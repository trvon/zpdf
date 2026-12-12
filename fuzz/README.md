# Fuzzing

`capi_fuzz.c` is a libFuzzer target over the C API calls an embedding
host makes on untrusted input: `zpdf_open_memory`, `zpdf_get_page_info`,
`zpdf_extract_page`, `zpdf_extract_page_markdown` and
`zpdf_extract_page_reading_order`, for up to 16 pages per input.

Requires Linux and an LLVM clang with libFuzzer whose LLVM version is
not older than Zig's (clang reads the bitcode Zig emits). Zig's own
`-ffuzz` instrumentation is not used: libFuzzer rejects its PC tables.

Build:

    fuzz/build.sh                  # -> zig-out/fuzz/capi_fuzz
    CLANG=clang-21 fuzz/build.sh /tmp/zpdf-fuzz

Run, seeded with a directory of PDFs:

    mkdir -p corpus crashes
    zig-out/fuzz/capi_fuzz -fork=8 -timeout=10 -rss_limit_mb=4096 \
      -artifact_prefix=crashes/ corpus seeds/

Replay one artifact:

    zig-out/fuzz/capi_fuzz crashes/crash-<sha1>

Zig safety checks abort with a `panic:` line and a stack trace; ASan
and UBSan report memory errors in the usual way.
