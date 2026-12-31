<p align="center"><img src="gki-kernel-v2.png" alt="GKI Kernel SukiSU"></p>

# GKI Kernel SukiSU-Nova + SUSFS - Poco F6 Pro

A **GKI kernel** with **SukiSU-Nova** (root) and **SUSFS** (root hiding) built in, plus networking, memory and container extras. Built, flashed and daily-driven on the **Poco F6 Pro / Redmi K70 (`vermeer`)**, and published together with the build system that makes it.

Download the latest build from **[Releases](https://github.com/nikakvo/GKI_Kernel_SukiSU/releases)**. Each release lists its exact kernel, SukiSU-Nova and SUSFS versions and the matching Manager.

**Have a question? Read the [FAQ](#faq) first - the common ones are answered there.**

---

<a id="scope"></a>
## ⚠️ Scope - read this first

| Target | Status |
|--------|--------|
| `android13-5.15` on `vermeer` (Poco F6 Pro / K70), clean Xiaomi.eu HyperOS | **Built, flashed, tested, daily-driven.** This is the project. |
| Other `android13-5.15` devices / ROMs | Standard GKI, so it may boot, but **untested** - your risk. |
| `android12-5.10`, `android14-6.1`, `android15-6.6` | The scripts can build them, **untested** on a device. |
| Non-GKI devices | Not supported. |

**Personal build.** I build this kernel for my own phone on clean Xiaomi.eu HyperOS and share it as is, **without support**. Other ROMs (including CN/Global), modified systems and other module setups are not tested. If something doesn't work for you, flash your stock `boot.img` back. Please don't open issues or report problems from other setups.

**Always keep a working `boot.img` backup before flashing.**

---

## Features

| Feature | What it gives you |
|---------|-------------------|
| **[SukiSU-Nova](https://git.nya.shirkneko.top:20003/shirkneko/SukiSU)** | Kernel-level root (built in, not LKM), with module preinit support |
| **[SUSFS v2.4.0](https://gitlab.com/simonpunk/susfs4ksu)** | Kernel-side root hiding (paths, mounts, uname/cmdline spoofing). Needs the [userspace module](#susfs-userspace) |
| **KPM** | Load KernelPatch modules at runtime |
| **BBR v3** | Newer TCP congestion control (falls back to BBR v1 if the patch doesn't fit) |
| **BIC, Westwood+, H-TCP** | Extra congestion control algorithms to switch to at runtime |
| **CAKE qdisc** | Less bufferbloat, lower latency under load |
| **WireGuard** | In-kernel WireGuard VPN (always-on tunnel without an app: [WG Shield](https://github.com/nikakvo/wg-shield-arm64)) |
| **[AmneziaWG](https://github.com/amnezia-vpn/amneziawg-linux-kernel-module)** | WireGuard with DPI obfuscation, built in next to WireGuard. Use it with [WG Shield](https://github.com/nikakvo/wg-shield-arm64) 2.0+ (the AmneziaWG app falls back to userspace for AmneziaWG configs) |
| **IP Set** | Fast IP/network sets for iptables (userspace binary: [ipset-arm64](https://github.com/nikakvo/ipset-arm64)) |
| **TTL / Hop-Limit, CONNMARK** | Netfilter targets for hotspot TTL normalisation and policy routing |
| **CIFS/SMB** | Mount Windows/Samba shares directly |
| **ZRAM + LZ4KD** | Better ZRAM compression (also LZ4K, LZ4HC, deflate, 842, lz4k_oplus) |
| **MGLRU + PSI** | Modern memory reclaim and pressure stats for smarter LMKD |
| **Full LTO** | Release builds use Full LTO (CI builds Thin LTO) |
| **[Droidspaces](https://github.com/ravindu644/Droidspaces-OSS)** | Real Linux containers (PID/IPC/mount/user namespaces, macvlan, pids cgroup), kABI-safe |
| **NTSync** | `/dev/ntsync` for Wine/Winlator |
| **[Baseband-guard](https://github.com/vc-teahouse/Baseband-guard)** | Blocks unauthorised writes to modem/baseband partitions |
| **KernelSU fixes** | Fixes from KernelSU that SUSFS already builds on but SukiSU has not merged yet (now: SELinux policy length, #4148); left out once SukiSU has them |
| **Ptrace leak fix, Unicode fix** | Upstream backports (ptrace race, UTF-8 normalisation bypass) |
| **USB CD-ROM without the 2.36 GB cap** | The USB mass-storage gadget shows CD-ROM images (ISOs) at their full size, so DVD-sized Live and installer ISOs boot as CD-ROM from the phone (e.g. with DriveDroid-style apps) |
| **USB mass-storage forced eject** | Backport of the upstream `lun.N/forced_eject` attribute (Linux 6.0): an app can eject the hosted image even while the PC keeps the drive locked, without resetting the USB connection |
| **USB HID gadget rebind fix** | Backport of the upstream f_hid fix (Cc stable, not in 5.15.227 yet): an app can keep the USB keyboard node `/dev/hidg0` open while the USB connection is reset or the cable is replugged, without crashing the phone |
| **ath9k_htc** | TP-Link TL-WN722N **v1** over OTG: monitor mode + injection, internal WiFi keeps working ([details](ath9k-module/README.md)) |

### Check what is active

Every release ships **`check-features.sh`** (also in the repo root). It reads the kernel config and the live `/proc` and `/sys` state, and runs small real tests where it can (a test interface, a test ipset, a test USB CD-ROM on a gadget that is never connected), then prints one line per feature: `OK`, `MISSING` (please report), `NOT BUILT` (off in this build) or `N/A` (can't be checked on the device), each with what it measured.

Copy it out of `/sdcard` first - under `su` the shared storage is invisible or `noexec`. In Termux:

```bash
cp /sdcard/Download/check-features.sh ~
chmod +x ~/check-features.sh
su -c "$HOME/check-features.sh"
```

Add `-s` for a short list without the measured values, or `--no-color` for text to paste into an issue.

---

## Installation

1. Back up your current `boot.img`.
2. Flash **one** of the two:
   - **boot.img** over fastboot (from the bootloader, `adb reboot bootloader`):
     ```bash
     fastboot boot <boot.img>          # try it once, nothing is written
     fastboot flash boot_ab <boot.img> # install on both slots
     ```
   - **AnyKernel3 zip** from a custom recovery or a kernel flasher app such as [HorizonKernelFlasher](https://github.com/libxzr/HorizonKernelFlasher/releases).
3. Install the **SukiSU-Nova Manager named in the release notes**, or the optional [Uncle Moe Manager](#uncle-moe). Kernel and Manager must report the same version number, otherwise the Manager shows a mismatch - don't use any other Manager build with this kernel.
4. Open the manager: it should show **Working** and **Built-in**.

<a id="uncle-moe"></a>
### Uncle Moe Manager (optional)

The kernel accepts two manager signatures: the official SukiSU-Nova one and the one of Uncle Moe (`com.uncle.moe`, source in [`uncle-moe-manager/`](uncle-moe-manager/)), my own build of the same manager with a different name and icon, SukiSU's optional AI assistant and a fix for the "Reboot required" text next to ReZygisk. Install one of the two, no extra setup is needed.

- With both installed, the kernel picks the official one.
- Uncle Moe gets no updates from SukiSU-Nova. Use the build attached to the same release as your kernel.
- Every kernel built from this repo trusts my signing key as well. To build one that accepts only the official manager, set `SECOND_MANAGER_KEY = None` in `.github/workflows/scripts/config.py`.

<a id="susfs-userspace"></a>
### SUSFS userspace module

The kernel side of SUSFS is already built in, but nothing gets hidden without the userspace module. Flash **[sidex15/susfs4ksu-module](https://github.com/sidex15/susfs4ksu-module)** in the manager (the tested build is attached to every release), reboot, and configure it there.

### Emergency recovery

If the phone does not boot: hold **Power + Volume Down** for fastboot and flash your backup:

```bash
fastboot flash boot_ab <your-backup-boot.img>
```

---

## FAQ

1. [Does it pass Duck Detector (or any other detector)?](#faq-detectors)
2. [How do I install it?](#faq-install)
3. [Will it work on my device / ROM?](#faq-device)
4. [What is Full LTO? Is it different from Thin LTO or no LTO?](#faq-lto)
5. [The manager shows a version mismatch](#faq-manager)
6. [How do I know a feature is working?](#faq-features)
7. [My phone doesn't boot after flashing](#faq-noboot)
8. [Can you add support for my device or build it for me?](#faq-support)
9. [32-bit apps hang on a white screen when a Linux container runs](#faq-pidmax)

<a id="faq-detectors"></a>
### 1. Does it pass Duck Detector (or any other detector)?

I don't run detector apps and I don't publish detector results. The test that matters here is real life: on my setup, Google Wallet, Revolut, PayPal and banking apps all work every day.

Detector apps are made to find every possible trace of root or kernel changes, far more than any real app checks. Chasing a clean detector score often means breaking a setup that already works, just to make one test app happy. That is not the goal of this kernel.

The kernel gives you the tools (SukiSU-Nova and the SUSFS kernel side). What gets hidden depends on the [SUSFS userspace module](#susfs-userspace) and how you configure it, not on the kernel alone.

**A green screen in a detector doesn't pay your bills.** 😄

<a id="faq-install"></a>
### 2. How do I install it?

Everything is in [Installation](#installation): back up your `boot.img`, flash the `boot.img` or the AnyKernel3 zip, install the manager named in the release notes, then flash the SUSFS userspace module.

<a id="faq-device"></a>
### 3. Will it work on my device / ROM?

See [Scope](#scope). Only `vermeer` (Poco F6 Pro / K70) on clean Xiaomi.eu HyperOS is tested. Other `android13-5.15` GKI devices may boot, but that is untested and at your own risk. Try it first with `fastboot boot <boot.img>` - nothing is written, and a reboot brings your old kernel back.

<a id="faq-lto"></a>
### 4. What is Full LTO? Is it different from Thin LTO or no LTO?

LTO (Link Time Optimization) is how the compiler optimizes the kernel when it is put together:

| Mode | What it means |
|------|---------------|
| **No LTO** | Every source file is optimized on its own. |
| **Thin LTO** | Optimizes across files in parallel chunks. Fast to build, needs less RAM. |
| **Full LTO** | Optimizes the whole kernel as one unit. Slightly tighter code, but needs ~27 GB RAM and a much longer build. |

The features are the same in all modes. Release builds are Full LTO; GitHub Actions builds are Thin LTO.

<a id="faq-manager"></a>
### 5. The manager shows a version mismatch

Use the **SukiSU-Nova Manager linked in the release notes** or the Uncle Moe build attached to the same release. Any other Manager build can report a different version number than the kernel.

<a id="faq-features"></a>
### 6. How do I know a feature is working?

Run [`check-features.sh`](#check-what-is-active). It prints `OK`, `MISSING`, `NOT BUILT` or `N/A` for every feature.

<a id="faq-noboot"></a>
### 7. My phone doesn't boot after flashing

Hold **Power + Volume Down** for fastboot and flash your backup - see [Emergency recovery](#emergency-recovery).

<a id="faq-support"></a>
### 8. Can you add support for my device or build it for me?

No. This is a personal build for my own phone, shared as is, without support. The whole build system is in this repo - see [Building it yourself](#building-it-yourself) to build for your own kernel version.

<a id="faq-pidmax"></a>
### 9. 32-bit apps hang on a white screen when a Linux container runs

Not a kernel bug. A privileged Linux container that runs systemd (for example Ubuntu 24.04 in [Droidspaces](https://github.com/ravindu644/Droidspaces-OSS)) applies the distro's `/usr/lib/sysctl.d/50-pid-max.conf` to the whole phone and raises `kernel.pid_max` from Android's 32768 to 4194304. Once process IDs go above 65535, 32-bit apps hang on their splash screen at start (32-bit Android keeps the lock owner's thread ID in 16 bits), and soon every other app start hangs too. A reboot helps only for a while.

Any file in `/etc/sysctl.d` or `/usr/lib/sysctl.d` of a privileged container changes the Android kernel itself: check them after distro updates.

#### Fix in the Droidspaces terminal

Run all steps, in this order - one alone is not enough. If you are root in the container, run the commands without `sudo`.

**Step 1** - stop the container from raising the value again (containers that run systemd, for example Ubuntu):
```
sudo ln -sf /dev/null /etc/sysctl.d/50-pid-max.conf
```

**Step 2** - set the value back now:
```
echo 32768 | sudo tee /proc/sys/kernel/pid_max
```

**Step 3** - reboot the phone once (processes that already have a high ID stay alive until then).

**Step 4** - after the reboot, with the container started again, check that it prints `32768`:
```
cat /proc/sys/kernel/pid_max
```

Why both step 1 and step 2: step 1 alone leaves the high value until a reboot, step 2 alone is undone the next time the container starts.

#### Fix in Termux

Step 1 must always be run in the container's terminal (see above). Steps 2 and 4 also work in Termux, because the value is shared by the whole phone.

**Step 2** - set the value back now:
```
su -c 'echo 32768 > /proc/sys/kernel/pid_max'
```

**Step 4** - after the reboot, with the container started again, check that it prints `32768`:
```
su -c '/system/bin/cat /proc/sys/kernel/pid_max'
```

---

## Building it yourself

Local build in Ubuntu / WSL. Dependencies are installed automatically.

```bash
git clone https://github.com/nikakvo/GKI_Kernel_SukiSU
cd GKI_Kernel_SukiSU
./build-kernel.sh            # menu: 1) tested default, 2) custom, 3) all from matrix.json
./cleanup-workspace.sh       # free disk space between builds
```

Every build starts from a clean tree: if `~/gki-workspace/<android>-<kernel>-<sub_level>` still holds a previous (or interrupted) build, it is deleted first, and that build's zips, boot images and `ath9k-modules/` are moved to `~/gki-workspace/previous-<android>-<kernel>-<sub_level>/` (only the last one is kept). `GKI_WORKSPACE=<folder>` in front of `./build-kernel.sh` builds in another folder than `~/gki-workspace`. `cleanup-workspace.sh` is still there to free the disk space by hand. After a successful build, the same folder also holds everything a release needs: the boot image, the AnyKernel3 zip, the flashable `ath9k_htc_vermeer-<kernel version>.zip` (packed by `ath9k-module/make-ath9k-module.sh`), `check-features.sh`, a copy of the build log, `PATCH_STATUS.json` and `BUILD_REPORT.txt`. `PATCH_STATUS.json` has a `sources` block (before `patches`): the exact commit of every source the build used (kernel + tag, SukiSU-Nova + version code, susfs + branch, AmneziaWG, KernelPatch, SukiSU_patch, AnyKernel3, kernel_patches, Baseband-guard), read from the checkouts themselves.

After a successful build `collect-release.sh` copies the kernel files, the official Manager and the [Uncle Moe Manager](uncle-moe-manager/README.md), both with the kernel's version code, into a new folder `<sub_level>-<version code>_<date>_<time>`. The target is `GKI_RELEASE_DIR=<folder>`, or `/mnt/d/SukiSU/Kernel` when that exists; otherwise, or with `GKI_RELEASE_DIR=off`, nothing is copied. It ends with `RELEASE_FILES_READY`, or with `RELEASE_FILES_INCOMPLETE` when a manager is missing (the kernel files are there anyway).

With no flags it builds **exactly the SukiSU-Nova / SUSFS combination of the latest release**. The pins live at the top of `.github/workflows/scripts/config.py`.

Useful `build-kernel.sh` options:

| Option | Meaning |
|--------|---------|
| `--no-pids` | Build without `CONFIG_CGROUP_PIDS` for Droidspaces (it is on by default, android13-5.15) |
| `--kpm-commit <sha>` | Build KPM's `kpimg` + `kptools` from this SukiSU_KernelPatch_patch commit (see "KernelPatch from source"). Default is the known-good `DEFAULT_KPM_REF` from `config.py` |
| `--kpm-legacy` | Old KPM patcher (KernelPatch 0.13.0) for SukiSU 41083 and older. Default is the pinned KernelPatch (KPM bridge), which current SukiSU needs |
| `--ksu-commit <ref>` | Other SukiSU-Nova commit / tag / `main` |
| `--ksu-version-code <n>` | Version number the kernel reports - must match your manager |
| `--susfs-commit <ref>` | Other susfs commit, `branch=hash,...`, or `latest` |
| `--no-ath9k` | Skip the ath9k_htc modules |
| `--no-amneziawg` | Build without AmneziaWG |
| `--amneziawg-commit <sha>` | Other amneziawg-linux-kernel-module commit (full SHA) |

### Checking for updates: `check-release.sh`

SukiSU-Nova and SUSFS move fast, and the newest commits don't always fit together. `check-release.sh` takes the SukiSU-Nova commit of the newest official manager build (the `manager-ci` tag, so kernel and manager show the same version; `--ksu main` takes main HEAD instead) and the newest susfs commit, applies the SUSFS patch in a throwaway tree with the same recovery code the build uses, and prints the exact build command. When a susfs commit re-bases its KernelSU patch onto KernelSU code SukiSU-Nova does not have yet, but a file still ends up the same, the build takes only that file's part of the patch from an older susfs commit and keeps everything else from the new one. If that is not enough, the command gets a split pin `--susfs-commit <new>+<older>`: the kernel side from the new commit, the KernelSU patch from the last one that fits. That happens only when the new commit changed nothing but the KernelSU patch, or when both versions of that patch give the same code; a warning names every commit whose code the build then lacks. Hunks that `patch` could only apply with fuzz are checked too: code that landed outside a function stops it, anything new is shown as a warning. It checks the newest AmneziaWG commit the same way; one that doesn't fit is left out and the build keeps the last working one. KernelPatch (KPM) too: when main of SukiSU_KernelPatch_patch has commits that change `kpimg` or `kptools`, its KPM bridge matches the SukiSU-Nova being built and its `kpimg` compiles, the build command gets `--kpm-commit <sha>`:

- **OK ... Build this** - new combination, patches cleanly.
- **OK ... You're up to date** - nothing new.
- **STOP** - upstream changed something the pipeline doesn't handle yet; the last working command is printed instead.

After you build, flash and test, run it again and answer `1`: it saves the new pins in `config.py`, commits it (`Pin SukiSU <code> + susfs <sha7>`) and pushes `main` to your `origin` (`--no-push` commits without pushing; if `config.py` already had other local edits it saves the pins but commits nothing). If `matrix.json` was updated, it goes into the same commit, but only when `PATCH_STATUS.json` shows that the build used exactly that kernel commit. A new kernel commit alone is enough for a new build suggestion. With a new KernelPatch it also moves the `kpimg` that build made and you tested (`kpimg-<sha7>` next to `PATCH_STATUS.json`) into `.github/workflows/scripts/kpm/` and commits it with `config.py`. Answer `3` to blacklist a broken combination.

### Building offline from a local mirror

Upstream servers move or disappear (SukiSU-Nova left GitHub, then changed its Forgejo address twice). When a folder of bare git mirrors exists, `check-release.sh` and the build read every repo from there instead of the network: SukiSU-Nova, SukiSU_Patch, SukiSU_KernelPatch_patch, susfs4ksu, AmneziaWG, AnyKernel3, Baseband-guard and kernel_patches, one `<name>.git` each. Only the Google kernel sources and toolchain are still downloaded. The folder is `~/SukiSU-Repo-Backup/repos` by default; set `GKI_SOURCE_MIRROR=<dir>` for another one or `GKI_SOURCE_MIRROR=off` to always use the upstream URLs. Repos with no mirror there, GitHub Actions and forks without the folder use the upstream URLs as before. Make a mirror with `git clone --bare <url> <dir>/<name>.git` and refresh it with `git -C <dir>/<name>.git fetch origin '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*'` before running `check-release.sh`.

### KernelPatch from source

The known-good KernelPatch is `DEFAULT_KPM_REF` in `config.py`: `kptools` is built from that commit and its `kpimg` is kept in `.github/workflows/scripts/kpm/` (sha256-checked), so normal builds and GitHub Actions need nothing extra. `--kpm-commit <sha>` builds `kpimg` and `kptools` from another SukiSU_KernelPatch_patch commit. `kpimg` must be built with the same compiler upstream's CI uses, the Arm GNU Toolchain 12.2.Rel1 for `aarch64-none-elf` (x86_64 Linux host), from Arm's download page; check it against Arm's `.sha256asc` file and unpack it into `~/toolchains/` (or point `KPM_TOOLCHAIN` at its folder). If that build fails for any reason (no toolchain, Forgejo not reachable, compile error, a KPM bridge that doesn't match SukiSU-Nova) the kernel build stops with the reason and marks `kpm_image_patch` as `failed` in `PATCH_STATUS.json`. It never falls back to the known-good KernelPatch by itself: to build that one, leave out `--kpm-commit`.

`--susfs <commit>` tests one susfs commit instead of the branch HEAD, and `--ksu <commit>` one SukiSU-Nova commit instead of the `manager-ci` commit (for example the commit right before one susfs has not synced with yet - a STOP prints that command). The manager must be the build of that same commit.

### GitHub Actions

The **Kernel Build** (one version) and **Build Kernels** (whole matrix) workflows use the same pins when their inputs are left empty. With all its fields left as they are, **Kernel Build** builds the same kernel as `./build-kernel.sh` with no flags (android13-5.15.227, AmneziaWG, ath9k_htc modules included). CI builds **Thin LTO** (Full LTO needs ~27 GB RAM), so they are not the tested release binaries. The **Check Release** workflow runs `check-release.sh` and writes on its Summary page what to put into Kernel Build for the newest commits that fit.

Building from a fork: press **Sync fork** on your fork's GitHub page after every new release here, so your workflows get the same pins as that release.

Kernel versions and Google tags come from `.github/workflows/config/matrix.json`, kept current by `update_matrix.py` and the scheduled **update-matrix** workflow. A sub_level that has no Google tag yet is pinned to the newest commit for it on the `-lts` branch. The newest sub_level always follows the head of the `-lts` branch, even after Google tags it: Google keeps merging fixes into the branch after the `_r00` tag, so the entry holds the head commit while it is newer than the tag and switches back to the official tag once a tag points at the head. The default build uses that entry. Run locally, `check-release.sh` asks whether to update the matrix (after the question about the last build): **1** runs `update_matrix.py` (about 2-3 minutes) so menu option 1 of the build command it prints takes Google's newest kernel commit, **2** (or Enter) keeps matrix.json as it is. `--matrix` / `--no-matrix` answer it without asking; with `--no-ask` or in GitHub Actions the matrix is kept.

---

## Credits

- **[ShirkNeko/GKI_KernelSU_SUSFS](https://github.com/ShirkNeko/GKI_KernelSU_SUSFS)** - the build system this started as a fork of.
- **[SukiSU-Nova](https://git.nya.shirkneko.top:20003/shirkneko/SukiSU)** and **[SukiSU_Patch](https://git.nya.shirkneko.top:20003/shirkneko/SukiSU_Patch)** - root implementation, KPM and extra patches (ZRAM, hooks).
- **[susfs4ksu](https://gitlab.com/simonpunk/susfs4ksu)** - SUSFS.
- **[WildKernels/kernel_patches](https://github.com/WildKernels/kernel_patches)** - BBRv3 backport.
- **[amnezia-vpn/amneziawg-linux-kernel-module](https://github.com/amnezia-vpn/amneziawg-linux-kernel-module)** - AmneziaWG.
- **[ravindu644/Droidspaces-OSS](https://github.com/ravindu644/Droidspaces-OSS)** - Droidspaces app and kABI-safe patches.
- **[vc-teahouse/Baseband-guard](https://github.com/vc-teahouse/Baseband-guard)**, **[AnyKernel3](https://github.com/WildPlusKernel/AnyKernel3)**.

## License

This repository's own files are [GPL-3.0-or-later](LICENSE). Kernel patches, firmware and the released kernel images keep their own licenses (GPL-2.0 for kernel code) - see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
