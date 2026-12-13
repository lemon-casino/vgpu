# Third-Party Notices (`reims-vgpu` Linux x86-64 Portable Runtime)

The build and packaging scripts under `packaging/linux-runtime/` are licensed
under the Apache License, Version 2.0 (see repository `NOTICE.md` / `LICENSE`).
Any local compatibility patches under `patches/` use license terms compatible
with their target upstream projects.

The portable runtime bundle (`reims-runtime-linux-x64-<release-id>.tar.zst`)
contains precompiled Linux x86-64 binaries built inside an Ubuntu 22.04 LTS
(glibc 2.35) environment from the following open-source projects. Every public
GitHub Release ships the matching source archive
(`reims-runtime-linux-src-<release-id>.tar.zst`, including `ubuntu-sources/` for
all bundled copyleft system shared libraries), detached debug symbols
(`reims-runtime-linux-symbols-<release-id>.tar.zst`), `NOTICE.md`,
`LINUX-PACKAGES.txt`, and `licenses/`:

1. **reims-vgpu / reims-ctl**
   - Upstream: https://github.com/steelbrain/reims-vgpu / https://github.com/lemon-casino/vgpu
   - License: `GPL-2.0-or-later OR LGPL-3.0-or-later`
2. **metal2vulkan / metal2vulkan-runtime**
   - Upstream: https://github.com/steelbrain/metal2vulkan / https://github.com/lemon-casino/metal2vulkan
   - License: `GPL-2.0-or-later OR LGPL-3.0-or-later`
3. **reims-util**
   - Upstream: https://github.com/steelbrain/reims-util
   - License: `GPL-2.0-or-later OR LGPL-3.0-or-later`
4. **QEMU (`vendor/qemu` / `qemu-reims-vgpu` fork)**
   - Upstream: https://www.qemu.org / https://github.com/steelbrain/qemu-reims-vgpu
   - License: `GPL-2.0-only` / `GPL-2.0-or-later` (and component licenses in `licenses/`)
5. **EDK2 OVMF x86-64 UEFI firmware (bundled with QEMU `pc-bios`)**
   - Upstream: https://github.com/tianocore/edk2
   - License: `BSD-2-Clause-Patent` (see `qemu/share/edk2-licenses.txt`)
6. **Ubuntu 22.04 LTS (Jammy) bundled runtime shared libraries (`qemu/lib/`)**
   - Upstream: https://packages.ubuntu.com/jammy/
   - License: Respective open-source licenses of each bundled `.so` library
     (mapped to exact Debian/Ubuntu package names and versions in
     `LINUX-PACKAGES.txt`, with `/usr/share/doc/<package>/copyright` copied
     under `licenses/ubuntu/<package>/copyright`, and matching Debian source
     packages `.dsc` / `.orig.tar.*` / `.debian.tar.*` included under
     `ubuntu-sources/` inside `reims-runtime-linux-src-<release-id>.tar.zst`).

Host graphics, display, audio, and core C runtime libraries (`glibc`, Vulkan
loader/ICDs, Mesa/EGL/GBM/DRM, VA-API, CUDA/NVDEC, X11, Wayland, PipeWire,
PulseAudio, ALSA, GTK 3, GLib, systemd/udev) are intentionally excluded so the
portable runtime binds cleanly to the host distribution's native drivers.

No Apple proprietary files, macOS installers, recovery images, or real SMC keys
are included in this repository or in any runtime release.
