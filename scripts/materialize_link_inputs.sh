#!/usr/bin/env sh
# scripts/materialize_link_inputs.sh
#
# Zig 0.17: produce platform link inputs without reading ~/.cache/zig
# (that caused local false positives vs clean GHA).
#
# Strategy:
#   1) zig build-lib -dynamic -fPIC  → libcompiler_rt.a (optional backup)
#   2) zig cc -target $TRIPLE -fPIC  → libzigc.a + libc.a (+ crt) in probe cache
#   3) Copy those into INSTALL_DIR / platform/targets-out/x64musl
#   4) nm-check strcmp/close/strnlen/strdup in libc.a OR libzigc.a
#
# Usage: ./scripts/materialize_link_inputs.sh [INSTALL_DIR]
# Env:   ZIG_TRIPLE default x86_64-linux-musl

set -eu

ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

INSTALL_DIR="${1:-.cache/link-inputs/out}"
ZIG_TRIPLE="${ZIG_TRIPLE:-x86_64-linux-musl}"
OUT="platform/targets-out/x64musl"
PROBE=".cache/link-inputs/probe"

command -v zig >/dev/null 2>&1 || { echo "zig not on PATH" >&2; exit 1; }

echo "link-inputs: zig=$(zig version) triple=$ZIG_TRIPLE"

rm -rf "$PROBE"
mkdir -p "$PROBE"

find_newest() {
  name="$1"
  shift
  find "$@" -type f -name "$name" 2>/dev/null \
    | while IFS= read -r p; do
        printf '%s\t%s\n' "$(date -r "$p" +%s 2>/dev/null || echo 0)" "$p"
      done \
    | sort -nr | head -n1 | cut -f2-
}

# ---------------------------------------------------------------------------
# Isolated Zig caches only (never ~/.cache/zig)
# ---------------------------------------------------------------------------
export ZIG_LOCAL_CACHE_DIR="$PROBE/zig-local"
export ZIG_GLOBAL_CACHE_DIR="$PROBE/zig-global"
mkdir -p "$ZIG_LOCAL_CACHE_DIR" "$ZIG_GLOBAL_CACHE_DIR"

# ---------------------------------------------------------------------------
# 1) Optional dynamic probe for compiler-rt
# ---------------------------------------------------------------------------
cat >"$PROBE/empty.zig" <<'EOF'
export fn roc_link_inputs_probe() callconv(.c) void {}
EOF

echo "link-inputs: dynamic PIC probe ..."
if zig build-lib "$PROBE/empty.zig" \
  -target "$ZIG_TRIPLE" -dynamic -fPIC -lc -fcompiler-rt \
  -OReleaseSafe -femit-bin="$PROBE/libprobe.so" \
  >"$PROBE/zig-dynamic.txt" 2>&1
then
  :
else
  echo "link-inputs: dynamic probe failed (non-fatal if zig cc supplies rt):" >&2
  tail -n 20 "$PROBE/zig-dynamic.txt" >&2 || true
fi

# ---------------------------------------------------------------------------
# 2) zig cc — this is what actually emits libzigc.a on 0.17
# ---------------------------------------------------------------------------
echo 'int main(void) { return 0; }' >"$PROBE/m.c"

echo "link-inputs: zig cc probe (libzigc + libc) ..."
if ! zig cc -target "$ZIG_TRIPLE" -fPIC \
  "$PROBE/m.c" -o "$PROBE/m_exe" \
  >"$PROBE/zig-cc.txt" 2>&1
then
  echo "link-inputs: zig cc FAILED:" >&2
  cat "$PROBE/zig-cc.txt" >&2 || true
  exit 1
fi

LIBZIGC="$(find_newest libzigc.a "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR")"
LIBC="$(find_newest libc.a "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR")"
LIBRT="$(find_newest libcompiler_rt.a "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR")"
CRT1="$(find_newest crt1.o "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR")"
if [ -z "$CRT1" ]; then
  CRT1="$(find_newest Scrt1.o "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR")"
fi

if [ -z "$LIBZIGC" ] || [ ! -f "$LIBZIGC" ]; then
  echo "link-inputs: no libzigc.a after zig cc; probe tree:" >&2
  find "$PROBE" -type f \( -name '*.a' -o -name '*zigc*' \) 2>/dev/null | head -40 >&2
  exit 1
fi
if [ -z "$LIBC" ] || [ ! -f "$LIBC" ]; then
  echo "link-inputs: no libc.a after zig cc" >&2
  exit 1
fi
if [ -z "$LIBRT" ] || [ ! -f "$LIBRT" ]; then
  echo "link-inputs: no libcompiler_rt.a after zig cc" >&2
  exit 1
fi
if [ -z "$CRT1" ] || [ ! -f "$CRT1" ]; then
  echo "link-inputs: no crt1/Scrt1 after zig cc" >&2
  find "$PROBE" -type f -name '*.o' 2>/dev/null | head -40 >&2
  exit 1
fi

echo "link-inputs: libzigc.a        ← $LIBZIGC"
echo "link-inputs: libc.a           ← $LIBC"
echo "link-inputs: libcompiler_rt.a ← $LIBRT"
echo "link-inputs: crt1             ← $CRT1"

# ---------------------------------------------------------------------------
# Symbol gate — must appear in libc and/or libzigc (Zig splits these)
# ---------------------------------------------------------------------------
has_sym() {
  sym="$1"
  nm -g "$LIBC" 2>/dev/null | grep -qE " (T|W) ${sym}$" && return 0
  nm -g "$LIBZIGC" 2>/dev/null | grep -qE " (T|W) ${sym}$" && return 0
  return 1
}

missing=0
for s in strcmp strnlen close strdup; do
  if has_sym "$s"; then
    echo "link-inputs: OK symbol $s"
  else
    echo "link-inputs: MISSING symbol $s" >&2
    missing=1
  fi
done
if [ "$missing" -ne 0 ]; then
  echo "link-inputs: refusing incomplete libc/zigc" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Install (do not delete PROBE before copy)
# ---------------------------------------------------------------------------
rm -rf "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
cp -f "$CRT1"   "$INSTALL_DIR/crt1.o"
cp -f "$LIBC"   "$INSTALL_DIR/libc.a"
cp -f "$LIBRT"  "$INSTALL_DIR/libcompiler_rt.a"
cp -f "$LIBZIGC" "$INSTALL_DIR/libzigc.a"

{
  echo "zig=$(zig version)"
  echo "triple=$ZIG_TRIPLE"
  echo "strategy=zig-cc-isolated-cache"
  echo "crt1_src=$CRT1"
  echo "libc_src=$LIBC"
  echo "libcompiler_rt_src=$LIBRT"
  echo "libzigc_src=$LIBZIGC"
  date -u +%Y-%m-%dT%H:%M:%SZ
} >"$INSTALL_DIR/PROVENANCE.txt"

if command -v readelf >/dev/null 2>&1; then
  if readelf -r "$INSTALL_DIR/libc.a" 2>/dev/null | grep -qE 'R_X86_64_32[^P]|R_X86_64_32S'; then
    echo "link-inputs: warning: libc.a has R_X86_64_32/32S (shared link may fail)" >&2
  fi
fi

mkdir -p "$OUT"
cp -a "$INSTALL_DIR/." "$OUT/"
echo "link-inputs: materialized → $INSTALL_DIR and $OUT"
ls -la "$INSTALL_DIR"
