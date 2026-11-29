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
#      hunks. If HEAD's KernelSU patch no longer fits SukiSU (upstream synced
#      it to tiann/KernelSU), it tries the older versions of THAT ONE FILE and
#      suggests a split pin "<HEAD>+<older>" - kernel-side fixes from HEAD,
#      KernelSU wiring from the newest version that still fits - but only when
#      the commits being skipped touched nothing except that patch file.
#      It only does this when that patch actually changed since the last
#      good build - if it didn't, the drift is on the SukiSU side and older
#      patches can't help,
#   3b. on STOP, prints a drift report: for every file with a rejected hunk,
#      which SukiSU commits changed it since the last good build (or that
#      SukiSU didn't touch it, so the susfs patch is what moved),
#   4. prints the exact ./build-kernel.sh command to run,
#   5. remembers that suggestion, and on the NEXT run asks whether you built,
#      flashed and tested it - answer 1 and it updates the known-good pins
#      in config.py by itself, commits ONLY config.py ("Pin SukiSU <code> +
#      susfs <sha7>") and pushes main to origin (--no-push: commit only,
#      nothing pushed). If config.py already had other local edits it saves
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

FORGEJO="https://git.zako.shirkneko.top:20004/shirkneko"
SUKI_URL="$FORGEJO/SukiSU.git"
SUSFS_URL="https://gitlab.com/simonpunk/susfs4ksu.git"
AWG_URL="https://github.com/amnezia-vpn/amneziawg-linux-kernel-module.git"
CACHE="${GKI_CHECK_CACHE:-$HOME/.cache/gki-check}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILDER_DIR="$SCRIPT_DIR/.github/workflows/scripts"
CONFIG_PY="$BUILDER_DIR/config.py"
ASK=1
PUSH=1
SUSFS_FORCE=""
KSU_FORCE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --branch) BRANCH="$2"; shift 2 ;;
        --cache)  CACHE="$2"; shift 2 ;;
        --no-ask) ASK=0; shift ;;
        --no-push) PUSH=0; shift ;;
        --susfs)  [ $# -ge 2 ] || { echo "--susfs needs a susfs commit" >&2; exit 1; }
                  SUSFS_FORCE="$2"; shift 2 ;;
        --ksu)    [ $# -ge 2 ] || { echo "--ksu needs a SukiSU-Ultra commit" >&2; exit 1; }
                  KSU_FORCE="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: $0 [--branch gki-android13-5.15|gki-android14-6.1|gki-android15-6.6] [--cache DIR] [--no-ask] [--no-push]"
            echo "          [--no-push]          answer 1 commits config.py but does not push"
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
                    "DEFAULT_AMNEZIAWG_REF"):
            vals[name] = ast.literal_eval(n.value)
print(f"PINNED_KSU_REF={vals.get('DEFAULT_KSU_REF', '')}")
print(f"PINNED_KSU_VERSION_CODE={vals.get('DEFAULT_KSU_VERSION_CODE', '')}")
print(f"PINNED_AWG_REF={vals.get('DEFAULT_AMNEZIAWG_REF', '')}")
for b, r in vals.get("DEFAULT_SUSFS_PINS", {}).items():
    print(f"SUSFS {b} {r}")
PY
)" || return 1
    PINNED_KSU_REF="$(printf '%s\n' "$out" | sed -n 's/^PINNED_KSU_REF=//p')"
    PINNED_KSU_VERSION_CODE="$(printf '%s\n' "$out" | sed -n 's/^PINNED_KSU_VERSION_CODE=//p')"
    PINNED_AWG_REF="$(printf '%s\n' "$out" | sed -n 's/^PINNED_AWG_REF=//p')"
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
# KPM image patcher (informational only, never stops the run)
SKPATCH_URL="$FORGEJO/SukiSU_Patch.git"
SKPATCH="$CACHE/SukiSU_patch"
sync_repo "$SKPATCH_URL" "$SKPATCH" "SukiSU_patch (KPM patcher)" || SKPATCH=""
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

save_pins() {   # $1=ksu sha  $2=susfs sha  $3=version code  [$4=amneziawg sha] -> edits config.py
    # temp file in the same dir so the final mv is an atomic rename
    local tmp; tmp="$(mktemp "$BUILDER_DIR/.config.py.XXXXXX")" || return 1
    python3 - "$CONFIG_PY" "$tmp" "$BRANCH" "$1" "$2" "$3" "${4:-}" <<'PY' || { rm -f "$tmp"; return 1; }
import ast, re, sys
src_path, dst, branch, ksu, susfs, code, awg = sys.argv[1:]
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
open(dst, "w").write(s)
PY
    chmod --reference="$CONFIG_PY" "$tmp" 2>/dev/null
    mv -f "$tmp" "$CONFIG_PY"
}

commit_pins() {   # $1=commit message  $2=1 if config.py had no other edits  [$3=version code]
    local g=(git -C "$SCRIPT_DIR") br sha
    if [ "$2" != 1 ]; then
        warn "config.py had other local edits (or this is not a git clone) -"
        echo "        nothing committed. Commit and push config.py by hand."
        return 0
    fi
    if "${g[@]}" diff --quiet HEAD -- "$CONFIG_PY"; then
        info "config.py already holds these pins - nothing to commit."
        return 0
    fi
    if ! "${g[@]}" commit -q -m "$1" -- "$CONFIG_PY"; then
        warn "git commit failed - config.py is saved, commit and push it by hand."
        return 0
    fi
    sha="$("${g[@]}" rev-parse --short HEAD)"
    ok "Committed $sha  \"$1\"  (config.py only)"
    br="$("${g[@]}" symbolic-ref -q --short HEAD)"
    if [ "$PUSH" != 1 ]; then
        echo "        --no-push: not pushed. Push it yourself: git push origin main"
    elif [ "$br" != "main" ]; then
        warn "Current branch is '${br:-detached}', not main - not pushed."
    elif "${g[@]}" push -q origin main; then
        ok "Pushed main to origin - CI and forks (after Sync fork) use the new pins."
        [ -n "${3:-}" ] && echo "        Release: tag v$3 on $sha (the pushed main HEAD)."
    else
        warn "git push failed - the commit is local. Run:"
        echo "        git pull --rebase origin main && git push origin main"
    fi
}

if [ -s "$PENDING" ]; then
    # 5th field (AmneziaWG sha) is empty in files written by older versions
    read -r P_KSU P_SUSFS P_CODE P_DATE P_AWG < "$PENDING"
    PIN_NOW="$(git -C "$SUKI" rev-parse -q --verify "$PINNED_KSU_REF^{commit}" 2>/dev/null)"
    P_KSU_SAVED=0
    [ "$P_KSU" = "$PIN_NOW" ] && [ "$P_SUSFS" = "$(norm_susfs "${PINNED_SUSFS[$BRANCH]:-}")" ] && P_KSU_SAVED=1
    if [ "$P_KSU_SAVED" = 1 ] && { [ -z "${P_AWG:-}" ] || [ "$P_AWG" = "$PINNED_AWG_REF" ]; }; then
        rm -f "$PENDING"          # already saved (e.g. by hand)
    elif [ "$ASK" = 1 ] && [ -t 0 ]; then
        hdr "Last suggested build ($P_DATE)"
        echo "  SukiSU  ${P_KSU:0:8}   version $P_CODE"
        echo "  susfs   $(short_susfs "$P_SUSFS")   ($BRANCH)"
        [ -n "${P_AWG:-}" ] && echo "  AmneziaWG ${P_AWG:0:8}"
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
                if save_pins "$P_KSU" "$P_SUSFS" "$P_CODE" "${P_AWG:-}"; then
                    rm -f "$PENDING"
                    [ "$BRANCH" = "gki-android13-5.15" ] && {
                        PINNED_KSU_REF="$P_KSU"; PINNED_KSU_VERSION_CODE="$P_CODE"; }
                    PINNED_SUSFS[$BRANCH]="$P_SUSFS"
                    [ -n "${P_AWG:-}" ] && PINNED_AWG_REF="$P_AWG"
                    ok "Saved as the known-good build in config.py."
                    commit_pins "$COMMIT_MSG" "$CFG_CLEAN" "$([ "$BRANCH" = "gki-android13-5.15" ] && echo "$P_CODE")"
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
                rm -f "$PENDING"
                echo "        It won't be suggested again." ;;
            *)
                echo "  OK, asking again next time." ;;
        esac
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
CAND_SHA="$MAIN_SHA"; CAND_LABEL="main"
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
        "$(git -C "$SUKI" log -1 --format=%cs "$CAND_SHA")" "$CAND_CODE  (--ksu)"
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

# ---- 2b. KPM patcher (KernelPatch) - information only ----------------------
# Two pinned KernelPatch versions, both in kernel_builder.py:
#   KPM_PATCH_REF       SukiSU_patch kpm/patch_linux, --kpm-legacy only (0.13.0)
#   KPM_NEXT_KPIMG_REF  the default: kpimg kept in this repository
#                       (.github/workflows/scripts/kpm/kpimg-<ref>, sha256
#                       pinned) + kptools built from KPM_NEXT_TOOLS_REF
# Since 2026-10-28 ShirkNeko no longer commits new kpimg builds to SukiSU_patch
# kpm/; they are only assets of the `kpm-ci` pre-release of Forgejo
# SukiSU_KernelPatch_patch (re-uploaded in place, the tag does not move), so
# this script can't follow them - look at that release by hand now and then.
# It still lists new SukiSU_patch kpm/ commits, in case uploads come back.
# It never moves a pin.
KPM_PATCH_SEEN="eec45788c9a115e5498040298133336d6b6071dd"   # last SukiSU_patch kpm/ commit looked at
# Patcher versions known to make a kernel that doesn't boot on our phone:
KPM_PATCH_BROKEN="7c6289c"   # 2026-10-18 "更新KPM": its patch_linux has an empty kpimg - bootloop at POCO logo
# KernelPatch version of the KPM pin, from KPM_NEXT_VERSION ("e00" -> 0.14.0).
KPM_NEXT_VER="$(sed -n 's/^KPM_NEXT_VERSION = "\([0-9a-f]*\)".*/\1/p' "$BUILDER_DIR/kernel_builder.py" 2>/dev/null | head -n 1)"
KPM_NEXT_DOT="?"
if [ -n "$KPM_NEXT_VER" ]; then
    _kv=$((16#$KPM_NEXT_VER))
    KPM_NEXT_DOT="$((_kv >> 16)).$(((_kv >> 8) & 255)).$((_kv & 255))"
fi
kpm_patcher_report() {
    local pin pin_full next tools seen_full newer c short line kfile
    pin="$(sed -n 's/^KPM_PATCH_REF = "\([0-9a-f]*\)".*/\1/p' "$BUILDER_DIR/kernel_builder.py" 2>/dev/null | head -n 1)"
    next="$(sed -n 's/^KPM_NEXT_KPIMG_REF = "\([0-9a-f]*\)".*/\1/p' "$BUILDER_DIR/kernel_builder.py" 2>/dev/null | head -n 1)"
    tools="$(sed -n 's/^KPM_NEXT_TOOLS_REF = "\([0-9a-f]*\)".*/\1/p' "$BUILDER_DIR/kernel_builder.py" 2>/dev/null | head -n 1)"
    hdr "KPM patcher (KernelPatch)"
    kfile="$BUILDER_DIR/kpm/kpimg-${next:0:7}"
    if [ -n "$next" ] && [ -f "$kfile" ]; then
        echo "  ${G}pinned${N}  kpimg ${next:0:7} (in this repo) + kptools ${tools:0:7}   (KernelPatch $KPM_NEXT_DOT)"
    else
        warn "The KPM pin kpimg ${next:0:8} is not in the repository ($kfile)."
    fi
    if [ -z "$SKPATCH" ] || [ -z "$pin" ]; then
        warn "Could not check SukiSU_patch kpm/ (no copy or no KPM_PATCH_REF in kernel_builder.py)."
        return 0
    fi
    pin_full="$(sha_of "$SKPATCH" "$pin")"
    seen_full="$(sha_of "$SKPATCH" "$KPM_PATCH_SEEN")"
    if [ -z "$pin_full" ] || [ -z "$seen_full" ]; then
        warn "Could not find ${pin:0:8} / ${KPM_PATCH_SEEN:0:8} in SukiSU_patch."
        return 0
    fi
    newer=0
    while read -r c; do
        [ -n "$c" ] || continue
        short="${c:0:7}"
        line="$(git -C "$SKPATCH" log -1 --date=short --format='%h   %ad   %s' "$c")"
        case " $KPM_PATCH_BROKEN " in
            *" $short "*) echo "  newer   $line   ${D:-}(known broken - bootloop)${N}" ;;
            *) echo "  ${B}NEW${N}     $line"; newer=$((newer + 1)) ;;
        esac
    done < <(git -C "$SKPATCH" log --format=%H "$seen_full..origin/main" -- kpm/ 2>/dev/null)
    echo "  legacy  $(git -C "$SKPATCH" log -1 --date=short --format='%h   %ad   %s' "$pin_full")   (--kpm-legacy)"
    if [ "$newer" -gt 0 ]; then
        warn "SukiSU_patch kpm/ has new commits again."
        echo "        Send this output for a look - a new kpimg needs a test build and"
        echo "        'fastboot boot boot.img' before it can replace the pin."
        echo "        $FORGEJO/SukiSU_Patch/commits/branch/main/kpm"
    else
        ok "No new SukiSU_patch kpm/ commits. Newer kpimg builds: kpm-ci release (check by hand)."
        echo "        $FORGEJO/SukiSU_KernelPatch_patch/releases"
    fi
}
kpm_patcher_report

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
    local ref="$1" out rc failed_files n_failed reversed_files rec left rej
    VERDICT="STOP"; DETAIL=""; LAST_FAILED=""
    drop_worktree
    if ! git -C "$SUSFS" show "$ref:$KSU_PATCH_REL" > "$PATCHFILE" 2>/dev/null; then
        DETAIL="10_enable_susfs_for_ksu.patch not found in susfs ${ref:0:8}"; return
    fi
    WORKTREE="$(mktemp -d)"; rm -rf "$WORKTREE"
    if ! git -C "$SUKI" worktree add -q --detach "$WORKTREE" "$CAND_SHA" >/dev/null 2>&1; then
        DETAIL="cannot check out SukiSU ${CAND_SHA:0:8}"; return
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
# is a paired API change and must not be split.
if [ "$VERDICT" = "STOP" ] && [ "$TRY_FALLBACK" = 1 ]; then
    mapfile -t KSU_CHANGES < <(git -C "$SUSFS" log --format=%H "$SUSFS_HEAD" -- "$KSU_PATCH_REL" 2>/dev/null | head -n 6)
    skipped=()
    for ((i = 0; i + 1 < ${#KSU_CHANGES[@]}; i++)); do
        c="${KSU_CHANGES[$i]}"
        other="$(git -C "$SUSFS" show --name-only --format= "$c" | grep -vxF "$KSU_PATCH_REL" | grep -c . || true)"
        if [ "$other" != "0" ]; then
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
            echo "  Leaving out these KernelSU-patch-only change(s), which don't fit SukiSU:"
            for x in "${skipped[@]}"; do
                git -C "$SUSFS" log -1 --format='      %h %s' "$x"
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
# (kernel/extension/kpm/bridge.h). Only the pinned KernelPatch has it, and both
# sides must use the same protocol and ABI number (KPM_NEXT_BRIDGE in
# kernel_builder.py) - KernelPatch refuses any other ABI number.
# The build checks the same thing before compiling; this just says it early.
KPM_ARG=""
kpm_bridge_report() {
    local hdrfile out
    hdr "KPM bridge (SukiSU kernel/extension/kpm/bridge.h)"
    hdrfile="$(git -C "$SUKI" show "$CAND_SHA:kernel/extension/kpm/bridge.h" 2>/dev/null)"
    if [ -z "$hdrfile" ]; then
        warn "SukiSU ${CAND_SHA:0:8} is older than the KPM bridge (3b58d46f)."
        echo "        The pinned KernelPatch $KPM_NEXT_DOT only speaks the bridge, so the"
        echo "        commands below use --kpm-legacy (KernelPatch 0.13.0)."
        KPM_ARG=" --kpm-legacy"
        return 0
    fi
    out="$(BRIDGE_H="$hdrfile" python3 - "$BUILDER_DIR/kernel_builder.py" <<'PYEOF'
import ast, os, re, sys
want = None
for node in ast.parse(open(sys.argv[1]).read()).body:
    if isinstance(node, ast.Assign) and any(getattr(t, "id", "") == "KPM_NEXT_BRIDGE" for t in node.targets):
        want = ast.literal_eval(node.value)
if not want:
    print("NOPIN"); sys.exit(0)
have = dict(re.findall(r"^#define\s+(SUKISU_KPM_\w+)\s+(\S+)", os.environ["BRIDGE_H"], re.M))
bad = [f"{k}: SukiSU {have.get(k, 'missing')}, KernelPatch pin {v}" for k, v in want.items() if have.get(k) != v]
print("OK" if not bad else "DIFF " + "; ".join(bad))
PYEOF
)"
    case "$out" in
        OK)
            ok "SukiSU ${CAND_SHA:0:8} uses the KPM bridge - matches the pinned KernelPatch." ;;
        NOPIN)
            bad "SukiSU ${CAND_SHA:0:8} needs the KPM bridge, but kernel_builder.py has no KPM_NEXT_BRIDGE."
            echo "        This kernel_builder.py is too old for this SukiSU."
            VERDICT="STOP" ;;
        *)
            bad "SukiSU changed the KPM bridge - it no longer matches the pinned KernelPatch."
            echo "        ${out#DIFF }"
            echo "        KPM_NEXT_* in kernel_builder.py must move to a matching KernelPatch first."
            VERDICT="STOP" ;;
    esac
}
kpm_bridge_report

# ---- verdict + command -------------------------------------------------------
hdr "What to do"

case "$BRANCH" in
    gki-android13-5.15) EXTRA=""; MENU="menu option 1 (or pick a newer 5.15 sub_level)" ;;
    *)                  EXTRA="--no-ath9k "; MENU="menu option 2 (Custom), values from matrix.json" ;;
esac
# Kernel commit menu option 1 builds: the matrix.json row of build-kernel.sh's
# SUB_LEVEL (update_matrix.py keeps it on the newest commit for that sub_level).
if [ "$BRANCH" = "gki-android13-5.15" ]; then
    DEF_SUB="$(sed -n 's/^SUB_LEVEL="\([0-9]*\)".*/\1/p' "$SCRIPT_DIR/build-kernel.sh" 2>/dev/null | head -n 1)"
    DEF_TAG="$(python3 - "$SCRIPT_DIR/.github/workflows/config/matrix.json" "$DEF_SUB" <<'PY' 2>/dev/null
import json, sys
try:
    rows = json.load(open(sys.argv[1])).get("android13-5.15", [])
except Exception:
    sys.exit(0)
rows = [r for r in rows if str(r.get("sub_level")) == sys.argv[2] and r.get("enabled")]
if len(rows) == 1:
    print(rows[0].get("kernel_tag", ""))
PY
)"
    [ -n "$DEF_TAG" ] && \
        # A raw commit SHA is shortened to 12 characters, a tag name is shown whole.
        if [[ "$DEF_TAG" =~ ^[0-9a-f]{40}$ ]]; then DEF_TAG_SHOW="${DEF_TAG:0:12}"; else DEF_TAG_SHOW="$DEF_TAG"; fi
        MENU="menu option 1: kernel 5.15.$DEF_SUB @ $DEF_TAG_SHOW (matrix.json - run update_matrix.py first for the newest)"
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
    if [ -z "$KSU_FORCE" ] && [ -n "$PIN_SHA" ] && [ -n "${LAST_FAILED// /}" ]; then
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

if [ "$KSU_NEW" = 0 ] && [ "$SUSFS_NEW" = 0 ] && [ "$AWG_NEW" = 0 ]; then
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
echo "    --ksu-version-code $CAND_CODE${KPM_ARG}${AWG_ARG}${N}"
echo
echo "  $MENU"

if [ "$KSU_NEW" = 1 ] || [ "$SUSFS_NEW" = 1 ] || [ "$AWG_NEW" = 1 ]; then
    [ "$CAND_CODE" != "<manager version>" ] && \
        echo "$CAND_SHA $SUSFS_USE $CAND_CODE $(date +%F) $AWG_USE" > "$PENDING"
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
        echo "        kpm_image_patch            -> applied (KPM_NEXT kptools $(sed -n 's/^KPM_NEXT_TOOLS_REF = "\([0-9a-f]\{12\}\).*/\1/p' "$BUILDER_DIR/kernel_builder.py") + kpimg $(sed -n 's/^KPM_NEXT_KPIMG_REF = "\([0-9a-f]\{12\}\).*/\1/p' "$BUILDER_DIR/kernel_builder.py") ($KPM_NEXT_VER))"
        echo "      After boot: su -c '/data/adb/ksud kpm version' must print a number, not an error."
    fi
    echo "   3. After it boots: manager shows ${CAND_CODE}-${MAIN_UAPI} for both, check-features.sh is clean."
    echo "   4. Run ${B}./check-release.sh${N} again - it will ask if this build works."
    echo "      Answer 1 and it saves these values into config.py, commits"
    echo "      config.py and pushes main by itself. Then release as v${CAND_CODE}."
fi
