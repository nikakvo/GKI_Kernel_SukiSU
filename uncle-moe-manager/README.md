# Uncle Moe Manager

The SukiSU-Nova Manager built from source as `com.uncle.moe`: own name and icon, SukiSU's
optional AI assistant, and a ReZygisk status fix. Everything else is as upstream.

    ./build-manager.sh [<SukiSU commit>]

`collect-release.sh` runs it after every kernel build with the SukiSU commit of that kernel,
so both have the same version code.

- `patches/` - the source changes, applied in order. When upstream changes that code and a
  patch no longer applies, the build stops and the patch needs an update.
- `branding/res/` - the icon, copied over the manager's `res/`.
- The AI assistant is `ai.aar` from
  [SukiSU-AI-AAR](https://git.nya.shirkneko.top:20003/shirkneko/SukiSU-AI-AAR).
- Needs the local mirrors (`~/SukiSU-Repo-Backup`), the Android SDK and NDK, Rust, and a
  signing key in `~/manager-signing` (`signing.properties`, `cert.der`). The key is never
  part of this repo. With your own key, put its certificate size and sha256 in
  `SECOND_MANAGER_KEY` (`.github/workflows/scripts/config.py`).
- `work/` (build tree) and `out/` (the APK) are created by the build and not committed.
