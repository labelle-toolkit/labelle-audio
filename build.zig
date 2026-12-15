const std = @import("std");
const emsdk_source = @import("emsdk_source.zig");
// C header -> Zig bindings. Zig 0.17 removed `@cImport`; translate-c is the
// `translate_c` package now (Aro-based), driven from the build graph.
const Translator = @import("translate_c").Translator;

/// Zig bindings for a C header, wired onto `mod` as the import `import_name`.
/// This is what `@cImport(@cInclude(...))` did inside the Zig source before
/// Zig 0.17; the source now does `@import(import_name)`. Same helper as
/// labelle-bgfx's build.zig, so the toolkit has one way of doing this.
///
/// `@cImport` took its include paths and macros from the module that
/// contained it. A translate-c run does not: it gets its own, so every path
/// and macro the header needs is repeated here. `system_includes` is the
/// target's libc headers where Zig ships none (the emscripten sysroot on
/// wasm); empty on desktop.
const CBindings = struct {
    import_name: []const u8,
    header: std.Build.LazyPath,
    include_dir: std.Build.LazyPath,
    system_includes: []const std.Build.LazyPath = &.{},
    macros: []const []const u8 = &.{},
    /// Steps that must run before the header is translated.
    wait_for: ?*std.Build.Step = null,
};

fn addCBindings(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    c: CBindings,
) void {
    const t: Translator = .init(b.dependency("translate_c", .{}), .{
        .name = c.import_name,
        .c_source_file = c.header,
        .target = target,
        .optimize = optimize,
    });
    t.addIncludePath(c.include_dir);
    for (c.system_includes) |p| t.addSystemIncludePath(p);
    for (c.macros) |m| t.defineCMacro(m, null);
    if (c.wait_for) |step| t.run.step.dependOn(step);
    mod.addImport(c.import_name, t.mod);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Dependencies.
    const core_mod = b.dependency("labelle_core", .{
        .target = target,
        .optimize = optimize,
    }).module("labelle-core");
    const zspec = b.dependency("zspec", .{ .target = target, .optimize = optimize });

    // The shared audio module. It has NO dependencies — the source never
    // imports `labelle-core` (the `AudioInterface` comptime conformance check
    // lives in the tests, which carry the core import themselves). Keeping the
    // consumed module dependency-free means a backend (bgfx, …) that imports it
    // doesn't transitively pull a second labelle-core into its build graph.
    const audio_module = b.addModule("labelle-audio", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The OPT-IN multi-format decoder module (issue #391). Carries the
    // `stb_vorbis` C source so the shared `decodeAudio` can decode OGG, and the
    // vendored `dr_mp3` (labelle-bgfx#213) for MP3, plus a resampler; the
    // base `labelle-audio` module above stays C-free. Only backends that
    // decode audio in-process depend on this: raylib, bgfx (desktop) and
    // wgpu. A backend that needs only the pure-Zig mixer imports
    // `labelle-audio` alone and never compiles stb_vorbis.
    //
    // stb_vorbis.c is single-file: the .c IS the API + implementation, so we
    // compile it directly as a C source. The Zig side imports `stb_vorbis_c`,
    // the translation of the hand-rolled `stb_vorbis_decl.h` (prototypes
    // only), so the impl is not compiled into a second TU (duplicate-symbol
    // link error).
    const decode_module = b.addModule("labelle-audio-decode", .{
        .root_source_file = b.path("src/decode.zig"),
        .target = target,
        .optimize = optimize,
        // stb_vorbis.c pulls in <stdio.h>/<stdlib.h>/<math.h>; macOS links libc by
        // default but Linux CI needs it explicit, or the C TU fails to find the
        // headers. Propagates to any artifact that uses this module.
        .link_libc = true,
        // decode.zig reaches `wav`/`DecodedAudio` through the BASE module BY NAME
        // (not a path import of wav.zig). That's what lets a consumer import both
        // `labelle-audio` and `labelle-audio-decode` in one Compile: every shared
        // file (wav.zig, backend.zig) is rooted in exactly ONE module — the base —
        // and decode references it by name. A path import re-roots those files
        // into the decode module too → "file exists in two modules" (the
        // mixer+OGG case).
        .imports = &.{
            .{ .name = "labelle-audio", .module = audio_module },
        },
    });
    // For wasm32-emscripten, libc headers (<stdio.h>/<stdlib.h>/<math.h>) live
    // in the emscripten SDK sysroot, NOT on any default system path — so
    // `link_libc` alone (which only resolves libc at LINK time) leaves the
    // stb_vorbis.c COMPILE unable to find <stdio.h>. Add the emsdk sysroot
    // include path, gated to emscripten: from a valid `EMSDK` when one is set
    // (labelle-assembler#823, same rule as labelle-bgfx), else from the emsdk
    // package, which is the same one the backends pull (matching hash →
    // fetched once) and lazy so native builds never fetch it. The header
    // translations get the same path: they do not inherit the module's.
    const emscripten_sysroot = emscriptenSysroot(b, target);
    addDecoderC(b, decode_module, target, optimize, emscripten_sysroot);

    // -- `test`: built-in unit tests -----------------------------------
    // src/root.zig refAllDecls pulls in every module's inline tests
    // (wav decode, device_sink contract, mixer spinlock/mix).
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "labelle-core", .module = core_mod },
            },
        }),
    });

    // Round-trip + conformance tests that import the package by name.
    const root_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/root_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "labelle-audio", .module = audio_module },
                .{ .name = "labelle-core", .module = core_mod },
            },
        }),
    });

    // Inline tests for the OGG-capable decoder module. Built from
    // src/decode.zig with the stb_vorbis C source + include path attached, so
    // the WAV-dispatch + guard tests run AND the stb_vorbis symbols link.
    const decode_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/decode.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true, // stb_vorbis.c needs libc headers (Linux CI)
            .imports = &.{
                .{ .name = "labelle-audio", .module = audio_module },
            },
        }),
    });
    addDecoderC(b, decode_tests.root_module, target, optimize, emscripten_sysroot);

    // Regression guard (#391): import BOTH the base mixer module AND the OGG
    // decode module into ONE Compile — the mixer+OGG case v0.4.0 couldn't build.
    const both_modules_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/both_modules_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true, // decode module carries stb_vorbis (libc)
            .imports = &.{
                .{ .name = "labelle-audio", .module = audio_module },
                .{ .name = "labelle-audio-decode", .module = decode_module },
            },
        }),
    });

    // Fixture-driven MP3/OGG decode + resample-to-48k tests (labelle-bgfx#213).
    // A module root inside test/ so it can @embedFile test/fixtures/*.
    const decode_formats_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/decode_formats_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "labelle-audio-decode", .module = decode_module },
            },
        }),
    });

    const run_tests = b.addRunArtifact(tests);
    const run_root_tests = b.addRunArtifact(root_tests);
    const run_decode_tests = b.addRunArtifact(decode_tests);
    const run_both_modules_test = b.addRunArtifact(both_modules_test);
    const test_step = b.step("test", "Run labelle-audio unit tests");
    const threaded_wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_features_add = std.Target.wasm.featureSet(&.{ .atomics, .bulk_memory }),
    });
    const threaded_audio = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = threaded_wasm_target,
        .optimize = .safe,
        .single_threaded = false,
    });
    const threaded_wasm = b.addObject(.{
        .name = "threaded-wasm-audio",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/threaded_wasm.zig"),
            .target = threaded_wasm_target,
            .optimize = .safe,
            .single_threaded = false,
            .imports = &.{.{ .name = "labelle-audio", .module = threaded_audio }},
        }),
    });
    test_step.dependOn(&threaded_wasm.step);
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_root_tests.step);
    test_step.dependOn(&run_decode_tests.step);
    test_step.dependOn(&run_both_modules_test.step);
    test_step.dependOn(&b.addRunArtifact(decode_formats_test).step);

    // The wasm emsdk-source decision (assembler#823): external EMSDK vs the
    // package. Host-only, pure.
    const emsdk_source_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("emsdk_source.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(emsdk_source_tests).step);

    // -- `spec`: zspec behavioral specs --------------------------------
    const mixer_spec = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/mixer_spec.zig"),
            .target = target,
            .optimize = optimize,
            // The zspec runner's JUnit writer uses libc (std.c). macOS links it
            // by default; on Linux CI it must be explicit or the test fails to
            // compile.
            .link_libc = true,
            .imports = &.{
                .{ .name = "labelle-audio", .module = audio_module },
                .{ .name = "labelle-core", .module = core_mod },
            },
        }),
        .test_runner = .{ .path = zspec.path("src/runner.zig"), .mode = .simple },
    });
    const run_mixer_spec = b.addRunArtifact(mixer_spec);

    // The f32 output-path specs — `Mixer(NullSinkF32)` /
    // `mixF32`. Separate module from the i16 specs so each stays focused.
    const mixer_f32_spec = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/mixer_f32_spec.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "labelle-audio", .module = audio_module },
                .{ .name = "labelle-core", .module = core_mod },
            },
        }),
        .test_runner = .{ .path = zspec.path("src/runner.zig"), .mode = .simple },
    });
    const run_mixer_f32_spec = b.addRunArtifact(mixer_f32_spec);

    // Decode specs (issue #391): WAV path + OGG path + dispatch/guard
    // behaviour, driven against the OGG-capable `labelle-audio-decode` module
    // (so stb_vorbis is compiled + linked here). It re-exports `wav` so the
    // spec reaches `wav.buildWav` without a second `labelle-audio` import
    // (which would make wav.zig belong to two module roots).
    const decode_spec = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/decode_spec.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "labelle-audio-decode", .module = decode_module },
            },
        }),
        .test_runner = .{ .path = zspec.path("src/runner.zig"), .mode = .simple },
    });
    const run_decode_spec = b.addRunArtifact(decode_spec);

    const spec_step = b.step("spec", "Run zspec behavioral specs");
    spec_step.dependOn(&run_mixer_spec.step);
    spec_step.dependOn(&run_mixer_f32_spec.step);
    spec_step.dependOn(&run_decode_spec.step);
}

/// The decoder module's C side: the stb_vorbis TU (OGG) and the dr_mp3
/// implementation TU (MP3, `src/dr_mp3.c` includes the vendored
/// `src/dr_mp3.h` with `DR_MP3_IMPLEMENTATION`), with `src/` on the include
/// path for them, plus the Zig bindings `decode.zig` imports:
///
///   - `stb_vorbis_c`: `src/stb_vorbis_decl.h` (hand-rolled prototypes);
///   - `dr_mp3_c`: `src/dr_mp3.h` with `DR_MP3_NO_STDIO`, the macro
///     `src/dr_mp3.c` is compiled with (it shapes the declarations).
///
/// `emscripten_sysroot` is the emscripten libc include dir (wasm only): the
/// C compiles need it, and so do the translations, which see none of the
/// module's include paths.
fn addDecoderC(
    b: *std.Build,
    module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    emscripten_sysroot: ?std.Build.LazyPath,
) void {
    module.addCSourceFile(.{ .file = b.path("src/stb_vorbis.c"), .flags = &.{} });
    module.addCSourceFile(.{ .file = b.path("src/dr_mp3.c"), .flags = &.{} });
    module.addIncludePath(b.path("src"));
    if (emscripten_sysroot) |sysroot| module.addIncludePath(sysroot);

    const system_includes: []const std.Build.LazyPath = if (emscripten_sysroot) |sysroot|
        b.graph.arena.dupe(std.Build.LazyPath, &.{sysroot}) catch @panic("OOM")
    else
        &.{};
    addCBindings(b, module, target, optimize, .{
        .import_name = "stb_vorbis_c",
        .header = b.path("src/stb_vorbis_decl.h"),
        .include_dir = b.path("src"),
        .system_includes = system_includes,
    });
    addCBindings(b, module, target, optimize, .{
        .import_name = "dr_mp3_c",
        .header = b.path("src/dr_mp3.h"),
        .include_dir = b.path("src"),
        .system_includes = system_includes,
        .macros = &.{"DR_MP3_NO_STDIO"},
    });
}

/// An environment variable the configure logic branches on. The configure
/// cache key (Zig 0.17) holds the `-D` options and the target, NOT the
/// environment, so a cached configuration would keep answering with the
/// value from the run that produced it. There is no "depend on this
/// variable" declaration, so reading one poisons the configure cache.
fn configureEnv(b: *std.Build, key: []const u8) ?[]const u8 {
    b.graph.poisonCache();
    return b.graph.environ_map.get(key);
}

/// The emscripten libc include dir when building for wasm32-emscripten, else
/// null. The C sources (stb_vorbis.c, dr_mp3.c) need the emscripten libc
/// headers on their include path: they live in the emsdk sysroot, not on any
/// default path, and `link_libc` only covers the link step. Gated to
/// emscripten so native/other targets are untouched and never fetch the emsdk
/// package.
///
/// Source (emsdk_source.zig, the rule labelle-bgfx and labelle-imgui use): a
/// valid `EMSDK` (`upstream/emscripten/emcc` + `.emscripten`, as labelle-web's
/// provider exports it) supplies the sysroot, under `EM_CACHE` when set, filled
/// at configure time when cold; the emsdk package is then not fetched at all
/// (labelle-assembler#823). Otherwise `dependencyLazy` fetches the package on
/// first use, as before; its sysroot is populated by the backend's emsdk
/// install (the same package, deduplicated by hash). Null on the configure
/// pass before the package is fetched (the build runner fetches it and runs
/// build() again).
///
/// The choice depends on the environment (EMSDK, EM_CACHE), on files under
/// it, and (cold cache) on running embuilder right here. None of that is in
/// the configure cache key, so the wasm configure poisons the cache and runs
/// on every `zig build`, as on 0.16.
fn emscriptenSysroot(b: *std.Build, target: std.Build.ResolvedTarget) ?std.Build.LazyPath {
    if (target.result.os.tag != .emscripten) return null;
    const BuildFs = struct {
        b: *std.Build,
        pub fn exists(self: @This(), path: []const u8) bool {
            self.b.graph.poisonCache();
            std.Io.Dir.cwd().access(self.b.graph.io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => return false,
                // Anything else (permissions, I/O) is not "missing": report it
                // rather than silently falling back to the package.
                else => std.debug.panic("emsdk: cannot check EMSDK path '{s}': {s}", .{ path, @errorName(err) }),
            };
            return true;
        }
    };
    const source = emsdk_source.resolve(b.allocator, configureEnv(b, "EMSDK"), .{
        .emcc_name = emsdk_source.emccName(@import("builtin").target.os.tag),
        .em_cache = configureEnv(b, "EM_CACHE"),
    }, BuildFs{ .b = b });
    switch (source) {
        .external => |ext| {
            emsdk_source.ensureSysroot(b, ext);
            return b.graph.cwdRelativePath(ext.sysroot);
        },
        .package => {
            const emsdk = b.dependencyLazy("emsdk", .{}) catch return null;
            return emsdk.path("upstream/emscripten/cache/sysroot/include");
        },
    }
}
