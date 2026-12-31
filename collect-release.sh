#!/bin/bash
# collect-release.sh - put everything a release needs into one new folder:
# the kernel files, the official SukiSU-Nova Manager and the Uncle Moe Manager,
# both with the version code of the kernel.
#
#   ./collect-release.sh <build output folder>
#
# build-kernel.sh runs it after every successful build. The folder is
#   <release dir>/<sub_level>-<version code>_<date>_<time>
# with the time the kernel was finished, so the last one in the list is the newest.
# Release dir: $GKI_RELEASE_DIR, else /mnt/d/SukiSU/Kernel when it exists, else
# nothing is copied. GKI_RELEASE_DIR=off turns it off.
#
# Exit: 0 = complete, 1 = nothing usable copied, 2 = kernel copied, a manager is missing.
set -u

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
SRC="${1:-}"
DEFAULT_DIR="/mnt/d/SukiSU/Kernel"
DEST_ROOT="${GKI_RELEASE_DIR:-}"
OFFICIAL_DIR="$HOME/SukiSU-Repo-Backup/releases/SukiSU/manager-ci"
SIGN_DIR="${MANAGER_SIGNING_DIR:-$HOME/manager-signing}"

die() { echo "ERROR: $*" >&2; exit 1; }

[ "$DEST_ROOT" = "off" ] && exit 0
if [ -z "$DEST_ROOT" ]; then
    [ -d "$DEFAULT_DIR" ] || exit 0
    DEST_ROOT="$DEFAULT_DIR"
fi
[ -d "$DEST_ROOT" ] || die "$DEST_ROOT does not exist"
[ -f "$SRC/PATCH_STATUS.json" ] || die "no PATCH_STATUS.json in '$SRC'"

read -r SUB CODE COMMIT < <(python3 - "$SRC/PATCH_STATUS.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
s = d.get("sources", {}).get("sukisu", {})
print(d.get("sub_level") or "-", s.get("version_code") or "-", s.get("commit") or "-")
PY
)
case "${SUB:--}${CODE:--}${COMMIT:--}" in
    *-*) die "sub_level, version code or SukiSU commit missing in PATCH_STATUS.json" ;;
esac

shopt -s nullglob
BOOT=( "$SRC"/*-boot.img )
[ "${#BOOT[@]}" -gt 0 ] || die "no boot image in $SRC"
STAMP="$(date -r "${BOOT[0]}" +%Y-%m-%d_%H-%M)"
DEST="$DEST_ROOT/$SUB-${CODE}_$STAMP"
[ -e "$DEST" ] && DEST="${DEST}-$(date +%S)"

echo ""
echo "=== Collecting the release files ==="
mkdir "$DEST" || die "cannot create $DEST"

put() {
    if cp -f "$1" "$DEST/" && cmp -s "$1" "$DEST/$(basename "$1")"; then
        echo "  OK    $(basename "$1")"
    else
        die "copying $(basename "$1") to $DEST failed (disk full?)"
    fi
}

for f in "${BOOT[@]}" "$SRC"/*AnyKernel3*.zip "$SRC"/ath9k_htc_vermeer*.zip \
         "$SRC"/PATCH_STATUS.json "$SRC"/build-*.log "$SRC"/check-features.sh; do
    [ -f "$f" ] && put "$f"
done

MISSING=0

OFFICIAL=( "$OFFICIAL_DIR"/SukiSU_Nova_*_"$CODE"-arm64-v8a-release.apk )
if [ "${#OFFICIAL[@]}" -gt 0 ]; then
    put "${OFFICIAL[0]}"
else
    echo "  WARN  official manager $CODE is not in $OFFICIAL_DIR (run suki-backup-sync)"
    MISSING=1
fi

if [ -f "$SIGN_DIR/signing.properties" ]; then
    echo "  ...   building the Uncle Moe Manager $CODE (a few minutes)"
    MOE_LOG="$SCRIPT_DIR/uncle-moe-manager/build.log"
    if bash "$SCRIPT_DIR/uncle-moe-manager/build-manager.sh" "$COMMIT" > "$MOE_LOG" 2>&1 < /dev/null; then
        MOE=( "$SCRIPT_DIR"/uncle-moe-manager/out/*_"$CODE"-*.apk )
        if [ "${#MOE[@]}" -gt 0 ]; then
            put "${MOE[0]}"
        else
            echo "  WARN  the Uncle Moe Manager has another version code than the kernel ($CODE), not copied"
            MISSING=1
        fi
    else
        echo "  WARN  the Uncle Moe Manager was not built:"
        grep -aE 'ERROR|error|FAILED' "$MOE_LOG" | head -5 | sed 's/^/          /'
        echo "        full log: $MOE_LOG"
        MISSING=1
    fi
else
    echo "  SKIP  Uncle Moe Manager (no signing key in $SIGN_DIR)"
fi

SHOWN="$DEST"
command -v wslpath >/dev/null 2>&1 && SHOWN="$(wslpath -w "$DEST" 2>/dev/null || echo "$DEST")"
echo ""
if [ "$MISSING" -eq 0 ]; then
    echo "RELEASE_FILES_READY  $SHOWN"
    exit 0
fi
echo "RELEASE_FILES_INCOMPLETE  $SHOWN  (the kernel files are there, see WARN above)"
exit 2
