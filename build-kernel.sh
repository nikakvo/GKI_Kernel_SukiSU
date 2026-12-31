#!/bin/bash
set -e

# Locates the repo automatically - works whether this script sits inside
# the repo itself, or next to it (e.g. in $HOME alongside
# GKI_KernelSU_SUSFS, GKI_KernelSU_SUSFS-main, or any other folder name;
# git clone vs GitHub's "Download ZIP" produce different folder names).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

find_repo_dir() {
    # 1) Maybe the script is already sitting inside the repo.
    if [ -d "$SCRIPT_DIR/.github/workflows/scripts" ]; then
        echo "$SCRIPT_DIR"
        return 0
    fi

    # 2) Otherwise scan subdirectories next to the script (depth 1-3) for
    #    the first one that contains .github/workflows/scripts.
    local match
    match="$(find "$SCRIPT_DIR" -maxdepth 3 -type d -path '*/.github/workflows/scripts' 2>/dev/null | head -n1)"
    if [ -n "$match" ]; then
        # strip the trailing /.github/workflows/scripts to get the repo root
        echo "${match%/.github/workflows/scripts}"
        return 0
    fi

    return 1
}

REPO_ROOT="$(find_repo_dir)" || {
    echo "Could not find the GKI_KernelSU_SUSFS repo (looked for a"
    echo "'.github/workflows/scripts' folder under: $SCRIPT_DIR"
    echo "Place build-kernel.sh either inside the repo, or in a parent"
    echo "folder that contains the repo as a subfolder."
    exit 1
}

REPO_DIR="$REPO_ROOT/.github/workflows/scripts"
MATRIX_FILE="$REPO_DIR/../config/matrix.json"
WORKSPACE="${GKI_WORKSPACE:-$HOME/gki-workspace}"
LOGFILE="$HOME/build-$(date +%Y%m%d-%H%M%S).log"

# ---- CLI args ----
# --ksu-commit <ref>: pin SukiSU-Ultra's kernel-side source to a tag/
# commit/branch instead of leaving it on whatever the local KernelSU/
# clone happens to already be sitting on (see KSU_COMMIT default below
# for why that matters). Same idea as the kernelsu_commit input in the
# GitHub Actions workflows - not hardcoded here, passed per-run instead,
# so it always tracks whatever release you actually want that day.
# --no-hide-stuff: skip SukiSU_patch's 69_hide_stuff.patch (LineageOS/
# jit-zygote-cache path spoofing - cosmetic root-hiding extra, not core
# SUSFS/SukiSU functionality). Currently stale against susfs4ksu's
# refactored show_map_vma() (the "bypass_orig_flow:" label it expects
# there was removed upstream), so `patch -F 3` fuzzy-matches onto an
# unrelated label in a different function and produces dead code that
# fails the build under -Werror=unused-*. Pass this until ShirkNeko/
# SukiSU_patch updates it to match current susfs4ksu.
# Usage: ./build-kernel.sh --no-hide-stuff
#
# PINS: with no --ksu-commit / --susfs-commit / --ksu-version-code, the
# build uses the known-good pins in .github/workflows/scripts/config.py
# (DEFAULT_KSU_REF, DEFAULT_KSU_VERSION_CODE, DEFAULT_SUSFS_PINS) - the
# exact combination the latest release was built from. ./check-release.sh
# tells you when upstream has something newer, prints the command to
# build it, and updates those config.py pins once you confirm it works.
# --susfs-commit <ref>: pin susfs4ksu's KernelSU-integration patch
# (kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch) to a specific
# commit instead of tracking its moving branch. That patch is
# written against a specific SukiSU-Ultra API shape, and susfs4ksu
# keeps evolving it independently of any given SukiSU-Ultra tag - so
# leaving it unpinned means a build that worked yesterday can start
# failing tomorrow (rejected hunks in sucompat.c/supercall.c/etc.) even
# though --ksu-commit is pinned and unchanged. Pin both together for a
# fully reproducible combination.
#
# IMPORTANT - the pin is per-GKI-branch, not global. susfs4ksu keeps a
# separate branch for each GKI version (gki-android12-5.10,
# gki-android13-5.15, ...), and each branch carries ONLY its own
# 50_add_susfs_in_gki-<android>-<kernel>.patch. So an android13 hash is
# meaningless on an android12 build - it checks out a tree with the
# wrong SUSFS patch in it. The build now refuses that outright instead
# of failing later with "SUSFS patch file not found".
#
# For a single-version build just pass that branch's own ref:
#   ./build-kernel.sh --ksu-commit cf87e3f4ddd3f6e5464d85acf56aaa6950e70841 \
#       --susfs-commit e565931d19256fd821ada01b35263506e7c7a364 --ksu-version-code 40939
#
# For option 3 (build everything in matrix.json), use the per-branch
# form so each branch gets its own correct pin - branches you leave out
# simply build from their branch HEAD:
#   ./build-kernel.sh --susfs-commit 'gki-android13-5.15=e565931,gki-android15-6.6=9d9464f'
#
# --susfs-commit latest   tracks every susfs4ksu branch HEAD
# --ksu-commit main       tracks SukiSU-Ultra main (pass --ksu-version-code
#                         too, or the number won't match your manager)
KSU_COMMIT=""
SUSFS_COMMIT=""
AMNEZIAWG_COMMIT=""
KPM_COMMIT=""
NO_HIDE_STUFF=""
NO_PIDS=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --ksu-commit)
            KSU_COMMIT="$2"
            shift 2
            ;;
        --ksu-commit=*)
            KSU_COMMIT="${1#--ksu-commit=}"
            shift
            ;;
        --susfs-commit)
            SUSFS_COMMIT="$2"
            shift 2
            ;;
        --susfs-commit=*)
            SUSFS_COMMIT="${1#--susfs-commit=}"
            shift
            ;;
        --no-hide-stuff)
            NO_HIDE_STUFF="1"
            shift
            ;;
        --ksu-version-code)
            KSU_VERSION_CODE="$2"
            shift 2
            ;;
        --ksu-version-code=*)
            KSU_VERSION_CODE="${1#--ksu-version-code=}"
            shift
            ;;
        --pids|--droidspaces-pids)
            # Droidspaces pids is on by default since 2026-11 (see
            # DROIDSPACES_PIDS below). Kept so old commands still work.
            shift
            ;;
        --no-pids)
            # Build without CONFIG_CGROUP_PIDS (keeps the stock net_prio
            # cgroup) - for an A/B test if pids is ever suspected.
            NO_PIDS="1"
            shift
            ;;
        --kpm-next)
            # The pinned KernelPatch (DEFAULT_KPM_REF in config.py) is the
            # default since 2026-10-26. Kept so old commands still work.
            shift
            ;;
        --kpm-commit)
            # KernelPatch (SukiSU_KernelPatch_patch) commit, full 40-char SHA.
            # Empty = DEFAULT_KPM_REF in config.py (kpimg kept in the repo).
            # Any other commit: kpimg + kptools built from source (needs the
            # Arm GNU Toolchain 12.2.Rel1, see README); if that fails the
            # build falls back to the known-good one and says so.
            # check-release.sh prints this when a newer KernelPatch fits.
            KPM_COMMIT="$2"
            shift 2
            ;;
        --kpm-commit=*)
            KPM_COMMIT="${1#--kpm-commit=}"
            shift
            ;;
        --kpm-legacy)
            # Old KPM patcher (SukiSU_patch 547ae94 patch_linux, KernelPatch
            # 0.13.0). Only for SukiSU 41083 and older (no KPM bridge); the
            # build stops if this SukiSU needs the bridge.
            export KPM_LEGACY=1
            shift
            ;;
        --amneziawg-commit)
            # One build from another amneziawg-linux-kernel-module commit
            # (full 40-char SHA). Empty = DEFAULT_AMNEZIAWG_REF in config.py.
            # check-release.sh prints this when a newer upstream commit fits.
            AMNEZIAWG_COMMIT="$2"
            shift 2
            ;;
        --amneziawg-commit=*)
            AMNEZIAWG_COMMIT="${1#--amneziawg-commit=}"
            shift
            ;;
        --no-amneziawg)
            # Build without AmneziaWG (A/B test builds; other branches
            # skip it on their own, see AMNEZIAWG below).
            NO_AMNEZIAWG="1"
            shift
            ;;
        --no-ath9k)
            # ath9k_htc support needs a per-branch
            # ath9k_htc_no_mac80211_leds_<branch>.patch (the MAC80211_LEDS
            # select differs per kernel version), and one only exists for
            # android13-5.15 so far. Use this when building any other
            # branch, where the antenna isn't relevant anyway.
            NO_ATH9K="1"
            shift
            ;;
        *)
            echo "Unknown argument: $1"
            echo "Usage: $0 [--ksu-commit <tag|commit|branch>] [--susfs-commit <commit|branch=commit,...|latest>] [--ksu-version-code <N>] [--no-hide-stuff] [--no-ath9k] [--no-amneziawg] [--amneziawg-commit <sha>] [--kpm-commit <sha>] [--no-pids] [--kpm-legacy]"
            echo "Without pin flags, the known-good pins from .github/workflows/scripts/config.py are used."
            exit 1
            ;;
    esac
done

# ---- Default values ----
ANDROID_VERSION="android13"
KERNEL_VERSION="5.15"
SUB_LEVEL="227"
OS_PATCH="2026-09"
# Either a respin tag (android13-5.15.220_r00) or a raw commit SHA from
# android.googlesource.com/kernel/common. This is the SHA of the 227 tree
# (LTS merge, same as matrix.json) that has been built and confirmed
# booting on device.
# Since 2026-11-11 the default build takes the commit from matrix.json
# (see "Default kernel commit from matrix.json" below); this value is only
# the fallback when matrix.json can't be read.
# NOTE: this is the KERNEL source ref - do NOT paste a susfs4ksu commit
# here. They are different repositories; the build will fail with an
# HTTP 500 from googlesource if they get swapped.
KERNEL_TAG="494211fa98cc076eb6f5a607bb7e1d5f225712d4"
# Set to "1" if KERNEL_TAG above is an LTS-merge respin (e.g.
# android13-5.15.209_r00, dotted sub_level style) rather than a regular
# date-based one (e.g. android13-5.15-2026-06_r4) - adds a "-lts" marker
# to the output filename so it's clear at a glance where it came from.
IS_LTS="1"
# Set to "1" to enable Droidspaces container-runtime support (real
# Linux namespace isolation - see README's "Droidspaces" section).
# Wired up for android12-5.10/android13-5.15/android14-6.1/android15-6.6
# (below-6.12 branches). Only 3 legitimate ANDROID_KABI_RESERVE-based
# kABI patch variants are tried, in order - if none matches this
# sub_level's task_struct layout, Droidspaces is cleanly skipped for
# that build rather than forcing a match (currently happens on some
# android15-6.6 sub_levels - check PATCH_STATUS.json's "droidspaces"
# entry after a build to see whether it actually landed).
# Defaults to enabled - set to "" to build without it.
DROIDSPACES="1"
# DROIDSPACES_PIDS: CONFIG_CGROUP_PIDS for Droidspaces' --pids-limit
# (android13-5.15 only, needs DROIDSPACES; other branches skip it by
# themselves). pids takes the cgroup id of net_prio (turned off), so the
# GKI kABI and symbol CRCs stay stock. Check PATCH_STATUS.json
# "droidspaces_pids". Output files get a "-pids" marker.
# On by default since 2026-11 (was an experimental opt-in, proven on the
# device in every release since v40996). Build without it: --no-pids.
DROIDSPACES_PIDS="1"
[ -n "$NO_PIDS" ] && DROIDSPACES_PIDS=""
# Congestion control: "none", "bbr1", or "bbr3" (android12/13/14/15
# so far - see README's "BBRv3" note).
BBR_VERSION="bbr3"
# LTO mode: "thin" (default, faster/lower-RAM) or "full" (slower,
# single-threaded, RAM-heavy link step, marginally better
# perf/code-size). Only applies to android12/android13 (legacy
# build.sh path) - ignored on Bazel branches.
LTO_MODE="full"
# Set to "1" to enable Baseband-guard (blocks unauthorized writes to
# baseband/modem and other protected partitions at the LSM level).
BBG="1"

# EXTRA_NET: optional networking config set - IPv6 NAT (ip6tables nat
# table + MASQUERADE), nftables with the sub-options that make it
# usable, the four ipset hash types stock GKI omits, plus
# NET_ACT_CONNMARK / INET_RAW_DIAG / CIFS_XATTR.
#
# The reason to want nftables specifically: current Debian and Kali ship
# /usr/sbin/iptables as xtables-nft-multi, so iptables commands inside a
# chroot are translated to nftables and fail outright when the kernel
# has no NF_TABLES. Everything in the set is additive - it does not
# change any existing behaviour, and Android's netd keeps using the
# xtables path untouched.
#
# Set to "" to build without it.
EXTRA_NET="1"

# ATH9K: build ath9k_htc + ath9k_common + ath9k_hw + ath as loadable
# modules, for the TP-Link TL-WN722N v1 (AR9271) over OTG - monitor mode
# and injection in the Kali chroot.
#
# CFG80211/MAC80211 are turned on as =m ONLY, so the driver has
# something to link against. Nothing wireless goes into the Image, and
# the cfg80211.ko/mac80211.ko this produces are deliberately NOT
# packaged: the phone loads Qualcomm's from /vendor/lib/modules, and a
# second copy of that symbol surface is exactly what killed internal
# WiFi the first time this was attempted. Never set these to =y.
#
# The build verifies the modules' symbol CRCs against the vendor stack
# and fails if they disagree, so a mismatch costs a build, not a flash.
# Modules land in <workspace>/ath9k-modules/ alongside Module.symvers.
#
# Set to "" to build without it, or pass --no-ath9k on the command line
# (needed for any branch other than android13-5.15, which is the only one
# that currently ships the required no_mac80211_leds patch).
ATH9K="1"
[ -n "$NO_ATH9K" ] && ATH9K=""

# AMNEZIAWG: AmneziaWG (WireGuard with DPI obfuscation) built into the
# Image as CONFIG_AMNEZIAWG=y, next to the stock WireGuard (which stays
# exactly as it is). Interface type "amneziawg"; the AmneziaWG app uses it
# in kernel mode. Source: amneziawg-linux-kernel-module at the commit pinned
# in config.py (DEFAULT_AMNEZIAWG_REF), or --amneziawg-commit <sha>.
# android13-5.15 only for now - other branches build without it by themselves.
# Set to "" to build without it, or pass --no-amneziawg.
AMNEZIAWG="1"
[ -n "$NO_AMNEZIAWG" ] && AMNEZIAWG=""
# Pin the version number SukiSU reports (must match the manager).
# Empty = DEFAULT_KSU_VERSION_CODE from config.py when building the default
# SukiSU pin, otherwise the live GitHub count.
KSU_VERSION_CODE="${KSU_VERSION_CODE:-}"
# ZRAM (LZ4KD compression). Was hardcoded on before - now toggleable.
# Defaults to enabled to preserve current behavior.
USE_ZRAM="1"
# MGLRU / PSI / NTSync - all have been unconditionally on until now.
# Toggleable here now for testing; default on to preserve current behavior.
USE_MGLRU="1"
USE_PSI="1"
USE_NTSYNC="1"
# KSU_COMMIT / SUSFS_COMMIT are set above from the command line. Empty
# means "use the known-good pins from config.py" (resolved in build.py),
# not "track upstream" - see the PINS note at the top of this file.
# NOTE: there used to be an ALLOW_BAZEL flag here gating whether
# Bazel/Kleaf-only branches (android15-6.6+, some newer android14-6.1
# sub_levels) were allowed to build at all. Removed - kernel_builder.py
# now builds those branches automatically the same as legacy
# build/build.sh branches (is_legacy is auto-detected either way). KMI
# symbol-list enforcement stays fully ON regardless - that was always
# the actual safety net, not the flag - so a genuine violation still
# fails the build loudly instead of producing an unverified Image.

# ============================================================
#  Dependency check / auto-install
# ============================================================
check_dependencies() {
    # System apt packages - based on the GitHub Actions workflows
    # (kernel-build.yml / build-kernels.yml) + standard host build tools
    local apt_packages=(
        git curl wget zip unzip xz-utils openssl pixz
        ccache python3 python3-pip
        build-essential bc bison flex
        libssl-dev libelf-dev rsync zlib1g-dev
    )
    local missing_apt=()

    for pkg in "${apt_packages[@]}"; do
        dpkg -s "$pkg" &>/dev/null || missing_apt+=("$pkg")
    done

    if [ ${#missing_apt[@]} -gt 0 ]; then
        echo "========================================"
        echo "  Missing dependencies, installing..."
        echo "========================================"
        echo "  ${missing_apt[*]}"
        echo ""
        sudo apt-get update
        sudo apt-get install -y "${missing_apt[@]}"
        echo ""
    fi

    # Python PyYAML module (used by matrix_generator.py and others)
    if ! python3 -c "import yaml" &>/dev/null; then
        echo "Missing Python module PyYAML, installing..."
        pip3 install --user PyYAML 2>/dev/null || pip3 install PyYAML
        echo ""
    fi

    if [ ${#missing_apt[@]} -eq 0 ]; then
        echo "All dependencies are present."
        echo ""
    else
        echo "Dependencies installed."
        echo ""
    fi
}

check_dependencies

# ---- Default kernel commit from matrix.json ----
# The default build uses the matrix.json entry of SUB_LEVEL (enabled, one
# match): update_matrix.py keeps an untagged LTS sub_level on the newest
# commit of android13-5.15-lts for it, so this is always the newest 227.
# The KERNEL_TAG / OS_PATCH / IS_LTS values above are only the fallback
# when matrix.json can't be read.
KERNEL_TAG_SRC="build-kernel.sh fallback"
if [ -f "$MATRIX_FILE" ] && command -v python3 >/dev/null 2>&1; then
    MATRIX_ROW="$(python3 - "$MATRIX_FILE" "$ANDROID_VERSION-$KERNEL_VERSION" "$SUB_LEVEL" <<'PY'
import json, sys
path, key, sub = sys.argv[1:]
try:
    rows = json.load(open(path)).get(key, [])
except Exception:
    sys.exit(0)
rows = [r for r in rows if str(r.get("sub_level")) == sub and r.get("enabled") and r.get("kernel_tag")]
if len(rows) == 1:
    r = rows[0]
    print(r["kernel_tag"], r.get("os_patch_level") or "-", "1" if r.get("lts") else "0")
PY
)"
    if [ -n "$MATRIX_ROW" ]; then
        read -r KERNEL_TAG M_OS_PATCH M_LTS <<< "$MATRIX_ROW"
        [ "$M_OS_PATCH" != "-" ] && OS_PATCH="$M_OS_PATCH"
        if [ "$M_LTS" = "1" ]; then IS_LTS="1"; else IS_LTS=""; fi
        KERNEL_TAG_SRC="matrix.json"
    fi
fi

# ============================================================
#  Build menu
# ============================================================
echo "========================================"
echo "  GKI KernelSU SUSFS - Build Menu"
echo "========================================"
# A raw commit SHA is shortened to 12 characters, a tag name is shown whole.
if [[ "$KERNEL_TAG" =~ ^[0-9a-f]{40}$ ]]; then KERNEL_TAG_SHOW="${KERNEL_TAG:0:12}"; else KERNEL_TAG_SHOW="$KERNEL_TAG"; fi
echo "1) Default ($ANDROID_VERSION / $KERNEL_VERSION / $SUB_LEVEL / $OS_PATCH, kernel $KERNEL_TAG_SHOW from $KERNEL_TAG_SRC)"
echo "2) Custom (choose your own versions)"
echo "3) All versions from matrix.json"
echo "========================================"
read -rp "Choose an option [1-3]: " BUILD_OPTION

cd "$REPO_DIR"

if [ "$BUILD_OPTION" == "3" ]; then
    if [ ! -f "$MATRIX_FILE" ]; then
        echo "Could not find matrix.json at: $MATRIX_FILE"
        exit 1
    fi

    echo ""
    echo "Reading configurations from: $MATRIX_FILE"
    echo ""

    # android|kernel|sub_level|os_patch|revision|kernel_tag|lts, one line per configuration
    mapfile -t CONFIGS < <(python3 -c "
import json
with open('$MATRIX_FILE') as f:
    data = json.load(f)
for key, entries in data.items():
    android, kernel = key.split('-', 1)
    for e in entries:
        if not e.get('enabled', True):
            continue
        print(f\"{android}|{kernel}|{e['sub_level']}|{e['os_patch_level']}|{e.get('revision', '')}|{e.get('kernel_tag', '')}|{'1' if e.get('lts') else ''}\")
")

    TOTAL=${#CONFIGS[@]}
    if [ "$TOTAL" -eq 0 ]; then
        echo "matrix.json is empty, nothing to build."
        exit 1
    fi

    echo "Found $TOTAL configuration(s) to build:"
    for line in "${CONFIGS[@]}"; do
        IFS='|' read -r a k s p r t lts <<< "$line"
        echo "  - $a-$k-$s ($p)$( [ -n "$lts" ] && echo ' [LTS]')"
    done
    echo ""
    read -rp "Continue with all $TOTAL build(s)? (y/n) " confirm
    [ "$confirm" == "y" ] || { echo "Cancelled."; exit 0; }

    SUCCESS=0
    FAILED=0
    FAILED_LIST=()
    N=0

    for line in "${CONFIGS[@]}"; do
        IFS='|' read -r a k s p r t lts <<< "$line"
        N=$((N + 1))
        echo ""
        echo "========================================"
        echo "  [$N/$TOTAL] $a-$k-$s ($p)"
        echo "========================================"

        EXTRA_ARGS=()
        [ -n "$r" ] && EXTRA_ARGS+=(--revision "$r")
        # Pin kernel/common to the exact respin tag update_matrix.py recorded
        # for this sub_level/os_patch (instead of the moving branch HEAD),
        # so this matches the known-working respin the matrix was updated
        # from - not whatever Google has pushed to the branch since.
        [ -n "$t" ] && EXTRA_ARGS+=(--kernel-tag "$t")
        [ -n "$lts" ] && EXTRA_ARGS+=(--lts)
        [ -n "$DROIDSPACES" ] && EXTRA_ARGS+=(--droidspaces)
        [ -n "$DROIDSPACES_PIDS" ] && EXTRA_ARGS+=(--droidspaces-pids)
        [ -n "$BBG" ] && EXTRA_ARGS+=(--bbg)
        [ -n "$EXTRA_NET" ] && EXTRA_ARGS+=(--extra-net)
        [ -n "$ATH9K" ] && EXTRA_ARGS+=(--ath9k)
        [ -n "$AMNEZIAWG" ] && EXTRA_ARGS+=(--amneziawg)
        [ -n "$AMNEZIAWG_COMMIT" ] && EXTRA_ARGS+=(--amneziawg-commit "$AMNEZIAWG_COMMIT")
        [ -n "$KPM_COMMIT" ] && EXTRA_ARGS+=(--kpm-commit "$KPM_COMMIT")
        [ -n "$KSU_VERSION_CODE" ] && EXTRA_ARGS+=(--ksu-version-code "$KSU_VERSION_CODE")
        [ -n "$USE_ZRAM" ] && EXTRA_ARGS+=(--zram)
        [ -z "$USE_MGLRU" ] && EXTRA_ARGS+=(--no-mglru)
        [ -z "$USE_PSI" ] && EXTRA_ARGS+=(--no-psi)
        [ -z "$USE_NTSYNC" ] && EXTRA_ARGS+=(--no-ntsync)
        [ -n "$KSU_COMMIT" ] && EXTRA_ARGS+=(--ksu-commit "$KSU_COMMIT")
        [ -n "$SUSFS_COMMIT" ] && EXTRA_ARGS+=(--susfs-commit "$SUSFS_COMMIT")
        [ -n "$NO_HIDE_STUFF" ] && EXTRA_ARGS+=(--no-hide-stuff)

        python3 build.py \
            --android "$a" \
            --kernel "$k" \
            --sub-level "$s" \
            --os-patch "$p" \
            --bbr-version "$BBR_VERSION" \
            --lto-mode "$LTO_MODE" \
            --workspace "$WORKSPACE" \
            "${EXTRA_ARGS[@]}" \
            2>&1 | tee -a "$LOGFILE"
        # PIPESTATUS[0], not the pipeline's own status: piping through
        # tee meant this loop read tee's exit code, which is 0 whether
        # or not the build failed - so every configuration was counted
        # as a success and the "Failed" line was always 0.
        if [ "${PIPESTATUS[0]}" -eq 0 ]; then
            SUCCESS=$((SUCCESS + 1))
        else
            FAILED=$((FAILED + 1))
            FAILED_LIST+=("$a-$k-$s")
        fi
    done

    echo ""
    echo "========================================"
    echo "  Summary"
    echo "========================================"
    echo "Total:   $TOTAL"
    echo "Success: $SUCCESS"
    echo "Failed:  $FAILED"
    if [ "$FAILED" -gt 0 ]; then
        echo "Failed configurations:"
        for f in "${FAILED_LIST[@]}"; do
            echo "  - $f"
        done
    fi
    echo "Build log saved to: $LOGFILE"
    exit 0
fi

if [ "$BUILD_OPTION" == "2" ]; then
    echo ""
    echo "Check available versions here:"
    echo "https://zzh20188.github.io/GKI_KernelSU_SUSFS/index.html"
    echo ""

    read -rp "Android Version (e.g. android13): " ANDROID_VERSION
    read -rp "Kernel Version (e.g. 5.15): " KERNEL_VERSION
    read -rp "Sublevel (e.g. 220): " SUB_LEVEL
    read -rp "Security Patch Level (e.g. 2026-09): " OS_PATCH
    echo ""
    echo "Check the exact respin tag here (optional, e.g. android13-5.15.220_r00):"
    echo "https://android.googlesource.com/kernel/common/+refs"
    read -rp "Kernel Tag (Enter to skip - uses the branch's latest HEAD): " KERNEL_TAG

elif [ "$BUILD_OPTION" != "1" ]; then
    echo "Invalid choice. Exiting."
    exit 1
fi

echo ""
echo "Building with:"
echo "  Android:  $ANDROID_VERSION"
echo "  Kernel:   $KERNEL_VERSION"
echo "  Sublevel: $SUB_LEVEL"
echo "  OS Patch: $OS_PATCH"
[ -n "$KERNEL_TAG" ] && echo "  Kernel Tag: $KERNEL_TAG"
[ -z "$DROIDSPACES_PIDS" ] && echo "  Droidspaces pids: OFF (--no-pids)"
if [ -n "$KPM_LEGACY" ]; then
    echo "  KPM: KernelPatch 0.13.0 (--kpm-legacy, SukiSU 41083 and older only)"
else
    echo "  KPM: KernelPatch ${KPM_COMMIT:-known-good from config.py}${KPM_COMMIT:+ (built from source, falls back to the known-good one)}"
fi
if [ -n "$AMNEZIAWG" ]; then
    echo "  AmneziaWG: ON (built in)${AMNEZIAWG_COMMIT:+, commit $AMNEZIAWG_COMMIT}"
else
    echo "  AmneziaWG: OFF (--no-amneziawg)"
fi
echo ""

EXTRA_ARGS=()
[ -n "$KERNEL_TAG" ] && EXTRA_ARGS+=(--kernel-tag "$KERNEL_TAG")
[ -n "$IS_LTS" ] && EXTRA_ARGS+=(--lts)
[ -n "$DROIDSPACES" ] && EXTRA_ARGS+=(--droidspaces)
[ -n "$DROIDSPACES_PIDS" ] && EXTRA_ARGS+=(--droidspaces-pids)
[ -n "$BBG" ] && EXTRA_ARGS+=(--bbg)
[ -n "$EXTRA_NET" ] && EXTRA_ARGS+=(--extra-net)
[ -n "$ATH9K" ] && EXTRA_ARGS+=(--ath9k)
[ -n "$AMNEZIAWG" ] && EXTRA_ARGS+=(--amneziawg)
[ -n "$AMNEZIAWG_COMMIT" ] && EXTRA_ARGS+=(--amneziawg-commit "$AMNEZIAWG_COMMIT")
[ -n "$KPM_COMMIT" ] && EXTRA_ARGS+=(--kpm-commit "$KPM_COMMIT")
[ -n "$KSU_VERSION_CODE" ] && EXTRA_ARGS+=(--ksu-version-code "$KSU_VERSION_CODE")
[ -n "$USE_ZRAM" ] && EXTRA_ARGS+=(--zram)
[ -z "$USE_MGLRU" ] && EXTRA_ARGS+=(--no-mglru)
[ -z "$USE_PSI" ] && EXTRA_ARGS+=(--no-psi)
[ -z "$USE_NTSYNC" ] && EXTRA_ARGS+=(--no-ntsync)
[ -n "$KSU_COMMIT" ] && EXTRA_ARGS+=(--ksu-commit "$KSU_COMMIT")
[ -n "$SUSFS_COMMIT" ] && EXTRA_ARGS+=(--susfs-commit "$SUSFS_COMMIT")
[ -n "$NO_HIDE_STUFF" ] && EXTRA_ARGS+=(--no-hide-stuff)

python3 build.py \
    --android "$ANDROID_VERSION" \
    --kernel "$KERNEL_VERSION" \
    --sub-level "$SUB_LEVEL" \
    --os-patch "$OS_PATCH" \
    --bbr-version "$BBR_VERSION" \
    --lto-mode "$LTO_MODE" \
    --workspace "$WORKSPACE" \
    "${EXTRA_ARGS[@]}" \
    2>&1 | tee "$LOGFILE"

# PIPESTATUS[0], not $? - the pipeline's own status is tee's, which is
# essentially always 0, so this script used to exit 0 even when the
# build failed.
BUILD_RC="${PIPESTATUS[0]}"

OUT_DIR="$WORKSPACE/${ANDROID_VERSION}-${KERNEL_VERSION}-${SUB_LEVEL}"

# Everything that goes into a release ends up in OUT_DIR, so it can be
# copied from one place: the ath9k_htc flashable module (same script as
# by hand, ath9k-module/make-ath9k-module.sh, packed from
# ath9k-module/ath9k-htc-vermeer/ - module.prop, banner.png and the
# scripts all come from that folder), a copy of the build log
# and check-features.sh. Only after a successful build. A problem here
# is a warning - the kernel itself is already built.
if [ "$BUILD_RC" -eq 0 ] && [ -d "$OUT_DIR" ]; then
    if [ -n "$ATH9K" ] && [ -d "$OUT_DIR/ath9k-modules" ]; then
        echo ""
        echo "=== Packaging the ath9k_htc module ==="
        if (cd "$SCRIPT_DIR/ath9k-module" && \
            bash ./make-ath9k-module.sh "$OUT_DIR/ath9k-modules" \
                "$SCRIPT_DIR/.github/workflows/scripts/firmware/ath9k_htc/htc_9271-1.4.0.fw") && \
           mv -f "$SCRIPT_DIR"/ath9k-module/ath9k_htc_vermeer*.zip "$OUT_DIR/"; then
            :
        else
            echo "WARNING: ath9k_htc module packaging failed - run ath9k-module/make-ath9k-module.sh by hand"
        fi
    fi
    cp -f "$LOGFILE" "$OUT_DIR/" 2>/dev/null || true
    cp -f "$SCRIPT_DIR/check-features.sh" "$OUT_DIR/" 2>/dev/null || true
fi

echo ""
echo "Build log saved to: $LOGFILE"
echo "Artifacts in: $OUT_DIR"
if [ -d "$OUT_DIR" ]; then
    # Both the boot.img and the AnyKernel3 zip land here now (the zip
    # used to be written one directory up, into $WORKSPACE).
    find "$OUT_DIR" -maxdepth 1 \( -name '*-boot.img' -o -name '*AnyKernel3*.zip' \
        -o -name 'ath9k_htc_vermeer*.zip' -o -name 'build-*.log' -o -name 'check-features.sh' \) \
        -printf '  %f\n' 2>/dev/null | sort
    for f in PATCH_STATUS.json BUILD_REPORT.txt; do
        [ -f "$OUT_DIR/$f" ] && echo "  $f"
    done
    true
fi
# Kernel files + both managers into one dated folder. Never changes the
# result of the build: the kernel is already done here.
if [ "$BUILD_RC" -eq 0 ] && [ -d "$OUT_DIR" ]; then
    bash "$SCRIPT_DIR/collect-release.sh" "$OUT_DIR" || true
fi
exit $BUILD_RC
