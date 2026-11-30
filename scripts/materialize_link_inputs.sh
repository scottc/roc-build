#!/usr/bin/env sh
# scripts/materialize_link_inputs.sh
#
# Build PIC-oriented musl link inputs for the roc-build platform bundle (Zig 0.17+).
#
# Strategy:
#   1) zig build-lib -dynamic -fPIC  → libcompiler_rt.a (PIC)
#   2) zig build-exe -fPIC -lc       → libc.a + crt1.o (full musl static)
#   3) libzigc.a from Zig cache, or a small -fPIC stub archive
#
# Install dir is separate from the probe tree so we never delete sources
# before copying.
#
# Usage:
#   ./scripts/materialize_link_inputs.sh [INSTALL_DIR]
#
# Env:
#   ZIG_TRIPLE  default: x86_64-linux-musl
#   MODE        default: shared (provenance only)
#
# Requires: zig on PATH
# Optional: readelf (warns on non-PIC relocs in libc.a)

set -eu

ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

INSTALL_DIR="${1:-.cache/link-inputs/out}"
ZIG_TRIPLE="${ZIG_TRIPLE:-x86_64-linux-musl}"
MODE="${MODE:-shared}"
OUT="platform/targets-out/x64musl"
PROBE=".cache/link-inputs/probe"

command -v zig >/dev/null 2>&1 || {
  echo "materialize_link_inputs: zig not on PATH" >&2
  exit 1
}

echo "link-inputs: zig=$(zig version) triple=$ZIG_TRIPLE mode=$MODE"

rm -rf "$PROBE"
mkdir -p "$PROBE"

cat >"$PROBE/empty.zig" <<'EOF'
export fn roc_link_inputs_probe() callconv(.c) void {}
EOF

# Newest regular file named $1 under given roots (by mtime).
find_newest() {
  name="$1"
  shift
  find "$@" -type f -name "$name" 2>/dev/null \
    | while IFS= read -r p; do
        printf '%s\t%s\n' "$(date -r "$p" +%s 2>/dev/null || echo 0)" "$p"
      done \
    | sort -nr \
    | head -n1 \
    | cut -f2-
}

# ---------------------------------------------------------------------------
# 1) Dynamic PIC probe → libcompiler_rt.a
# ---------------------------------------------------------------------------
export ZIG_LOCAL_CACHE_DIR="$PROBE/zig-local"
export ZIG_GLOBAL_CACHE_DIR="$PROBE/zig-global"
mkdir -p "$ZIG_LOCAL_CACHE_DIR" "$ZIG_GLOBAL_CACHE_DIR"

echo "link-inputs: building PIC probe for $ZIG_TRIPLE ..."
if ! zig build-lib \
  "$PROBE/empty.zig" \
  -target "$ZIG_TRIPLE" \
  -dynamic \
  -fPIC \
  -lc \
  -fcompiler-rt \
  -OReleaseSafe \
  -femit-bin="$PROBE/libprobe.so" \
  >"$PROBE/zig-dynamic.txt" 2>&1
then
  echo "link-inputs: dynamic probe FAILED:" >&2
  cat "$PROBE/zig-dynamic.txt" >&2 || true
  exit 1
fi

LIBRT="$(find_newest libcompiler_rt.a "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR")"
if [ -z "$LIBRT" ] || [ ! -f "$LIBRT" ]; then
  echo "link-inputs: no libcompiler_rt.a from dynamic probe" >&2
  find "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" -path '*/o/*' -type f 2>/dev/null | head -80 >&2 || true
  exit 1
fi
echo "link-inputs: libcompiler_rt.a ← $LIBRT"

# ---------------------------------------------------------------------------
# 2) Static -fPIC *exe* probe → libc.a + crt1.o
#    (build-lib alone does not materialize libc.a under Zig 0.17)
# ---------------------------------------------------------------------------
export ZIG_LOCAL_CACHE_DIR="$PROBE/zig-local-static"
export ZIG_GLOBAL_CACHE_DIR="$PROBE/zig-global-static"
mkdir -p "$ZIG_LOCAL_CACHE_DIR" "$ZIG_GLOBAL_CACHE_DIR"

cat >"$PROBE/main.zig" <<'EOF'
pub fn main() void {}
EOF

echo "link-inputs: building static -fPIC exe probe for $ZIG_TRIPLE ..."
if ! zig build-exe \
  "$PROBE/main.zig" \
  -target "$ZIG_TRIPLE" \
  -fPIC \
  -lc \
  -fcompiler-rt \
  -OReleaseSafe \
  -femit-bin="$PROBE/probe-exe" \
  >"$PROBE/zig-static.txt" 2>&1
then
  echo "link-inputs: static exe probe FAILED:" >&2
  cat "$PROBE/zig-static.txt" >&2 || true
  exit 1
fi

LIBC="$(find_newest libc.a "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR")"
CRT1="$(find_newest crt1.o "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR")"
if [ -z "$CRT1" ]; then
  CRT1="$(find_newest Scrt1.o "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR")"
fi
if [ -z "$CRT1" ]; then
  CRT1="$(find_newest rcrt1.o "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR")"
fi

if [ -z "$LIBC" ] || [ ! -f "$LIBC" ]; then
  echo "link-inputs: no libc.a from static exe probe" >&2
  cat "$PROBE/zig-static.txt" >&2 || true
  find "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" -path '*/o/*' -type f 2>/dev/null | head -80 >&2 || true
  exit 1
fi
if [ -z "$CRT1" ] || [ ! -f "$CRT1" ]; then
  echo "link-inputs: no crt1/Scrt1/rcrt1 from static exe probe" >&2
  find "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" -path '*/o/*' -type f 2>/dev/null | head -80 >&2 || true
  exit 1
fi
echo "link-inputs: libc.a ← $LIBC"
echo "link-inputs: crt1   ← $CRT1"

# ---------------------------------------------------------------------------
# 3) libzigc.a — probe caches, then ~/.cache/zig, else stub
# ---------------------------------------------------------------------------
LIBZIGC="$(find_newest libzigc.a \
  "$PROBE/zig-global" "$PROBE/zig-local" \
  "$PROBE/zig-global-static" "$PROBE/zig-local-static" \
  "${XDG_CACHE_HOME:-$HOME/.cache}/zig" || true)"

# ---------------------------------------------------------------------------
# Install — never rm -rf the probe tree (sources live under PROBE)
# ---------------------------------------------------------------------------
rm -rf "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"

cp -f "$CRT1"  "$INSTALL_DIR/crt1.o"
cp -f "$LIBC"  "$INSTALL_DIR/libc.a"
cp -f "$LIBRT" "$INSTALL_DIR/libcompiler_rt.a"

if [ -n "${LIBZIGC:-}" ] && [ -f "$LIBZIGC" ]; then
  cp -f "$LIBZIGC" "$INSTALL_DIR/libzigc.a"
  echo "link-inputs: libzigc.a ← $LIBZIGC"
else
  echo "link-inputs: building stub libzigc.a"
  cat >"$PROBE/zigc_stub.zig" <<'EOF'
export fn roc_zigc_stub() callconv(.c) void {}
EOF
  if ! zig build-lib \
    "$PROBE/zigc_stub.zig" \
    -target "$ZIG_TRIPLE" \
    -fPIC \
    -OReleaseSafe \
    -femit-bin="$INSTALL_DIR/libzigc.a" \
    >"$PROBE/zig-zigc.txt" 2>&1
  then
    echo "link-inputs: stub libzigc.a FAILED:" >&2
    cat "$PROBE/zig-zigc.txt" >&2 || true
    exit 1
  fi
  echo "link-inputs: libzigc.a ← stub $INSTALL_DIR/libzigc.a"
fi

{
  echo "zig=$(zig version)"
  echo "triple=$ZIG_TRIPLE"
  echo "mode=$MODE"
  echo "strategy=dynamic-rt+static-fPIC-exe-libc+zigc"
  echo "crt1_src=$CRT1"
  echo "libc_src=$LIBC"
  echo "libcompiler_rt_src=$LIBRT"
  echo "libzigc_src=${LIBZIGC:-stub}"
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
