# Third-Party Notices (`qemu-virtio` Linux x86-64 Portable Runtime)

The build and packaging scripts under `packaging/linux-virtio/` are licensed
under the Apache License, Version 2.0. Any local compatibility patches under
`patches/` use license terms compatible with their respective upstream targets.

The portable runtime bundle (`qemu-virtio-linux-x64-<release-id>.tar.zst`)
contains precompiled Linux x86-64 binaries built inside an Ubuntu 22.04 LTS
(glibc 2.35) environment from the following open-source projects. Every public
GitHub Release ships the matching source archive
(`qemu-virtio-linux-src-<release-id>.tar.zst`, including `ubuntu-sources/` for
all bundled copyleft system shared libraries), detached debug symbols
(`qemu-virtio-linux-symbols-<release-id>.tar.zst`), `NOTICE.md`,
`LINUX-PACKAGES.txt`, and `licenses/`:

1. **QEMU (from `lemon-casino/vgpu` `vendor/qemu`)**
   - Upstream: https://www.qemu.org / https://github.com/steelbrain/qemu-reims-vgpu
   - License: `GPL-2.0-only` / `GPL-2.0-or-later` (and component licenses in `licenses/qemu/`)
2. **virglrenderer (Vulkan Venus + OpenGL VirGL 3D renderer)**
   - Upstream: https://gitlab.freedesktop.org/virgl/virglrenderer
   - License: `MIT` (see `licenses/virglrenderer/`)
3. **EDK2 OVMF x86-64 UEFI firmware (bundled with QEMU `pc-bios`)**
   - Upstream: https://github.com/tianocore/edk2
   - License: `BSD-2-Clause-Patent` (see `qemu/share/edk2-licenses.txt`)
4. **Ubuntu 22.04 LTS (Jammy) bundled runtime shared libraries (`qemu/lib/`)**
   - Upstream: https://packages.ubuntu.com/jammy/
   - License: Respective open-source licenses of each bundled `.so` library
     (`libepoxy`, `libSDL2`, `libslirp`, `pixman`, `libusb`, `usbredir`, `libfdt`,
     `liburing`, `libaio`, `zstd`, etc.), mapped to exact Debian/Ubuntu package
     names and versions in `LINUX-PACKAGES.txt`, with
     `/usr/share/doc/<package>/copyright` copied under
     `licenses/ubuntu/<package>/copyright`, and matching Debian source packages
     `.dsc` / `.orig.tar.*` / `.debian.tar.*` included under `ubuntu-sources/`
     inside `qemu-virtio-linux-src-<release-id>.tar.zst`.

Host graphics, display, audio, and core C runtime libraries (`glibc`, Vulkan
loader/ICDs, Mesa/EGL/GBM/DRM/OpenGL, X11, Wayland, PipeWire, PulseAudio, ALSA,
GLib, systemd/udev) are intentionally excluded so the portable runtime binds
cleanly to the host distribution's native GPU and desktop drivers.

No proprietary OS images, Apple system files, Windows ISOs, or closed-source
drivers are included in this repository or in any runtime release.
