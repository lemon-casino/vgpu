#!/usr/bin/env bash
#
# Pack a portable reims-vgpu runtime for Linux x86-64 (KVM), detached debug
# symbols, complete corresponding source archive (including Debian/Ubuntu source
# packages for every bundled copyleft shared library), and SHA256SUMS.txt.
#
# Designed to run inside an ubuntu:22.04 (glibc 2.35) build container after
# reims-vgpu (cargo xtask dist), vendor/qemu, reims-ctl, and reims-util are built.
#
# Outputs in --out-dir:
#   reims-runtime-linux-x64-<id>.tar.zst      portable runtime bundle
#   reims-runtime-linux-src-<id>.tar.zst      upstream git trees + subprojects + ubuntu-sources/
#   reims-runtime-linux-symbols-<id>.tar.zst  detached .debug symbols
#   SHA256SUMS.txt                            SHA-256 sums for all 3 archives
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACKAGING_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DEFAULT_REPO="$(cd "$PACKAGING_DIR/../.." && pwd)"

REIMS_REPO="$DEFAULT_REPO"
QEMU_DIR=""
CARGO_HOME_DIR="${CARGO_HOME:-$HOME/.cargo}"
CARGO_BIN_DIR=""
UTIL_REPO=""
M2V_REPO=""
OUT_DIR=""
TEMP_ROOT=""
RELEASE_ID=""
CHANNEL="alpha"
UPSTREAM_REPO=""
SUSPEND_COMPAT_ID=""
PACKAGING_COMMIT=""
ZSTD_LEVEL=15

usage() {
  cat <<'EOF'
Usage: pack-linux-runtime.sh [options]

Required:
  --qemu-dir DIR           Installed/staged QEMU root (containing bin/qemu-system-x86_64)
  --out-dir DIR            Output directory for .tar.zst archives and SHA256SUMS.txt

Optional:
  --reims-repo DIR         reims-vgpu checkout directory (default: repo root)
  --cargo-home DIR         Cargo home directory (default: $CARGO_HOME or ~/.cargo)
  --cargo-bin DIR          Directory containing built reims-ctl and reims-util
  --util-repo DIR          Clean git checkout of reims-util at pinned REV
  --m2v-repo DIR           Clean git checkout of metal2vulkan at pinned rev
  --temp-root DIR          Scratch directory for staging (default: <out-dir>/.stage-tmp)
  --release-id ID          Release identifier (default: 7-char HEAD commit SHA)
  --channel CHANNEL        alpha or stable (default: alpha)
  --upstream-repo URL      Upstream repository URL or owner/repo
  --suspend-compat-id ID   Optional suspend compatibility family ID
  --packaging-commit SHA   Optional 40-char packaging commit SHA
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
    --reims-repo) REIMS_REPO="$2"; shift 2 ;;
    --qemu-dir) QEMU_DIR="$2"; shift 2 ;;
    --cargo-home) CARGO_HOME_DIR="$2"; shift 2 ;;
    --cargo-bin) CARGO_BIN_DIR="$2"; shift 2 ;;
    --util-repo) UTIL_REPO="$2"; shift 2 ;;
    --m2v-repo) M2V_REPO="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --temp-root) TEMP_ROOT="$2"; shift 2 ;;
    --release-id) RELEASE_ID="$2"; shift 2 ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    --upstream-repo) UPSTREAM_REPO="$2"; shift 2 ;;
    --suspend-compat-id) SUSPEND_COMPAT_ID="$2"; shift 2 ;;
    --packaging-commit) PACKAGING_COMMIT="$2"; shift 2 ;;
    --zstd-level) ZSTD_LEVEL="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[[ -n "$QEMU_DIR" ]] || die "--qemu-dir is required"
[[ -n "$OUT_DIR" ]] || die "--out-dir is required"
[[ "$CHANNEL" == "alpha" || "$CHANNEL" == "stable" ]] || die "--channel must be alpha or stable (got: $CHANNEL)"

for tool in git tar zstd objcopy strip patchelf ldd dpkg dpkg-query apt-get python3 sha256sum find; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found on PATH: $tool"
done

REIMS_REPO="$(cd "$REIMS_REPO" && pwd)"
QEMU_DIR="$(cd "$QEMU_DIR" && pwd -P)"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

if [[ -z "$CARGO_BIN_DIR" ]]; then
  CARGO_BIN_DIR="$CARGO_HOME_DIR/bin"
fi
if [[ -z "$TEMP_ROOT" ]]; then
  TEMP_ROOT="$OUT_DIR/.stage-tmp"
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

# Locate required binaries.
CTL_BIN="$CARGO_BIN_DIR/reims-ctl"
UTIL_BIN="$CARGO_BIN_DIR/reims-util"
QEMU_SYS_BIN=""
if [[ -x "$QEMU_DIR/bin/qemu-system-x86_64" ]]; then
  QEMU_ROOT="$QEMU_DIR"
  QEMU_SYS_BIN="$QEMU_DIR/bin/qemu-system-x86_64"
else
  found_qemu="$(find "$QEMU_DIR" -type f -path '*/bin/qemu-system-x86_64' | head -n 1 || true)"
  [[ -n "$found_qemu" ]] || die "qemu-system-x86_64 not found under $QEMU_DIR"
  QEMU_SYS_BIN="$found_qemu"
  QEMU_ROOT="$(cd "$(dirname "$found_qemu")/.." && pwd -P)"
fi

QEMU_IMG_BIN="$QEMU_ROOT/bin/qemu-img"
if [[ ! -x "$QEMU_IMG_BIN" ]]; then
  found_img="$(find "$QEMU_DIR" -type f -name 'qemu-img' -perm -u+x | head -n 1 || true)"
  [[ -n "$found_img" ]] || die "qemu-img not found alongside qemu-system-x86_64 under $QEMU_DIR (configure QEMU with --enable-tools)"
  QEMU_IMG_BIN="$found_img"
fi

HELPER_BIN=""
if [[ -x "$QEMU_ROOT/bin/reims-vgpu-compile" ]]; then
  HELPER_BIN="$QEMU_ROOT/bin/reims-vgpu-compile"
elif [[ -x "$REIMS_REPO/target/dist-vulkan/bin/reims-vgpu-compile" ]]; then
  HELPER_BIN="$REIMS_REPO/target/dist-vulkan/bin/reims-vgpu-compile"
elif [[ -n "${CARGO_TARGET_DIR:-}" && -x "$CARGO_TARGET_DIR/dist-vulkan/bin/reims-vgpu-compile" ]]; then
  HELPER_BIN="$CARGO_TARGET_DIR/dist-vulkan/bin/reims-vgpu-compile"
fi

for req_bin in "$CTL_BIN" "$UTIL_BIN" "$QEMU_SYS_BIN" "$QEMU_IMG_BIN"; do
  [[ -x "$req_bin" ]] || die "required executable missing or not executable: $req_bin"
done
[[ -n "$HELPER_BIN" && -x "$HELPER_BIN" ]] || die "reims-vgpu-compile helper binary not found (run cargo xtask dist --platform vulkan)"

# ── 1. Provenance & pinned dependency commits ────────────────────────────────
SHORT_COMMIT="$(git -C "$REIMS_REPO" rev-parse --short=7 HEAD)"
FULL_COMMIT="$(git -C "$REIMS_REPO" rev-parse HEAD)"
ID="${RELEASE_ID:-$SHORT_COMMIT}"
[[ "$ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{1,63}$ ]] || die "invalid release ID: $ID"

if [[ -n "$SUSPEND_COMPAT_ID" && ! "$ID" =~ ^${SUSPEND_COMPAT_ID}(-p[1-9][0-9]*)?$ ]]; then
  die "suspend compatibility ID $SUSPEND_COMPAT_ID does not match release ID $ID"
fi

if [[ -n "$UPSTREAM_REPO" ]]; then
  REIMS_SOURCE="$(normalize_github_url "$UPSTREAM_REPO" "lemon-casino/vgpu")"
else
  origin_url="$(git -C "$REIMS_REPO" config --get remote.origin.url 2>/dev/null || true)"
  REIMS_SOURCE="$(normalize_github_url "$origin_url" "lemon-casino/vgpu")"
fi

QEMU_REPO_DIR="$REIMS_REPO/vendor/qemu"
if [[ -e "$QEMU_REPO_DIR/.git" ]]; then
  VENDOR_QEMU_COMMIT="$(git -C "$QEMU_REPO_DIR" rev-parse HEAD)"
  qemu_sub_url="$(git -C "$REIMS_REPO" config --file .gitmodules --get submodule.vendor/qemu.url 2>/dev/null || true)"
  VENDOR_QEMU_SOURCE="$(normalize_github_url "$qemu_sub_url" "steelbrain/qemu-reims-vgpu")"
else
  [[ -f "$QEMU_REPO_DIR/configure" ]] || die "vendored vendor/qemu/configure is missing: $QEMU_REPO_DIR"
  VENDOR_QEMU_COMMIT="$FULL_COMMIT"
  VENDOR_QEMU_SOURCE="$REIMS_SOURCE"
fi

# Parse reims-util and metal2vulkan pins directly from the authoritative files.
readarray -t PINS < <(python3 - "$REIMS_REPO" <<'PY'
import pathlib, re, sys

root = pathlib.Path(sys.argv[1])
gh = r"https://github\.com/[\w.-]+/[\w.-]+"

util_rs = (root / "crates/reims-ctl/src/reims_util.rs").read_text(encoding="utf-8")
u_url = re.search(rf'pub const REPO: &str = "({gh})";', util_rs)
u_rev = re.search(r'pub const REV: &str = "([0-9a-f]{40})";', util_rs)
if not u_url or not u_rev:
    sys.exit("reims-util REPO or REV missing in crates/reims-ctl/src/reims_util.rs")

cargo_toml = (root / "Cargo.toml").read_text(encoding="utf-8")
metals = []
for crate in ("metal2vulkan", "metal2vulkan-runtime"):
    m = re.search(rf"(?m)^{re.escape(crate)}\s*=\s*\{{([^}}]+)\}}", cargo_toml)
    if not m:
        sys.exit(f"{crate} entry missing in Cargo.toml")
    body = m.group(1)
    url_m = re.search(rf'git\s*=\s*"({gh})(?:\.git)?"', body)
    rev_m = re.search(r'rev\s*=\s*"([0-9a-f]{40})"', body)
    if not url_m:
        sys.exit(f"{crate} git URL missing in Cargo.toml")
    url = url_m.group(1)
    rev = rev_m.group(1) if rev_m else ""
    if not rev and (root / "Cargo.lock").is_file():
        lock = (root / "Cargo.lock").read_text(encoding="utf-8")
        lm = re.search(rf'(?m)^source = "git\+{re.escape(url)}(?:\.git)?\?rev=([0-9a-f]{{40}})#[0-9a-f]{{40}}"', lock)
        if lm:
            rev = lm.group(1)
    if not rev:
        sys.exit(f"{crate} commit rev missing in Cargo.toml and Cargo.lock")
    metals.append((url, rev))

if metals[0] != metals[1]:
    sys.exit("metal2vulkan and metal2vulkan-runtime pins differ")

print(u_url.group(1))
print(u_rev.group(1))
print(metals[0][0])
print(metals[0][1])
PY
)
UTIL_SOURCE_URL="${PINS[0]}"
UTIL_COMMIT="${PINS[1]}"
M2V_SOURCE_URL="${PINS[2]}"
M2V_COMMIT="${PINS[3]}"

find_cargo_checkout() {
  local prefix="$1" rev="$2"
  local checkouts="$CARGO_HOME_DIR/git/checkouts"
  [[ -d "$checkouts" ]] || return 1
  local cand
  for cand in "$checkouts/${prefix}"-*/*; do
    [[ -d "$cand" ]] || continue
    if [[ "$(git -C "$cand" rev-parse HEAD 2>/dev/null || true)" == "$rev" ]]; then
      printf '%s' "$cand"
      return 0
    fi
  done
  return 1
}

if [[ -n "$UTIL_REPO" ]]; then
  UTIL_TREE="$(cd "$UTIL_REPO" && pwd)"
else
  UTIL_TREE="$(find_cargo_checkout "reims-util" "$UTIL_COMMIT" || true)"
fi
[[ -n "$UTIL_TREE" && -d "$UTIL_TREE" ]] || die "reims-util checkout at $UTIL_COMMIT not found (pass --util-repo)"
[[ "$(git -C "$UTIL_TREE" rev-parse HEAD)" == "$UTIL_COMMIT" ]] || die "reims-util checkout HEAD does not match $UTIL_COMMIT"

if [[ -n "$M2V_REPO" ]]; then
  M2V_TREE="$(cd "$M2V_REPO" && pwd)"
else
  M2V_TREE="$(find_cargo_checkout "metal2vulkan" "$M2V_COMMIT" || true)"
fi
[[ -n "$M2V_TREE" && -d "$M2V_TREE" ]] || die "metal2vulkan checkout at $M2V_COMMIT not found (pass --m2v-repo)"
[[ "$(git -C "$M2V_TREE" rev-parse HEAD)" == "$M2V_COMMIT" ]] || die "metal2vulkan checkout HEAD does not match $M2V_COMMIT"

QEMU_VERSION_LINE="$("$QEMU_SYS_BIN" --version | head -n 1 | tr -d '\r')"
UTIL_VERSION_LINE="$("$UTIL_BIN" --version | head -n 1 | tr -d '\r')"

# ── 2. Stage runtime bundle and detached debug symbols ───────────────────────
BUNDLE_NAME="reims-runtime-linux-x64-$ID"
SRC_NAME="reims-runtime-linux-src-$ID"
SYMBOLS_NAME="reims-runtime-linux-symbols-$ID"

STAGE_ROOT="$TEMP_ROOT/pack-linux-runtime-$ID"
rm -rf "$STAGE_ROOT"
BUNDLE_DIR="$STAGE_ROOT/$BUNDLE_NAME"
SYMBOLS_DIR="$STAGE_ROOT/$SYMBOLS_NAME"
SRC_DIR="$STAGE_ROOT/$SRC_NAME"

mkdir -p "$BUNDLE_DIR/bin" "$BUNDLE_DIR/qemu/bin" "$BUNDLE_DIR/qemu/lib" \
  "$BUNDLE_DIR/qemu/share" "$BUNDLE_DIR/licenses" "$SYMBOLS_DIR" "$SRC_DIR"

say "Staging $BUNDLE_NAME ($CHANNEL)"

# Locate QEMU share data directory (handles both -Dqemu_suffix="" -> share/ and default -> share/qemu/).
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

# Copy firmware & share files dereferencing all symlinks (-rL) so the archive contains regular files only.
cp -rL "$SHARE_SRC"/. "$BUNDLE_DIR/qemu/share/"
rm -rf "$BUNDLE_DIR/qemu/share/applications" "$BUNDLE_DIR/qemu/share/icons" "$BUNDLE_DIR/qemu/share/doc"

# Drop unused non-x86 EDK2 firmware images to match Windows portable runtime layout.
find "$BUNDLE_DIR/qemu/share" -type f \( \
  -regextype posix-extended \
  -regex '.*/edk2-(arm|aarch64|riscv64|loongarch64)-(code|vars)\.fd$' -o \
  -regex '.*/[0-9]+-edk2-(arm|aarch64|riscv64|loongarch64)\.json$' \
\) -delete

[[ -f "$BUNDLE_DIR/qemu/share/edk2-x86_64-code.fd" ]] || die "missing qemu/share/edk2-x86_64-code.fd after staging share/"
[[ -f "$BUNDLE_DIR/qemu/share/bios-256k.bin" ]] || die "missing qemu/share/bios-256k.bin after staging share/"

# If QEMU was configured with default qemu_suffix='qemu' (../share/qemu), mirror regular files
# into qemu/share/qemu/ as well (zero symlinks) so QEMU's built-in relocated datadir works without -L.
if ((NEEDS_SUBDIR_MIRROR == 1)) && [[ ! -f "$BUNDLE_DIR/qemu/share/qemu/bios-256k.bin" ]]; then
  tmp_share_mirror="$STAGE_ROOT/share-mirror"
  mkdir -p "$tmp_share_mirror"
  cp -rL "$BUNDLE_DIR/qemu/share"/. "$tmp_share_mirror/"
  mkdir -p "$BUNDLE_DIR/qemu/share/qemu"
  cp -rL "$tmp_share_mirror"/. "$BUNDLE_DIR/qemu/share/qemu/"
  rm -rf "$tmp_share_mirror"
fi

# Stage binaries into a working dir, apply patchelf RPATH first, then split .debug symbols.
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

stage_and_split_elf "$CTL_BIN"      "bin/reims-ctl"               ""
stage_and_split_elf "$UTIL_BIN"     "bin/reims-util"              ""
stage_and_split_elf "$QEMU_SYS_BIN" "qemu/bin/qemu-system-x86_64" '$ORIGIN/../lib'
stage_and_split_elf "$QEMU_IMG_BIN" "qemu/bin/qemu-img"           '$ORIGIN/../lib'
stage_and_split_elf "$HELPER_BIN"   "qemu/bin/reims-vgpu-compile" '$ORIGIN/../lib'

# ── 3. Bundle non-core / non-driver shared libraries into qemu/lib/ ──────────
# Host glibc, C/C++ runtime, GPU/Vulkan/GL/DRM/VA-API/CUDA drivers, X11/Wayland,
# PipeWire/PulseAudio/ALSA, D-Bus/systemd/udev, GLib, GTK3/Pango/Cairo/Fontconfig,
# and zlib come from the host Linux distribution so native GPU/display/audio
# drivers load without ABI conflicts.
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
  done < <(ldd "$target" 2>/dev/null || true)
}

BFS_QUEUE=(
  "$BUNDLE_DIR/qemu/bin/qemu-system-x86_64"
  "$BUNDLE_DIR/qemu/bin/qemu-img"
  "$BUNDLE_DIR/qemu/bin/reims-vgpu-compile"
)
for seed in "${BFS_QUEUE[@]}"; do
  record_ldd_paths "$seed"
done

declare -A SEEN_ELF=()
declare -A BUNDLED_ORIGIN_PATH=()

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
      # Strip trailing ": /path" and Handle dpkg diversion lines if any.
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
declare -A USED_SRC_PKGS=()
declare -A COPYLEFT_SRC_PKGS=()
PKG_TABLE_LINES=()

for so_path in "${SO_FILES[@]}"; do
  [[ -f "$so_path" ]] || continue
  so_name="$(basename "$so_path")"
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
  USED_SRC_PKGS["$src_pkg"]="$src_ver"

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
  printf '# Shared libraries bundled in qemu/lib and their owning Ubuntu 22.04 packages\n'
  printf '# (dpkg -S on the build container, %s).\n#\n' "$(date -u +%Y-%m-%d)"
  printf '# Copyleft (GPL / LGPL / MPL) Debian/Ubuntu source packages (.dsc + .orig.tar.* + .debian.tar.*)\n'
  printf '# are shipped inside %s.tar.zst under ubuntu-sources/.\n' "$SRC_NAME"
  printf '# Per-package copyright and license files are bundled under licenses/ubuntu/<package>/copyright.\n\n'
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

# Copy repository licenses & NOTICE.md.
cp -L "$PACKAGING_DIR/NOTICE.md" "$BUNDLE_DIR/NOTICE.md"
[[ -f "$REIMS_REPO/LICENSE" ]] && cp -L "$REIMS_REPO/LICENSE" "$BUNDLE_DIR/licenses/reims-vgpu-LICENSE.txt"
[[ -f "$QEMU_REPO_DIR/COPYING" ]] && cp -L "$QEMU_REPO_DIR/COPYING" "$BUNDLE_DIR/licenses/qemu-COPYING.txt"
[[ -f "$QEMU_REPO_DIR/COPYING.LIB" ]] && cp -L "$QEMU_REPO_DIR/COPYING.LIB" "$BUNDLE_DIR/licenses/qemu-COPYING.LIB.txt"
if [[ -d "$REIMS_REPO/LICENSES" ]]; then
  cp -rL "$REIMS_REPO/LICENSES"/. "$BUNDLE_DIR/licenses/"
fi
for extra_entry in "reims-util:$UTIL_TREE" "metal2vulkan:$M2V_TREE"; do
  extra_name="${extra_entry%%:*}"
  extra_tree="${extra_entry#*:}"
  for lf in LICENSE LICENSE.txt LICENSE.md COPYING COPYING.LIB; do
    if [[ -f "$extra_tree/$lf" ]]; then
      cp -L "$extra_tree/$lf" "$BUNDLE_DIR/licenses/${extra_name}-${lf}"
    fi
  done
  if [[ -d "$extra_tree/LICENSES" ]]; then
    cp -rL "$extra_tree/LICENSES"/. "$BUNDLE_DIR/licenses/"
  fi
done

# Collect optional Linux patches if any exist under packaging/linux-runtime/patches/.
PATCHES_JSON="[]"
if [[ -d "$PACKAGING_DIR/patches" ]]; then
  shopt -s nullglob
  patch_files=("$PACKAGING_DIR/patches"/*.patch)
  shopt -u nullglob
  if ((${#patch_files[@]} > 0)); then
    mkdir -p "$BUNDLE_DIR/patches" "$SRC_DIR/patches"
    for pf in "${patch_files[@]}"; do
      cp -L "$pf" "$BUNDLE_DIR/patches/"
      cp -L "$pf" "$SRC_DIR/patches/"
    done
    PATCHES_JSON="$(python3 - "${patch_files[@]}" <<'PY'
import hashlib, json, pathlib, sys
items = []
for raw in sys.argv[1:]:
    p = pathlib.Path(raw)
    items.append({
        "name": p.name,
        "target": "reims-vgpu",
        "sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
    })
print(json.dumps(items))
PY
)"
  fi
fi

# Verify zero symlinks exist anywhere in the runtime bundle before hashing!
symlink_hits="$(find "$BUNDLE_DIR" -type l || true)"
[[ -z "$symlink_hits" ]] || die "symlinks are forbidden in portable runtime bundle, found:\n$symlink_hits"

# ── 5. Build manifest.json (Schema Version 2) via Python 3 json.dump ─────────
BUILT_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
DLL_COUNT="${#SO_FILES[@]}"

python3 - "$BUNDLE_DIR" "$ID" "$FULL_COMMIT" "$VENDOR_QEMU_COMMIT" "$UTIL_COMMIT" "$M2V_COMMIT" \
  "$REIMS_SOURCE" "$VENDOR_QEMU_SOURCE" "$UTIL_SOURCE_URL" "$M2V_SOURCE_URL" \
  "$QEMU_VERSION_LINE" "$UTIL_VERSION_LINE" "$BUILT_AT" "$CHANNEL" \
  "$SRC_NAME.tar.zst" "$SYMBOLS_NAME.tar.zst" "$DLL_COUNT" "$PATCHES_JSON" \
  "$SUSPEND_COMPAT_ID" "$PACKAGING_COMMIT" <<'PY'
import hashlib
import json
import os
import pathlib
import sys

(
    bundle_dir_s,
    release_id,
    full_commit,
    vendor_qemu_commit,
    util_commit,
    m2v_commit,
    reims_source,
    vendor_qemu_source,
    util_source,
    m2v_source,
    qemu_version,
    util_version,
    built_at,
    channel,
    source_pkg,
    symbols_pkg,
    dll_count_s,
    patches_json,
    suspend_compat_id,
    packaging_commit,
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
    "client-window-close",
    "vm-suspend",
    "display-fixed-mode",
    "window-aspect-lock",
    "window-file-drop",
    "window-text-drop",
    "window-release-shortcut",
    "nested-virt-nonfatal",
    "linux-kvm",
    "linux-native-aio",
]

manifest = {
    "schema_version": 2,
    "name": "reims-vgpu-portable-runtime",
    "platform": "linux-x86_64",
    "kind": "reims-vgpu",
    "runtime_api": "1.0.0",
    "origin": "official",
    "publisher": "Lemon-UNR",
    "license": "GPL-2.0-only AND LGPL-2.1-or-later AND MIT AND Apache-2.0",
    "upstream_repo": reims_source,
    "commit": release_id,
    "full_commit": full_commit,
    "vendor_qemu_repo": vendor_qemu_source,
    "vendor_qemu_commit": vendor_qemu_commit,
    "util_repo": util_source,
    "util_commit": util_commit,
    "metal2vulkan_repo": m2v_source,
    "metal2vulkan_commit": m2v_commit,
    "patches": json.loads(patches_json),
    "capabilities": capabilities,
    "channel": channel,
    "source_package": source_pkg,
    "symbols_package": symbols_pkg,
    "qemu_version": qemu_version,
    "util_version": util_version,
    "built_at": built_at,
    "file_count": len(files) + 1,
    "dll_count": int(dll_count_s),
    "raw_bytes": pre_manifest_bytes,
    "sha256": sha256_map,
}
if suspend_compat_id:
    manifest["suspend_compat_id"] = suspend_compat_id
if packaging_commit:
    manifest["packaging_commit"] = packaging_commit

# Fixed-point serialization so raw_bytes includes manifest.json's exact byte size.
for _ in range(5):
    encoded = (json.dumps(manifest, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    total = pre_manifest_bytes + len(encoded)
    if manifest["raw_bytes"] == total:
        break
    manifest["raw_bytes"] = total

manifest_path.write_bytes(encoded)
PY

# ── 6. Build complete source archive (upstream git trees + ubuntu-sources/) ──
say "Staging corresponding source package $SRC_NAME"

export_git_tree() {
  local repo="$1" rev="$2" dest="$3"
  mkdir -p "$dest"
  git -C "$repo" archive --format=tar "$rev" | tar -xf - -C "$dest"
}

export_git_tree "$REIMS_REPO" "$FULL_COMMIT" "$SRC_DIR/reims-vgpu-$SHORT_COMMIT"
if [[ -e "$QEMU_REPO_DIR/.git" ]]; then
  export_git_tree "$QEMU_REPO_DIR" "$VENDOR_QEMU_COMMIT" "$SRC_DIR/reims-vgpu-$SHORT_COMMIT/vendor/qemu"
fi

# Include QEMU meson subprojects downloaded during configure (keycodemapdb, dtc, etc.).
if [[ -d "$QEMU_REPO_DIR/subprojects" ]]; then
  mkdir -p "$SRC_DIR/reims-vgpu-$SHORT_COMMIT/vendor/qemu/subprojects"
  for sub in "$QEMU_REPO_DIR/subprojects"/*; do
    [[ -d "$sub" ]] || continue
    sub_name="$(basename "$sub")"
    [[ "$sub_name" == "packagecache" ]] && continue
    if [[ ! -d "$SRC_DIR/reims-vgpu-$SHORT_COMMIT/vendor/qemu/subprojects/$sub_name" ]]; then
      cp -rL "$sub" "$SRC_DIR/reims-vgpu-$SHORT_COMMIT/vendor/qemu/subprojects/"
    fi
  done
fi

export_git_tree "$UTIL_TREE" "$UTIL_COMMIT" "$SRC_DIR/reims-util-${UTIL_COMMIT:0:7}"
export_git_tree "$M2V_TREE"  "$M2V_COMMIT"  "$SRC_DIR/metal2vulkan-${M2V_COMMIT:0:7}"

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

cat > "$SRC_DIR/README.md" <<EOF
# Source for $BUNDLE_NAME

Complete corresponding source code for \`$BUNDLE_NAME.tar.zst\`.

| Directory | Source repository | Commit |
| :-- | :-- | :-- |
| \`reims-vgpu-$SHORT_COMMIT/\` | $REIMS_SOURCE | \`$FULL_COMMIT\` |
| \`reims-vgpu-$SHORT_COMMIT/vendor/qemu/\` | $VENDOR_QEMU_SOURCE | \`$VENDOR_QEMU_COMMIT\` |
| \`reims-util-${UTIL_COMMIT:0:7}/\` | $UTIL_SOURCE_URL | \`$UTIL_COMMIT\` |
| \`metal2vulkan-${M2V_COMMIT:0:7}/\` | $M2V_SOURCE_URL | \`$M2V_COMMIT\` |
| \`ubuntu-sources/\` | Ubuntu 22.04 LTS (\`apt-get source\`) | Exact \`.dsc\` + \`.orig.tar.*\` + \`.debian.tar.*\` for bundled copyleft \`.so\` packages |

## Rebuilding on Ubuntu 22.04 LTS (x86-64)

1. Point Cargo at the bundled \`metal2vulkan-${M2V_COMMIT:0:7}\` checkout via \`.cargo/config.toml\`.
2. Build \`reims-vgpu\` dist artifacts: \`cargo xtask dist --platform vulkan\`.
3. Configure and build \`vendor/qemu\` with \`PKG_CONFIG_PATH=<target>/dist-vulkan/lib/pkgconfig\`, \`--target-list=x86_64-softmmu\`, \`-Dqemu_suffix=\`, \`--enable-reims-vgpu\`, \`--enable-kvm\`, \`--enable-linux-aio\`, \`--enable-tools\`.
4. Build \`crates/reims-ctl\` and \`reims-util-${UTIL_COMMIT:0:7}\` with \`cargo install --locked\`.
5. Run \`packaging/linux-runtime/scripts/pack-linux-runtime.sh\` to stage and package the portable archive.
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

say "Done! Packed Linux x86-64 reims-vgpu runtime assets in $OUT_DIR:"
ls -lh "$RUNTIME_ARCHIVE" "$SRC_ARCHIVE" "$SYMBOLS_ARCHIVE" "$OUT_DIR/SHA256SUMS.txt"
