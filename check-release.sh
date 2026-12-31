#!/usr/bin/env bash
# check-release.sh - is there something new to build, and exactly how?
#
# Tracks SukiSU-Ultra main HEAD + susfs4ksu branch HEAD. Without building
# anything it:
#   1. takes SukiSU main HEAD (never a tag: the manager everyone installs is
#      the CI build of main HEAD, and a tag is usually followed by a version
#      bump commit, so building the tag gives a kernel one version code
#      behind that manager) and computes its version code the same way the
#      kernel Kbuild and the manager do,
#   2. finds the newest susfs commit for the branch,
#   3. applies 10_enable_susfs_for_ksu.patch FOR REAL in a throwaway worktree
#      and runs the pipeline's own recovery (_recover_susfs_init_c(), which
#      also calls the selinux_hide.c / ksud_integration.c / dispatch.c
#      recoveries) plus the post-patch fixups on it - so the
#      verdict comes from the same code the build will run, not from counting
#      hunks. A file whose section is rejected but ends as the same file in an
#      older susfs commit gets that older section, in the build too
#      (_use_older_susfs_sections). If HEAD's KernelSU patch still doesn't fit
#      SukiSU, it tries the older versions of the whole patch and
#      suggests a split pin "<HEAD>+<older>" - kernel-side fixes from HEAD,
#      KernelSU wiring from the newest version that still fits - but only when
#      the commits being skipped touched nothing except that patch file, or
#      left its result alone (ksu_patch_same_result: the patch only follows
#      code tiann/KernelSU changed and susfs deletes anyway).
#      It only does this when that patch actually changed since the last
#      good build - if it didn't, the drift is on the SukiSU side and older
#      patches can't help,
#   3b. on STOP, prints a drift report: for every file with a rejected hunk,
#      which SukiSU commits changed it since the last good build (or that
#      SukiSU didn't touch it, so the susfs patch is what moved),
#   4. prints the exact ./build-kernel.sh command to run,
#   5. remembers that suggestion, and on the NEXT run asks whether you built,
#      flashed and tested it - answer 1 and it updates the known-good pins
#      in config.py by itself, commits config.py ("Pin SukiSU <code> +
#      susfs <sha7>") and pushes main to origin (--no-push: commit only,
#      nothing pushed). A matrix.json that was updated goes into the same
#      commit when PATCH_STATUS.json shows that the build used its kernel.
#      If config.py already had other local edits it saves
#      the pins but commits nothing - you commit by hand then.
#   5b. --susfs <commit> tests that one susfs commit instead of the branch
#      HEAD (e.g. an older one that made a good kernel) and prints the
#      commands for it. No fallbacks then. The list of newer commits it leaves
#      out is printed, so you can step through them one by one.
#   5c. --ksu <commit> tests that one SukiSU-Ultra commit instead of main
#      HEAD (e.g. the last commit before one susfs has not synced with yet).
#      Its own manager CI build must exist - kernel and manager version
#      codes must match.
#   6. (android13-5.15) takes amneziawg-linux-kernel-module master HEAD and
#      runs the build's own prepare_amneziawg_src() on it. If it fits, the
#      commands get --amneziawg-commit <HEAD> and answer 1 saves it too; if
#      not, the build keeps the known-good AmneziaWG pin - a broken AmneziaWG
#      upstream never blocks a kernel. (No compile here: the build proves it.)
#
# The known-good pins live in ONE place:
#   .github/workflows/scripts/config.py
#     DEFAULT_KSU_REF, DEFAULT_KSU_VERSION_CODE, DEFAULT_SUSFS_PINS,
#     DEFAULT_AMNEZIAWG_REF
# They are what every unpinned build uses (build-kernel.sh, build.py, both
# Actions workflows), so saving here also moves the defaults for forks/CI.
#
# Read-only for the build workspace. Clones into a cache dir.
#
# SukiSU and SukiSU_Patch come from ShirkNeko's Forgejo server (SukiSU-Nova
# left GitHub on 2026-11-16); SUSFS comes from GitLab.

set -uo pipefail

BRANCH="gki-android13-5.15"

FORGEJO="https://git.nya.shirkneko.top:20003/shirkneko"   # moved from git.zako.shirkneko.top:20004 on 2026-12-17
# Local source mirror (same rule as config.py): when <name>.git exists in
# $GKI_SOURCE_MIRROR (default ~/SukiSU-Repo-Backup/repos), it is read instead
# of the network. Refresh the mirror first (SukiSU-Repo-Backup/sync.sh).
# GKI_SOURCE_MIRROR=off uses the upstream URLs.
MIRROR="${GKI_SOURCE_MIRROR:-$HOME/SukiSU-Repo-Backup/repos}"
murl() {   # $1=mirror name $2=upstream url
    case "$MIRROR" in off|OFF|0|no|none|"") echo "$2"; return ;; esac
    if [ -f "$MIRROR/$1.git/HEAD" ]; then echo "file://$MIRROR/$1.git"; else echo "$2"; fi
}
SUKI_URL="$(murl SukiSU "$FORGEJO/SukiSU.git")"
SUSFS_URL="$(murl susfs4ksu "https://gitlab.com/simonpunk/susfs4ksu.git")"
AWG_URL="$(murl amneziawg-linux-kernel-module "https://github.com/amnezia-vpn/amneziawg-linux-kernel-module.git")"
KP_URL="$(murl SukiSU_KernelPatch_patch "$FORGEJO/SukiSU_KernelPatch_patch.git")"
case "$SUKI_URL" in file://*) echo "Sources: local mirror $MIRROR (run suki-backup-sync first for the newest commits)" ;; esac
CACHE="${GKI_CHECK_CACHE:-$HOME/.cache/gki-check}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILDER_DIR="$SCRIPT_DIR/.github/workflows/scripts"
CONFIG_PY="$BUILDER_DIR/config.py"
ASK=1
PUSH=1
# matrix.json refresh (update_matrix.py, 2-3 min) before the checks:
# "" = ask (interactive runs), 1 = refresh (--matrix), 0 = keep (--no-matrix).
# Without a terminal (--no-ask, CI) the committed matrix is kept; the
# update-matrix workflow refreshes that one.
MATRIX_UPDATE=""
SUSFS_FORCE=""
KSU_FORCE=""
KSU_FROM_CI=""

while [ $# -gt 0 ]; do
    case "$1" in
        --branch) BRANCH="$2"; shift 2 ;;
        --cache)  CACHE="$2"; shift 2 ;;
        --no-ask) ASK=0; shift ;;
        --no-push) PUSH=0; shift ;;
        --matrix) MATRIX_UPDATE=1; shift ;;
        --no-matrix) MATRIX_UPDATE=0; shift ;;
        --susfs)  [ $# -ge 2 ] || { echo "--susfs needs a susfs commit" >&2; exit 1; }
                  SUSFS_FORCE="$2"; shift 2 ;;
        --ksu)    [ $# -ge 2 ] || { echo "--ksu needs a SukiSU commit (or main)" >&2; exit 1; }
                  KSU_FORCE="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: $0 [--branch gki-android13-5.15|gki-android14-6.1|gki-android15-6.6] [--cache DIR] [--no-ask] [--no-push]"
            echo "          [--no-push]          answer 1 commits config.py (and an updated matrix.json) but does not push"
            echo "          [--matrix]           refresh matrix.json (update_matrix.py) first, without asking"
            echo "          [--no-matrix]        keep matrix.json as it is, without asking"
            echo "          [--susfs <commit>]   test this susfs commit instead of the branch HEAD"
            echo "          [--ksu <commit>]     test this SukiSU commit instead of main HEAD"
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done

if [ -t 1 ]; then
    R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[1m'; C=$'\e[36m'; N=$'\e[0m'
else
    R=""; G=""; Y=""; B=""; C=""; N=""
fi
ok()   { echo "  ${G}OK${N}    $*"; }
warn() { echo "  ${Y}WARN${N}  $*"; }
bad()  { echo "  ${R}STOP${N}  $*"; }
info() { echo "  ${C}INFO${N}  $*"; }
# a combination that was tried and doesn't fit - not the final verdict
tried() { echo "  ${Y}NO FIT${N} $*"; }
hdr()  { echo; echo "${B}=== $* ===${N}"; }

for c in git patch python3; do
    command -v "$c" >/dev/null || { echo "$c not found" >&2; exit 1; }
done
[ -f "$BUILDER_DIR/kernel_builder.py" ] || {
    echo "kernel_builder.py not found at $BUILDER_DIR" >&2
    echo "Run this script from the repo root (next to build-kernel.sh)." >&2
    exit 1; }

# ---- known-good pins, read from config.py ------------------------------------
# ast, not import: importing config.py does a network fetch at import time.
read_pins() {
    local out
    out="$(python3 - "$CONFIG_PY" <<'PY'
import ast, sys
vals = {}
for n in ast.parse(open(sys.argv[1]).read()).body:
    if isinstance(n, ast.Assign) and len(n.targets) == 1:
        name = getattr(n.targets[0], "id", None)
        if name in ("DEFAULT_KSU_REF", "DEFAULT_KSU_VERSION_CODE", "DEFAULT_SUSFS_PINS",
                    "DEFAULT_AMNEZIAWG_REF", "DEFAULT_KPM_REF", "DEFAULT_KPM_KPIMG_SHA256"):
            vals[name] = ast.literal_eval(n.value)
print(f"PINNED_KSU_REF={vals.get('DEFAULT_KSU_REF', '')}")
print(f"PINNED_KSU_VERSION_CODE={vals.get('DEFAULT_KSU_VERSION_CODE', '')}")
print(f"PINNED_AWG_REF={vals.get('DEFAULT_AMNEZIAWG_REF', '')}")
print(f"PINNED_KPM_REF={vals.get('DEFAULT_KPM_REF', '')}")
print(f"PINNED_KPM_SHA={vals.get('DEFAULT_KPM_KPIMG_SHA256', '')}")
for b, r in vals.get("DEFAULT_SUSFS_PINS", {}).items():
    print(f"SUSFS {b} {r}")
PY
)" || return 1
    PINNED_KSU_REF="$(printf '%s\n' "$out" | sed -n 's/^PINNED_KSU_REF=//p')"
    PINNED_KSU_VERSION_CODE="$(printf '%s\n' "$out" | sed -n 's/^PINNED_KSU_VERSION_CODE=//p')"
    PINNED_AWG_REF="$(printf '%s\n' "$out" | sed -n 's/^PINNED_AWG_REF=//p')"
    PINNED_KPM_REF="$(printf '%s\n' "$out" | sed -n 's/^PINNED_KPM_REF=//p')"
    PINNED_KPM_SHA="$(printf '%s\n' "$out" | sed -n 's/^PINNED_KPM_SHA=//p')"
    declare -gA PINNED_SUSFS=()
    while read -r _ b r; do PINNED_SUSFS[$b]="$r"; done \
        < <(printf '%s\n' "$out" | grep '^SUSFS ')
    [ -n "$PINNED_KSU_REF" ]
}
read_pins || { echo "Could not read DEFAULT_KSU_REF & co. from $CONFIG_PY" >&2; exit 1; }

mkdir -p "$CACHE"
SUKI="$CACHE/SukiSU-Ultra"
SUSFS="$CACHE/susfs4ksu"

sync_repo() {   # $1=url $2=dir $3=label
    if [ -d "$2/.git" ] || [ -f "$2/HEAD" ]; then
        echo "Updating $3..."
        # Re-point a cached clone whose remote moved (ShirkNeko's susfs4ksu
        # mirror was removed 2026-11-15; GitLab is used now).
        [ "$(git -C "$2" remote get-url origin 2>/dev/null)" = "$1" ] || {
            echo "  remote moved -> $1"
            git -C "$2" remote set-url origin "$1"; }
        # --force: upstream moves tags sometimes (SukiSU-Nova re-tagged v3.0.0
        # on 2026-11-16); without it git refuses the whole fetch with
        # "would clobber existing tag" and the cached copy goes stale.
        git -C "$2" fetch -q --tags --prune --force origin || {
            echo "  fetch failed - using cached copy (see the git error above)" >&2; return 0; }
    else
        echo "Cloning $3..."
        git clone -q --filter=blob:none --no-checkout "$1" "$2" || return 1
    fi
}
sync_repo "$SUKI_URL"  "$SUKI"  "SukiSU"       || exit 1
sync_repo "$SUSFS_URL" "$SUSFS" "susfs4ksu"    || exit 1
# AmneziaWG (never stops the run: on any trouble the known-good pin is used)
AWGREPO="$CACHE/amneziawg-linux-kernel-module"
if [ "$BRANCH" = "gki-android13-5.15" ]; then
    sync_repo "$AWG_URL" "$AWGREPO" "amneziawg-linux-kernel-module" || AWGREPO=""
else
    AWGREPO=""
fi

sha_of()   { git -C "$1" rev-parse -q --verify "$2^{commit}" 2>/dev/null; }

# A susfs pin is either "<sha>" or the split form "<kernel-side>+<KernelSU-patch>"
# (kernel_builder.py: _split_susfs_ref). These keep both forms comparable.
susfs_k()     { printf '%s' "${1%%+*}"; }                           # kernel-side part
susfs_p()     { case "$1" in *+*) printf '%s' "${1#*+}" ;; esac; }  # patch part or ""
norm_susfs() {  # both parts as full SHAs
    local k p
    [ -n "$1" ] || return 0
    k="$(sha_of "$SUSFS" "$(susfs_k "$1")")"; p="$(susfs_p "$1")"
    if [ -n "$p" ]; then printf '%s+%s' "$k" "$(sha_of "$SUSFS" "$p")"; else printf '%s' "$k"; fi
}
short_susfs() { local p; p="$(susfs_p "$1")"; printf '%s' "${1:0:8}${p:+"+${p:0:8}"}"; }

# ---- 0. follow-up on the build suggested last time ---------------------------
# When the script prints "Build this:" it saves that exact combination here.
# Next run it asks about THAT combination - not whatever upstream has moved to
# in the meantime - so answering "1" can never save something you didn't build.
PENDING="$CACHE/pending-$BRANCH"
BROKEN="$CACHE/broken-$BRANCH"
touch "$BROKEN"
# AmneziaWG commits marked broken (answer 3), one full SHA per line.
AWG_BROKEN="$CACHE/broken-amneziawg"
touch "$AWG_BROKEN"

MATRIX_JSON="$SCRIPT_DIR/.github/workflows/config/matrix.json"
MATRIX_REL=".github/workflows/config/matrix.json"
DEF_SUB="$(sed -n 's/^SUB_LEVEL="\([0-9]*\)".*/\1/p' "$SCRIPT_DIR/build-kernel.sh" 2>/dev/null | head -n 1)"
# kernel_tag of the enabled android13-5.15 row build-kernel.sh menu option 1
# uses (matrix.json text on stdin); nothing when there isn't exactly one.
default_kernel_tag() {
    python3 -c '
import json, sys
try:
    rows = json.load(sys.stdin).get("android13-5.15", [])
except Exception:
    sys.exit(0)
rows = [r for r in rows if str(r.get("sub_level")) == sys.argv[1] and r.get("enabled")]
if len(rows) == 1:
    print(rows[0].get("kernel_tag", ""))
' "$DEF_SUB" 2>/dev/null
}
matrix_tag_now()  { default_kernel_tag < "$MATRIX_JSON"; }
matrix_tag_head() { git -C "$SCRIPT_DIR" show "HEAD:$MATRIX_REL" 2>/dev/null | default_kernel_tag; }
short_tag() { if [[ "$1" =~ ^[0-9a-f]{40}$ ]]; then echo "${1:0:12}"; else echo "$1"; fi; }

# Did a build of this SukiSU + susfs really use this kernel? Read from the
# "sources" block of the builds' PATCH_STATUS.json (the commits checked out).
tested_kernel() {   # $1=ksu sha  $2=susfs sha (kernel-side part)  $3=kernel_tag from matrix.json
    local f
    for f in "$HOME"/gki-workspace/*/PATCH_STATUS.json; do
        [ -f "$f" ] || continue
        python3 - "$f" "$1" "$2" "$3" <<'PY' && return 0
import json, sys
path, ksu, susfs, tag = sys.argv[1:]
try:
    src = json.load(open(path)).get("sources", {})
except Exception:
    sys.exit(1)
k = src.get("kernel", {})
ok = (src.get("sukisu", {}).get("commit") == ksu
      and src.get("susfs", {}).get("commit") == susfs
      and tag != "" and tag in (k.get("commit"), k.get("tag")))
sys.exit(0 if ok else 1)
PY
    done
    return 1
}

save_pins() {   # $1=ksu sha  $2=susfs sha  $3=version code  [$4=amneziawg sha] [$5=kpm sha $6=kpimg sha256] -> edits config.py
    # temp file in the same dir so the final mv is an atomic rename
    local tmp; tmp="$(mktemp "$BUILDER_DIR/.config.py.XXXXXX")" || return 1
    python3 - "$CONFIG_PY" "$tmp" "$BRANCH" "$1" "$2" "$3" "${4:-}" "${5:-}" "${6:-}" <<'PY' || { rm -f "$tmp"; return 1; }
import ast, re, sys
src_path, dst, branch, ksu, susfs, code, awg, kpm, kpm_sha = sys.argv[1:]
s = open(src_path).read()

def sub1(pattern, repl, text):
    new, n = re.subn(pattern, repl, text, count=1, flags=re.M)
    if n != 1:
        sys.exit(f"pattern not found: {pattern}")
    return new

if branch == "gki-android13-5.15":
    # the phone build moves the SukiSU pin + version code too
    s = sub1(r'^DEFAULT_KSU_REF = "[^"]*"', f'DEFAULT_KSU_REF = "{ksu}"', s)
    s = sub1(r'^DEFAULT_KSU_VERSION_CODE = \d+', f'DEFAULT_KSU_VERSION_CODE = {code}', s)
if awg:
    if not re.fullmatch(r"[0-9a-f]{40}", awg):
        sys.exit(f"not a full AmneziaWG commit SHA: {awg}")
    s = sub1(r'^DEFAULT_AMNEZIAWG_REF = "[^"]*"', f'DEFAULT_AMNEZIAWG_REF = "{awg}"', s)
if kpm:
    if not re.fullmatch(r"[0-9a-f]{40}", kpm) or not re.fullmatch(r"[0-9a-f]{64}", kpm_sha):
        sys.exit(f"not a full KernelPatch SHA / kpimg sha256: {kpm} {kpm_sha}")
    s = sub1(r'^DEFAULT_KPM_REF = "[^"]*"', f'DEFAULT_KPM_REF = "{kpm}"', s)
    s = sub1(r'^DEFAULT_KPM_KPIMG_SHA256 = "[^"]*"', f'DEFAULT_KPM_KPIMG_SHA256 = "{kpm_sha}"', s)

line = re.compile(r'^(\s*)"' + re.escape(branch) + r'": "[0-9a-f+]*",', re.M)
if line.search(s):
    s = line.sub(lambda m: f'{m.group(1)}"{branch}": "{susfs}",', s, count=1)
else:   # branch not pinned yet: add it before the closing brace of the dict
    s = sub1(r'^(DEFAULT_SUSFS_PINS = \{\n(?:.*\n)*?)(\})',
             lambda m: f'{m.group(1)}    "{branch}": "{susfs}",\n{m.group(2)}', s)

# must still parse and hold exactly what we meant to write
vals = {}
for n in ast.parse(s).body:
    if isinstance(n, ast.Assign) and len(n.targets) == 1:
        vals[getattr(n.targets[0], "id", None)] = n.value
pins = ast.literal_eval(vals["DEFAULT_SUSFS_PINS"])
assert pins.get(branch) == susfs
if branch == "gki-android13-5.15":
    assert ast.literal_eval(vals["DEFAULT_KSU_REF"]) == ksu
    assert ast.literal_eval(vals["DEFAULT_KSU_VERSION_CODE"]) == int(code)
if awg:
    assert ast.literal_eval(vals["DEFAULT_AMNEZIAWG_REF"]) == awg
if kpm:
    assert ast.literal_eval(vals["DEFAULT_KPM_REF"]) == kpm
    assert ast.literal_eval(vals["DEFAULT_KPM_KPIMG_SHA256"]) == kpm_sha
open(dst, "w").write(s)
PY
    chmod --reference="$CONFIG_PY" "$tmp" 2>/dev/null
    mv -f "$tmp" "$CONFIG_PY"
}

commit_pins() {   # $1=commit message  $2=1 if config.py had no other edits  [$3=version code] [more paths: matrix.json, kpm/ files]
    local g=(git -C "$SCRIPT_DIR") br sha msg="$1" clean="$2" code="${3:-}" what="config.py only"
    shift 3 2>/dev/null || shift $#
    if [ "$clean" != 1 ]; then
        warn "config.py had other local edits (or this is not a git clone) -"
        echo "        nothing committed. Commit and push it by hand${1:+, with:}"
        [ $# -gt 0 ] && printf '          %s\n' "${@#"$SCRIPT_DIR"/}"
        return 0
    fi
    if "${g[@]}" diff --quiet HEAD -- "$CONFIG_PY" "$@"; then
        info "config.py already holds these pins - nothing to commit."
        return 0
    fi
    if [ $# -gt 0 ]; then
        # new kpimg must be known to git before a commit with paths can take it
        "${g[@]}" add -- "$@" 2>/dev/null
        what="config.py"
        case " $* " in *"/matrix.json "*) what="$what + matrix.json" ;; esac
        case " $* " in *"/kpm/kpimg-"*) what="$what + kpm/" ;; esac
    fi
    if ! "${g[@]}" commit -q -m "$msg" -- "$CONFIG_PY" "$@"; then
        warn "git commit failed - the files are saved, commit and push them by hand."
        return 0
    fi
    sha="$("${g[@]}" rev-parse --short HEAD)"
    ok "Committed $sha  \"$msg\"  ($what)"
    br="$("${g[@]}" symbolic-ref -q --short HEAD)"
    if [ "$PUSH" != 1 ]; then
        echo "        --no-push: not pushed. Push it yourself: git push origin main"
    elif [ "$br" != "main" ]; then
        warn "Current branch is '${br:-detached}', not main - not pushed."
    elif "${g[@]}" push -q origin main; then
        ok "Pushed main to origin - CI and forks (after Sync fork) use the new pins."
        [ -n "$code" ] && echo "        Release: tag v$code on $sha (the pushed main HEAD)."
    else
        warn "git push failed - the commit is local. Run:"
        echo "        git pull --rebase origin main && git push origin main"
    fi
}

# The kpimg a --kpm-commit build made: kpimg-<ref7> next to PATCH_STATUS.json in
# a build folder, PATCH_STATUS.json saying it was built from source (not
# FALLBACK) with exactly this sha256. Prints "<path> <sha256>", newest first.
tested_kpimg() {   # $1=KernelPatch sha
    local f dir sum
    for f in $(ls -t "$HOME"/gki-workspace/*/kpimg-"${1:0:7}" 2>/dev/null); do
        dir="$(dirname "$f")"
        [ -f "$dir/PATCH_STATUS.json" ] || continue
        sum="$(sha256sum "$f" | cut -d' ' -f1)"
        python3 - "$dir/PATCH_STATUS.json" "$1" "$sum" <<'PY' || continue
import json, sys
d = json.load(open(sys.argv[1])).get("patches", {}).get("kpm_image_patch", {})
det = d.get("detail", "")
ok = (d.get("status") == "applied" and not det.startswith("FALLBACK")
      and f"KernelPatch {sys.argv[2][:12]} built from source" in det
      and f"kpimg sha256 {sys.argv[3]}" in det)
sys.exit(0 if ok else 1)
PY
        printf '%s %s\n' "$f" "$sum"
        return 0
    done
    return 1
}

if [ -s "$PENDING" ]; then
    # 5th field (AmneziaWG sha) is empty in files written by older versions,
    # 6th (KernelPatch sha) is new since 2026-12-01, 7th (kernel_tag, when
    # matrix.json moved) since 2026-12-24; "-" = none
    read -r P_KSU P_SUSFS P_CODE P_DATE P_AWG P_KPM P_KERNEL < "$PENDING"
    [ "${P_KERNEL:-}" = "-" ] && P_KERNEL=""
    # kernel part done: none, already committed, or matrix.json was put back
    P_KERNEL_SAVED=0
    { [ -z "${P_KERNEL:-}" ] || [ "$(matrix_tag_head)" = "$P_KERNEL" ] \
        || [ "$(matrix_tag_now)" != "$P_KERNEL" ]; } && P_KERNEL_SAVED=1
    [ "${P_AWG:-}" = "-" ] && P_AWG=""
    [ "${P_KPM:-}" = "-" ] && P_KPM=""
    PIN_NOW="$(git -C "$SUKI" rev-parse -q --verify "$PINNED_KSU_REF^{commit}" 2>/dev/null)"
    P_KSU_SAVED=0
    [ "$P_KSU" = "$PIN_NOW" ] && [ "$P_SUSFS" = "$(norm_susfs "${PINNED_SUSFS[$BRANCH]:-}")" ] && P_KSU_SAVED=1
    if [ "$P_KSU_SAVED" = 1 ] && [ "$P_KERNEL_SAVED" = 1 ] && { [ -z "${P_AWG:-}" ] || [ "$P_AWG" = "$PINNED_AWG_REF" ]; } \
       && { [ -z "${P_KPM:-}" ] || [ "$P_KPM" = "$PINNED_KPM_REF" ]; }; then
        rm -f "$PENDING"          # already saved (e.g. by hand)
    elif [ "$ASK" = 1 ] && [ -t 0 ]; then
        hdr "Last suggested build ($P_DATE)"
        echo "  SukiSU  ${P_KSU:0:8}   version $P_CODE"
        echo "  susfs   $(short_susfs "$P_SUSFS")   ($BRANCH)"
        [ -n "${P_AWG:-}" ] && echo "  AmneziaWG ${P_AWG:0:8}"
        [ -n "${P_KPM:-}" ] && echo "  KernelPatch ${P_KPM:0:8} (built from source)"
        [ -n "${P_KERNEL:-}" ] && echo "  kernel  5.15.$DEF_SUB @ $(short_tag "$P_KERNEL")"
        echo
        echo "  Did you build, flash and test it?"
        echo "    1) Yes, it works  - save it as the new known-good build"
        echo "    2) Not yet        - ask me again next time"
        echo "    3) It's broken    - never suggest this combination again"
        read -rp "  Choice [1/2/3, Enter = 2]: " ans
        case "$ans" in
            1)
                # auto-commit only when config.py has no other local edits,
                # so the commit holds the pins and nothing else
                CFG_CLEAN=0
                git -C "$SCRIPT_DIR" rev-parse -q --git-dir >/dev/null 2>&1 &&
                    git -C "$SCRIPT_DIR" diff --quiet HEAD -- "$CONFIG_PY" 2>/dev/null && CFG_CLEAN=1
                if [ "$BRANCH" = "gki-android13-5.15" ]; then
                    COMMIT_MSG="Pin SukiSU $P_CODE + susfs ${P_SUSFS:0:7}"
                else
                    COMMIT_MSG="Pin susfs $BRANCH ${P_SUSFS:0:7}"
                fi
                [ -n "${P_AWG:-}" ] && [ "$P_AWG" != "$PINNED_AWG_REF" ] &&
                    COMMIT_MSG="$COMMIT_MSG + AmneziaWG ${P_AWG:0:7}"
                # new KernelPatch: take the kpimg that build made and tested
                KP_SAVE=""; KP_SUM=""; KP_FILES=()
                if [ -n "${P_KPM:-}" ] && [ "$P_KPM" != "$PINNED_KPM_REF" ]; then
                    if KP_FOUND="$(tested_kpimg "$P_KPM")"; then
                        KP_SRC="${KP_FOUND% *}"; KP_SUM="${KP_FOUND#* }"
                        KP_NEW_FILE="$BUILDER_DIR/kpm/kpimg-${P_KPM:0:7}"
                        KP_OLD_FILE="$BUILDER_DIR/kpm/kpimg-${PINNED_KPM_REF:0:7}"
                        if install -m 644 "$KP_SRC" "$KP_NEW_FILE"; then
                            KP_SAVE="$P_KPM"; KP_FILES=("$KP_NEW_FILE")
                            if [ "$KP_OLD_FILE" != "$KP_NEW_FILE" ] && [ -f "$KP_OLD_FILE" ]; then
                                rm -f "$KP_OLD_FILE"; KP_FILES+=("$KP_OLD_FILE")
                            fi
                            COMMIT_MSG="$COMMIT_MSG + KernelPatch ${P_KPM:0:7}"
                            ok "kpimg-${P_KPM:0:7} taken from $(dirname "$KP_SRC") (sha256 ${KP_SUM:0:16}...)."
                        fi
                    fi
                    if [ -z "$KP_SAVE" ]; then
                        warn "No tested kpimg-${P_KPM:0:7} found (the build fell back, or ran elsewhere) -"
                        echo "        the KernelPatch pin stays ${PINNED_KPM_REF:0:8}; the rest is saved."
                    fi
                fi
                # matrix.json changed since the last commit: goes into the same
                # commit, but only when the build used exactly that kernel
                MX_FILES=(); MX_NOW=""
                if [ "$BRANCH" = "gki-android13-5.15" ] &&
                   ! git -C "$SCRIPT_DIR" diff --quiet HEAD -- "$MATRIX_JSON" 2>/dev/null; then
                    MX_NOW="$(matrix_tag_now)"
                    if tested_kernel "$P_KSU" "$(susfs_k "$P_SUSFS")" "$MX_NOW"; then
                        MX_FILES=("$MATRIX_JSON")
                        [ "$MX_NOW" != "$(matrix_tag_head)" ] &&
                            COMMIT_MSG="$COMMIT_MSG + kernel 5.15.$DEF_SUB $(short_tag "$MX_NOW")"
                    else
                        warn "matrix.json changed, but no build of this combination with its kernel"
                        echo "        ($(short_tag "${MX_NOW:-?}")) was found in ~/gki-workspace - matrix.json is not committed."
                    fi
                fi
                if save_pins "$P_KSU" "$P_SUSFS" "$P_CODE" "${P_AWG:-}" "$KP_SAVE" "$KP_SUM"; then
                    rm -f "$PENDING"
                    [ "$BRANCH" = "gki-android13-5.15" ] && {
                        PINNED_KSU_REF="$P_KSU"; PINNED_KSU_VERSION_CODE="$P_CODE"; }
                    PINNED_SUSFS[$BRANCH]="$P_SUSFS"
                    [ -n "${P_AWG:-}" ] && PINNED_AWG_REF="$P_AWG"
                    [ -n "$KP_SAVE" ] && { PINNED_KPM_REF="$KP_SAVE"; PINNED_KPM_SHA="$KP_SUM"; }
                    ok "Saved as the known-good build in config.py."
                    commit_pins "$COMMIT_MSG" "$CFG_CLEAN" "$([ "$BRANCH" = "gki-android13-5.15" ] && echo "$P_CODE")" "${MX_FILES[@]}" "${KP_FILES[@]}"
                else
                    bad "Could not update config.py - pins unchanged. Edit them by hand."
                fi ;;
            3)
                # Mark only what was new in that build: a new AmneziaWG on
                # top of the known-good SukiSU/susfs must not block those.
                if [ "$P_KSU_SAVED" = 0 ]; then
                    echo "$P_KSU $P_SUSFS $P_DATE" >> "$BROKEN"
                    warn "SukiSU ${P_KSU:0:8} + susfs $(short_susfs "$P_SUSFS") marked as broken (list: $BROKEN)."
                fi
                if [ -n "${P_AWG:-}" ] && [ "$P_AWG" != "$PINNED_AWG_REF" ]; then
                    echo "$P_AWG" >> "$AWG_BROKEN"
                    warn "AmneziaWG ${P_AWG:0:8} marked as broken (list: $AWG_BROKEN)."
                fi
                if [ -n "${P_KPM:-}" ] && [ "$P_KPM" != "$PINNED_KPM_REF" ]; then
                    echo "$P_KPM" >> "$CACHE/broken-kpm"
                    warn "KernelPatch ${P_KPM:0:8} marked as broken (list: $CACHE/broken-kpm)."
                fi
                rm -f "$PENDING"
                if [ "$P_KERNEL_SAVED" = 0 ]; then
                    warn "matrix.json still has the new kernel $(short_tag "$P_KERNEL"). To go back to the committed one:"
                    echo "        git restore $MATRIX_REL"
                else
                    echo "        It won't be suggested again."
                fi ;;
            *)
                echo "  OK, asking again next time." ;;
        esac
    fi
fi

# ---- matrix.json: refresh from Google or keep --------------------------------
# build-kernel.sh menu option 1 builds the kernel commit matrix.json holds
# for its SUB_LEVEL; update_matrix.py moves it to Google's newest commit.
# Asked after the follow-up question above, so answer 1 there still sees the
# matrix the tested build used.
MATRIX_STATE=""
if [ "$BRANCH" = "gki-android13-5.15" ]; then
    if [ -z "$MATRIX_UPDATE" ]; then
        if [ "$ASK" = 1 ] && [ -t 0 ] && [ -z "${GITHUB_ACTIONS:-}" ]; then
            echo
            echo "${B}matrix.json${N} (kernel commit for build-kernel.sh menu option 1)"
            echo "    1) Update matrix first   - take Google's newest commit (~2-3 min)"
            echo "    2) Continue              - use the matrix as it is"
            read -rp "  Choice [1/2, Enter = 2]: " ans
            [ "$ans" = 1 ] && MATRIX_UPDATE=1 || MATRIX_UPDATE=0
        else
            MATRIX_UPDATE=0
        fi
    fi
    if [ "$MATRIX_UPDATE" = 1 ]; then
        MATRIX_LOG="${TMPDIR:-/tmp}/check-release-update-matrix.log"
        echo "Refreshing matrix.json from Google (update_matrix.py)..."
        if (cd "$SCRIPT_DIR/.github/workflows/config" && python3 update_matrix.py) > "$MATRIX_LOG" 2>&1; then
            if grep -q "matrix.json updated" "$MATRIX_LOG"; then
                ok "matrix.json refreshed:"
                grep -E '^\s+[~+] ' "$MATRIX_LOG" | sed 's/^ */        /'
                MATRIX_STATE="refreshed now"
            else
                ok "matrix.json already has Google's newest commits."
                MATRIX_STATE="checked now, up to date"
            fi
            if grep -q "untagged LTS scan failed" "$MATRIX_LOG"; then
                warn "Google's -lts branch could not be read - the kernel commit may not be the newest (log: $MATRIX_LOG)"
                MATRIX_STATE="branch scan FAILED - may not be the newest"
            fi
        else
            warn "update_matrix.py failed (log: $MATRIX_LOG) - using matrix.json as it is."
            MATRIX_STATE="refresh FAILED - may not be the newest"
        fi
    else
        MATRIX_STATE="not refreshed this run"
    fi
fi

uapi_of() {     # $1=ref -> number or nothing
    git -C "$SUKI" show "$1:uapi/supercall.h" 2>/dev/null \
        | grep -m1 -oE "KERNEL_SU_UAPI_VERSION = [0-9]+" | grep -oE "[0-9]+$"
}
version_code_of() {   # $1=sha -> same formula as kernel/Kbuild and the manager
    # Up to 30000 Kbuild subtracts the offset, since the Forgejo move
    # (b938c53c, 35000) it adds it - the sign is read from the KSU_VERSION
    # line of that commit's own Kbuild, same as kernel_builder.py does.
    local kb base off count sign
    kb="$(git -C "$SUKI" show "$1:kernel/Kbuild" 2>/dev/null)"
    base="$(printf '%s\n' "$kb" | grep -m1 -E '^VERSION_BASE[[:space:]]*:=' | grep -oE '[0-9]+$')"
    off="$(printf '%s\n'  "$kb" | grep -m1 -E '^VERSION_OFFSET[[:space:]]*:=' | grep -oE '[0-9]+$')"
    sign="$(printf '%s\n' "$kb" | grep -E '^KSU_VERSION[[:space:]]*:=' \
        | sed -n 's/.*\$(VERSION_BASE)[[:space:]]*+[[:space:]]*\$(LOCAL_COUNT)[[:space:]]*\([+-]\)[[:space:]]*\$(VERSION_OFFSET).*/\1/p')"
    count="$(git -C "$SUKI" rev-list --count "$1" 2>/dev/null)"
    [ -n "$base" ] && [ -n "$off" ] && [ -n "$count" ] || return 1
    [ "$(printf '%s\n' "$sign" | grep -c .)" = 1 ] || return 1
    if [ "$sign" = "+" ]; then
        echo $(( base + count + off ))
    else
        echo $(( base + count - off ))
    fi
}
repo_name_of() {   # $1=sha -> REPO_NAME from that commit's Kbuild (log line "<name> version:")
    git -C "$SUKI" show "$1:kernel/Kbuild" 2>/dev/null \
        | sed -n 's/^REPO_NAME[[:space:]]*:=[[:space:]]*\([^[:space:]]*\).*/\1/p' | head -n1
}

# ---- 1. which SukiSU to build ------------------------------------------------
hdr "SukiSU (Forgejo)"

PIN_SHA="$(sha_of "$SUKI" "$PINNED_KSU_REF")"
# The pin is a full hash. When SukiSU rewrites main or moves a tag (on
# 2026-11-17 the 35000 pin b938c53c was left on no branch or tag), a fresh
# clone doesn't have the pinned commit; Forgejo still gives it by hash, but
# may drop it at its next git gc. kernel_builder.py fetches it the same way.
PIN_STATE=ok
if [ -z "$PIN_SHA" ] && [[ "$PINNED_KSU_REF" =~ ^[0-9a-f]{40}$ ]]; then
    git -C "$SUKI" fetch -q origin "$PINNED_KSU_REF" 2>/dev/null \
        && PIN_SHA="$(sha_of "$SUKI" "$PINNED_KSU_REF")"
fi
if [ -z "$PIN_SHA" ]; then
    PIN_STATE=gone
elif [ -z "$(git -C "$SUKI" branch -r --contains "$PIN_SHA" 2>/dev/null)" ] \
     && [ -z "$(git -C "$SUKI" tag --list 'v[0-9]*' --contains "$PIN_SHA" 2>/dev/null)" ]; then
    PIN_STATE=orphan
fi
MAIN_SHA="$(sha_of "$SUKI" origin/main)"
MAIN_UAPI="$(uapi_of origin/main)"; : "${MAIN_UAPI:=?}"

# Always main HEAD: the manager CI builds (and the release APK) come from main,
# and SukiSU tags a release BEFORE bumping VERSION_TAG in kernel/Kbuild, so the
# tag itself is one version code behind the manager people install. The newest
# tag is only shown for reference (handy for the release notes).
#
# Default since 35196: the commit of the newest OFFICIAL manager build, i.e.
# the "manager-ci" release on SukiSU-Nova's Forgejo
# ($FORGEJO/SukiSU/releases/tag/manager-ci; on Codeberg zako_nya/SukiSU until
# 35201). main can be a few manager-only commits ahead with no official APK
# for them yet, and kernel and manager must show the same version.
# "--ksu main" builds main HEAD.
# The commit is read from the release text ("- Commit: `<sha>`"): since the
# move back to Forgejo (35204) the git tag "manager-ci" is no longer moved
# with the release and points at an older commit. The git tag is only the
# fallback when the release text can't be read.
manager_ci_sha() {
    local rel="${MIRROR%/repos}/releases/SukiSU/releases.json" json=""
    case "$MIRROR" in off|OFF|0|no|none|"") rel="" ;; esac
    if [ -n "$rel" ] && [ -f "$rel" ]; then
        json="$(jq -r '.[] | select(.tag_name=="manager-ci") | .body' "$rel" 2>/dev/null)"
    else
        json="$(curl -fsS -m 30 "${FORGEJO%/shirkneko}/api/v1/repos/shirkneko/SukiSU/releases/tags/manager-ci" 2>/dev/null \
            | jq -r '.body' 2>/dev/null)"
    fi
    printf '%s\n' "$json" | grep -m1 -oE 'Commit: `[0-9a-f]{40}`' | grep -oE '[0-9a-f]{40}'
}
CAND_SHA="$MAIN_SHA"; CAND_LABEL="main"
CI_SHA=""
CI_REL_SHA="$(manager_ci_sha)"
if [ -n "$CI_REL_SHA" ]; then
    CI_SHA="$(sha_of "$SUKI" "$CI_REL_SHA")"
    [ -z "$CI_SHA" ] && warn "manager-ci release names commit ${CI_REL_SHA:0:8}, not in the SukiSU clone (run suki-backup-sync)"
fi
if [ -z "$CI_SHA" ]; then
    CI_SHA="$(sha_of "$SUKI" manager-ci)"
    [ -n "$CI_SHA" ] && warn "manager-ci release text not readable - using the git tag manager-ci (${CI_SHA:0:8}), check its version against the APK"
fi
if [ "$KSU_FORCE" = "main" ]; then
    KSU_FORCE=""
elif [ -z "$KSU_FORCE" ] && [ -n "$CI_SHA" ] \
     && git -C "$SUKI" merge-base --is-ancestor "$CI_SHA" "$MAIN_SHA" 2>/dev/null; then
    KSU_FORCE="$CI_SHA"; KSU_FROM_CI=1
fi
# --ksu <commit>: this SukiSU commit instead of main HEAD (must be on main).
if [ -n "$KSU_FORCE" ]; then
    CAND_SHA="$(sha_of "$SUKI" "$KSU_FORCE")"
    if [ -z "$CAND_SHA" ]; then
        bad "--ksu $KSU_FORCE: no such commit in SukiSU"; exit 1
    fi
    if ! git -C "$SUKI" merge-base --is-ancestor "$CAND_SHA" "$MAIN_SHA" 2>/dev/null; then
        bad "--ksu ${CAND_SHA:0:8} is not on main"; exit 1
    fi
    CAND_LABEL="SukiSU"
    MAIN_UAPI="$(uapi_of "$CAND_SHA")"; : "${MAIN_UAPI:=?}"   # UAPI of the chosen commit
fi
BUILDING="building main"
[ -n "$KSU_FORCE" ] && BUILDING="building ${CAND_SHA:0:8} (--ksu)"
[ -n "$KSU_FROM_CI" ] && BUILDING="building ${CAND_SHA:0:8} (manager-ci = newest official manager)"
# Version tags only (v1.2.3, v4.3.0-r2): SukiSU-Nova also keeps a moving
# "manager-ci" tag on main HEAD, which is not a release.
NEWEST_TAG="$(git -C "$SUKI" tag --list 'v[0-9]*' --sort=-creatordate | head -n1)"
if [ -n "$NEWEST_TAG" ]; then
    TAG_SHA="$(sha_of "$SUKI" "$NEWEST_TAG")"
    if [ "$TAG_SHA" = "$MAIN_SHA" ]; then
        echo "  Newest tag: ${B}$NEWEST_TAG${N} - main HEAD is the tag itself (UAPI $MAIN_UAPI)."
    elif git -C "$SUKI" merge-base --is-ancestor "$TAG_SHA" "$MAIN_SHA" 2>/dev/null; then
        echo "  Newest tag: ${B}$NEWEST_TAG${N} ($(version_code_of "$TAG_SHA" || echo '?')) - main is" \
             "$(git -C "$SUKI" rev-list --count "$TAG_SHA..$MAIN_SHA") commit(s) ahead, $BUILDING (UAPI $MAIN_UAPI)."
    else
        echo "  Newest tag: $NEWEST_TAG (not on main) - $BUILDING (UAPI $MAIN_UAPI)."
    fi
fi
CAND_CODE="$(version_code_of "$CAND_SHA")" || CAND_CODE="?"

printf "  %-10s %-10s %-12s %s\n" "" "SHA" "DATE" "VERSION"
printf "  %-10s %-10s %-12s %s\n" "built" "${PIN_SHA:0:8}" \
    "$(git -C "$SUKI" log -1 --format=%cs "$PIN_SHA" 2>/dev/null)" "$PINNED_KSU_VERSION_CODE"
if [ -n "$KSU_FORCE" ]; then
    printf "  %-10s %-10s %-12s %s\n" "chosen" "${CAND_SHA:0:8}" \
        "$(git -C "$SUKI" log -1 --format=%cs "$CAND_SHA")" "$CAND_CODE  ($([ -n "$KSU_FROM_CI" ] && echo 'manager-ci' || echo '--ksu'))"
    if [ "$CAND_SHA" != "$MAIN_SHA" ]; then
        printf "  %-10s %-10s %-12s %s\n" "main" "${MAIN_SHA:0:8}" \
            "$(git -C "$SUKI" log -1 --format=%cs "$MAIN_SHA")" "$(version_code_of "$MAIN_SHA" || echo '?')  (left out)"
        echo "  Newer kernel commits left out:"
        git -C "$SUKI" log --oneline --no-decorate "$CAND_SHA..$MAIN_SHA" -- kernel uapi 2>/dev/null \
            | sed 's/^/      /' | grep . || echo "      (none - only manager/CI commits)"
    fi
else
    printf "  %-10s %-10s %-12s %s\n" "newest" "${CAND_SHA:0:8}" \
        "$(git -C "$SUKI" log -1 --format=%cs "$CAND_SHA")" "$CAND_CODE"
fi

case "$PIN_STATE" in
    orphan)
        warn "The pinned SukiSU ${PIN_SHA:0:8} is no longer on any branch or version tag"
        echo "        (upstream rewrote main or moved a tag). It still builds - it is"
        echo "        fetched by hash - but the server can drop it at any time. Build,"
        echo "        test and release a newer commit soon, so the pin is on main again." ;;
    gone)
        warn "The pinned SukiSU ${PINNED_KSU_REF:0:8} can't be fetched from $SUKI_URL any more."
        echo "        Nobody can build the current pin now (not CI, not forks). Build,"
        echo "        test and release a newer commit." ;;
esac

KSU_NEW=0
if [ "$CAND_SHA" != "$PIN_SHA" ]; then
    KSU_NEW=1
    n_all="$(git -C "$SUKI" rev-list --count "$PIN_SHA..$CAND_SHA" 2>/dev/null || echo '?')"
    kernel_log="$(git -C "$SUKI" log --oneline --no-decorate "$PIN_SHA..$CAND_SHA" -- kernel uapi 2>/dev/null)"
    n_kernel="$(printf '%s' "$kernel_log" | grep -c . || true)"
    echo
    echo "  $n_all new commit(s) since the last build, ${B}$n_kernel${N} of them touch kernel/ or uapi/:"
    if [ -n "$kernel_log" ]; then
        printf '%s\n' "$kernel_log" | head -n 15 | sed 's/^/      /'
    else
        echo "      (none - manager/CI changes only)"
    fi
fi

# ---- 2. susfs ----------------------------------------------------------------
hdr "susfs4ksu ($BRANCH)"
SUSFS_PIN="${PINNED_SUSFS[$BRANCH]:-}"
SUSFS_PIN_FULL="$(norm_susfs "$SUSFS_PIN")"
SUSFS_PIN_K="$(susfs_k "$SUSFS_PIN_FULL")"
SUSFS_HEAD="$(sha_of "$SUSFS" "origin/$BRANCH")"
[ -n "$SUSFS_HEAD" ] || { bad "branch $BRANCH does not exist on $SUSFS_URL"; exit 1; }
if [ -n "$SUSFS_FORCE" ]; then
    # --susfs <commit>: this commit instead of HEAD, no re-base walk, no fallbacks.
    SUSFS_BRANCH_HEAD="$SUSFS_HEAD"
    SUSFS_HEAD="$(sha_of "$SUSFS" "$SUSFS_FORCE")"
    if [ -z "$SUSFS_HEAD" ]; then
        bad "--susfs $SUSFS_FORCE: no such commit in susfs4ksu"; exit 1
    fi
    if ! git -C "$SUSFS" merge-base --is-ancestor "$SUSFS_HEAD" "$SUSFS_BRANCH_HEAD" 2>/dev/null; then
        bad "--susfs ${SUSFS_HEAD:0:8} is not on branch $BRANCH"; exit 1
    fi
    [ -n "$SUSFS_PIN" ] && echo "  built   $(short_susfs "$SUSFS_PIN_FULL")"
    echo "  chosen  $(git -C "$SUSFS" log -1 --format='%h  %ad  %s' --date=short "$SUSFS_HEAD")  (--susfs)"
    if [ "$SUSFS_HEAD" != "$SUSFS_BRANCH_HEAD" ]; then
        echo "  newer commits left out ($(git -C "$SUSFS" rev-list --count "$SUSFS_HEAD..$SUSFS_BRANCH_HEAD"), newest first) - each one can be tried with --susfs:"
        git -C "$SUSFS" log --format='      %h  %ad  %s' --date=short "$SUSFS_HEAD..$SUSFS_BRANCH_HEAD" \
            | head -n 25
    fi
    # The build keeps SukiSU's module preinit only when the susfs kernel-side
    # patch wires it (kernel_builder.py _susfs_wires_preinit, susfs 3ebb8a6+).
    if ! git -C "$SUSFS" show "$SUSFS_HEAD:kernel_patches/50_add_susfs_in_${BRANCH}.patch" 2>/dev/null \
         | grep -q ksu_setup_preinit_file; then
        echo "  INFO  this susfs is older than SUSFS module preinit support - the build"
        echo "        compiles SukiSU's module preinit out (like v41030 and older)."
    fi
elif [ -z "$SUSFS_PIN" ]; then
    echo "  HEAD   ${SUSFS_HEAD:0:8}  (no known-good pin for this branch in config.py yet)"
elif [ "$SUSFS_HEAD" != "$SUSFS_PIN_K" ]; then
    echo "  built  $(short_susfs "$SUSFS_PIN_FULL")"
    echo "  HEAD   ${SUSFS_HEAD:0:8}  ($(git -C "$SUSFS" rev-list --count "$SUSFS_PIN_K..$SUSFS_HEAD" 2>/dev/null || echo '?') new):"
    git -C "$SUSFS" log --oneline --no-decorate "$SUSFS_PIN_K..$SUSFS_HEAD" 2>/dev/null \
        | head -n 15 | sed 's/^/      /'
else
    echo "  HEAD   ${SUSFS_HEAD:0:8}  (same as last build)"
fi

# susfs_same_code <old> <new>: true when everything under kernel_patches/ is
# the same code - only .patch files differ, and only in line numbers, index
# lines and unchanged context lines (a "rebase onto 5.15.X" commit). Such a
# commit adds nothing to the kernel, but its new context can stop fitting our
# sub_level (054b2432 "rebase onto 5.15.211" failed on fs/namespace.c on 220).
susfs_same_code() {
    local old="$1" new="$2" f
    while read -r f; do
        [ -n "$f" ] || continue
        case "$f" in *.patch) ;; *) return 1 ;; esac
        python3 - "$SUSFS" "$old" "$new" "$f" <<'PY' || return 1
import subprocess, sys
repo, old, new, path = sys.argv[1:]
def body(ref):
    r = subprocess.run(["git", "-C", repo, "show", f"{ref}:{path}"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        return None
    # only the lines the patch adds/removes, per file - not context/@@/index
    out, cur = [], None
    for l in r.stdout.splitlines():
        if l.startswith("+++ ") or l.startswith("--- "):
            if l.startswith("+++ "):
                cur = l[4:].split("\t")[0]
            continue
        if l.startswith(("+", "-")):
            out.append((cur, l))
    return out
a, b = body(old), body(new)
sys.exit(0 if a is not None and a == b else 1)
PY
    done < <(git -C "$SUSFS" diff --name-only "$old" "$new" -- kernel_patches/ 2>/dev/null)
    return 0
}

# Always the newest susfs: susfs only moves forward, and a re-base of the
# KernelSU patch (10_) is what makes it fit the newest SukiSU. Until
# 2026-11-11 this walked back to the oldest commit with the same code; that
# kept the known-good pin on every "Sync with upstream" re-base. Now it only
# says so - the patch test below decides, the build is the real test.
if [ -z "$SUSFS_FORCE" ] && [ -n "$SUSFS_PIN" ] && [ "$SUSFS_HEAD" != "$SUSFS_PIN_K" ] && \
   susfs_same_code "$SUSFS_PIN_K" "$SUSFS_HEAD"; then
    echo
    info "susfs ${SUSFS_HEAD:0:8} only re-bases its patches (line numbers / context),"
    echo "        no new code. Using it anyway - always the newest susfs."
    if ! git -C "$SUSFS" diff --quiet "$SUSFS_PIN_K" "$SUSFS_HEAD" -- \
         "kernel_patches/50_add_susfs_in_${BRANCH}.patch" 2>/dev/null; then
        echo "        Its kernel-side patch (50_) moved too: check-release does not test it,"
        echo "        the build does (it stops if a hunk does not fit the kernel commit)."
    fi
fi

# ---- 2b. KernelPatch (KPM) --------------------------------------------------
# The known-good KernelPatch is DEFAULT_KPM_REF in config.py: kptools built
# from that commit + its kpimg kept in this repository
# (.github/workflows/scripts/kpm/kpimg-<ref7>, sha256 DEFAULT_KPM_KPIMG_SHA256).
# This compares it with main of Forgejo SukiSU_KernelPatch_patch. When main has
# commits that change kpimg or kptools (kernel/, tools/, version, banner), its bridge
# matches the SukiSU being built and its kpimg compiles here (same toolchain as
# the build), the build command gets --kpm-commit <main>: the build makes kpimg
# + kptools from source and falls back to the known-good pair if that fails.
# Answer 1 then moves the tested kpimg into kpm/ and the pin in config.py.
# Commits outside those folders (kpms/, KernelPatchModule/, docs) don't change
# the kpimg, so they never trigger a new build. Never a STOP.
# SukiSU_patch kpm/patch_linux (KPM_PATCH_REF) is only the --kpm-legacy patcher.
KPREPO="$CACHE/SukiSU_KernelPatch_patch"
sync_repo "$KP_URL" "$KPREPO" "SukiSU_KernelPatch_patch (KernelPatch)" || KPREPO=""
KPM_BROKEN="$CACHE/broken-kpm"
touch "$KPM_BROKEN"
KPM_USE="$PINNED_KPM_REF"; KPM_NEW=0; KPMC_ARG=""
KPM_TC_NAME="arm-gnu-toolchain-12.2.rel1-x86_64-aarch64-none-elf"
kpm_toolchain() {   # -> TARGET_COMPILE prefix, same lookup as kernel_builder.py
    local d gcc
    for d in "${KPM_TOOLCHAIN:-}" "$HOME/toolchains/$KPM_TC_NAME"; do
        [ -n "$d" ] || continue
        gcc="$d/bin/aarch64-none-elf-gcc"
        [ -x "$gcc" ] || continue
        "$gcc" --version 2>/dev/null | head -n 1 | grep -qF "12.2.Rel1" && { printf '%s' "${gcc%gcc}"; return 0; }
    done
    return 1
}
kp_version_of() {   # $1=ref -> "0.14.0"
    git -C "$KPREPO" show "$1:version" 2>/dev/null | awk '/MAJOR/{a=$3} /MINOR/{b=$3} /PATCH/{c=$3} END{if (a!="") print a"."b"."c}'
}
kp_bridge_of() {    # $1=ref -> the 4 bridge defines of its kpimg, one per line
    git -C "$KPREPO" show "$1:kernel/patch/sukisu/supercall.h" 2>/dev/null \
        | grep -E '^#define[[:space:]]+SUKISU_KPM_(SUPERCALL_MAGIC[23]?|ABI_VERSION)[[:space:]]' \
        | awk '{print $2" "$3}' | sort
}
suki_bridge_of() {  # $1=SukiSU ref -> same 4 defines from bridge.h
    git -C "$SUKI" show "$1:kernel/extension/kpm/bridge.h" 2>/dev/null \
        | grep -E '^#define[[:space:]]+SUKISU_KPM_(SUPERCALL_MAGIC[23]?|ABI_VERSION)[[:space:]]' \
        | awk '{print $2" "$3}' | sort
}
kpm_report() {
    local kfile head pin_full rel other tc tmp epoch log size legacy
    hdr "KernelPatch (KPM)"
    kfile="$BUILDER_DIR/kpm/kpimg-${PINNED_KPM_REF:0:7}"
    if [ -z "$PINNED_KPM_REF" ]; then
        warn "No DEFAULT_KPM_REF in config.py - this config.py is too old for this script."
        return 0
    fi
    if [ ! -f "$kfile" ] || [ "$(sha256sum "$kfile" | cut -d' ' -f1)" != "$PINNED_KPM_SHA" ]; then
        warn "kpimg-${PINNED_KPM_REF:0:7} is missing in kpm/ or its sha256 is not DEFAULT_KPM_KPIMG_SHA256 - the build would stop."
    fi
    legacy="$(sed -n 's/^KPM_PATCH_REF = "\([0-9a-f]*\)".*/\1/p' "$BUILDER_DIR/kernel_builder.py" 2>/dev/null | head -n 1)"
    if [ -z "$KPREPO" ]; then
        echo "  ${G}pinned${N}  ${PINNED_KPM_REF:0:8}   (kpimg in this repo)"
        warn "Could not reach SukiSU_KernelPatch_patch - the build uses the known-good ${PINNED_KPM_REF:0:8}."
        return 0
    fi
    head="$(sha_of "$KPREPO" origin/main)"
    pin_full="$(sha_of "$KPREPO" "$PINNED_KPM_REF")"
    echo "             SHA        DATE         VERSION"
    if [ -n "$pin_full" ]; then
        echo "  pinned     ${pin_full:0:8}   $(git -C "$KPREPO" log -1 --date=short --format=%ad "$pin_full")   $(kp_version_of "$pin_full")   (kpimg in this repo)"
    else
        echo "  pinned     ${PINNED_KPM_REF:0:8}   ?            ?        (not found upstream any more - kpimg in this repo still works)"
    fi
    [ -n "$head" ] && echo "  newest     ${head:0:8}   $(git -C "$KPREPO" log -1 --date=short --format=%ad "$head")   $(kp_version_of "$head")"
    [ -n "$legacy" ] && echo "  legacy     ${legacy:0:8}   SukiSU_patch kpm/patch_linux, KernelPatch 0.13.0 (--kpm-legacy only)"
    if [ -z "$head" ]; then
        warn "No main branch upstream - the build uses the known-good ${PINNED_KPM_REF:0:8}."
        return 0
    fi
    if [ "$head" = "$pin_full" ]; then
        ok "KernelPatch main is the known-good commit - up to date."
        return 0
    fi
    if [ -n "$pin_full" ] && git -C "$KPREPO" merge-base --is-ancestor "$pin_full" "$head" 2>/dev/null; then
        rel="$(git -C "$KPREPO" rev-list --count "$pin_full..$head" -- kernel tools version banner)"
        other="$(( $(git -C "$KPREPO" rev-list --count "$pin_full..$head") - rel ))"
        echo
        if [ "$rel" = 0 ]; then
            ok "$other new commit(s), none in kernel/ tools/ version banner - kpimg and kptools would be the same."
            echo "        Staying on the known-good ${PINNED_KPM_REF:0:8}."
            return 0
        fi
        if [ "$other" -gt 0 ]; then
            echo "  $rel commit(s) change kpimg / kptools (kernel/ tools/ version banner), $other more are elsewhere (kpms/, docs):"
        else
            echo "  $rel commit(s) change kpimg / kptools (kernel/ tools/ version banner):"
        fi
        git -C "$KPREPO" log --format='      %h %ad %s' --date=short "$pin_full..$head" -- kernel tools version banner \
            | head -n 15
    else
        echo
        echo "  The pinned commit is not in main's history (history rewritten?) - checking main as new."
    fi
    if grep -qxF "$head" "$KPM_BROKEN" 2>/dev/null; then
        tried "You marked KernelPatch ${head:0:8} as broken earlier."
        echo "        Keeping the known-good ${PINNED_KPM_REF:0:8}. To allow it again, delete its line in:"
        echo "        $KPM_BROKEN"
        return 0
    fi
    if [ -n "$(suki_bridge_of "$CAND_SHA")" ] && [ "$(kp_bridge_of "$head")" != "$(suki_bridge_of "$CAND_SHA")" ]; then
        tried "KernelPatch ${head:0:8} has another KPM bridge than SukiSU ${CAND_SHA:0:8}:"
        diff <(suki_bridge_of "$CAND_SHA") <(kp_bridge_of "$head") | sed -n 's/^</        SukiSU     /p; s/^>/        KernelPatch/p'
        echo "        Keeping the known-good ${PINNED_KPM_REF:0:8}."
        return 0
    fi
    if ! tc="$(kpm_toolchain)"; then
        warn "Arm GNU Toolchain 12.2.Rel1 (aarch64-none-elf) is not installed, so KernelPatch"
        echo "        ${head:0:8} can't be built - the build stays on the known-good ${PINNED_KPM_REF:0:8}."
        echo "        Install it once (README, \"KernelPatch from source\") and run this again."
        return 0
    fi
    tmp="$(mktemp -d)"; log="$tmp/kpimg-build.log"
    epoch="$(git -C "$KPREPO" log -1 --format=%ct "$head")"
    if git -C "$KPREPO" archive "$head" kernel version banner 2>/dev/null | tar -x -C "$tmp" 2>/dev/null \
       && env -i PATH=/usr/bin:/bin HOME="$HOME" SOURCE_DATE_EPOCH="$epoch" \
            make -C "$tmp/kernel" -j"$(nproc)" TARGET_COMPILE="$tc" > "$log" 2>&1 \
       && [ -f "$tmp/kernel/kpimg" ]; then
        size="$(stat -c %s "$tmp/kernel/kpimg")"
        KPM_USE="$head"; KPM_NEW=1; KPMC_ARG=" --kpm-commit $head"
        ok "KernelPatch ${head:0:8} ($(kp_version_of "$head")): kpimg builds here ($size bytes), bridge matches SukiSU."
        echo "        The build makes kpimg + kptools from it (stops if that fails - no fallback to ${PINNED_KPM_REF:0:8})."
    else
        tried "KernelPatch ${head:0:8}: kpimg does not build here. Last lines:"
        tail -n 4 "$log" 2>/dev/null | sed 's/^/        /'
        echo "        Keeping the known-good ${PINNED_KPM_REF:0:8}. Send this output for a look."
    fi
    rm -rf "$tmp"
}
kpm_report

# ---- 2c. AmneziaWG (android13-5.15 only) ------------------------------------
# Probes master HEAD with the build's own prepare_amneziawg_src() (copy,
# Android fixups, wg_ -> awg_ rename) - no compile. FIT: the build commands
# get --amneziawg-commit <HEAD>. NO FIT: they don't, so the build uses the
# known-good DEFAULT_AMNEZIAWG_REF and AmneziaWG still ships. Never a STOP.
AWG_USE="$PINNED_AWG_REF"; AWG_NEW=0; AWG_VER=""
awg_version_of() {   # $1=ref -> AmneziaWG version from src/version.h
    git -C "$AWGREPO" show "$1:src/version.h" 2>/dev/null \
        | sed -n 's/^#define[[:space:]]*WIREGUARD_VERSION[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
}
amneziawg_report() {
    local head pin_full tmp out
    [ "$BRANCH" = "gki-android13-5.15" ] || return 0
    hdr "AmneziaWG (amneziawg-linux-kernel-module)"
    if [ -z "$PINNED_AWG_REF" ]; then
        warn "No DEFAULT_AMNEZIAWG_REF in config.py - nothing to compare against."
        return 0
    fi
    if [ -z "$AWGREPO" ]; then
        warn "Could not reach the repo - the build uses the known-good ${PINNED_AWG_REF:0:8}."
        return 0
    fi
    head="$(sha_of "$AWGREPO" origin/master)"
    pin_full="$(sha_of "$AWGREPO" "$PINNED_AWG_REF")"
    if [ -z "$head" ]; then
        warn "No master branch upstream - the build uses the known-good ${PINNED_AWG_REF:0:8}."
        return 0
    fi
    echo "  built  ${PINNED_AWG_REF:0:8}  $(awg_version_of "$PINNED_AWG_REF")"
    if [ "$head" = "$pin_full" ]; then
        ok "Upstream master is the known-good commit - up to date."
        return 0
    fi
    if [ -n "$pin_full" ] && git -C "$AWGREPO" merge-base --is-ancestor "$pin_full" "$head" 2>/dev/null; then
        echo "  HEAD   ${head:0:8}  $(awg_version_of "$head")  ($(git -C "$AWGREPO" rev-list --count "$pin_full..$head") new):"
        git -C "$AWGREPO" log --oneline --no-decorate "$pin_full..$head" 2>/dev/null \
            | head -n 15 | sed 's/^/      /'
    else
        echo "  HEAD   ${head:0:8}  $(awg_version_of "$head")  (the known-good commit is not in master's history)"
    fi
    if grep -qxF "$head" "$AWG_BROKEN" 2>/dev/null; then
        tried "You marked AmneziaWG ${head:0:8} as broken earlier."
        echo "        Keeping the known-good ${PINNED_AWG_REF:0:8}. To allow it again, delete its line in:"
        echo "        $AWG_BROKEN"
        return 0
    fi
    tmp="$(mktemp -d)"
    if ! git -C "$AWGREPO" archive "$head" src 2>/dev/null | tar -x -C "$tmp" 2>/dev/null \
       || [ ! -d "$tmp/src" ]; then
        rm -rf "$tmp"
        warn "Could not read src/ of ${head:0:8} - keeping the known-good ${PINNED_AWG_REF:0:8}."
        return 0
    fi
    out="$(cd "$BUILDER_DIR" && python3 - "$tmp/src" "$tmp/out" 2>/dev/null <<'AWGPY'
import sys, logging
logging.disable(logging.CRITICAL)
sys.path.insert(0, '.')
import kernel_builder as kb
try:
    print("AWG_FIT=" + kb.prepare_amneziawg_src(sys.argv[1], sys.argv[2]))
except kb.AmneziaWGPrepareError as e:
    print("AWG_NOFIT=" + str(e))
AWGPY
)"
    rm -rf "$tmp"
    if printf '%s\n' "$out" | grep -q '^AWG_FIT='; then
        AWG_VER="$(printf '%s\n' "$out" | sed -n 's/^AWG_FIT=//p' | head -n 1)"
        AWG_USE="$head"; AWG_NEW=1
        ok "AmneziaWG ${head:0:8} ($AWG_VER) fits: Android fixups and the wg_ -> awg_ rename apply."
        echo "        Not compiled here - the build is the real test (no warnings in"
        echo "        drivers/net/amneziawg, amneziawg -> applied in PATCH_STATUS.json)."
    elif printf '%s\n' "$out" | grep -q '^AWG_NOFIT='; then
        tried "AmneziaWG ${head:0:8}: $(printf '%s\n' "$out" | sed -n 's/^AWG_NOFIT=//p' | head -n 1)"
        echo "        The build keeps the known-good ${PINNED_AWG_REF:0:8} - AmneziaWG still ships."
        echo "        Send this output for a look (the fixups need an update)."
    else
        warn "Could not run kernel_builder.py (python error) - keeping the known-good ${PINNED_AWG_REF:0:8}."
    fi
}
amneziawg_report

# ---- 3. the real test: apply + run the pipeline's own recovery ---------------
KSU_PATCH_REL="kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch"

WORKTREE=""
PATCHFILE="$(mktemp)"
PATCHOUT="$(mktemp)"
drop_worktree() {
    if [ -n "$WORKTREE" ]; then
        git -C "$SUKI" worktree remove --force "$WORKTREE" >/dev/null 2>&1
        rm -rf "$WORKTREE"
        WORKTREE=""
    fi
}
cleanup() { drop_worktree; rm -f "$PATCHFILE" "$PATCHOUT"; }
trap cleanup EXIT

# patch_test <susfs ref to take the KernelSU patch from>  -> sets VERDICT, DETAIL
patch_test() {
    local ref="$1" out rc failed_files n_failed reversed_files rec left rej older backports
    VERDICT="STOP"; DETAIL=""; LAST_FAILED=""
    drop_worktree
    if ! git -C "$SUSFS" show "$ref:$KSU_PATCH_REL" > "$PATCHFILE" 2>/dev/null; then
        DETAIL="10_enable_susfs_for_ksu.patch not found in susfs ${ref:0:8}"; return
    fi
    WORKTREE="$(mktemp -d)"; rm -rf "$WORKTREE"
    if ! git -C "$SUKI" worktree add -q --detach "$WORKTREE" "$CAND_SHA" >/dev/null 2>&1; then
        DETAIL="cannot check out SukiSU ${CAND_SHA:0:8}"; return
    fi
    # Same as the build: a rejected section that ends as the same file in an
    # older susfs commit is taken from there (rewrites $PATCHFILE).
    older="$(cd "$BUILDER_DIR" && python3 - "$SUSFS" "$ref" "$PATCHFILE" "$WORKTREE" 2>/dev/null <<'PY'
import sys
sys.path.insert(0, '.')
import kernel_builder as kb
susfs, ref, patch, tree = sys.argv[1:]
for name in kb.KernelBuilder._apply_ksu_backports(tree, patch):
    print(f"BACKPORT={name}")
for name, sha in kb.KernelBuilder._use_older_susfs_sections(susfs, ref, patch, tree, patch):
    print(f"OLDER={name} (from susfs {sha[:8]})")
PY
)"
    backports="$(printf '%s\n' "$older" | sed -n 's/^BACKPORT=//p')"
    older="$(printf '%s\n' "$older" | sed -n 's/^OLDER=//p')"
    if [ -n "$backports" ]; then
        info "KernelSU fix added by the pipeline (SukiSU does not have it yet, susfs expects it):"
        printf '%s\n' "$backports" | sed 's/^/          /'
    fi
    if [ -n "$older" ]; then
        info "older patch section used, it gives the same file and fits SukiSU:"
        printf '%s\n' "$older" | sed 's/^/          /'
    fi
    out="$(cd "$WORKTREE" && patch -p1 --fuzz=3 < "$PATCHFILE" 2>&1)"; rc=$?
    printf '%s\n' "$out" > "$PATCHOUT"
    # "N out of N hunks ignored" = patch thought the whole file was already
    # patched ("Reversed (or previously applied) patch detected") and skipped
    # it - every hunk of that file is in the .rej, so count it as failed too.
    failed_files="$(printf '%s\n' "$out" \
        | awk '/^patching file /{f=$3} /FAILED|hunks? ignored/{if(f!=""){print f; f=""}}' \
        | sort -u | tr '\n' ' ')"
    n_failed="$(printf '%s\n' "$out" | awk '
        /^Hunk.*FAILED/ {n++}
        /^[0-9]+ out of [0-9]+ hunks? ignored/ {n += $1}
        END {print n+0}')"
    reversed_files="$(printf '%s\n' "$out" \
        | awk '/^patching file /{f=$3} /^Reversed \(or previously applied\) patch detected/{if(f!=""){print f; f=""}}' \
        | sort -u | tr '\n' ' ')"
    LAST_FAILED="$failed_files"
    # Exit 2 = patch gave up (malformed patch file, ...): the files after that
    # point were never patched, so no recovery can make this a real fit.
    if [ "$rc" -gt 1 ]; then
        echo "  patch stopped with exit code $rc: $(printf '%s\n' "$out" | grep -m1 -E '^patch: ' || echo '?')"
        DETAIL="patch exit code $rc (the patch file itself is broken)"; drop_worktree; return
    fi
    if [ "$rc" -ne 0 ]; then
        echo "  $n_failed hunk(s) failed in: ${failed_files:-?}"
    fi
    if [ -n "$reversed_files" ]; then
        echo "  patch skipped (\"Reversed (or previously applied) patch detected\"): $reversed_files"
        echo "    = SukiSU now has lines the susfs patch also adds or changes there."
    fi
    # Same code the build runs: the drift recovery (only when hunks failed),
    # then _disable_susfs_preinit() + _fixup_susfs_sucompat_util_h() +
    # _fixup_susfs_pkg_observer_c() + _disable_susfs_mount_hide() on every
    # SUSFS build.
    rec="$(cd "$BUILDER_DIR" && python3 - "$WORKTREE" "$rc" 2>/dev/null <<'PY'
import sys, logging
# Only the recovery's own ERROR lines (why it refused) are passed through,
# as REASON= markers; everything else kernel_builder logs stays quiet.
class _Reason(logging.Handler):
    def emit(self, record):
        print("REASON=" + record.getMessage())
logging.basicConfig(level=logging.ERROR, handlers=[_Reason()])
sys.path.insert(0, '.')
from pathlib import Path
import kernel_builder as kb
b = object.__new__(kb.KernelBuilder)
tree = Path(sys.argv[1])
ok = True if sys.argv[2] == "0" else kb.KernelBuilder._recover_susfs_init_c(b, tree)
if ok and not kb.KernelBuilder._disable_susfs_preinit(b, tree):
    print("REASON=kernel/Kbuild: preinit block in an unknown shape (_disable_susfs_preinit)")
    ok = False
if ok and not kb.KernelBuilder._fixup_susfs_sucompat_util_h(b, tree):
    print("REASON=feature/sucompat.c: userspace_stack_buffer() not reachable (_fixup_susfs_sucompat_util_h)")
    ok = False
if ok and not kb.KernelBuilder._fixup_susfs_pkg_observer_c(b, tree):
    print("REASON=manager/pkg_observer.c: susfs priority call in an unknown place (_fixup_susfs_pkg_observer_c)")
    ok = False
if ok and not kb.KernelBuilder._disable_susfs_mount_hide(b, tree):
    print("REASON=feature/mount_hide: Kbuild/header in an unknown shape (_disable_susfs_mount_hide)")
    ok = False
print("RECOVERY=" + ("True" if ok else "False"))
PY
)"
    # kernel_builder prints things on import - keep only our marker lines
    reasons="$(printf '%s\n' "$rec" | grep '^REASON=' | cut -d= -f2-)"
    rec="$(printf '%s\n' "$rec" | grep -m1 '^RECOVERY=' | cut -d= -f2)"
    if [ "$rec" = "True" ] && [ "$rc" -eq 0 ]; then
        VERDICT="CLEAN"; DETAIL="patch applies fully - no recovery needed"
    elif [ "$rec" = "True" ]; then
        left="$(grep -rn --include='*.c' --include='*.h' ksu_late_loaded "$WORKTREE/kernel" 2>/dev/null | grep -vc '\.orig' || true)"
        rej="$(find "$WORKTREE" -name '*.rej' | wc -l)"
        if [ "$left" = "0" ] && [ "$rej" = "0" ]; then
            VERDICT="RECOVERED"
            DETAIL="pipeline recovery fixed it (same code the build runs)"
        else
            DETAIL="recovery ran but left $left ksu_late_loaded ref(s) / $rej .rej file(s)"
        fi
    elif [ "$rec" = "False" ]; then
        DETAIL="pipeline recovery could not handle this - upstream changed something new"
        if [ -n "$reasons" ]; then
            printf '%s\n' "$reasons" | sed 's/^/    recovery: /'
        fi
    else
        DETAIL="could not run kernel_builder.py (python error)"
    fi
    if [ "$VERDICT" = "CLEAN" ] || [ "$VERDICT" = "RECOVERED" ]; then
        fuzz_report "$PATCHOUT"
        if [ "$FUZZ_BAD" -gt 0 ]; then
            VERDICT="STOP"
            DETAIL="$FUZZ_BAD hunk(s) applied with fuzz but landed outside a function (see above)"
        fi
    fi
}

# fuzz_report  - after a CLEAN/RECOVERED patch_test: look at every hunk that
# `patch` applied with fuzz 2 or 3. Fuzz 3 can drop ALL context lines, and
# then `patch` says "succeeded" while the lines land in the wrong place
# (41083: susfs' pkg_observer.c call went into a comment above the function
# and only the compile failed). Checks the FINAL tree (after the pipeline's
# recovery/fixups), so a fuzzy hunk a fixup already moved shows as fine.
# Code that ends up outside any function = certain compile failure -> STOP.
# A new fuzzy hunk, or one in a file SukiSU changed since the last good
# build -> WARN with where it landed. Same hunk, same file -> counted only.
KNOWN_FUZZ_kernel_manager_pkg_observer_c="_fixup_susfs_pkg_observer_c"
FUZZ_BAD=0; FUZZ_WARN=0
fuzz_report() {
    local outfile="$1" goodpatch rows f num fz age st key known changed line where n_old=0
    FUZZ_BAD=0; FUZZ_WARN=0
    goodpatch="$(mktemp)"
    if [ -n "${PIN_PATCH_REF:-}" ]; then
        git -C "$SUSFS" show "$PIN_PATCH_REF:$KSU_PATCH_REL" > "$goodpatch" 2>/dev/null || : > "$goodpatch"
    fi
    rows="$(python3 - "$WORKTREE" "$outfile" "$PATCHFILE" "$goodpatch" 2>/dev/null <<'PY'
import re, sys, hashlib
# argv: <tree> <patch output file> <candidate patch> [<last good patch>]
# Prints one line per hunk that applied with fuzz >= 2:
#   FUZZ|<file>|<hunk>|<fuzz>|<new or old>|<OUTSIDE|inside <func>|removal|unchecked>
tree, outf, patchf = sys.argv[1], sys.argv[2], sys.argv[3]
goodf = sys.argv[4] if len(sys.argv) > 4 else ""

def hunks(path):
    """{file: [ {'plus': [...], 'sig': str}, ... ]} in patch order."""
    res, cur_file, cur = {}, None, None
    try:
        lines = open(path, errors="surrogateescape").read().splitlines()
    except OSError:
        return res
    for ln in lines:
        if ln.startswith("+++ "):
            p = ln[4:].split("\t")[0].strip()
            cur_file = p[2:] if p.startswith("b/") else p
            res.setdefault(cur_file, [])
            cur = None
        elif ln.startswith("@@") and cur_file is not None:
            cur = {"plus": [], "body": []}
            res[cur_file].append(cur)
        elif cur is not None and ln[:1] in ("+", "-"):
            cur["body"].append(ln)
            if ln[:1] == "+":
                cur["plus"].append(ln[1:])
    for hs in res.values():
        for h in hs:
            h["sig"] = hashlib.sha1("\n".join(h["body"]).encode("utf-8", "surrogateescape")).hexdigest()
    return res

cand, good = hunks(patchf), (hunks(goodf) if goodf else {})

def strip_code(text):
    """Blank out comments, strings and char literals; keep newlines."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i); j = n if j < 0 else j
            out.append(" " * (j - i)); i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2); j = n if j < 0 else j + 2
            out.append("".join(ch if ch == "\n" else " " for ch in text[i:j])); i = j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            j = min(j + 1, n)
            out.append(" " * (j - i)); i = j
        else:
            out.append(c); i += 1
    return "".join(out)

def depth_map(text):
    """Brace depth at the start of each line (1-based) + enclosing function name."""
    clean = strip_code(text).split("\n")
    depth, last_sig, func = 0, "", ""
    depths, funcs = [0], [""]
    for ln in clean:
        depths.append(depth); funcs.append(func if depth > 0 else "")
        if ln.lstrip().startswith("#"):
            continue
        for ch in ln:
            if ch == "{":
                if depth == 0:
                    m = re.findall(r"([A-Za-z_]\w*)\s*\(", last_sig)
                    func = m[-1] if m else "?"
                depth += 1
            elif ch == "}":
                depth = max(0, depth - 1)
        if depth == 0 and ln.strip():
            last_sig = (last_sig + " " + ln.strip())[-300:] if not ln.strip().endswith(";") else ""
    return depths, funcs

out_lines = open(outf, errors="surrogateescape").read().splitlines()
cur = None
for ln in out_lines:
    m = re.match(r"patching file (\S+)", ln)
    if m:
        cur = m.group(1); continue
    m = re.match(r"Hunk #(\d+) succeeded at (\d+) with fuzz (\d+)", ln)
    if not m or cur is None:
        continue
    num, at, fuzz = int(m.group(1)), int(m.group(2)), int(m.group(3))
    if fuzz < 2:
        continue
    h = (cand.get(cur) or [None] * num)[num - 1] if len(cand.get(cur) or []) >= num else None
    sigs = {x["sig"] for x in good.get(cur, [])}
    age = "old" if h is not None and h["sig"] in sigs else "new"
    status = "unchecked"
    if h is not None and cur.endswith((".c", ".h")):
        plus = [p for p in h["plus"] if p.strip() and not p.strip().startswith(("//", "/*", "*", "#"))]
        if not [p for p in h["plus"] if p.strip()]:
            status = "removal"  # removed lines must match exactly, even with fuzz
        elif not plus:
            status = "no-code"  # only includes/comments/blank lines added
        else:
            try:
                text = open(f"{tree}/{cur}", errors="surrogateescape").read()
            except OSError:
                text = None
            if text is not None:
                flines = text.split("\n")
                target = plus[0]
                hits = [i + 1 for i, fl in enumerate(flines) if fl == target]
                if hits:
                    line = min(hits, key=lambda x: abs(x - at))
                    depths, funcs = depth_map(text)
                    indented = target[:1] in (" ", "\t")
                    if depths[line] == 0 and indented and target.rstrip().endswith(";"):
                        status = f"OUTSIDE:{line}"
                    elif depths[line] > 0:
                        status = f"inside {funcs[line] or '?'}:{line}"
                    else:
                        status = f"top-level:{line}"
    print(f"FUZZ|{cur}|{num}|{fuzz}|{age}|{status}")
PY
)"
    rm -f "$goodpatch"
    [ -n "$rows" ] || return 0
    while IFS='|' read -r _ f num fz age st; do
        [ -n "$f" ] || continue
        key="KNOWN_FUZZ_$(printf '%s' "$f" | tr '/.-' '___')"
        known="${!key:-}"
        changed=""
        if [ -n "$PIN_SHA" ] && [ -n "$(git -C "$SUKI" log --oneline -1 "$PIN_SHA..$CAND_SHA" -- "$f" 2>/dev/null)" ]; then
            changed=1
        fi
        line="${st##*:}"; [ "$line" = "$st" ] && line=""
        case "$st" in
            OUTSIDE:*)
                FUZZ_BAD=$((FUZZ_BAD + 1))
                bad "$f hunk #$num (fuzz $fz) landed OUTSIDE any function (line $line) -"
                echo "        patch said \"succeeded\", but this code can't compile there."
                ;;
            *)
                if [ "$age" = "old" ] && [ -z "$changed" ]; then
                    n_old=$((n_old + 1)); continue
                fi
                if [ -n "$known" ]; then
                    echo "  ${C}INFO${N}  $f hunk #$num (fuzz $fz): checked and placed by $known"
                    continue
                fi
                if [ "$st" = "removal" ]; then
                    echo "  ${C}INFO${N}  $f hunk #$num (fuzz $fz): only removes lines (they must match exactly) - fine."
                    continue
                fi
                FUZZ_WARN=$((FUZZ_WARN + 1))
                case "$st" in
                    inside\ *) where="inside ${st#inside }"; where="${where%:*}() at line $line" ;;
                    top-level:*) where="at file level, line $line" ;;
                    no-code) where="(adds only includes/comments)" ;;
                    *) where="(position not checked)" ;;
                esac
                warn "$f hunk #$num applied with fuzz $fz - $where"
                if [ "$age" = "new" ]; then
                    echo "        new hunk in this susfs patch - check it went to the right place."
                else
                    echo "        SukiSU changed this file since the last good build - check it."
                fi
                ;;
        esac
    done <<< "$rows"
    if [ "$n_old" -gt 0 ]; then
        echo "  ${C}INFO${N}  $n_old fuzzy hunk(s), same as in the last good build (file unchanged) - fine."
    fi
}

# drift_report <files>  - who changed each file with a rejected hunk
KNOWN_DRIFT_kernel_core_init_c="_recover_susfs_init_c"
KNOWN_DRIFT_kernel_feature_selinux_hide_c="_recover_susfs_selinux_hide_c"
KNOWN_DRIFT_kernel_runtime_ksud_integration_c="_recover_susfs_ksud_integration_c"
KNOWN_DRIFT_kernel_supercall_dispatch_c="_recover_susfs_dispatch_c"
KNOWN_DRIFT_kernel_hook_setuid_hook_c="_recover_susfs_setuid_hook_c"
drift_report() {
    local f log key known
    [ -n "$1" ] || return 0
    echo
    echo "  ${B}Drift report${N} (SukiSU ${PIN_SHA:0:8} -> ${CAND_SHA:0:8}):"
    for f in $1; do
        key="KNOWN_DRIFT_$(printf '%s' "$f" | tr '/.-' '___')"
        known="${!key:-}"
        echo "    ${C}$f${N}${known:+  (known drift point, handled by $known)}"
        if [ -n "$PIN_SHA" ]; then
            log="$(git -C "$SUKI" log --oneline --no-decorate "$PIN_SHA..$CAND_SHA" -- "$f" 2>/dev/null)"
        else
            log=""
        fi
        if [ -n "$log" ]; then
            echo "      changed in SukiSU since the last good build by:"
            printf '%s\n' "$log" | head -n 10 | sed 's/^/        /'
        else
            if [ "$PATCH_SAME" = 1 ]; then
                echo "      not changed in SukiSU since the last good build, and the susfs"
                echo "      patch is the same - old drift, normally handled by recovery."
            else
                echo "      not changed in SukiSU since the last good build -"
                echo "      the susfs KernelSU patch is what moved for this file."
            fi
        fi
    done
    echo
    echo "  Send this whole output for a look. Files marked 'known drift point'"
    echo "  usually need only a small extension of that recovery function."
}

# Was the susfs KernelSU patch at HEAD the very same one that worked last
# time? Then any drift is on the SukiSU side, and trying older versions of
# that patch can only fit worse.
PATCH_SAME=0
if [ -n "$SUSFS_PIN_FULL" ]; then
    PIN_PATCH_REF="$(susfs_p "$SUSFS_PIN_FULL")"; : "${PIN_PATCH_REF:=$SUSFS_PIN_K}"
    if [ -n "$PIN_PATCH_REF" ] && \
       git -C "$SUSFS" diff --quiet "$PIN_PATCH_REF" "$SUSFS_HEAD" -- "$KSU_PATCH_REL" 2>/dev/null; then
        PATCH_SAME=1
    fi
fi

hdr "Patch test: ${CAND_LABEL} ${CAND_SHA:0:8} + susfs ${SUSFS_HEAD:0:8}"
SUSFS_USE="$SUSFS_HEAD"
patch_test "$SUSFS_HEAD"
case "$VERDICT" in
    CLEAN|RECOVERED) ok "$DETAIL" ;;
    *)               tried "$DETAIL"; drift_report "$LAST_FAILED" ;;
esac
TRY_FALLBACK=1
if [ "$VERDICT" = "STOP" ] && [ -n "$SUSFS_FORCE" ]; then
    TRY_FALLBACK=0
    echo "  (--susfs: no fallbacks - this exact susfs commit or nothing)"
elif [ "$VERDICT" = "STOP" ] && [ "$PATCH_SAME" = 1 ]; then
    TRY_FALLBACK=0
    echo "  The susfs KernelSU patch is the same one that worked last time"
    echo "  (${PIN_PATCH_REF:0:8}), so older versions of it won't help - skipping fallbacks."
fi

# ---- 3b. fallback: older KernelSU patch + HEAD's kernel side -----------------
# susfs upstream sometimes rewrites ONLY the KernelSU patch for tiann/KernelSU
# (e.g. 0c82f6e "Sync with the official KernelSU main repo"), so it stops
# fitting SukiSU, while later commits fix the kernel side only. Walk back
# through the versions of that one file and take the newest that fits - but
# stop at any commit that changed the KernelSU patch AND something else: that
# is a paired API change and must not be split. Except when both versions of
# the KernelSU patch give the same code (e.g. dda7ee7 "kernel & KernelSU: Sync
# with upstream"): then the kernel side cannot depend on the newer one.

# Do two versions of the KernelSU patch give the same code? True when every
# file has the same hunks (line numbers aside) or ends up as the same blob
# ("index <before>..<after>": <after> is equal, only <before> moved).
ksu_patch_same_result() {   # $1=older susfs ref  $2=newer one -> prints the files that differ only in <before>
    python3 - "$SUSFS" "$KSU_PATCH_REL" "$1" "$2" <<'PY'
import re, subprocess, sys
repo, path, old, new = sys.argv[1:]

def sections(ref):
    text = subprocess.run(["git", "-C", repo, "show", f"{ref}:{path}"], check=True, capture_output=True).stdout.decode("utf-8", "surrogateescape")
    out = {}
    for sec in re.split(r"(?m)^(?=diff --git )", text)[1:]:
        head, at, body = sec.partition("\n@@ ")
        after = re.search(r"(?m)^index [0-9a-f]+\.\.([0-9a-f]{8,})", head)
        head = re.sub(r"(?m)^index .*$", "index", head)
        body = re.sub(r"(?m)^@@ -[0-9,]+ \+[0-9,]+ @@.*$", "@@", at.lstrip("\n") + body)
        name = sec.split("\n", 1)[0]
        if name in out:
            sys.exit(1)
        out[name] = (head, body, after and after.group(1))
    return out

try:
    a, b = sections(old), sections(new)
except (subprocess.CalledProcessError, OSError):
    sys.exit(1)
if not a or a.keys() != b.keys():
    sys.exit(1)
for name in a:
    (ha, ba, ra), (hb, bb, rb) = a[name], b[name]
    if ha != hb:
        sys.exit(1)
    if ba != bb:
        if not ra or ra != rb:
            sys.exit(1)
        print(name.rsplit(" b/", 1)[-1])
PY
}

if [ "$VERDICT" = "STOP" ] && [ "$TRY_FALLBACK" = 1 ]; then
    mapfile -t KSU_CHANGES < <(git -C "$SUSFS" log --format=%H "$SUSFS_HEAD" -- "$KSU_PATCH_REL" 2>/dev/null | head -n 6)
    skipped=()
    for ((i = 0; i + 1 < ${#KSU_CHANGES[@]}; i++)); do
        c="${KSU_CHANGES[$i]}"
        other="$(git -C "$SUSFS" show --name-only --format= "$c" | grep -vxF "$KSU_PATCH_REL" | grep -c . || true)"
        if [ "$other" != "0" ] && same="$(ksu_patch_same_result "$c^" "$c")"; then
            echo
            info "susfs $(git -C "$SUSFS" log -1 --format='%h "%s"' "$c")"
            echo "        changes the kernel side too, but its KernelSU patch gives the same code as the"
            echo "        one before it - safe to split. It only follows KernelSU code that susfs deletes:"
            printf '%s\n' "${same:-(line numbers only)}" | sed 's/^/          /'
        elif [ "$other" != "0" ]; then
            echo
            tried "susfs $(git -C "$SUSFS" log -1 --format='%h "%s"' "$c")"
            echo "        changes the KernelSU patch AND the kernel side together - not safe to split."
            break
        fi
        skipped+=("$c")
        cand="$(sha_of "$SUSFS" "$c^")"     # last commit with the version before $c
        hdr "Fallback: ${CAND_LABEL} ${CAND_SHA:0:8} + KernelSU patch from susfs ${cand:0:8}"
        patch_test "$cand"
        if [ "$VERDICT" = "CLEAN" ] || [ "$VERDICT" = "RECOVERED" ]; then
            ok "$DETAIL"
            SUSFS_USE="$SUSFS_HEAD+$cand"
            echo
            echo "  Split pin: kernel side from susfs ${B}${SUSFS_HEAD:0:8}${N} (HEAD),"
            echo "             KernelSU patch from susfs ${B}${cand:0:8}${N}."
            echo "  Leaving out the KernelSU patch of these commit(s), which doesn't fit SukiSU:"
            for x in "${skipped[@]}"; do
                git -C "$SUSFS" log -1 --format='      %h %s' "$x"
            done
            for x in "${skipped[@]}"; do
                ksu_patch_same_result "$x^" "$x" >/dev/null || \
                    warn "$(git -C "$SUSFS" log -1 --format=%h "$x") changes the code of the KernelSU patch - this build will NOT have that change."
            done
            break
        fi
        tried "$DETAIL"
    done
fi

# ---- 3c. fallback: new SukiSU + the known-good susfs pin ---------------------
# susfs sometimes reworks its patches in a way that needs new recovery work
# (or that doesn't fit our kernel sub_level yet), while SukiSU itself moved
# only a little. Then the new SukiSU can still be built with the susfs that
# already works on the phone - same SUSFS code as the current kernel. The
# newer susfs waits for a separate look.
SUSFS_HELD=0
if [ "$VERDICT" = "STOP" ] && [ -z "$SUSFS_FORCE" ] && [ "$PATCH_SAME" = 0 ] && [ -n "$SUSFS_PIN_FULL" ] && \
   [ "$SUSFS_HEAD" != "$SUSFS_PIN_K" ]; then
    PIN_PATCH_REF="$(susfs_p "$SUSFS_PIN_FULL")"; : "${PIN_PATCH_REF:=$SUSFS_PIN_K}"
    hdr "Fallback: ${CAND_LABEL} ${CAND_SHA:0:8} + known-good susfs $(short_susfs "$SUSFS_PIN_FULL")"
    patch_test "$PIN_PATCH_REF"
    if [ "$VERDICT" = "CLEAN" ] || [ "$VERDICT" = "RECOVERED" ]; then
        ok "$DETAIL"
        SUSFS_USE="$SUSFS_PIN_FULL"
        SUSFS_HELD=1
        echo
        echo "  The newer susfs ${SUSFS_HEAD:0:8} doesn't fit yet, so this build keeps the"
        echo "  susfs your current kernel already uses ($(short_susfs "$SUSFS_PIN_FULL")) - same SUSFS code,"
        echo "  nothing changes on the SUSFS side. Only SukiSU moves forward."
        echo "  Send this output if you want the newer susfs looked at."
    else
        tried "$DETAIL"
        PATCH_SAME=1   # same susfs patch as last time: any drift is SukiSU's
        drift_report "$LAST_FAILED"
    fi
fi

SUSFS_NEW=0
[ "$SUSFS_USE" != "$SUSFS_PIN_FULL" ] && SUSFS_NEW=1

# ---- KPM bridge (SukiSU 3b58d46f+) -------------------------------------------
# Newer SukiSU talks to KernelPatch over a kernel-to-kernel bridge
# (kernel/extension/kpm/bridge.h). Both sides must use the same magic words and
# ABI number - KernelPatch refuses any other ABI number. The KernelPatch side is
# read from kernel/patch/sukisu/supercall.h of the commit the build will use
# (KPM_USE: the pin, or --kpm-commit from 2b). The build checks the same thing
# before compiling; this just says it early.
KPM_ARG=""
kpm_bridge_report() {
    local have want
    hdr "KPM bridge (SukiSU kernel/extension/kpm/bridge.h)"
    have="$(suki_bridge_of "$CAND_SHA")"
    if [ -z "$(git -C "$SUKI" show "$CAND_SHA:kernel/extension/kpm/bridge.h" 2>/dev/null)" ]; then
        warn "SukiSU ${CAND_SHA:0:8} is older than the KPM bridge (3b58d46f)."
        echo "        Current KernelPatch only speaks the bridge, so the commands below"
        echo "        use --kpm-legacy (KernelPatch 0.13.0)."
        KPM_ARG=" --kpm-legacy"; KPMC_ARG=""; KPM_NEW=0; KPM_USE="$PINNED_KPM_REF"
        return 0
    fi
    want="$( [ -n "$KPREPO" ] && kp_bridge_of "$KPM_USE")"
    if [ -z "$want" ]; then
        warn "Could not read the bridge of KernelPatch ${KPM_USE:0:8} (repo not reachable) - the build checks it."
        return 0
    fi
    if [ "$have" = "$want" ]; then
        ok "SukiSU ${CAND_SHA:0:8} and KernelPatch ${KPM_USE:0:8} use the same KPM bridge ($(printf '%s\n' "$have" | sed -n 's/^SUKISU_KPM_ABI_VERSION /ABI /p'))."
    else
        bad "SukiSU ${CAND_SHA:0:8} and KernelPatch ${KPM_USE:0:8} use different KPM bridges:"
        diff <(printf '%s\n' "$have") <(printf '%s\n' "$want") | sed -n 's/^</        SukiSU     /p; s/^>/        KernelPatch/p'
        echo "        A KernelPatch made for this bridge is needed (see the KernelPatch section above)."
        VERDICT="STOP"
    fi
}
kpm_bridge_report

# ---- verdict + command -------------------------------------------------------
hdr "What to do"

KERNEL_NEW=0   # matrix.json default row differs from the committed one
case "$BRANCH" in
    gki-android13-5.15) EXTRA=""; MENU="menu option 1 (or pick a newer 5.15 sub_level)" ;;
    *)                  EXTRA="--no-ath9k "; MENU="menu option 2 (Custom), values from matrix.json" ;;
esac
# Kernel commit menu option 1 builds: the matrix.json row of build-kernel.sh's
# SUB_LEVEL (update_matrix.py keeps it on the newest commit for that sub_level).
if [ "$BRANCH" = "gki-android13-5.15" ]; then
    DEF_TAG="$(matrix_tag_now)"
    [ -n "$DEF_TAG" ] && [ "$DEF_TAG" != "$(matrix_tag_head)" ] && KERNEL_NEW=1
    [ -n "$DEF_TAG" ] && \
        # A raw commit SHA is shortened to 12 characters, a tag name is shown whole.
        if [[ "$DEF_TAG" =~ ^[0-9a-f]{40}$ ]]; then DEF_TAG_SHOW="${DEF_TAG:0:12}"; else DEF_TAG_SHOW="$DEF_TAG"; fi
        if [ -n "$MATRIX_STATE" ]; then
            MENU="menu option 1: kernel 5.15.$DEF_SUB @ $DEF_TAG_SHOW (matrix.json, $MATRIX_STATE)"
        else
            MENU="menu option 1: kernel 5.15.$DEF_SUB @ $DEF_TAG_SHOW (matrix.json - run update_matrix.py first for the newest)"
        fi
fi

if [ "$VERDICT" != "STOP" ] && grep -qF "$CAND_SHA $SUSFS_USE " "$BROKEN" 2>/dev/null; then
    VERDICT="STOP"
    bad "You marked SukiSU ${CAND_SHA:0:8} + susfs $(short_susfs "$SUSFS_USE") as broken earlier."
    echo "        Waiting for a newer commit. To allow it again, delete its line in:"
    echo "        $BROKEN"
    echo
fi

if [ "$VERDICT" = "STOP" ]; then
    bad "Do not build this combination. Send the output above for a look."
    # A SukiSU commit since the last good build changed a file with rejected
    # hunks: point at the commit right before the oldest such commit, so the
    # newest susfs can still be tried there until susfs syncs.
    if { [ -z "$KSU_FORCE" ] || [ -n "$KSU_FROM_CI" ]; } && [ -n "$PIN_SHA" ] && [ -n "${LAST_FAILED// /}" ]; then
        # shellcheck disable=SC2086
        culprit="$(git -C "$SUKI" log --format=%H --reverse "$PIN_SHA..$CAND_SHA" -- $LAST_FAILED 2>/dev/null | head -n1)"
        if [ -n "$culprit" ]; then
            before="$(git -C "$SUKI" rev-parse "$culprit^" 2>/dev/null)"
            echo
            echo "  SukiSU $(git -C "$SUKI" log -1 --format='%h "%s"' "$culprit")"
            echo "  changed a file the susfs patch needs. Until susfs syncs with it, try the"
            echo "  commit right before it ($(version_code_of "$before" || echo '?')):"
            echo "    ./check-release.sh --ksu $before"
        fi
    fi
    echo
    echo "  The last working build is still:"
    echo "    ./build-kernel.sh ${EXTRA}--ksu-commit $PINNED_KSU_REF \\"
    echo "      --susfs-commit ${SUSFS_PIN:-<pin>} \\"
    echo "      --ksu-version-code $PINNED_KSU_VERSION_CODE"
    exit 1
fi

if [ "$KSU_NEW" = 0 ] && [ "$SUSFS_NEW" = 0 ] && [ "$AWG_NEW" = 0 ] && [ "$KPM_NEW" = 0 ] && [ "$KERNEL_NEW" = 0 ]; then
    ok "Nothing new since the last build (${PIN_SHA:0:8} / $(short_susfs "$SUSFS_USE")). You're up to date."
    echo
    echo "  Rebuild command, if you need it (new kernel sub_level etc.):"
else
    ok "Something new and it patches cleanly. ${B}Build this:${N}"
    if [ "$FUZZ_WARN" -gt 0 ]; then
        warn "$FUZZ_WARN fuzzy hunk(s) to look at (WARN lines in the patch test above)."
        echo "        If the build fails in one of those files, that is the reason -"
        echo "        send this output and the build log."
    fi
    [ -n "$SUSFS_FORCE" ] && [ "$SUSFS_HEAD" != "$SUSFS_BRANCH_HEAD" ] && \
        echo "        (susfs ${SUSFS_HEAD:0:8} chosen with --susfs, not the branch HEAD ${SUSFS_BRANCH_HEAD:0:8})"
    [ "$SUSFS_HELD" = 1 ] && \
        echo "        (new SukiSU, susfs stays on $(short_susfs "$SUSFS_USE") - newer susfs ${SUSFS_HEAD:0:8} doesn't fit yet)"
    [ "$AWG_NEW" = 1 ] && [ "$KSU_NEW" = 0 ] && [ "$SUSFS_NEW" = 0 ] && \
        echo "        (only AmneziaWG is new: ${AWG_USE:0:8}, $AWG_VER)"
    [ "$KPM_NEW" = 1 ] && [ "$KSU_NEW" = 0 ] && [ "$SUSFS_NEW" = 0 ] && [ "$AWG_NEW" = 0 ] && \
        echo "        (only KernelPatch is new: ${KPM_USE:0:8})"
    [ "$KERNEL_NEW" = 1 ] && [ "$KSU_NEW$SUSFS_NEW$AWG_NEW$KPM_NEW" = 0000 ] && \
        echo "        (only the kernel is new: 5.15.$DEF_SUB @ $(short_tag "$DEF_TAG"))"
fi
# AmneziaWG is on by default in build-kernel.sh; the flag only moves the commit.
AWG_ARG=""
[ "$AWG_NEW" = 1 ] && AWG_ARG=" --amneziawg-commit $AWG_USE"

if [ "$CAND_CODE" = "?" ]; then
    warn "Could not compute the version code - read it from the manager instead."
    CAND_CODE="<manager version>"
fi

echo
echo "  ${C}./build-kernel.sh ${EXTRA}--ksu-commit $CAND_SHA \\"
echo "    --susfs-commit $SUSFS_USE \\"
echo "    --ksu-version-code $CAND_CODE${KPM_ARG}${AWG_ARG}${KPMC_ARG}${N}"
echo
echo "  $MENU"

if [ "$KSU_NEW" = 1 ] || [ "$SUSFS_NEW" = 1 ] || [ "$AWG_NEW" = 1 ] || [ "$KPM_NEW" = 1 ] || [ "$KERNEL_NEW" = 1 ]; then
    # 5th/6th/7th field: AmneziaWG / KernelPatch sha, new kernel_tag, "-" = none
    [ "$CAND_CODE" != "<manager version>" ] && \
        echo "$CAND_SHA $SUSFS_USE $CAND_CODE $(date +%F) ${AWG_USE:--} $([ "$KPM_NEW" = 1 ] && echo "$KPM_USE" || echo -) $([ "$KERNEL_NEW" = 1 ] && echo "$DEF_TAG" || echo -)" > "$PENDING"
    echo
    echo "  Before flashing:"
    echo "   1. Manager: install the SukiSU Manager for commit ${CAND_SHA:0:8} and"
    echo "      check it says ${B}$CAND_CODE${N} - kernel and manager must match."
    echo "      $FORGEJO/SukiSU/releases  (or its Actions page for a CI build)"
    echo "   2. In the build log / PATCH_STATUS.json:"
    echo "        $(repo_name_of "$CAND_SHA" || true) version: $CAND_CODE [...-${CAND_SHA:0:8}@...]"
    echo "        susfs_kernelsu_integration -> applied"
    echo "        image_ikconfig             -> all expected present"
    if [ "$BRANCH" = "gki-android13-5.15" ] && [ -n "$AWG_USE" ]; then
        echo "        amneziawg                  -> applied (AmneziaWG $(awg_version_of "$AWG_USE") @ ${AWG_USE:0:12})"
    fi
    if [ -z "$KPM_ARG" ]; then
        echo "        kpm_bridge                 -> applied"
        if [ "$KPM_NEW" = 1 ]; then
            echo "        kpm_image_patch            -> applied (KernelPatch ${KPM_USE:0:12} built from source ..."
            echo "                                      - NOT \"FALLBACK\", that means the known-good kpimg was used)"
        else
            echo "        kpm_image_patch            -> applied (KernelPatch ${PINNED_KPM_REF:0:12} kpimg from the repo ...)"
        fi
        echo "      After boot: su -c '/data/adb/ksud kpm version' must print a number, not an error."
    fi
    echo "   3. After it boots: manager shows ${CAND_CODE}-${MAIN_UAPI} for both, check-features.sh is clean."
    echo "   4. Run ${B}./check-release.sh${N} again - it will ask if this build works."
    echo "      Answer 1 and it saves these values into config.py, commits"
    echo "      config.py (and matrix.json if it was updated) and pushes main by itself. Then release as v${CAND_CODE}."
    if [ "$KPM_NEW" = 1 ]; then
        echo "      With the new KernelPatch it also moves the kpimg this build made"
        echo "      (kpimg-${KPM_USE:0:7} next to PATCH_STATUS.json) into kpm/ and commits it too."
    fi
fi
