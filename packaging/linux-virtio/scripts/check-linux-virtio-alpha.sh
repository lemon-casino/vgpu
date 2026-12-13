#!/usr/bin/env bash
#
# Alpha entry gate for the Linux x86-64 qemu-virtio portable runtime.
#
# Verifies:
#   1. All 3 .tar.zst archives + SHA256SUMS.txt exist and match SHA-256 sums.
#   2. Zero symlinks and zero hardlinks exist in the runtime archive.
#   3. manifest.json schema_version 2 fields, capabilities, file_count, raw_bytes,
#      and every single file's SHA-256 hash match the extracted bundle.
#   4. Detached debug symbols archive and compliant source archive
#      (vendor-qemu/, virglrenderer/, ubuntu-sources/) are valid.
#   5. ldd resolves libvirglrenderer.so* and every bundled qemu/lib/*.so*
#      specifically inside the extracted bundle's qemu/lib/ via $ORIGIN/../lib.
#   6. Clean-PATH smoke runs of qemu-system-x86_64 (-version, virtio-vga-gl with
#      venus/blob/hostmem, qemu-vdagent, sdl display) and qemu-img.
set -euo pipefail

OUT_DIR=""
RELEASE_ID=""
EXPECT_CHANNEL="alpha"
TEMP_ROOT=""

die() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'PASS  %s\n' "$*"
}

while (($# > 0)); do
  case "$1" in
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --release-id | --commit) RELEASE_ID="$2"; shift 2 ;;
    --expect-channel) EXPECT_CHANNEL="$2"; shift 2 ;;
    --temp-root) TEMP_ROOT="$2"; shift 2 ;;
    -h | --help)
      printf 'Usage: check-linux-virtio-alpha.sh --out-dir DIR --release-id ID [--expect-channel alpha] [--temp-root DIR]\n'
      exit 0
      ;;
    *) die "unknown option: $1" ;;
  esac
done

[[ -n "$OUT_DIR" ]] || die "--out-dir is required"
[[ -n "$RELEASE_ID" ]] || die "--release-id is required"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

if [[ -z "$TEMP_ROOT" ]]; then
  TEMP_ROOT="$OUT_DIR/.virtio-alpha-gate-tmp"
fi
mkdir -p "$TEMP_ROOT"
TEMP_ROOT="$(cd "$TEMP_ROOT" && pwd)"

BUNDLE_NAME="qemu-virtio-linux-x64-$RELEASE_ID"
SRC_NAME="qemu-virtio-linux-src-$RELEASE_ID"
SYMBOLS_NAME="qemu-virtio-linux-symbols-$RELEASE_ID"

RUNTIME_ARCHIVE="$OUT_DIR/$BUNDLE_NAME.tar.zst"
SRC_ARCHIVE="$OUT_DIR/$SRC_NAME.tar.zst"
SYMBOLS_ARCHIVE="$OUT_DIR/$SYMBOLS_NAME.tar.zst"
SUMS_FILE="$OUT_DIR/SHA256SUMS.txt"

# ── 1. Verify assets & SHA256SUMS.txt ────────────────────────────────────────
for f in "$RUNTIME_ARCHIVE" "$SRC_ARCHIVE" "$SYMBOLS_ARCHIVE" "$SUMS_FILE"; do
  [[ -s "$f" ]] || die "missing or empty release asset: $f"
done

for archive_base in "$BUNDLE_NAME.tar.zst" "$SRC_NAME.tar.zst" "$SYMBOLS_NAME.tar.zst"; do
  grep -Eq "^[0-9a-fA-F]{64}  ${archive_base}\$" "$SUMS_FILE" || \
    die "SHA256SUMS.txt missing entry for $archive_base"
done
(cd "$OUT_DIR" && sha256sum -c --strict SHA256SUMS.txt >/dev/null) || \
  die "SHA256SUMS.txt verification failed"
pass "all 3 .tar.zst archives + SHA256SUMS.txt present and verified"

# ── 2. Extract runtime & verify zero symlinks ────────────────────────────────
WORK="$TEMP_ROOT/gate-$BUNDLE_NAME-$$"
rm -rf "$WORK"
mkdir -p "$WORK/extract"
trap 'rm -rf "$WORK"' EXIT

bad_links="$(zstd -dc "$RUNTIME_ARCHIVE" | tar -tvf - | awk '/^[lh]/ { print }' || true)"
[[ -z "$bad_links" ]] || die "runtime tar.zst contains symlink/hardlink entries:\n$bad_links"

zstd -dc "$RUNTIME_ARCHIVE" | tar -xf - -C "$WORK/extract"
ROOT="$WORK/extract/$BUNDLE_NAME"
[[ -d "$ROOT" ]] || die "extracted archive missing top-level directory $BUNDLE_NAME"

fs_symlinks="$(find "$ROOT" -type l || true)"
[[ -z "$fs_symlinks" ]] || die "extracted runtime directory contains symlinks:\n$fs_symlinks"
pass "runtime archive extracted cleanly with zero symlinks"

# ── 3. Verify required files & manifest.json (schema 2 + all SHA-256s) ───────
for req in \
  "manifest.json" \
  "NOTICE.md" \
  "LINUX-PACKAGES.txt" \
  "licenses" \
  "qemu/bin/qemu-system-x86_64" \
  "qemu/bin/qemu-img" \
  "qemu/libexec/virgl_render_server" \
  "qemu/share/edk2-x86_64-code.fd" \
  "qemu/share/bios-256k.bin"
do
  [[ -e "$ROOT/$req" ]] || die "bundle missing required entry: $req"
done

shopt -s nullglob
virgl_libs=("$ROOT/qemu/lib"/libvirglrenderer.so*)
shopt -u nullglob
((${#virgl_libs[@]} > 0)) || die "bundle missing qemu/lib/libvirglrenderer.so*"

python3 - "$ROOT" "$RELEASE_ID" "$EXPECT_CHANNEL" "$SRC_NAME.tar.zst" "$SYMBOLS_NAME.tar.zst" <<'PY'
import hashlib
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
release_id, expect_channel, expect_src, expect_sym = sys.argv[2:]

m = json.loads((root / "manifest.json").read_text(encoding="utf-8"))

def check_eq(field, expected):
    got = m.get(field)
    if got != expected:
        sys.exit(f"manifest.{field} mismatch: expected {expected!r}, got {got!r}")

check_eq("schema_version", 2)
check_eq("kind", "qemu-virtio")
check_eq("platform", "linux-x86_64")
check_eq("runtime_api", "1.0.0")
check_eq("origin", "official")
check_eq("publisher", "Lemon-UNR")
check_eq("commit", release_id)
check_eq("channel", expect_channel)
check_eq("source_package", expect_src)
check_eq("symbols_package", expect_sym)

for non_empty in ("name", "full_commit", "vendor_qemu_commit", "virglrenderer_commit", "qemu_version", "built_at", "license"):
    if not str(m.get(non_empty, "")).strip():
        sys.exit(f"manifest.{non_empty} must be non-empty")

required_caps = {
    "virtio-gpu-venus",
    "virtio-gpu-virgl",
    "linux-kvm",
    "linux-native-aio",
}
got_caps = set(m.get("capabilities") or [])
missing_caps = sorted(required_caps - got_caps)
if missing_caps:
    sys.exit(f"manifest.capabilities missing required entries: {missing_caps}")

all_files = sorted(p for p in root.rglob("*") if p.is_file() and not p.is_symlink())
actual_count = len(all_files)
actual_bytes = sum(p.stat().st_size for p in all_files)
if m.get("file_count") != actual_count:
    sys.exit(f"manifest.file_count is {m.get('file_count')}, actual {actual_count}")
if m.get("raw_bytes") != actual_bytes:
    sys.exit(f"manifest.raw_bytes is {m.get('raw_bytes')}, actual {actual_bytes}")

lib_dir = root / "qemu/lib"
actual_so = len([p for p in lib_dir.glob("*.so*") if p.is_file()]) if lib_dir.is_dir() else 0
if m.get("dll_count") != actual_so:
    sys.exit(f"manifest.dll_count is {m.get('dll_count')}, actual {actual_so}")

sha_map = m.get("sha256")
if not isinstance(sha_map, dict) or not sha_map:
    sys.exit("manifest.sha256 map is missing or empty")

expected_rels = {
    p.relative_to(root).as_posix()
    for p in all_files
    if p.name != "manifest.json" or p.parent != root
}
mapped_rels = set(sha_map.keys())
if mapped_rels != expected_rels:
    extra = sorted(mapped_rels - expected_rels)[:5]
    unlisted = sorted(expected_rels - mapped_rels)[:5]
    sys.exit(f"manifest.sha256 key mismatch (extra={extra}, unlisted={unlisted})")

for rel in sorted(expected_rels):
    digest = hashlib.sha256((root / rel).read_bytes()).hexdigest()
    if digest != sha_map[rel].lower():
        sys.exit(f"SHA-256 mismatch for {rel}: manifest={sha_map[rel]}, actual={digest}")
PY
pass "manifest.json schema_version 2, provenance, capabilities, and all file SHA-256s verified"

# ── 4. Verify symbols & source archives ──────────────────────────────────────
sym_members="$(zstd -dc "$SYMBOLS_ARCHIVE" | tar -tf -)"
for rel_dbg in \
  "$SYMBOLS_NAME/qemu/bin/qemu-system-x86_64.debug" \
  "$SYMBOLS_NAME/qemu/bin/qemu-img.debug" \
  "$SYMBOLS_NAME/qemu/libexec/virgl_render_server.debug"
do
  grep -Fxq "$rel_dbg" <<<"$sym_members" || die "symbols archive missing $rel_dbg"
done
grep -Eq "^${SYMBOLS_NAME}/qemu/lib/libvirglrenderer\.so.*\.debug\$" <<<"$sym_members" || \
  die "symbols archive missing libvirglrenderer .debug file"
pass "symbols archive contains all detached .debug files"

src_members="$(zstd -dc "$SRC_ARCHIVE" | tar -tf -)"
for req_src in \
  "$SRC_NAME/NOTICE.md" \
  "$SRC_NAME/LINUX-PACKAGES.txt" \
  "$SRC_NAME/REBUILD.md" \
  "$SRC_NAME/vendor-qemu/configure" \
  "$SRC_NAME/virglrenderer/meson.build"
do
  grep -Fxq "$req_src" <<<"$src_members" || die "source archive missing $req_src"
done
grep -Eq "^${SRC_NAME}/ubuntu-sources/" <<<"$src_members" || die "source archive missing ubuntu-sources/ directory"
pass "source archive is valid and contains vendor-qemu + virglrenderer + ubuntu-sources/"

# ── 5. Verify libvirglrenderer & bundled .so resolution via ldd ──────────────
for elf in "$ROOT/qemu/bin/qemu-system-x86_64" "$ROOT/qemu/bin/qemu-img" "$ROOT/qemu/libexec/virgl_render_server"; do
  ldd_out="$(env -u LD_LIBRARY_PATH ldd "$elf")"
  if grep -Fq "not found" <<<"$ldd_out"; then
    die "missing shared library dependency in $(basename "$elf"):\n$ldd_out"
  fi
done

server_ldd="$(env -u LD_LIBRARY_PATH ldd "$ROOT/qemu/libexec/virgl_render_server")"
if grep -Fq "libvirglrenderer.so" <<<"$server_ldd"; then
  if ! grep -Fq "$ROOT/qemu/lib/libvirglrenderer.so" <<<"$server_ldd" && \
     ! grep -Fq "$ROOT/qemu/libexec/../lib/libvirglrenderer.so" <<<"$server_ldd"; then
    die "virgl_render_server did not resolve libvirglrenderer.so to $ROOT/qemu/lib/ via RPATH:\n$server_ldd"
  fi
fi
shopt -s nullglob
for bundled_so in "$ROOT/qemu/lib"/*.so*; do
  so_base="$(basename "$bundled_so")"
  if grep -Eq "^[[:space:]]*${so_base}[[:space:]]+=>" <<<"$server_ldd"; then
    if ! grep -Fq "$ROOT/qemu/lib/$so_base" <<<"$server_ldd" && \
       ! grep -Fq "$ROOT/qemu/libexec/../lib/$so_base" <<<"$server_ldd"; then
      die "virgl_render_server resolved $so_base outside bundle qemu/lib:\n$server_ldd"
    fi
  fi
done
shopt -u nullglob

qemu_ldd="$(env -u LD_LIBRARY_PATH ldd "$ROOT/qemu/bin/qemu-system-x86_64")"
if ! grep -Fq "$ROOT/qemu/lib/libvirglrenderer.so" <<<"$qemu_ldd" && \
   ! grep -Fq "$ROOT/qemu/bin/../lib/libvirglrenderer.so" <<<"$qemu_ldd"; then
  die "libvirglrenderer.so did not resolve to $ROOT/qemu/lib/ via RPATH:\n$qemu_ldd"
fi

shopt -s nullglob
for bundled_so in "$ROOT/qemu/lib"/*.so*; do
  so_base="$(basename "$bundled_so")"
  if grep -Eq "^[[:space:]]*${so_base}[[:space:]]+=>" <<<"$qemu_ldd"; then
    if ! grep -Fq "$ROOT/qemu/lib/$so_base" <<<"$qemu_ldd" && \
       ! grep -Fq "$ROOT/qemu/bin/../lib/$so_base" <<<"$qemu_ldd"; then
      die "qemu-system-x86_64 resolved $so_base outside bundle qemu/lib:\n$qemu_ldd"
    fi
  fi
done
shopt -u nullglob
pass "ldd resolves libvirglrenderer.so and all bundled qemu/lib/*.so* via \$ORIGIN/../lib"

# ── 6. Clean-PATH functional smoke checks ────────────────────────────────────
CLEAN_ENV=(env -i HOME="$WORK" TMPDIR="$WORK" PATH="/usr/bin:/bin")

"${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-system-x86_64" -version >/dev/null
"${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-img" --version >/dev/null

devs="$("${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-system-x86_64" -display none -device help)"
for req_dev in virtio-vga-gl virtio-gpu-gl-pci virtio-tablet-pci virtio-sound-pci; do
  grep -Fq "$req_dev" <<<"$devs" || die "qemu-system-x86_64 -device help missing $req_dev"
done

vga_props="$("${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-system-x86_64" -display none -device virtio-vga-gl,help 2>&1)"
for prop in "venus=" "blob=" "hostmem="; do
  grep -Fq "$prop" <<<"$vga_props" || die "virtio-vga-gl missing property $prop (was virglrenderer >= 1.0 linked with Venus?)"
done

chdevs="$("${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-system-x86_64" -display none -chardev help)"
grep -Fq 'qemu-vdagent' <<<"$chdevs" || die "qemu-system-x86_64 -chardev help missing qemu-vdagent"

disps="$("${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-system-x86_64" -display help)"
grep -Eq '^[[:space:]]*sdl[[:space:]]*$' <<<"$disps" || die "qemu-system-x86_64 -display help missing sdl"

TEST_QCOW2="$WORK/probe.qcow2"
"${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-img" create -f qcow2 "$TEST_QCOW2" 64M >/dev/null
qinfo="$("${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-img" info --output=json "$TEST_QCOW2")"
python3 -c 'import json, sys; assert json.loads(sys.stdin.read())["virtual-size"] == 64 * 1024 * 1024' <<<"$qinfo"

pass "clean-PATH QEMU VirtIO-GPU (Venus + VirGL + SDL2 + vdagent) & qemu-img smoke checks passed"
printf '\nAlpha entry gate PASSED for %s\n' "$BUNDLE_NAME"
