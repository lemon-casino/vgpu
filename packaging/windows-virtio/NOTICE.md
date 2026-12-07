# Third-Party Notices (`qemu-virtio` Portable Runtime)

The packaging scripts under `packaging/windows-virtio/` are licensed under the
Apache License, Version 2.0. Local compatibility patches under `patches/` use
license terms compatible with their respective upstream targets.

The portable runtime bundle (`qemu-virtio-win-x64-<release-id>.tar.zst`)
contains precompiled Windows x86-64 binaries built from the following open-source
projects. Every public GitHub Release ships the matching source archives
(`qemu-virtio-src-<release-id>.tar.zst` and
`qemu-virtio-msys2-src-<release-id>.tar.zst`), `NOTICE.md`, `patches/`, and
`licenses/`:

1. **QEMU (from `lemon-casino/vgpu` `vendor/qemu`)**
   - Upstream: https://www.qemu.org / https://github.com/steelbrain/qemu-reims-vgpu
   - License: `GPL-2.0-only` / `GPL-2.0-or-later` (and component licenses in `licenses/qemu/`)
2. **virglrenderer (Windows Venus/VirGL port)**
   - Upstream: https://gitlab.freedesktop.org/virgl/virglrenderer / https://github.com/cmspam/winq-emu-virglrenderer
   - License: `MIT` (see `licenses/virglrenderer/`)
3. **EDK2 OVMF x86-64 UEFI firmware (bundled with QEMU `pc-bios`)**
   - Upstream: https://github.com/tianocore/edk2
   - License: `BSD-2-Clause-Patent` (see `qemu/share/edk2-licenses.txt`)
4. **MSYS2 UCRT64 runtime libraries (SDL2/SDL3, libepoxy, GLib, pixman, libslirp, GnuTLS, libusb, usbredir, zstd, etc.)**
   - Upstream: https://github.com/msys2/MINGW-packages
   - License: Respective open-source licenses of each bundled DLL (listed in `MSYS2-PACKAGES.txt` and copied under `licenses/msys2/`; copyleft sources with MSYS2 signatures are shipped in `qemu-virtio-msys2-src-<release-id>.tar.zst`).

No proprietary OS images, Apple system files, Windows ISOs, or closed-source
drivers are included in this repository or in any runtime release.
