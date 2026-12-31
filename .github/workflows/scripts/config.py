from dataclasses import dataclass
from typing import Optional
from enum import Enum
import os
import re
import subprocess
import urllib.request
import ssl
from pathlib import Path

# Local source mirror (offline builds).
# A directory of bare git mirrors, one <name>.git per upstream repo (made by
# SukiSU-Repo-Backup/sync.sh). When <name>.git exists there, every clone and
# fetch of that repo uses the local copy instead of the network, so a build
# keeps working when an upstream server moves, goes down or deletes history.
# Only the Google kernel sources and toolchain stay remote. GitHub Actions
# and forks have no such directory and use the upstream URLs as before.
#   GKI_SOURCE_MIRROR=<dir>   other mirror directory
#   GKI_SOURCE_MIRROR=off     always use the upstream URLs
SOURCE_MIRROR_DIR = os.environ.get(
    "GKI_SOURCE_MIRROR", str(Path.home() / "SukiSU-Repo-Backup" / "repos"))


def mirror_path(name: str) -> Optional[Path]:
    """The bare mirror <name>.git, or None when mirrors are off or missing."""
    if SOURCE_MIRROR_DIR.lower() in ("", "off", "0", "no", "none"):
        return None
    p = Path(SOURCE_MIRROR_DIR).expanduser() / f"{name}.git"
    return p if (p / "HEAD").is_file() else None


def mirror_url(name: str, upstream: str) -> str:
    """file:// URL of the local mirror of a repo when it exists, else upstream."""
    p = mirror_path(name)
    return f"file://{p}" if p else upstream


def get_susfs_version() -> str:
    """Fetch the version number from the susfs repository"""
    ssl_ctx = ssl.create_default_context()
    ssl_ctx.check_hostname = False
    ssl_ctx.verify_mode = ssl.CERT_NONE

    # Try multiple branches to get the version number - android13-5.15 first,
    # the branch that is built, flashed and released
    branches = ["gki-android13-5.15", "gki-android14-6.1", "gki-android15-6.6", "gki-android12-5.10", "main"]
    version_pattern = re.compile(r'#define\s+SUSFS_VERSION\s+"([^"]+)"')

    local = mirror_path("susfs4ksu")
    if local:
        for branch in branches:
            try:
                content = subprocess.run(
                    ["git", "--git-dir", str(local), "show",
                     f"{branch}:kernel_patches/include/linux/susfs.h"],
                    capture_output=True, text=True, timeout=30).stdout
            except Exception:
                continue
            match = version_pattern.search(content or "")
            if match:
                return match.group(1)

    for branch in branches:
        try:
            url = f"https://gitlab.com/simonpunk/susfs4ksu/-/raw/{branch}/kernel_patches/include/linux/susfs.h"
            req = urllib.request.Request(url, headers={'User-Agent': 'Python'})
            with urllib.request.urlopen(req, context=ssl_ctx, timeout=10) as response:
                content = response.read().decode('utf-8')
                match = version_pattern.search(content)
                if match:
                    return match.group(1)
        except Exception:
            continue

    # If fetching fails, return the default value
    return "v2.1.0"


# Kernel version - automatically fetched from the susfs repository
KERNEL_VERSION = get_susfs_version()
print(f"SUSFS Version: {KERNEL_VERSION}")


class AndroidVersion(Enum):
    ANDROID12 = "android12"
    ANDROID13 = "android13"
    ANDROID14 = "android14"
    ANDROID15 = "android15"
    ANDROID16 = "android16"
    ANDROID17 = "android17"


class KernelVersion(Enum):
    KERNEL_5_10 = "5.10"
    KERNEL_5_15 = "5.15"
    KERNEL_6_1 = "6.1"
    KERNEL_6_6 = "6.6"
    KERNEL_6_12 = "6.12"
    KERNEL_6_18 = "6.18"


class KSUVersion(Enum):
    STABLE = "Stable"
    DEV = "Dev"


ANDROID_KERNEL_MAP = {
    AndroidVersion.ANDROID12: [KernelVersion.KERNEL_5_10],
    AndroidVersion.ANDROID13: [KernelVersion.KERNEL_5_10, KernelVersion.KERNEL_5_15],
    AndroidVersion.ANDROID14: [KernelVersion.KERNEL_5_15, KernelVersion.KERNEL_6_1],
    AndroidVersion.ANDROID15: [KernelVersion.KERNEL_6_6],
    AndroidVersion.ANDROID16: [KernelVersion.KERNEL_6_12],
    AndroidVersion.ANDROID17: [KernelVersion.KERNEL_6_18],
}

# Repository configuration
#
# DEFAULT_KSU_REF: the ref setup.sh is told to check out when no explicit
# --ksu-commit is given.
#
# This used to be the literal string "builtin", passed as `bash -s builtin`.
# That was never a mode flag - setup.sh's only non-option argument is
# <commit-or-tag>, and the word "builtin" appears nowhere in setup.sh's
# history. The reason it silently "worked" for years is that SukiSU-Ultra
# genuinely HAS a branch named `builtin`, so `git checkout builtin`
# succeeded and the build quietly tracked that branch instead of a tag.
#
# That branch has since diverged hard from main (it carries commit
# ad8949ef "kernel: Synchronize changes from upstream and remove susfs",
# and still uses the pre-refactor flat layout: kernel/ksu.c, no
# kernel/core/, no kernel/Kbuild). susfs4ksu's
# 10_enable_susfs_for_ksu.patch is written against the NEW layout, so
# applying it to `builtin` fails wholesale.
#
# Measured, patch --dry-run of susfs bca0d23's KernelSU patch per ref:
#   main     ->  2 failed hunks
#   v4.2.0   ->  2 failed hunks
#   v4.1.3   -> 29 failed hunks
#   v4.0.0   -> 26 failed hunks
#   builtin  -> 64 failed hunks   <- what we were building
#
# So: pin a real ref. Bump this deliberately, not accidentally.
#
# ---- KNOWN-GOOD PINS: the single source of truth ------------------------
# These three are what EVERY entry point builds when it isn't told
# otherwise: ./build-kernel.sh with no pin flags, build.py, and both
# GitHub Actions workflows with their pin inputs left empty. So a fresh
# fork builds exactly what the latest release was built from.
#
# check-release.sh reads them to decide what's "new", and rewrites these
# lines itself when you confirm a new build works (answer 1). Keep each on
# ONE line in exactly this shape, or it can't find them.
#
# Why main and not a tag: SukiSU-Ultra main carries UAPI 4 (what the
# current manager needs); the newest tag, v4.2.0, is still UAPI 2.
#
# DEFAULT_KSU_VERSION_CODE is only applied when the SukiSU ref IS
# DEFAULT_KSU_REF - a version code belongs to one exact commit (see
# _pin_ksu_version_code in kernel_builder.py). Any other --ksu-commit falls
# back to SukiSU's live GitHub count unless --ksu-version-code is given.
#
# DEFAULT_SUSFS_PINS is per susfs4ksu branch (one branch per GKI version,
# a hash is valid on exactly one). Branches not listed build from HEAD.
# android13-5.15 is built, flashed and daily-driven; 6.1 / 6.6 are
# verified to patch (incl. _recover_susfs_init_c) but not device-tested.
# Second manager signing key the kernel accepts next to SukiSU's own: the
# "Uncle Moe" manager (com.uncle.moe). Size and sha256 of the DER certificate
# (`keytool -exportcert`). Set SECOND_MANAGER_KEY = None to build without it.
SECOND_MANAGER_KEY = {
    "name": "Uncle Moe",
    "size": 1233,
    "sha256": "2fad2714f6df12c69109ae76848712a65f2ae9b3abc7fccd159f12d4c297b12a",
}

DEFAULT_KSU_REF = "c8051be35821675e3ccda269f7743a3b840d1144"
DEFAULT_KSU_VERSION_CODE = 35207
DEFAULT_SUSFS_PINS = {
    "gki-android13-5.15": "35502a890473569883e58e5a0c986c7dbffaddfa",
    "gki-android14-6.1": "273ae364c5b7c92ceb15634c9f075b6fc0501048",
    "gki-android15-6.6": "9d9464f191b2d846590ac4d1b52e123df135c401",
}
# AmneziaWG kernel module (github.com/amnezia-vpn/amneziawg-linux-kernel-module),
# built in next to WireGuard. Always a full commit SHA, never a branch.
# check-release.sh probes upstream master and rewrites this line too.
DEFAULT_AMNEZIAWG_REF = "63ed35de3d3f135b17e8eae0b84949e7700303be"
# KernelPatch for KPM (SukiSU_KernelPatch_patch on Forgejo). kptools is built
# from this commit and its kpimg is kept in this repository as
# .github/workflows/scripts/kpm/kpimg-<first 7 of the ref>, checked against
# the sha256 below. This pair is the known-good KPM: every build uses it
# unless --kpm-commit asks for another KernelPatch commit, which is then
# built from source (kpimg + kptools) and falls back to this pair when that
# fails. check-release.sh proposes the newest KernelPatch and, on answer 1,
# copies the kpimg that build made into kpm/ and rewrites both lines.
DEFAULT_KPM_REF = "79f1460fbdb1607c9dc38ae8a90d0f7f090e8511"
DEFAULT_KPM_KPIMG_SHA256 = "397c3a6c5d1c8c087ffb59d12d3026cade48768b25b2cc8adc42f387aedddb55"

# SukiSU-Nova moved to ShirkNeko's own Forgejo server on 2026-11-16
# (github.com/SukiSU-Nova/SukiSU-Nova stopped at c60f21b9 / 30000). SukiSU,
# SukiSU_Patch and SukiSU_KernelPatch_patch are all taken from there; the
# older commits we pin (c60f21b9, SukiSU_Patch eec4578 / 547ae94,
# KernelPatch 1c5b608) carry the same hashes on both servers, and the kpimg
# / patch_linux downloads stay sha256-checked. SUSFS stays on GitLab - the
# Forgejo susfs4ksu has no gki-android13-5.15 branch.
# 2026-12-17: the server moved again, git.zako.shirkneko.top:20004 ->
# git.nya.shirkneko.top:20003 (same repos, same hashes).
SUKISU_FORGEJO = "https://git.nya.shirkneko.top:20003/shirkneko"


def forgejo_raw_url(repo: str, ref: str, path: str) -> str:
    """Raw file URL on the Forgejo server. A full 40-hex SHA uses the
    explicit /raw/commit/ form; a tag or branch name uses the short
    /raw/<ref>/ form, which Forgejo resolves as branch, then tag."""
    if re.fullmatch(r"[0-9a-f]{40}", ref or ""):
        return f"{SUKISU_FORGEJO}/{repo}/raw/commit/{ref}/{path}"
    return f"{SUKISU_FORGEJO}/{repo}/raw/{ref}/{path}"


KSU_REPO_CONFIG = {"repo_url": mirror_url("SukiSU", f"{SUKISU_FORGEJO}/SukiSU.git"),
                    "branch": "main",
                    "web_url": f"{SUKISU_FORGEJO}/SukiSU",
                    "setup_script": f"{SUKISU_FORGEJO}/SukiSU/raw/branch/main/kernel/setup.sh"}

# SUSFS repository configuration
#
# 2026-11-15: ShirkNeko's GitHub mirror (github.com/ShirkNeko/susfs4ksu) was
# removed ("Repository not found"). Upstream simonpunk on GitLab carries the
# same commits with the same hashes (c1d1da4 checked), so it is now the
# primary remote; existing workspace / check-release clones are re-pointed
# to it automatically.
#
# History: ShirkNeko's GitHub fork only carried branches up to gki-android15-6.6 -
# there is no gki-android16-6.12 and no 6.18/android17 branch on it at all.
# Upstream (simonpunk on GitLab) does have gki-android16-6.12 (+ -dev), and
# is what WildKernels tracks. Commit hashes are shared between the two for
# the branches both carry (e.g. bca0d23 on gki-android13-5.15 is the same
# commit WildKernels pin), so an existing --susfs-commit pin stays valid
# across either remote.
#
# SUSFS_BRANCH_REPOS maps a kernel branch to the remote that actually has
# it. Anything not listed falls back to SUSFS_REPO_CONFIG["repo_url"], and
# the builder retries against SUSFS_UPSTREAM_URL if the primary clone fails.
SUSFS_REPO_CONFIG = {"repo_url": mirror_url("susfs4ksu", "https://gitlab.com/simonpunk/susfs4ksu.git")}
SUSFS_UPSTREAM_URL = SUSFS_REPO_CONFIG["repo_url"]
# Keys are BuildConfig.kernel_branch values, i.e. "gki-<android>-<kver>".
SUSFS_BRANCH_REPOS = {
    "gki-android16-6.12": SUSFS_UPSTREAM_URL,
}

# SukiSU Patch repository configuration
SUKISU_PATCH_REPO_CONFIG = {"repo_url": mirror_url("SukiSU_Patch", f"{SUKISU_FORGEJO}/SukiSU_Patch.git")}

# AnyKernel3 repository configuration
ANYKERNEL_CONFIG = {"repo_url": mirror_url("AnyKernel3", "https://github.com/WildPlusKernel/AnyKernel3.git"), "branch": "gki-2.0"}

# Kernel Patches repository configuration
KERNEL_PATCHES_CONFIG = {"repo_url": mirror_url("kernel_patches", "https://github.com/Tools-cx-app/kernel_patches.git")}

# Baseband-guard configuration
BBG_CONFIG = {"repo_url": mirror_url("Baseband-guard", "https://github.com/vc-teahouse/Baseband-guard.git"),
              "setup_script": "https://github.com/vc-teahouse/Baseband-guard/raw/main/setup.sh"}

# Toolchain configuration
TOOLCHAIN_CONFIG = {"aosp_mirror": "https://android.googlesource.com",
                    "build_tools_branch": "main-kernel-build-2024",
                    "mkbootimg_branch": "main-kernel-build-2024"}
LEGACY_FIXES = {
    "android13-5.15-below-123": {"url": "https://github.com/zzh20188/GKI_KernelSU_SUSFS/raw/refs/heads/legacy/fix_5.15.legacy", "min_sub_level": 123},
    "android12-5.10-below-136": {"url": "https://github.com/zzh20188/GKI_KernelSU_SUSFS/raw/refs/heads/legacy/fdinfo.c.patch", "min_sub_level": 136},
}
OP8E_PATCH_URL = "https://github.com/zzh20188/GKI_KernelSU_SUSFS/raw/refs/heads/dev/hmbird_patch.c"
KPM_PATCH_URL = f"{SUKISU_FORGEJO}/SukiSU_Patch/raw/branch/main/kpm/patch_linux"


@dataclass
class BuildConfig:
    android_version: str
    kernel_version: str
    sub_level: str
    os_patch_level: str
    kernelsu_version: str = "Stable"
    kernelsu_commit: Optional[str] = None
    ksu_version_code: Optional[int] = None
    susfs_commit: Optional[str] = None
    use_zram: bool = False
    use_kpm: bool = True
    use_mglru: bool = True
    use_psi: bool = True
    use_ntsync: bool = True
    use_bbg: bool = False
    allow_bazel: bool = False
    # ath9k_htc за TL-WN722N v1 (AR9271) по OTG. Целият wireless
    # стек влиза само като =m и НЕ се пакетира - на устройството
    # се ползват вендорските cfg80211/mac80211 от /vendor/lib/modules.
    use_ath9k: bool = False
    # AmneziaWG built in (=y) next to WireGuard, from the pinned commit
    # amneziawg_commit (build.py fills it from DEFAULT_AMNEZIAWG_REF).
    use_amneziawg: bool = False
    amneziawg_commit: Optional[str] = None
    # KernelPatch commit for KPM (build.py fills it from DEFAULT_KPM_REF).
    kpm_commit: Optional[str] = None
    use_droidspaces: bool = False
    # Experimental, opt-in: CONFIG_CGROUP_PIDS for Droidspaces --pids-limit
    # via the kABI-neutral net_prio -> pids cgroup slot swap (android13-5.15).
    use_droidspaces_pids: bool = False
    support_op8e: bool = False
    use_extra_net: bool = False
    bbr_version: str = "bbr1"
    lto_mode: str = "thin"
    make_release: bool = True
    custom_version: Optional[str] = None
    revision: Optional[str] = None
    kernel_tag: Optional[str] = None
    build_id: Optional[str] = None
    is_lts_build: bool = False
    # Whether to apply SukiSU_patch's 69_hide_stuff.patch (LineageOS/
    # jit-zygote-cache /proc path spoofing - cosmetic root-hiding extra,
    # not core SUSFS/SukiSU functionality). Default True to preserve
    # existing behavior, but this patch is currently stale relative to
    # susfs4ksu's refactored show_map_vma() (the "bypass_orig_flow:"
    # label it expects there was removed upstream), so `patch -F 3`
    # fuzzy-matches onto an unrelated label in a different function and
    # produces dead code that fails the build under -Werror=unused-*.
    # Set to False (--no-hide-stuff) to skip it until ShirkNeko/
    # SukiSU_patch updates it to match current susfs4ksu.
    use_hide_stuff: bool = True

    def __post_init__(self):
        self._validate_android_version()
        self._validate_kernel_version()
        self._validate_kernel_android_compat()
        self._validate_sub_level()
        self._validate_bbr_version()
        self._validate_lto_mode()
        self._set_build_id()

    def _validate_android_version(self):
        valid = [v.value for v in AndroidVersion]
        if self.android_version not in valid:
            raise ValueError(f"Invalid Android version: {self.android_version}. Supported: {', '.join(valid)}")

    def _validate_kernel_version(self):
        valid = [v.value for v in KernelVersion]
        if self.kernel_version not in valid:
            raise ValueError(f"Invalid Kernel version: {self.kernel_version}. Supported: {', '.join(valid)}")

    def _validate_kernel_android_compat(self):
        av = AndroidVersion(self.android_version)
        kv = KernelVersion(self.kernel_version)
        if kv not in ANDROID_KERNEL_MAP.get(av, []):
            raise ValueError(f"Android {self.android_version} does not support Kernel {self.kernel_version}")

    def _validate_sub_level(self):
        if self.sub_level != "X" and not self.sub_level.isdigit():
            raise ValueError(f"Invalid sub_level: {self.sub_level}")

    def _validate_bbr_version(self):
        valid = ("none", "bbr1", "bbr3")
        if self.bbr_version not in valid:
            raise ValueError(f"Invalid bbr_version: {self.bbr_version}. Supported: {', '.join(valid)}")

    def _validate_lto_mode(self):
        valid = ("thin", "full")
        if self.lto_mode not in valid:
            raise ValueError(f"Invalid lto_mode: {self.lto_mode}. Supported: {', '.join(valid)}")

    def _set_build_id(self):
        if self.build_id is None:
            self.build_id = f"{self.android_version}-{self.kernel_version}-{self.sub_level}-{self.os_patch_level}"

    @property
    def config_name(self) -> str:
        return f"{self.android_version}-{self.kernel_version}-{self.sub_level}"

    @property
    def formatted_branch(self) -> str:
        return f"{self.android_version}-{self.kernel_version}-{self.os_patch_level}"

    @property
    def kernel_branch(self) -> str:
        return f"gki-{self.android_version}-{self.kernel_version}"

    def get_susfs_patch_filename(self) -> str:
        return f"50_add_susfs_in_gki-{self.android_version}-{self.kernel_version}.patch"

    # NOTE: there used to be an is_lts() helper here returning
    # `sub_level == "X"`. It had nothing to do with is_lts_build above
    # (LTS-merge respin sourcing), was never called anywhere, and two
    # differently-meaning "is_lts" names in one dataclass is exactly the
    # kind of thing that gets misread later. Removed.

    def get_sub_level_int(self) -> Optional[int]:
        return None if self.sub_level == "X" else int(self.sub_level)

    def to_dict(self) -> dict:
        return {
            "android_version": self.android_version,
            "kernel_version": self.kernel_version,
            "sub_level": self.sub_level,
            "os_patch_level": self.os_patch_level,
            "kernelsu_version": self.kernelsu_version,
            "kernelsu_commit": self.kernelsu_commit,
            "use_zram": self.use_zram,
            "use_kpm": self.use_kpm,
            "use_mglru": self.use_mglru,
            "use_psi": self.use_psi,
            "use_ntsync": self.use_ntsync,
            "use_bbg": self.use_bbg,
            "allow_bazel": self.allow_bazel,
            "use_ath9k": self.use_ath9k,
            "use_amneziawg": self.use_amneziawg,
            "amneziawg_commit": self.amneziawg_commit,
            "kpm_commit": self.kpm_commit,
            "use_droidspaces": self.use_droidspaces,
            "use_droidspaces_pids": self.use_droidspaces_pids,
            "support_op8e": self.support_op8e,
            "use_extra_net": self.use_extra_net,
            "bbr_version": self.bbr_version,
            "make_release": self.make_release,
            "custom_version": self.custom_version,
            "revision": self.revision,
            "kernel_tag": self.kernel_tag,
            "build_id": self.build_id,
        }


def validate_commit_hash(commit_hash: str) -> bool:
    return bool(re.match(r'^[0-9a-f]{7,40}$', commit_hash, re.IGNORECASE))
