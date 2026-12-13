#!/usr/bin/env bash
#
# Alpha entry gate for the Linux x86-64 reims-vgpu portable runtime.
#
# Verifies:
#   1. All 3 .tar.zst archives + SHA256SUMS.txt exist and match SHA-256 sums.
#   2. Zero symlinks and zero hardlinks exist in the runtime archive.
#   3. manifest.json schema_version 2 fields, capabilities, file_count, raw_bytes,
#      and every single file's SHA-256 hash match the extracted bundle.
#   4. Detached debug symbols archive and non-empty compliant source archive
#      (including ubuntu-sources/) are valid.
#   5. ldd resolves every bundled qemu/lib/*.so* via $ORIGIN/../lib with zero
#      missing libraries.
#   6. Clean-PATH smoke runs of reims-ctl, reims-util, qemu-img (including qcow2
#      create/info), and qemu-system-x86_64 (-version and reims-graphics-pci in
#      -device help).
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
      printf 'Usage: check-linux-alpha.sh --out-dir DIR --release-id ID [--expect-channel alpha] [--temp-root DIR]\n'
      exit 0
      ;;
    *) die "unknown option: $1" ;;
  esac
done

[[ -n "$OUT_DIR" ]] || die "--out-dir is required"
[[ -n "$RELEASE_ID" ]] || die "--release-id is required"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

if [[ -z "$TEMP_ROOT" ]]; then
  TEMP_ROOT="$OUT_DIR/.alpha-gate-tmp"
fi
mkdir -p "$TEMP_ROOT"
TEMP_ROOT="$(cd "$TEMP_ROOT" && pwd)"

BUNDLE_NAME="reims-runtime-linux-x64-$RELEASE_ID"
SRC_NAME="reims-runtime-linux-src-$RELEASE_ID"
SYMBOLS_NAME="reims-runtime-linux-symbols-$RELEASE_ID"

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

# Check tar stream directly for symlink ('l') or hardlink ('h') entries.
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
  "bin/reims-ctl" \
  "bin/reims-util" \
  "qemu/bin/qemu-system-x86_64" \
  "qemu/bin/qemu-img" \
  "qemu/bin/reims-vgpu-compile" \
  "qemu/share/edk2-x86_64-code.fd" \
  "qemu/share/bios-256k.bin"
do
  [[ -e "$ROOT/$req" ]] || die "bundle missing required entry: $req"
done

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
check_eq("name", "reims-vgpu-portable-runtime")
check_eq("platform", "linux-x86_64")
check_eq("kind", "reims-vgpu")
check_eq("runtime_api", "1.0.0")
check_eq("origin", "official")
check_eq("publisher", "Lemon-UNR")
check_eq("commit", release_id)
check_eq("channel", expect_channel)
check_eq("source_package", expect_src)
check_eq("symbols_package", expect_sym)

for non_empty in ("full_commit", "vendor_qemu_commit", "util_commit", "metal2vulkan_commit", "qemu_version", "util_version", "built_at", "license"):
    if not str(m.get(non_empty, "")).strip():
        sys.exit(f"manifest.{non_empty} must be non-empty")

required_caps = {
    "vm-suspend",
    "display-fixed-mode",
    "window-aspect-lock",
    "window-file-drop",
    "window-text-drop",
    "window-release-shortcut",
    "nested-virt-nonfatal",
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
  "$SYMBOLS_NAME/bin/reims-ctl.debug" \
  "$SYMBOLS_NAME/bin/reims-util.debug" \
  "$SYMBOLS_NAME/qemu/bin/qemu-system-x86_64.debug" \
  "$SYMBOLS_NAME/qemu/bin/qemu-img.debug" \
  "$SYMBOLS_NAME/qemu/bin/reims-vgpu-compile.debug"
do
  grep -Fxq "$rel_dbg" <<<"$sym_members" || die "symbols archive missing $rel_dbg"
done
pass "symbols archive contains all detached .debug files"

src_members="$(zstd -dc "$SRC_ARCHIVE" | tar -tf -)"
for req_src in \
  "$SRC_NAME/NOTICE.md" \
  "$SRC_NAME/LINUX-PACKAGES.txt" \
  "$SRC_NAME/README.md"
do
  grep -Fxq "$req_src" <<<"$src_members" || die "source archive missing $req_src"
done
grep -Eq "^${SRC_NAME}/reims-vgpu-[^/]+/Cargo\.toml\$" <<<"$src_members" || die "source archive missing reims-vgpu Cargo.toml"
grep -Eq "^${SRC_NAME}/reims-vgpu-[^/]+/vendor/qemu/configure\$" <<<"$src_members" || die "source archive missing vendor/qemu/configure"
grep -Eq "^${SRC_NAME}/reims-util-[^/]+/Cargo\.toml\$" <<<"$src_members" || die "source archive missing reims-util tree"
grep -Eq "^${SRC_NAME}/metal2vulkan-[^/]+/Cargo\.toml\$" <<<"$src_members" || die "source archive missing metal2vulkan tree"
grep -Eq "^${SRC_NAME}/ubuntu-sources/" <<<"$src_members" || die "source archive missing ubuntu-sources/ directory"
pass "source archive is valid and contains upstream git trees + ubuntu-sources/"

# ── 5. Verify RPATH / ldd resolution (no LD_LIBRARY_PATH) ────────────────────
for elf in \
  "$ROOT/qemu/bin/qemu-system-x86_64" \
  "$ROOT/qemu/bin/qemu-img" \
  "$ROOT/qemu/bin/reims-vgpu-compile" \
  "$ROOT/bin/reims-ctl" \
  "$ROOT/bin/reims-util"
do
  ldd_out="$(env -u LD_LIBRARY_PATH ldd "$elf")"
  if grep -Fq "not found" <<<"$ldd_out"; then
    die "missing shared library dependency in $(basename "$elf"):\n$ldd_out"
  fi
done

shopt -s nullglob
for bundled_so in "$ROOT/qemu/lib"/*.so*; do
  so_ldd="$(env -u LD_LIBRARY_PATH ldd "$bundled_so")"
  if grep -Fq "not found" <<<"$so_ldd"; then
    die "missing shared library dependency in bundled $(basename "$bundled_so"):\n$so_ldd"
  fi
done
shopt -u nullglob

# Every direct DT_NEEDED library of qemu-system-x86_64 that is shipped in qemu/lib/
# must resolve inside the bundle via DT_RUNPATH ($ORIGIN/../lib). Transitive libraries
# that an unbundled host library (e.g. libgtk-3 -> libfreetype -> libbz2.so.1.0) loads
# earlier in ld.so's breadth-first order may legitimately come from the host first.
readarray -t DIRECT_NEEDED < <(python3 - "$ROOT/qemu/bin/qemu-system-x86_64" <<'PY'
import pathlib, struct, sys

data = pathlib.Path(sys.argv[1]).read_bytes()
if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
    sys.exit("expected 64-bit little-endian ELF for qemu-system-x86_64")
e_shoff = struct.unpack_from("<Q", data, 40)[0]
e_shentsize, e_shnum = struct.unpack_from("<HH", data, 58)
sections = [
    struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize)
    for i in range(e_shnum)
]
for sh in sections:
    sh_type, sh_offset, sh_size, sh_link = sh[1], sh[4], sh[5], sh[6]
    if sh_type == 6 and 0 <= sh_link < len(sections):  # SHT_DYNAMIC
        str_sh = sections[sh_link]
        dynstr = data[str_sh[4] : str_sh[4] + str_sh[5]]
        for off in range(0, sh_size, 16):
            if off + 16 > sh_size:
                break
            d_tag, d_val = struct.unpack_from("<QQ", data, sh_offset + off)
            if d_tag == 0:
                break
            if d_tag == 1 and d_val < len(dynstr):  # DT_NEEDED
                end = dynstr.find(b"\x00", d_val)
                name = dynstr[d_val : (end if end != -1 else len(dynstr))].decode("utf-8", "replace")
                if name:
                    print(name)
PY
)
((${#DIRECT_NEEDED[@]} > 0)) || die "could not parse direct DT_NEEDED entries from qemu-system-x86_64"

qemu_ldd="$(env -u LD_LIBRARY_PATH ldd "$ROOT/qemu/bin/qemu-system-x86_64")"
checked_direct_bundled=0
for so_base in "${DIRECT_NEEDED[@]}"; do
  if [[ -f "$ROOT/qemu/lib/$so_base" ]]; then
    if ! grep -Fq "$ROOT/qemu/lib/$so_base" <<<"$qemu_ldd" && \
       ! grep -Fq "$ROOT/qemu/bin/../lib/$so_base" <<<"$qemu_ldd"; then
      die "qemu-system-x86_64 resolved direct bundled dependency $so_base outside bundle qemu/lib:\n$qemu_ldd"
    fi
    checked_direct_bundled=$((checked_direct_bundled + 1))
  fi
done
((checked_direct_bundled > 0)) || die "verified 0 direct bundled shared libraries on qemu-system-x86_64"
pass "ldd resolves all $checked_direct_bundled direct bundled dependencies via \$ORIGIN/../lib RPATH (zero missing libs)"

# ── 6. Clean-PATH functional smoke checks ────────────────────────────────────
CLEAN_ENV=(env -i HOME="$WORK" TMPDIR="$WORK" PATH="/usr/bin:/bin")

"${CLEAN_ENV[@]}" "$ROOT/bin/reims-ctl" --version >/dev/null
"${CLEAN_ENV[@]}" "$ROOT/bin/reims-util" --version >/dev/null
"${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-img" --version >/dev/null
"${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-system-x86_64" -version >/dev/null

devs="$("${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-system-x86_64" -display none -device help)"
grep -Fq 'reims-graphics-pci' <<<"$devs" || \
  die "qemu-system-x86_64 -device help does not list reims-graphics-pci"

TEST_QCOW2="$WORK/probe.qcow2"
"${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-img" create -f qcow2 "$TEST_QCOW2" 32M >/dev/null
qinfo="$("${CLEAN_ENV[@]}" "$ROOT/qemu/bin/qemu-img" info --output=json "$TEST_QCOW2")"
python3 -c 'import json, sys; assert json.loads(sys.stdin.read())["virtual-size"] == 32 * 1024 * 1024' <<<"$qinfo"

pass "clean-PATH CLI & QEMU smoke checks passed (reims-graphics-pci registered)"
printf '\nAlpha entry gate PASSED for %s\n' "$BUNDLE_NAME"
