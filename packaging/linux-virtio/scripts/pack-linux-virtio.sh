#!/usr/bin/env bash
#
# Pack the self-contained Linux x86-64 qemu-virtio portable runtime (KVM +
# VirtIO-GPU Venus + VirGL + SDL2 GL), detached debug symbols, complete
# corresponding source archive (including Debian/Ubuntu source packages for
# bundled copyleft shared libraries), and SHA256SUMS.txt.
#
# Designed to run inside an ubuntu:22.04 (glibc 2.35) build container after
# virglrenderer and vendor/qemu are built and installed.
#
# Outputs in --out-dir:
#   qemu-virtio-linux-x64-<id>.tar.zst      portable runtime bundle
#   qemu-virtio-linux-src-<id>.tar.zst      upstream git trees + subprojects + ubuntu-sources/
#   qemu-virtio-linux-symbols-<id>.tar.zst  detached .debug symbols
#   SHA256SUMS.txt                          SHA-256 sums for all 3 archives
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACKAGING_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DEFAULT_REPO="$(cd "$PACKAGING_DIR/../.." && pwd)"

REPO_DIR="$DEFAULT_REPO"
VIRGL_REPO=""
STAGED_QEMU_DIR=""
VIRGL_LIB_DIR="/usr/local/lib"
VIRGL_LIBEXEC_DIR="/usr/local/libexec"
OUT_DIR=""
TEMP_ROOT=""
RELEASE_ID=""
FULL_COMMIT=""
VIRGL_COMMIT=""
CHANNEL="alpha"
UPSTREAM_REPO="lemon-casino/vgpu"
ZSTD_LEVEL=15

usage() {
  cat <<'EOF'
Usage: pack-linux-virtio.sh [options]

Required:
  --virgl-repo DIR         Clean git checkout of virglrenderer
  --staged-qemu-dir DIR    Installed/staged QEMU root (containing bin/qemu-system-x86_64)
  --out-dir DIR            Output directory for .tar.zst archives and SHA256SUMS.txt

Optional:
  --repo-dir DIR           reims-vgpu checkout directory (default: repo root)
  --virgl-lib-dir DIR      Directory containing built libvirglrenderer.so* (default: /usr/local/lib)
  --virgl-libexec-dir DIR  Directory containing built virgl_render_server (default: /usr/local/libexec)
  --temp-root DIR          Scratch directory for staging (default: <out-dir>/.virtio-stage-tmp)
  --release-id ID          Release identifier (default: 7-char HEAD commit SHA)
  --full-commit SHA        40-char repo commit SHA (default: git rev-parse HEAD)
  --virgl-commit SHA       40-char virglrenderer commit SHA (default: git rev-parse HEAD in --virgl-repo)
  --channel CHANNEL        alpha or stable (default: alpha)
  --upstream-repo URL      Upstream repository owner/repo or URL (default: lemon-casino/vgpu)
  --zstd-level N           zstd compression level for runtime/symbols (default: 15)
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

say() {
  printf '==> %s\n' "$*"
}

while (($# > 0)); do
  case "$1" in
    --repo-dir) REPO_DIR="$2"; shift 2 ;;
    --virgl-repo) VIRGL_REPO="$2"; shift 2 ;;
    --staged-qemu-dir) STAGED_QEMU_DIR="$2"; shift 2 ;;
    --virgl-lib-dir) VIRGL_LIB_DIR="$2"; shift 2 ;;
    --virgl-libexec-dir) VIRGL_LIBEXEC_DIR="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --temp-root) TEMP_ROOT="$2"; shift 2 ;;
    --release-id) RELEASE_ID="$2"; shift 2 ;;
    --full-commit) FULL_COMMIT="$2"; shift 2 ;;
    --virgl-commit) VIRGL_COMMIT="$2"; shift 2 ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    --upstream-repo) UPSTREAM_REPO="$2"; shift 2 ;;
    --zstd-level) ZSTD_LEVEL="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[[ -n "$VIRGL_REPO" ]] || die "--virgl-repo is required"
[[ -n "$STAGED_QEMU_DIR" ]] || die "--staged-qemu-dir is required"
[[ -n "$OUT_DIR" ]] || die "--out-dir is required"
[[ "$CHANNEL" == "alpha" || "$CHANNEL" == "stable" ]] || die "--channel must be alpha or stable (got: $CHANNEL)"

for tool in git tar zstd objcopy strip patchelf ldd dpkg dpkg-query apt-get python3 sha256sum find; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found on PATH: $tool"
done

REPO_DIR="$(cd "$REPO_DIR" && pwd)"
VIRGL_REPO="$(cd "$VIRGL_REPO" && pwd)"
STAGED_QEMU_DIR="$(cd "$STAGED_QEMU_DIR" && pwd -P)"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

if [[ -z "$TEMP_ROOT" ]]; then
  TEMP_ROOT="$OUT_DIR/.virtio-stage-tmp"
fi
mkdir -p "$TEMP_ROOT"
TEMP_ROOT="$(cd "$TEMP_ROOT" && pwd)"

normalize_github_url() {
  local raw="$1" fallback="$2"
  if [[ "$raw" =~ ^https://([^/@]+@)?github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)(\.git)?/?$ ]]; then
    printf 'https://github.com/%s' "${BASH_REMATCH[2]%.git}"
  elif [[ "$raw" =~ ^git@github\.com:([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)(\.git)?$ ]]; then
    printf 'https://github.com/%s' "${BASH_REMATCH[1]%.git}"
  elif [[ "$raw" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    printf 'https://github.com/%s' "$raw"
  else
    printf 'https://github.com/%s' "$fallback"
  fi
}

SHORT_COMMIT="$(git -C "$REPO_DIR" rev-parse --short=7 HEAD)"
if [[ -z "$FULL_COMMIT" ]]; then
  FULL_COMMIT="$(git -C "$REPO_DIR" rev-parse HEAD)"
fi
if [[ -z "$VIRGL_COMMIT" ]]; then
  VIRGL_COMMIT="$(git -C "$VIRGL_REPO" rev-parse HEAD)"
fi
ID="${RELEASE_ID:-$SHORT_COMMIT}"
[[ "$ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{1,63}$ ]] || die "invalid release ID: $ID"

UPSTREAM_URL="$(normalize_github_url "$UPSTREAM_REPO" "lemon-casino/vgpu")"
QEMU_REPO_DIR="$REPO_DIR/vendor/qemu"
if [[ -e "$QEMU_REPO_DIR/.git" ]]; then
  VENDOR_QEMU_COMMIT="$(git -C "$QEMU_REPO_DIR" rev-parse HEAD)"
else
  VENDOR_QEMU_COMMIT="$FULL_COMMIT"
fi

# Locate staged QEMU binaries & built libvirglrenderer.
if [[ -x "$STAGED_QEMU_DIR/bin/qemu-system-x86_64" ]]; then
  QEMU_ROOT="$STAGED_QEMU_DIR"
else
  found_qemu="$(find "$STAGED_QEMU_DIR" -type f -path '*/bin/qemu-system-x86_64' | head -n 1 || true)"
  [[ -n "$found_qemu" ]] || die "qemu-system-x86_64 not found under $STAGED_QEMU_DIR"
  QEMU_ROOT="$(cd "$(dirname "$found_qemu")/.." && pwd -P)"
fi

QEMU_SYS_BIN="$QEMU_ROOT/bin/qemu-system-x86_64"
QEMU_IMG_BIN="$QEMU_ROOT/bin/qemu-img"
[[ -x "$QEMU_SYS_BIN" ]] || die "missing executable: $QEMU_SYS_BIN"
[[ -x "$QEMU_IMG_BIN" ]] || die "missing executable: $QEMU_IMG_BIN (configure QEMU with --enable-tools)"

VIRGL_SO_SRC=""
for cand in \
  "$VIRGL_LIB_DIR/libvirglrenderer.so.1" \
  "$VIRGL_LIB_DIR/x86_64-linux-gnu/libvirglrenderer.so.1" \
  "$VIRGL_LIB_DIR/libvirglrenderer.so"
do
  if [[ -e "$cand" ]]; then
    VIRGL_SO_SRC="$(readlink -f "$cand")"
    break
  fi
done
[[ -n "$VIRGL_SO_SRC" && -f "$VIRGL_SO_SRC" ]] || die "libvirglrenderer.so* not found under $VIRGL_LIB_DIR"
VIRGL_SONAME="$(patchelf --print-soname "$VIRGL_SO_SRC" 2>/dev/null || true)"
if [[ -z "$VIRGL_SONAME" ]]; then
  VIRGL_SONAME="libvirglrenderer.so.1"
fi

VIRGL_SERVER_SRC=""
for cand in \
  "$VIRGL_LIBEXEC_DIR/virgl_render_server" \
  "$(dirname "$VIRGL_LIB_DIR")/libexec/virgl_render_server" \
  "/usr/local/libexec/virgl_render_server"
do
  if [[ -x "$cand" ]]; then
    VIRGL_SERVER_SRC="$(readlink -f "$cand")"
    break
  fi
done
[[ -n "$VIRGL_SERVER_SRC" && -x "$VIRGL_SERVER_SRC" ]] || \
  die "virgl_render_server not found under $VIRGL_LIBEXEC_DIR (was virglrenderer built with -Dvenus=true?)"

BUNDLE_NAME="qemu-virtio-linux-x64-$ID"
SRC_NAME="qemu-virtio-linux-src-$ID"
SYMBOLS_NAME="qemu-virtio-linux-symbols-$ID"

STAGE_ROOT="$TEMP_ROOT/virtio-linux-stage-$ID"
rm -rf "$STAGE_ROOT"
BUNDLE_DIR="$STAGE_ROOT/$BUNDLE_NAME"
SYMBOLS_DIR="$STAGE_ROOT/$SYMBOLS_NAME"
SRC_DIR="$STAGE_ROOT/$SRC_NAME"

mkdir -p "$BUNDLE_DIR/qemu/bin" "$BUNDLE_DIR/qemu/lib" "$BUNDLE_DIR/qemu/libexec" "$BUNDLE_DIR/qemu/share" \
  "$BUNDLE_DIR/licenses/qemu" "$BUNDLE_DIR/licenses/virglrenderer" \
  "$SYMBOLS_DIR" "$SRC_DIR"

say "Staging $BUNDLE_NAME ($CHANNEL)"

# ── 1. Stage QEMU firmware share/ (regular files only, zero symlinks) ────────
SHARE_SRC=""
if [[ -f "$QEMU_ROOT/share/bios-256k.bin" ]]; then
  SHARE_SRC="$QEMU_ROOT/share"
  NEEDS_SUBDIR_MIRROR=0
elif [[ -f "$QEMU_ROOT/share/qemu/bios-256k.bin" ]]; then
  SHARE_SRC="$QEMU_ROOT/share/qemu"
  NEEDS_SUBDIR_MIRROR=1
else
  found_bios="$(find "$QEMU_ROOT" -type f -name 'bios-256k.bin' | head -n 1 || true)"
  [[ -n "$found_bios" ]] || die "bios-256k.bin not found under $QEMU_ROOT"
  SHARE_SRC="$(dirname "$found_bios")"
  NEEDS_SUBDIR_MIRROR=1
fi

cp -rL "$SHARE_SRC"/. "$BUNDLE_DIR/qemu/share/"
rm -rf "$BUNDLE_DIR/qemu/share/applications" "$BUNDLE_DIR/qemu/share/icons" "$BUNDLE_DIR/qemu/share/doc"

find "$BUNDLE_DIR/qemu/share" -type f \( \
  -regextype posix-extended \
  -regex '.*/edk2-(arm|aarch64|riscv64|loongarch64)-(code|vars)\.fd$' -o \
  -regex '.*/[0-9]+-edk2-(arm|aarch64|riscv64|loongarch64)\.json$' \
\) -delete

[[ -f "$BUNDLE_DIR/qemu/share/edk2-x86_64-code.fd" ]] || die "missing qemu/share/edk2-x86_64-code.fd after staging share/"
[[ -f "$BUNDLE_DIR/qemu/share/bios-256k.bin" ]] || die "missing qemu/share/bios-256k.bin after staging share/"

if ((NEEDS_SUBDIR_MIRROR == 1)) && [[ ! -f "$BUNDLE_DIR/qemu/share/qemu/bios-256k.bin" ]]; then
  tmp_share_mirror="$STAGE_ROOT/share-mirror"
  mkdir -p "$tmp_share_mirror"
  cp -rL "$BUNDLE_DIR/qemu/share"/. "$tmp_share_mirror/"
  mkdir -p "$BUNDLE_DIR/qemu/share/qemu"
  cp -rL "$tmp_share_mirror"/. "$BUNDLE_DIR/qemu/share/qemu/"
  rm -rf "$tmp_share_mirror"
fi

# ── 2. Stage QEMU binaries & libvirglrenderer with RPATH + detached .debug ───
WORK_BINS="$STAGE_ROOT/work-bins"
mkdir -p "$WORK_BINS"

stage_and_split_elf() {
  local src="$1" rel="$2" rpath="$3"
  local work_copy="$WORK_BINS/$(basename "$rel")"
  local dst="$BUNDLE_DIR/$rel"
  local dbg="$SYMBOLS_DIR/$rel.debug"
  mkdir -p "$(dirname "$dst")" "$(dirname "$dbg")"
  cp -L "$src" "$work_copy"
  chmod 0755 "$work_copy"
  if [[ -n "$rpath" ]]; then
    patchelf --set-rpath "$rpath" "$work_copy"
  fi
  objcopy --only-keep-debug "$work_copy" "$dbg"
  chmod 0644 "$dbg"
  objcopy --strip-debug "--add-gnu-debuglink=$dbg" "$work_copy" "$dst"
  chmod 0755 "$dst"
  rm -f "$work_copy"
}

stage_and_split_elf "$QEMU_SYS_BIN"     "qemu/bin/qemu-system-x86_64"      '$ORIGIN/../lib'
stage_and_split_elf "$QEMU_IMG_BIN"     "qemu/bin/qemu-img"                '$ORIGIN/../lib'
stage_and_split_elf "$VIRGL_SERVER_SRC" "qemu/libexec/virgl_render_server" '$ORIGIN/../lib'
stage_and_split_elf "$VIRGL_SO_SRC"     "qemu/lib/$VIRGL_SONAME"           '$ORIGIN'

# ── 3. Bundle non-core / non-driver shared libraries into qemu/lib/ ──────────
# Note: libvirglrenderer.so*, libepoxy.so*, libSDL2*.so*, libslirp.so*,
# libusbredirparser.so*, libfdt.so*, libpixman-1.so*, libusb-1.0.so*, etc. ARE
# bundled in qemu/lib/ while glibc and host GPU/X11/Wayland/PipeWire/Pulse/ALSA/
# GLib/GTK/systemd/udev drivers stay on the host side.
is_excluded_so() {
  local soname="$1"
  case "$soname" in
    linux-vdso* | ld-linux* | libc.so* | libm.so* | libmvec.so* | libdl.so* | \
    libpthread.so* | librt.so* | libresolv.so* | libutil.so* | libanl.so* | \
    libBrokenLocale.so* | libcrypt.so* | libnss_* | \
    libgcc_s.so* | libstdc++.so* | libatomic.so* | \
    libvulkan.so* | libGL*.so* | libOpenGL.so* | libEGL*.so* | libGLES*.so* | \
    libgbm.so* | libdrm*.so* | libva*.so* | libcuda*.so* | libnvcuvid*.so* | \
    libX11*.so* | libXau.so* | libXdmcp.so* | libXext*.so* | libXcursor*.so* | \
    libXi*.so* | libXfixes*.so* | libXrandr*.so* | libXrender*.so* | \
    libXss*.so* | libXtst*.so* | libXinerama*.so* | libXdamage*.so* | \
    libXcomposite*.so* | libXxf86vm*.so* | libxcb*.so* | libxkbcommon*.so* | \
    libxshmfence.so* | libwayland-*.so* | \
    libasound.so* | libpulse*.so* | libpipewire*.so* | \
    libdbus-1.so* | libsystemd.so* | libudev.so* | \
    libglib-2.0.so* | libgobject-2.0.so* | libgio-2.0.so* | libgmodule-2.0.so* | libgthread-2.0.so* | \
    libgtk-3.so* | libgdk-3.so* | libgdk_pixbuf*.so* | libpango*.so* | \
    libcairo*.so* | libatk*.so* | libharfbuzz*.so* | libfontconfig*.so* | \
    libfreetype*.so* | libz.so* )
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

say "Collecting self-contained shared libraries into qemu/lib/"
declare -A LDD_MAP=()
LDD_MAP["$VIRGL_SONAME"]="$VIRGL_SO_SRC"

record_ldd_paths() {
  local target="$1"
  local line soname resolved
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([^[:space:]]+)[[:space:]]+'=>'[[:space:]]+(/[^[:space:]]+)[[:space:]] ]]; then
      soname="${BASH_REMATCH[1]}"
      resolved="${BASH_REMATCH[2]}"
      if [[ -z "${LDD_MAP[$soname]:-}" && -e "$resolved" ]]; then
        LDD_MAP["$soname"]="$resolved"
      fi
    fi
  done < <(LD_LIBRARY_PATH="$VIRGL_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ldd "$target" 2>/dev/null || true)
}

BFS_QUEUE=(
  "$BUNDLE_DIR/qemu/bin/qemu-system-x86_64"
  "$BUNDLE_DIR/qemu/bin/qemu-img"
  "$BUNDLE_DIR/qemu/libexec/virgl_render_server"
  "$BUNDLE_DIR/qemu/lib/$VIRGL_SONAME"
)
for seed in "$QEMU_SYS_BIN" "$QEMU_IMG_BIN" "$VIRGL_SERVER_SRC" "$VIRGL_SO_SRC"; do
  record_ldd_paths "$seed"
done

declare -A SEEN_ELF=()
declare -A BUNDLED_ORIGIN_PATH=()
BUNDLED_ORIGIN_PATH["$VIRGL_SONAME"]="$VIRGL_SO_SRC"

while ((${#BFS_QUEUE[@]} > 0)); do
  cur="${BFS_QUEUE[0]}"
  BFS_QUEUE=("${BFS_QUEUE[@]:1}")
  [[ -z "${SEEN_ELF[$cur]:-}" ]] || continue
  SEEN_ELF["$cur"]=1

  while IFS= read -r needed; do
    [[ -n "$needed" ]] || continue
    if is_excluded_so "$needed"; then
      continue
    fi
    dst_so="$BUNDLE_DIR/qemu/lib/$needed"
    if [[ ! -f "$dst_so" ]]; then
      src_so="${LDD_MAP[$needed]:-}"
      if [[ -z "$src_so" ]]; then
        record_ldd_paths "$cur"
        src_so="${LDD_MAP[$needed]:-}"
      fi
      [[ -n "$src_so" && -e "$src_so" ]] || die "could not resolve shared library $needed (needed by $cur)"
      cp -L "$src_so" "$dst_so"
      chmod 0755 "$dst_so"
      patchelf --set-rpath '$ORIGIN' "$dst_so"
      strip --strip-debug "$dst_so" 2>/dev/null || true
      BUNDLED_ORIGIN_PATH["$needed"]="$src_so"
      record_ldd_paths "$src_so"
    fi
    if [[ -z "${SEEN_ELF[$dst_so]:-}" ]]; then
      BFS_QUEUE+=("$dst_so")
    fi
  done < <(patchelf --print-needed "$cur" 2>/dev/null || true)
done

# ── 4. Map bundled .so libraries to Ubuntu packages & collect licenses ───────
resolve_dpkg_owner() {
  local orig="$1"
  local real
  real="$(readlink -f "$orig" 2>/dev/null || printf '%s' "$orig")"
  local cand out
  local cands=("$orig" "$real")
  if [[ "$real" == /usr/lib/* ]]; then
    cands+=("${real#/usr}")
  fi
  if [[ "$orig" == /lib/* ]]; then
    cands+=("/usr$orig")
  fi
  for cand in "${cands[@]}"; do
    if out="$(dpkg -S "$cand" 2>/dev/null | head -n 1)" && [[ -n "$out" ]]; then
      printf '%s' "${out%%: *}"
      return 0
    fi
  done
  return 1
}

is_copyleft_copyright() {
  local file="$1"
  grep -Eiq 'GPL|LGPL|MPL|General Public License|Lesser General Public|Library General Public|Mozilla Public License' "$file"
}

say "Recording Ubuntu package provenance and license notices"
shopt -s nullglob
SO_FILES=("$BUNDLE_DIR/qemu/lib"/*.so*)
shopt -u nullglob
IFS=$'\n' SO_FILES=($(printf '%s\n' "${SO_FILES[@]}" | sort))
unset IFS

declare -A USED_BIN_PKGS=()
declare -A COPYLEFT_SRC_PKGS=()
PKG_TABLE_LINES=()

for so_path in "${SO_FILES[@]}"; do
  [[ -f "$so_path" ]] || continue
  so_name="$(basename "$so_path")"
  if [[ "$so_name" == "$VIRGL_SONAME" || "$so_name" == libvirglrenderer.so* ]]; then
    PKG_TABLE_LINES+=("$(printf '%s\t(built from virglrenderer@%s)\t-\tvirglrenderer (in %s.tar.zst)' "$so_name" "${VIRGL_COMMIT:0:12}" "$SRC_NAME")")
    continue
  fi
  orig_so="${BUNDLED_ORIGIN_PATH[$so_name]:-$so_path}"
  owner="$(resolve_dpkg_owner "$orig_so" || true)"
  [[ -n "$owner" ]] || die "bundled shared library $so_name ($orig_so) is not owned by any dpkg package"

  pkg_short="${owner%%:*}"
  pkg_ver="$(dpkg-query -W -f='${Version}' "$owner" 2>/dev/null || dpkg-query -W -f='${Version}' "$pkg_short")"
  src_field="$(dpkg-query -W -f='${Source}' "$owner" 2>/dev/null || true)"
  if [[ -n "$src_field" ]]; then
    src_pkg="${src_field%% *}"
    paren_re='\(([^)]+)\)'
    if [[ "$src_field" =~ $paren_re ]]; then
      src_ver="${BASH_REMATCH[1]}"
    else
      src_ver="$pkg_ver"
    fi
  else
    src_pkg="$pkg_short"
    src_ver="$pkg_ver"
  fi

  PKG_TABLE_LINES+=("$(printf '%s\t%s\t%s\t%s (%s)' "$so_name" "$owner" "$pkg_ver" "$src_pkg" "$src_ver")")
  USED_BIN_PKGS["$pkg_short"]="$pkg_ver"

  copyright_src=""
  for cpath in "/usr/share/doc/$pkg_short/copyright" "/usr/share/doc/$owner/copyright"; do
    if [[ -f "$cpath" ]]; then
      copyright_src="$cpath"
      break
    fi
  done
  [[ -n "$copyright_src" ]] || die "missing /usr/share/doc/$pkg_short/copyright for bundled library $so_name"

  mkdir -p "$BUNDLE_DIR/licenses/ubuntu/$pkg_short"
  cp -L "$copyright_src" "$BUNDLE_DIR/licenses/ubuntu/$pkg_short/copyright"

  if is_copyleft_copyright "$copyright_src"; then
    COPYLEFT_SRC_PKGS["$src_pkg"]="$src_ver"
  fi
done

{
  printf '# Shared libraries bundled in qemu/lib for %s\n' "$BUNDLE_NAME"
  printf '# (dpkg -S on the Ubuntu 22.04 build container, %s).\n#\n' "$(date -u +%Y-%m-%d)"
  printf '# Copyleft (GPL / LGPL / MPL) Debian/Ubuntu source packages (.dsc + .orig.tar.* + .debian.tar.*)\n'
  printf '# and virglrenderer + vendor/qemu git trees are shipped inside %s.tar.zst.\n\n' "$SRC_NAME"
  printf 'LIBRARY\tBINARY_PACKAGE\tVERSION\tSOURCE_PACKAGE\n'
  for row in "${PKG_TABLE_LINES[@]}"; do
    printf '%s\n' "$row"
  done
  printf '\n# Binary Packages (%d)\n' "${#USED_BIN_PKGS[@]}"
  for k in $(printf '%s\n' "${!USED_BIN_PKGS[@]}" | sort); do
    printf '%s %s\n' "$k" "${USED_BIN_PKGS[$k]}"
  done
  printf '\n# Copyleft Source Packages (%d)\n' "${#COPYLEFT_SRC_PKGS[@]}"
  for k in $(printf '%s\n' "${!COPYLEFT_SRC_PKGS[@]}" | sort); do
    printf '%s %s\n' "$k" "${COPYLEFT_SRC_PKGS[$k]}"
  done
} > "$BUNDLE_DIR/LINUX-PACKAGES.txt"

cp -L "$PACKAGING_DIR/NOTICE.md" "$BUNDLE_DIR/NOTICE.md"
for qlic in COPYING COPYING.LIB LICENSE; do
  [[ -f "$QEMU_REPO_DIR/$qlic" ]] && cp -L "$QEMU_REPO_DIR/$qlic" "$BUNDLE_DIR/licenses/qemu/$qlic"
done
for vlic in COPYING LICENSE; do
  [[ -f "$VIRGL_REPO/$vlic" ]] && cp -L "$VIRGL_REPO/$vlic" "$BUNDLE_DIR/licenses/virglrenderer/$vlic"
done

# Collect optional Linux patches under packaging/linux-virtio/patches/{qemu,virglrenderer}/.
PATCHES_JSON="[]"
PATCH_LIST=()
for target_sub in qemu virglrenderer; do
  pdir="$PACKAGING_DIR/patches/$target_sub"
  [[ -d "$pdir" ]] || continue
  shopt -s nullglob
  pfiles=("$pdir"/*.patch)
  shopt -u nullglob
  if ((${#pfiles[@]} > 0)); then
    mkdir -p "$BUNDLE_DIR/patches/$target_sub"
    for pf in "${pfiles[@]}"; do
      cp -L "$pf" "$BUNDLE_DIR/patches/$target_sub/"
      PATCH_LIST+=("$target_sub:$pf")
    done
  fi
done
if ((${#PATCH_LIST[@]} > 0)); then
  PATCHES_JSON="$(python3 - "${PATCH_LIST[@]}" <<'PY'
import hashlib, json, pathlib, sys
items = []
for entry in sys.argv[1:]:
    sub, raw = entry.split(":", 1)
    p = pathlib.Path(raw)
    items.append({
        "name": f"{sub}/{p.name}",
        "target": "vendor/qemu" if sub == "qemu" else "virglrenderer",
        "sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
    })
print(json.dumps(items))
PY
)"
fi

symlink_hits="$(find "$BUNDLE_DIR" -type l || true)"
[[ -z "$symlink_hits" ]] || die "symlinks are forbidden in portable runtime bundle, found:\n$symlink_hits"

# ── 5. Write Schema-2 manifest.json via Python 3 json.dump ───────────────────
QEMU_VERSION_LINE="$(env -u LD_LIBRARY_PATH "$BUNDLE_DIR/qemu/bin/qemu-system-x86_64" --version | head -n 1 | tr -d '\r')"
BUILT_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
DLL_COUNT="${#SO_FILES[@]}"

python3 - "$BUNDLE_DIR" "$BUNDLE_NAME" "$ID" "$FULL_COMMIT" "$VENDOR_QEMU_COMMIT" \
  "$VIRGL_COMMIT" "$UPSTREAM_URL" "$QEMU_VERSION_LINE" "$BUILT_AT" "$CHANNEL" \
  "$SRC_NAME.tar.zst" "$SYMBOLS_NAME.tar.zst" "$DLL_COUNT" "$PATCHES_JSON" <<'PY'
import hashlib
import json
import pathlib
import sys

(
    bundle_dir_s,
    bundle_name,
    release_id,
    full_commit,
    vendor_qemu_commit,
    virgl_commit,
    upstream_url,
    qemu_version,
    built_at,
    channel,
    source_pkg,
    symbols_pkg,
    dll_count_s,
    patches_json,
) = sys.argv[1:]

bundle_dir = pathlib.Path(bundle_dir_s)
manifest_path = bundle_dir / "manifest.json"
if manifest_path.exists():
    manifest_path.unlink()

files = sorted(
    p for p in bundle_dir.rglob("*")
    if p.is_file() and not p.is_symlink()
)

sha256_map = {}
pre_manifest_bytes = 0
for f in files:
    rel = f.relative_to(bundle_dir).as_posix()
    data = f.read_bytes()
    pre_manifest_bytes += len(data)
    sha256_map[rel] = hashlib.sha256(data).hexdigest()

capabilities = [
    "virtio-gpu-venus",
    "virtio-gpu-virgl",
    "virtio-gpu-blob-hostmem",
    "ovmf-x64",
    "qemu-vdagent",
    "linux-kvm",
    "linux-native-aio",
]

manifest = {
    "schema_version": 2,
    "name": bundle_name,
    "kind": "qemu-virtio",
    "platform": "linux-x86_64",
    "runtime_api": "1.0.0",
    "origin": "official",
    "publisher": "Lemon-UNR",
    "license": "GPL-2.0-only AND LGPL-2.1-or-later AND MIT AND Apache-2.0",
    "upstream_repo": upstream_url,
    "commit": release_id,
    "full_commit": full_commit,
    "vendor_qemu_commit": vendor_qemu_commit,
    "virglrenderer_commit": virgl_commit,
    "qemu_version": qemu_version,
    "channel": channel,
    "built_at": built_at,
    "source_package": source_pkg,
    "symbols_package": symbols_pkg,
    "file_count": len(files) + 1,
    "dll_count": int(dll_count_s),
    "raw_bytes": pre_manifest_bytes,
    "capabilities": capabilities,
    "patches": json.loads(patches_json),
    "sha256": sha256_map,
}

for _ in range(5):
    encoded = (json.dumps(manifest, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    total = pre_manifest_bytes + len(encoded)
    if manifest["raw_bytes"] == total:
        break
    manifest["raw_bytes"] = total

manifest_path.write_bytes(encoded)
PY

# ── 6. Build complete source archive (vendor/qemu + virglrenderer + ubuntu-sources/) ──
say "Staging corresponding source package $SRC_NAME"

mkdir -p "$SRC_DIR/vendor-qemu" "$SRC_DIR/virglrenderer" "$SRC_DIR/packaging"
if [[ -e "$QEMU_REPO_DIR/.git" ]]; then
  git -C "$QEMU_REPO_DIR" archive --format=tar "$VENDOR_QEMU_COMMIT" | tar -xf - -C "$SRC_DIR/vendor-qemu"
else
  git -C "$REPO_DIR" archive --format=tar "$FULL_COMMIT:vendor/qemu" | tar -xf - -C "$SRC_DIR/vendor-qemu"
fi

if [[ -d "$QEMU_REPO_DIR/subprojects" ]]; then
  mkdir -p "$SRC_DIR/vendor-qemu/subprojects"
  for sub in "$QEMU_REPO_DIR/subprojects"/*; do
    [[ -d "$sub" ]] || continue
    sub_name="$(basename "$sub")"
    [[ "$sub_name" == "packagecache" ]] && continue
    if [[ ! -d "$SRC_DIR/vendor-qemu/subprojects/$sub_name" ]]; then
      cp -rL "$sub" "$SRC_DIR/vendor-qemu/subprojects/"
    fi
  done
fi

git -C "$VIRGL_REPO" archive --format=tar "$VIRGL_COMMIT" | tar -xf - -C "$SRC_DIR/virglrenderer"
cp -rL "$PACKAGING_DIR" "$SRC_DIR/packaging/linux-virtio"
cp -L "$BUNDLE_DIR/NOTICE.md" "$SRC_DIR/NOTICE.md"
cp -L "$BUNDLE_DIR/LINUX-PACKAGES.txt" "$SRC_DIR/LINUX-PACKAGES.txt"

UBUNTU_SRC_DIR="$SRC_DIR/ubuntu-sources"
mkdir -p "$UBUNTU_SRC_DIR"
if ((${#COPYLEFT_SRC_PKGS[@]} > 0)); then
  say "Downloading ${#COPYLEFT_SRC_PKGS[@]} copyleft Ubuntu source packages into ubuntu-sources/"
  for spkg in $(printf '%s\n' "${!COPYLEFT_SRC_PKGS[@]}" | sort); do
    sver="${COPYLEFT_SRC_PKGS[$spkg]}"
    pkg_dst="$UBUNTU_SRC_DIR/$spkg"
    mkdir -p "$pkg_dst"
    (
      cd "$pkg_dst"
      apt-get source --download-only "${spkg}=${sver}" >/dev/null 2>&1 || \
        apt-get source --download-only "$spkg" >/dev/null
    ) || die "apt-get source --download-only failed for copyleft package $spkg ($sver) — ensure deb-src is enabled in /etc/apt/sources.list"
    dsc_found="$(find "$pkg_dst" -maxdepth 1 -type f -name '*.dsc' | head -n 1 || true)"
    [[ -n "$dsc_found" ]] || die "apt-get source downloaded no .dsc for copyleft package $spkg"
  done
fi

cat > "$SRC_DIR/REBUILD.md" <<EOF
# Rebuilding $BUNDLE_NAME

- **QEMU tree**: $UPSTREAM_URL (\`vendor/qemu\`) @ \`$FULL_COMMIT\`
- **virglrenderer**: https://gitlab.freedesktop.org/virgl/virglrenderer @ \`$VIRGL_COMMIT\`
- **Build environment**: Ubuntu 22.04 LTS x86-64 (glibc 2.35)

## Steps

1. Build \`virglrenderer/\`:
   \`\`\`bash
   meson setup builddir --prefix=/usr/local --libdir=lib --buildtype=release -Dvenus=true -Dtests=false
   ninja -C builddir install
   ldconfig
   \`\`\`
2. Configure and build \`vendor-qemu/\`:
   \`\`\`bash
   mkdir build && cd build
   PKG_CONFIG_PATH=/usr/local/lib/pkgconfig ../vendor-qemu/configure \\
     --target-list=x86_64-softmmu --prefix=/qemu-virtio -Dqemu_suffix= \\
     --disable-reims-vgpu --enable-kvm --enable-opengl --enable-virglrenderer \\
     --enable-sdl --disable-gtk --enable-pa --enable-alsa --enable-slirp \\
     --enable-spice-protocol --enable-libusb --enable-usb-redir \\
     --enable-linux-aio --enable-tools --disable-docs --disable-tests --disable-werror
   ninja
   DESTDIR=/work/qemu-stage ninja install
   \`\`\`
3. Package with \`packaging/linux-virtio/scripts/pack-linux-virtio.sh\`.
EOF

# ── 7. Compress archives & write SHA256SUMS.txt ──────────────────────────────
pack_tar_zst() {
  local parent="$1" folder="$2" out_archive="$3" level="$4"
  rm -f "$out_archive"
  tar --sort=name -cf - -C "$parent" "$folder" | zstd -T0 "-$level" -q -f -o "$out_archive"
  chmod 0644 "$out_archive"
}

RUNTIME_ARCHIVE="$OUT_DIR/$BUNDLE_NAME.tar.zst"
SRC_ARCHIVE="$OUT_DIR/$SRC_NAME.tar.zst"
SYMBOLS_ARCHIVE="$OUT_DIR/$SYMBOLS_NAME.tar.zst"

say "Compressing $BUNDLE_NAME.tar.zst"
pack_tar_zst "$STAGE_ROOT" "$BUNDLE_NAME" "$RUNTIME_ARCHIVE" "$ZSTD_LEVEL"

say "Compressing $SRC_NAME.tar.zst"
pack_tar_zst "$STAGE_ROOT" "$SRC_NAME" "$SRC_ARCHIVE" 6

say "Compressing $SYMBOLS_NAME.tar.zst"
pack_tar_zst "$STAGE_ROOT" "$SYMBOLS_NAME" "$SYMBOLS_ARCHIVE" "$ZSTD_LEVEL"

(
  cd "$OUT_DIR"
  sha256sum \
    "$BUNDLE_NAME.tar.zst" \
    "$SRC_NAME.tar.zst" \
    "$SYMBOLS_NAME.tar.zst" > SHA256SUMS.txt
)

rm -rf "$STAGE_ROOT"

say "Done! Packed Linux x86-64 qemu-virtio runtime assets in $OUT_DIR:"
ls -lh "$RUNTIME_ARCHIVE" "$SRC_ARCHIVE" "$SYMBOLS_ARCHIVE" "$OUT_DIR/SHA256SUMS.txt"
