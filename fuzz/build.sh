#!/bin/sh
# Build the libFuzzer target for zpdf's C API.
# Usage: fuzz/build.sh [out-dir]        (default: zig-out/fuzz)
# Env:   CLANG (default: clang)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-$root/zig-out/fuzz}
clang=${CLANG:-clang}
mkdir -p "$out"
cd "$root"

# Zig emits uninstrumented LLVM bitcode for the C API. ReleaseSafe keeps
# bounds and overflow checks, which panic (abort) on a bug.
zig build-obj src/capi.zig -OReleaseSafe -fPIC -fno-emit-bin -femit-llvm-bc="$out/capi.bc"
# clang adds libFuzzer's coverage instrumentation to that bitcode.
"$clang" -g -O1 -fsanitize=fuzzer-no-link -c "$out/capi.bc" -o "$out/capi.o"
# Zig's compiler_rt (__zig_probe_stack and friends), from an empty library.
printf '' > "$out/empty.zig"
zig build-lib "$out/empty.zig" -static -OReleaseSafe -fPIC -fcompiler-rt \
  --name zigrt -femit-bin="$out/libzigrt.a"
# The vendored libdeflate (FlateDecode), instrumented like the harness.
deflate_objs=""
for src in deflate_decompress utils x86/cpu_features arm/cpu_features; do
  obj="$out/libdeflate_$(echo "$src" | tr / _).o"
  "$clang" -g -O1 -fsanitize=fuzzer-no-link,address,undefined -fvisibility=hidden \
    -ffreestanding -DFREESTANDING -DLIBDEFLATE_NO_LIBC_FALLBACKS \
    -Ivendor/libdeflate -c "vendor/libdeflate/lib/$src.c" -o "$obj"
  deflate_objs="$deflate_objs $obj"
done
# shellcheck disable=SC2086
"$clang" -g -O1 -fsanitize=fuzzer,address,undefined fuzz/capi_fuzz.c \
  "$out/capi.o" $deflate_objs "$out/libzigrt.a" -rtlib=compiler-rt -lpthread -o "$out/capi_fuzz"
echo "$out/capi_fuzz"
