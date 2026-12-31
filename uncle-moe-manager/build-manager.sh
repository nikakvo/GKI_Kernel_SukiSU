#!/usr/bin/env bash
# build-manager.sh - build the "Uncle Moe" manager (SukiSU-Nova Manager from
# source) entirely from the local mirror in ~/SukiSU-Repo-Backup.
#
#   ./build-manager.sh [<SukiSU commit>]     default: main of the mirror
#
# What it does:
#   1. clones the SukiSU mirror at the commit into work/SukiSU
#   2. applies branding/ (launcher icon) and patches/*.patch (our UI changes)
#      and adds the optional AI assistant (ai.aar from the SukiSU-AI-AAR mirror)
#   3. builds ksud (aarch64) with KSU_PACKAGE_NAME=com.uncle.moe
#   4. builds the manager with Gradle (name "Uncle Moe", package com.uncle.moe),
#      KPM tools taken from the local release mirror, signed with
#      ~/manager-signing (never ~/keys)
#   5. checks the signing certificate against ~/manager-signing/cert.der and
#      copies the APK to out/
# Kernels built from this repo accept it without any setup (SECOND_MANAGER_KEY in
# config.py). Other SukiSU kernels need the command from out/BUILD_INFO.txt.
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
MIRROR="${GKI_SOURCE_MIRROR:-$HOME/SukiSU-Repo-Backup/repos}/SukiSU.git"
RELEASES="$HOME/SukiSU-Repo-Backup/releases"
SIGN_DIR="${MANAGER_SIGNING_DIR:-$HOME/manager-signing}"
NAME="Uncle Moe"
PKG="com.uncle.moe"
AI_MIRROR="${GKI_SOURCE_MIRROR:-$HOME/SukiSU-Repo-Backup/repos}/SukiSU-AI-AAR.git"
WORK="$HERE/work"
OUT="$HERE/out"
REF="${1:-main}"

export ANDROID_HOME="${ANDROID_HOME:-$HOME/android-sdk}"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-$HOME/tools/android-ndk}"
export JAVA_HOME="${JAVA_HOME:-/usr/lib/jvm/java-21-openjdk-amd64}"

die() { echo "ERROR: $*" >&2; exit 1; }
[ -d "$MIRROR" ] || die "mirror $MIRROR missing (run suki-backup-sync)"
[ -f "$SIGN_DIR/signing.properties" ] || die "$SIGN_DIR/signing.properties missing"
[ -f "$SIGN_DIR/cert.der" ] || die "$SIGN_DIR/cert.der missing"
[ -d "$AI_MIRROR" ] || die "mirror $AI_MIRROR missing (run suki-backup-sync)"

echo "=== 1. source"
mkdir -p "$WORK" "$OUT"
SRC="$WORK/SukiSU"
if [ ! -d "$SRC/.git" ]; then
  git clone -q "$MIRROR" "$SRC"
fi
git -C "$SRC" remote set-url origin "$MIRROR"
git -C "$SRC" fetch -q --tags --force origin '+refs/heads/*:refs/remotes/origin/*'
git -C "$SRC" checkout -q -f --detach "$(git -C "$SRC" rev-parse --verify "origin/$REF^{commit}" 2>/dev/null || git -C "$SRC" rev-parse --verify "$REF^{commit}")"
git -C "$SRC" reset -q --hard
git -C "$SRC" clean -q -fdx -e target/ -e '.gradle/' -e 'manager/build/' -e 'manager/app/build/'
SHA="$(git -C "$SRC" rev-parse HEAD)"
echo "SukiSU $SHA ($(git -C "$SRC" --no-pager log -1 --format=%s))"

echo "=== 2. branding + patches"
RES="$SRC/manager/app/src/main/res"
# our icon is a PNG with the same name, the upstream vector must go
rm -f "$RES/drawable/ic_launcher_foreground.xml"
cp -r "$HERE/branding/res/." "$RES/"
shopt -s nullglob
for p in "$HERE"/patches/*.patch; do
  echo "patch: $(basename "$p")"
  git -C "$SRC" apply --whitespace=nowarn "$p"
done
shopt -u nullglob
AI_SHA="$(git -C "$AI_MIRROR" rev-parse HEAD)"
git -C "$AI_MIRROR" show "$AI_SHA:ai.aar" > "$SRC/manager/app/libs/ai.aar"
echo "AI assistant: SukiSU-AI-AAR $AI_SHA"

echo "=== 3. ksud (aarch64)"
(
  cd "$SRC"
  # shellcheck disable=SC1091
  source .github/scripts/setup-rust-build.sh aarch64-linux-android 26
  export KSU_PACKAGE_NAME="$PKG"
  # ksud links dynamically: a leftover RUSTFLAGS=+crt-static (used for
  # ksuinit) makes it fail with "unable to find library -llog".
  unset RUSTFLAGS CARGO_ENCODED_RUSTFLAGS
  cargo build -q --target aarch64-linux-android --release --manifest-path ./userspace/ksud/Cargo.toml
)
KSUD="$SRC/target/aarch64-linux-android/release/ksud"
[ -f "$KSUD" ] || die "ksud was not built"
grep -aq "$PKG" "$KSUD" || die "ksud does not contain $PKG"
mkdir -p "$SRC/manager/app/src/main/jniLibs/arm64-v8a"
cp -f "$KSUD" "$SRC/manager/app/src/main/jniLibs/arm64-v8a/libksud.so"

echo "=== 4. manager (Gradle)"
# shellcheck disable=SC1091
. "$SIGN_DIR/signing.properties"
KPM_DIR="$RELEASES/SukiSU_KernelPatch_patch/kpm-ci"
[ -f "$KPM_DIR/kptools-android" ] && [ -f "$KPM_DIR/kpimg" ] || die "KPM tools missing in $KPM_DIR"
(
  cd "$SRC/manager"
  KPM_TOOLS_BASE_URL="file://$KPM_DIR" \
  ./gradlew -q --no-daemon assembleRelease \
    -PKSU_PACKAGE_NAME="$PKG" -PKSU_NAME="$NAME" \
    -PKEYSTORE_FILE="$KEYSTORE_FILE" -PKEYSTORE_PASSWORD="$KEYSTORE_PASSWORD" \
    -PKEY_ALIAS="$KEY_ALIAS" -PKEY_PASSWORD="$KEY_PASSWORD"
)

echo "=== 5. check + copy"
APKS=( "$SRC"/manager/app/build/outputs/apk/release/*.apk )
[ -f "${APKS[0]}" ] || die "no APK built"
BT="$(ls -d "$ANDROID_HOME"/build-tools/*/ | sort -V | tail -1)"
want_hash="$(sha256sum "$SIGN_DIR/cert.der" | cut -d' ' -f1)"
cert_size="$(stat -c %s "$SIGN_DIR/cert.der")"
rm -f "$OUT"/*.apk
for apk in "${APKS[@]}"; do
  got="$("$BT/apksigner" verify --print-certs "$apk" | sed -n 's/.*SHA-256 digest: //p' | head -1)"
  [ "$got" = "$want_hash" ] || die "$(basename "$apk"): cert $got != $want_hash"
  pkg="$("$BT/aapt2" dump badging "$apk" | sed -n "s/^package: name='\([^']*\)'.*versionCode='\([0-9]*\)'.*/\1 \2/p")"
  echo "OK  $(basename "$apk")  ($pkg)"
  cp -f "$apk" "$OUT/"
done
{
  echo "SukiSU commit: $SHA"
  echo "AI commit: $AI_SHA"
  echo "Only for a kernel without our key, or with the official manager installed too:"
  echo "su -c '/data/adb/ksud manager add $PKG $cert_size $want_hash && /data/adb/ksud manager set-enabled true'"
} > "$OUT/BUILD_INFO.txt"
echo "MANAGER_BUILD_DONE  ->  $OUT"
