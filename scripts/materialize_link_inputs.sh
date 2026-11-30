#!/usr/bin/env sh
# scripts/materialize_link_inputs.sh
#
# Produce complete, PIC-oriented link inputs for roc-build (Zig 0.17+).
# Does NOT trust a random o/*/libc.a from an empty probe (those omit strcmp/close).
#
# Outputs into INSTALL_DIR and platform/targets-out/x64musl/:
#   crt1.o libc.a libcompiler_rt.a libzigc.a PROVENANCE.txt
#
# Usage: ./scripts/materialize_link_inputs.sh [INSTALL_DIR]
# Env:   ZIG_TRIPLE (default x86_64-linux-musl)

set -eu

ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

INSTALL_DIR="${1:-.cache/link-inputs/out}"
ZIG_TRIPLE="${ZIG_TRIPLE:-x86_64-linux-musl}"
OUT="platform/targets-out/x64musl"
PROBE=".cache/link-inputs/probe"
MUSL_BUILD="$PROBE/musl"

command -v zig >/dev/null 2>&1 || { echo "zig not on PATH" >&2; exit 1; }

echo "link-inputs: zig=$(zig version) triple=$ZIG_TRIPLE"

rm -rf "$PROBE"
mkdir -p "$PROBE" "$MUSL_BUILD/obj"

find_newest() {
  name="$1"
  shift
  find "$@" -type f -name "$name" 2>/dev/null \
    | while IFS= read -r p; do
        printf '%s\t%s\n' "$(date -r "$p" +%s 2>/dev/null || echo 0)" "$p"
      done \
    | sort -nr | head -n1 | cut -f2-
}

# Zig lib dir (musl sources)
ZIG_LIB="$(zig env 2>/dev/null | sed -n 's/^ *lib_dir: *\(.*\)$/\1/p' | head -n1)"
if [ -z "$ZIG_LIB" ]; then
  ZIG_LIB="$(zig env -f json 2>/dev/null | tr ',' '\n' | sed -n 's/.*"lib_dir"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
fi
if [ -z "$ZIG_LIB" ] || [ ! -d "$ZIG_LIB/libc/musl" ]; then
  # common layout
  ZIG_LIB="$(dirname "$(command -v zig)")/../lib/zig"
  ZIG_LIB="$(CDPATH= cd -- "$ZIG_LIB" 2>/dev/null && pwd || true)"
fi
MUSL_SRC="$ZIG_LIB/libc/musl"
if [ ! -d "$MUSL_SRC/src" ]; then
  echo "link-inputs: musl sources not found under ZIG_LIB=$ZIG_LIB" >&2
  zig env >&2 || true
  exit 1
fi
echo "link-inputs: musl sources ← $MUSL_SRC"

# ---------------------------------------------------------------------------
# libcompiler_rt.a via dynamic PIC probe
# ---------------------------------------------------------------------------
export ZIG_LOCAL_CACHE_DIR="$PROBE/zig-local"
export ZIG_GLOBAL_CACHE_DIR="$PROBE/zig-global"
mkdir -p "$ZIG_LOCAL_CACHE_DIR" "$ZIG_GLOBAL_CACHE_DIR"

cat >"$PROBE/empty.zig" <<'EOF'
export fn roc_link_inputs_probe() callconv(.c) void {}
EOF

echo "link-inputs: dynamic PIC probe (compiler-rt) ..."
zig build-lib "$PROBE/empty.zig" \
  -target "$ZIG_TRIPLE" -dynamic -fPIC -lc -fcompiler-rt \
  -OReleaseSafe -femit-bin="$PROBE/libprobe.so" \
  >"$PROBE/zig-dynamic.txt" 2>&1 || {
  cat "$PROBE/zig-dynamic.txt" >&2; exit 1
}

LIBRT="$(find_newest libcompiler_rt.a "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR")"
[ -n "$LIBRT" ] && [ -f "$LIBRT" ] || { echo "no libcompiler_rt.a" >&2; exit 1; }
echo "link-inputs: libcompiler_rt.a ← $LIBRT"

# ---------------------------------------------------------------------------
# libzigc.a — force zig to emit one in the probe cache (no stub)
# ---------------------------------------------------------------------------
cat >"$PROBE/need_zigc.zig" <<'EOF'
const std = @import("std");
pub fn main() void {
    var b: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&b, "{s}", .{"x"}) catch {};
}
EOF

echo "link-inputs: exe probe for libzigc.a ..."
export ZIG_LOCAL_CACHE_DIR="$PROBE/zig-local-static"
export ZIG_GLOBAL_CACHE_DIR="$PROBE/zig-global-static"
mkdir -p "$ZIG_LOCAL_CACHE_DIR" "$ZIG_GLOBAL_CACHE_DIR"

zig build-exe "$PROBE/need_zigc.zig" \
  -target "$ZIG_TRIPLE" -fPIC -lc -fcompiler-rt \
  -OReleaseSafe -femit-bin="$PROBE/need_zigc_exe" \
  >"$PROBE/zig-zigc.txt" 2>&1 || {
  cat "$PROBE/zig-zigc.txt" >&2; exit 1
}

LIBZIGC="$(find_newest libzigc.a "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" "$PROBE/zig-global" "$PROBE/zig-local")"
if [ -z "$LIBZIGC" ] || [ ! -f "$LIBZIGC" ]; then
  LIBZIGC="$(find_newest libzigc.a "${XDG_CACHE_HOME:-$HOME/.cache}/zig")"
fi
[ -n "$LIBZIGC" ] && [ -f "$LIBZIGC" ] || { echo "no libzigc.a" >&2; exit 1; }
echo "link-inputs: libzigc.a ← $LIBZIGC"

# CRT from static probe if present
CRT1="$(find_newest crt1.o "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" || true)"
if [ -z "$CRT1" ]; then
  CRT1="$(find_newest Scrt1.o "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" || true)"
fi

# ---------------------------------------------------------------------------
# Full-ish musl with zig cc -fPIC
# Compile arch + generic sources. Skip known non-object paths.
# ---------------------------------------------------------------------------
echo "link-inputs: compiling musl with zig cc -fPIC (this takes a bit) ..."

# Arch for triple (x86_64-linux-musl → x86_64)
ARCH="x86_64"
case "$ZIG_TRIPLE" in
  aarch64-*) ARCH=aarch64 ;;
  x86_64-*)  ARCH=x86_64 ;;
  *) echo "link-inputs: unsupported triple for this script: $ZIG_TRIPLE" >&2; exit 1 ;;
esac

CC="zig cc -target $ZIG_TRIPLE -fPIC -std=c99 -ffreestanding -fno-builtin -Os"
CC="$CC -D_XOPEN_SOURCE=700"
CC="$CC -I$MUSL_SRC/arch/$ARCH -I$MUSL_SRC/arch/generic"
CC="$CC -I$MUSL_SRC/src/include -I$MUSL_SRC/src/internal -I$MUSL_SRC/include"
# zig-provided bit headers if present
if [ -d "$ZIG_LIB/libc/include/$ARCH-linux-musl" ]; then
  CC="$CC -I$ZIG_LIB/libc/include/$ARCH-linux-musl"
fi
if [ -d "$ZIG_LIB/libc/include/generic-musl" ]; then
  CC="$CC -I$ZIG_LIB/libc/include/generic-musl"
fi

# CRT
if [ -f "$MUSL_SRC/crt/crt1.c" ]; then
  $CC -DCRT -c "$MUSL_SRC/crt/crt1.c" -o "$MUSL_BUILD/obj/crt1.o"
  CRT1="$MUSL_BUILD/obj/crt1.o"
fi
if [ -f "$MUSL_SRC/crt/crti.c" ]; then
  $CC -DCRT -c "$MUSL_SRC/crt/crti.c" -o "$MUSL_BUILD/obj/crti.o" || true
fi
if [ -f "$MUSL_SRC/crt/crtn.c" ]; then
  $CC -DCRT -c "$MUSL_SRC/crt/crtn.c" -o "$MUSL_BUILD/obj/crtn.o" || true
fi

# All musl C sources (prune huge/optional dirs if compile fails — adjust as needed)
fail=0
find "$MUSL_SRC/src" -type f -name '*.c' \
  ! -path '*/malloc/oldmalloc/*' \
  ! -path '*/compat/time32/*' \
  | while IFS= read -r src; do
      base="$(basename "$src" .c)"
      # unique object name
      rel="$(echo "$src" | sed "s|^$MUSL_SRC/src/||" | tr '/' '_')"
      obj="$MUSL_BUILD/obj/musl_$rel.o"
      if ! $CC -c "$src" -o "$obj" 2>>"$MUSL_BUILD/cc.err"; then
        echo "warn: skip $src" >>"$MUSL_BUILD/cc.skip"
        rm -f "$obj"
      fi
    done

# Note: the while loop in a pipeline may run in a subshell; re-run compile more carefully:
rm -f "$MUSL_BUILD/cc.err" "$MUSL_BUILD/cc.skip"
: >"$MUSL_BUILD/cc.err"
find "$MUSL_SRC/src" -type f -name '*.c' \
  ! -path '*/malloc/oldmalloc/*' \
  ! -path '*/compat/time32/*' \
  >"$MUSL_BUILD/srcs.txt"

while IFS= read -r src; do
  rel="$(echo "$src" | sed "s|^$MUSL_SRC/src/||" | tr '/' '_')"
  obj="$MUSL_BUILD/obj/musl_$rel.o"
  if ! eval "$CC -c \"$src\" -o \"$obj\"" 2>>"$MUSL_BUILD/cc.err"; then
    echo "skip $src" >>"$MUSL_BUILD/cc.skip"
    rm -f "$obj"
  fi
done <"$MUSL_BUILD/srcs.txt"

OBJ_COUNT="$(find "$MUSL_BUILD/obj" -name 'musl_*.o' | wc -l)"
echo "link-inputs: compiled $OBJ_COUNT musl objects (see $MUSL_BUILD/cc.skip for skips)"

if [ "$OBJ_COUNT" -lt 100 ]; then
  echo "link-inputs: too few musl objects; cc errors:" >&2
  tail -n 50 "$MUSL_BUILD/cc.err" >&2 || true
  exit 1
fi

# Archive
LIBC="$MUSL_BUILD/libc.a"
rm -f "$LIBC"
# zig ar if available, else ar
if zig ar 2>/dev/null | head -1 >/dev/null 2>&1; then
  zig ar crs "$LIBC" "$MUSL_BUILD/obj"/musl_*.o
else
  ar crs "$LIBC" "$MUSL_BUILD/obj"/musl_*.o
fi

[ -n "${CRT1:-}" ] && [ -f "$CRT1" ] || {
  echo "link-inputs: no crt1.o" >&2
  exit 1
}

# ---------------------------------------------------------------------------
# Sanity: required symbols must exist in libc or zigc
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
  echo "link-inputs: refusing to install incomplete libc/zigc" >&2
  echo "--- cc.err (tail) ---" >&2
  tail -n 40 "$MUSL_BUILD/cc.err" >&2 || true
  echo "--- skips (head) ---" >&2
  head -n 40 "$MUSL_BUILD/cc.skip" >&2 || true
  exit 1
fi

# ---------------------------------------------------------------------------
# Install
# ---------------------------------------------------------------------------
rm -rf "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
cp -f "$CRT1"  "$INSTALL_DIR/crt1.o"
cp -f "$LIBC"  "$INSTALL_DIR/libc.a"
cp -f "$LIBRT" "$INSTALL_DIR/libcompiler_rt.a"
cp -f "$LIBZIGC" "$INSTALL_DIR/libzigc.a"

{
  echo "zig=$(zig version)"
  echo "triple=$ZIG_TRIPLE"
  echo "strategy=zig-cc-musl-fPIC+probe-rt+zigc"
  echo "musl_src=$MUSL_SRC"
  echo "obj_count=$OBJ_COUNT"
  date -u +%Y-%m-%dT%H:%M:%SZ
} >"$INSTALL_DIR/PROVENANCE.txt"

mkdir -p "$OUT"
cp -a "$INSTALL_DIR/." "$OUT/"
echo "link-inputs: materialized → $INSTALL_DIR and $OUT"
ls -la "$INSTALL_DIR"
