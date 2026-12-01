# Third-party notices

This repository's own files — the build pipeline, workflows, scripts and
documentation — are licensed under the **GNU General Public License v3.0 or
later** (see [LICENSE](LICENSE)), Copyright (c) 2026 Tears Burn (nikakvo).

It was originally forked from
[ShirkNeko/GKI_KernelSU_SUSFS](https://github.com/ShirkNeko/GKI_KernelSU_SUSFS);
the `build.py` / `kernel_builder.py` architecture traces back to it. Credit for
that work belongs to its authors.

The components below are **not** covered by the license above and keep their
own terms.

## Kernel patches — `.github/workflows/scripts/patches/`

These patches modify the Linux kernel, so like the kernel they are licensed
under the **GNU General Public License v2.0** (GPL-2.0-only).

| Patches | Source |
|---|---|
| `bbrv3_*` | [WildKernels/kernel_patches](https://github.com/WildKernels/kernel_patches) — backport of Google's BBRv3 (`bbrv3_android13-5.15-lts.patch` = their android13-5.15-lts variant, commit 56009ac) |
| `droidspaces_*` | [ravindu644/Droidspaces-OSS](https://github.com/ravindu644/Droidspaces-OSS), kABI variants adapted here |
| `ntsync_*`, `gki_ptrace.patch`, `unicode_bypass_fix_*` | community kernel patches — see the README's Credits |
| `ath9k_htc_no_mac80211_leds_android13-5.15.patch` | this repository |

## Firmware — `.github/workflows/scripts/firmware/ath9k_htc/htc_9271-1.4.0.fw`

The open-source Qualcomm Atheros ath9k_htc firmware, redistributed unmodified
under its own license. Source and license:
[qca/open-ath9k-htc-firmware](https://github.com/qca/open-ath9k-htc-firmware),
also shipped in linux-firmware as `LICENCE.open-ath9k-htc-firmware`.

## KernelPatch image - `.github/workflows/scripts/kpm/kpimg-<sha7>`

The KernelPatch kernel image (`kpimg`) the build patches into the kernel for
KPM support, unmodified. It comes from ShirkNeko's
[SukiSU_KernelPatch_patch](https://git.zako.shirkneko.top:20004/shirkneko/SukiSU_KernelPatch_patch)
(a fork of [bmax121/KernelPatch](https://github.com/bmax121/KernelPatch)),
licensed under the **GPL-2.0**, and is built from the commit named in
`config.py` (`DEFAULT_KPM_REF`; the file name carries its first 7 characters)
- either the `kpimg` asset of the `kpm-ci` pre-release, or built from that
commit with `--kpm-commit` (see README, "KernelPatch from source"). Its
corresponding source is that commit. The build checks the file against
`DEFAULT_KPM_KPIMG_SHA256` in `config.py`.

## AmneziaWG - fetched at build time, modified

[amnezia-vpn/amneziawg-linux-kernel-module](https://github.com/amnezia-vpn/amneziawg-linux-kernel-module),
a fork of WireGuard (Copyright Jason A. Donenfeld / WireGuard LLC) by Amnezia,
licensed under the **GPL-2.0**. The build fetches the commit pinned in
`.github/workflows/scripts/config.py` (`DEFAULT_AMNEZIAWG_REF`) and builds it
into the kernel. Changes made by this repository
(`prepare_amneziawg_src()` in `kernel_builder.py`):

- every `wg_` identifier is renamed to `awg_`, so it can be built in next to
  the kernel's own WireGuard without duplicate symbols;
- `compat/compat.h` / `Kbuild`: fallbacks for `DEV_STATS_INC` / `DEV_STATS_ADD`
  and `timer_delete_sync`, which Android GKI 5.15 lacks.

## Fetched at build time (not stored in this repository)

The Linux kernel source (Android Common Kernel, GPL-2.0), SukiSU-Nova,
susfs4ksu, AnyKernel3, the toolchains and every other component downloaded
during a build keep their own licenses.

## Released kernel images

The kernel images and AnyKernel3 packages published under Releases are builds
of the Linux kernel and are distributed under the **GPL-2.0**. Their
corresponding source is the Android Common Kernel commit stated in each
release's notes, plus the patches in this repository, the SukiSU-Nova /
SUSFS / AmneziaWG commits pinned in `.github/workflows/scripts/config.py` for
that release and the KernelPatch commit of the kpimg above.
