const std = @import("std");

/// A module with the vendored libdeflate decompressor (FlateDecode,
/// src/decompress.zig) compiled in. Every artifact that can reach
/// decompress.zig is built from one of these.
///
/// libdeflate is built in its FREESTANDING mode: no libc, so artifacts keep
/// their libc linkage (none on Linux), the wasm build works, and memory comes
/// from Zig allocators through libdeflate_alloc_decompressor_ex. memcpy and
/// friends come from compiler_rt.
fn zpdfModule(b: *std.Build, options: std.Build.Module.CreateOptions) *std.Build.Module {
    var opts = options;
    // Debug builds default to the full UBSan runtime for C code, which the
    // static archive does not carry: C programs linking a Debug
    // libzpdf_capi.a would miss __ubsan_handle_*. Trap instead.
    if (opts.sanitize_c == null) {
        if (opts.optimize) |mode| {
            // Debug on Zig 0.15/0.16, debug on 0.17.
            if (std.ascii.eqlIgnoreCase(@tagName(mode), "debug")) opts.sanitize_c = .trap;
        }
    }
    const module = b.createModule(opts);
    module.addIncludePath(b.path("vendor/libdeflate"));
    module.addCSourceFiles(.{
        .root = b.path("vendor/libdeflate"),
        .files = &.{
            "lib/deflate_decompress.c",
            "lib/utils.c",
            "lib/x86/cpu_features.c",
            "lib/arm/cpu_features.c",
        },
        .flags = &.{
            "-ffreestanding",
            "-DFREESTANDING",
            "-DLIBDEFLATE_NO_LIBC_FALLBACKS",
            "-fvisibility=hidden",
        },
    });
    return module;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Main library
    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "zpdf",
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    b.installArtifact(lib);

    // Shared library for Python bindings
    const shared_lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "zpdf",
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/capi.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    b.installArtifact(shared_lib);

    // Static C API for hosts that link zpdf into their own image (the yams
    // zyp plugin). Loading libzpdf.dylib beside a plugin lets the plugin bind
    // to libzpdf's linker-defined ___dso_handle, so the plugin's exit-time
    // destructors outlive a dlclose of the plugin.
    const capi_static = b.addLibrary(.{
        .linkage = .static,
        .name = "zpdf_capi",
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/capi.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
        }),
    });
    capi_static.bundle_compiler_rt = true;

    b.installArtifact(capi_static);

    const shared_step = b.step("shared", "Build shared library for FFI");
    shared_step.dependOn(&shared_lib.step);

    // WebAssembly build
    const wasm = b.addExecutable(.{
        .name = "zpdf",
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/wapi.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .freestanding,
            }),
            .optimize = .ReleaseSmall,
        }),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;

    const wasm_step = b.step("wasm", "Build WebAssembly module");
    const install_wasm = b.addInstallArtifact(wasm, .{});
    wasm_step.dependOn(&install_wasm.step);

    // CLI tool
    const exe = b.addExecutable(.{
        .name = "zpdf",
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    b.installArtifact(exe);

    // Run command
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    if (comptime @hasDecl(std.Build.Step.Run, "addPassthruArgs")) {
        run_cmd.addPassthruArgs();
    } else if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the zpdf CLI");
    run_step.dependOn(&run_cmd.step);

    // Unit tests
    const lib_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);

    const simd_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/simd.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_simd_unit_tests = b.addRunArtifact(simd_unit_tests);

    const decompress_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/decompress.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_decompress_unit_tests = b.addRunArtifact(decompress_unit_tests);

    const parser_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/parser.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_parser_unit_tests = b.addRunArtifact(parser_unit_tests);

    const xref_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/xref.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_xref_unit_tests = b.addRunArtifact(xref_unit_tests);

    const encoding_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/encoding.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_encoding_unit_tests = b.addRunArtifact(encoding_unit_tests);

    const markdown_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/markdown.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_markdown_unit_tests = b.addRunArtifact(markdown_unit_tests);

    const cff_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/cff.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_cff_unit_tests = b.addRunArtifact(cff_unit_tests);

    const compat_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/compat.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_compat_unit_tests = b.addRunArtifact(compat_unit_tests);

    const interpreter_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/interpreter.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_interpreter_unit_tests = b.addRunArtifact(interpreter_unit_tests);

    const testpdf_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/testpdf.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_testpdf_unit_tests = b.addRunArtifact(testpdf_unit_tests);

    const integration_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/integration_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_integration_tests = b.addRunArtifact(integration_tests);

    const main_unit_tests = b.addTest(.{
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_main_unit_tests = b.addRunArtifact(main_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_unit_tests.step);
    test_step.dependOn(&run_simd_unit_tests.step);
    test_step.dependOn(&run_decompress_unit_tests.step);
    test_step.dependOn(&run_parser_unit_tests.step);
    test_step.dependOn(&run_xref_unit_tests.step);
    test_step.dependOn(&run_encoding_unit_tests.step);
    test_step.dependOn(&run_markdown_unit_tests.step);
    test_step.dependOn(&run_cff_unit_tests.step);
    test_step.dependOn(&run_compat_unit_tests.step);
    test_step.dependOn(&run_interpreter_unit_tests.step);
    test_step.dependOn(&run_testpdf_unit_tests.step);
    test_step.dependOn(&run_integration_tests.step);
    test_step.dependOn(&run_main_unit_tests.step);

    // Benchmark
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = zpdfModule(b, .{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
        }),
    });

    const bench_cmd = b.addRunArtifact(bench);
    bench_cmd.step.dependOn(b.getInstallStep());

    if (comptime @hasDecl(std.Build.Step.Run, "addPassthruArgs")) {
        bench_cmd.addPassthruArgs();
    } else if (b.args) |args| {
        bench_cmd.addArgs(args);
    }

    const bench_step = b.step("bench", "Run benchmarks");
    bench_step.dependOn(&bench_cmd.step);
}
