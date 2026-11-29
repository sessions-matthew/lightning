const std = @import("std");
const ZigDevEnv = enum { bootstrap, core, full };
const ZigIoMode = enum { threaded, evented };
const ZigValueInterpretMode = enum { direct, by_name };

fn createZigCompilerModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    is_ios: bool,
    ios_sdk_path: []const u8,
    is_android: bool,
    ndk_include_dir: []const u8,
    ndk_sys_include_dir: []const u8,
    ndk_lib_dir: []const u8,
    skia_lib_dir: std.Build.LazyPath,
) *std.Build.Module {
    const opts = b.addOptions();
    opts.addOption(u32, "mem_leak_frames", 0);
    opts.addOption(bool, "have_llvm", false);
    opts.addOption(bool, "llvm_has_m68k", false);
    opts.addOption(bool, "llvm_has_csky", false);
    opts.addOption(bool, "llvm_has_arc", false);
    opts.addOption(bool, "llvm_has_xtensa", false);
    opts.addOption(bool, "debug_gpa", false);
    opts.addOption(ZigDevEnv, "dev", .full);
    opts.addOption(ZigIoMode, "io_mode", .threaded);
    opts.addOption(ZigValueInterpretMode, "value_interpret_mode", .direct);
    opts.addOption([:0]const u8, "version", "0.17.0");
    opts.addOption(std.SemanticVersion, "semver", .{ .major = 0, .minor = 17, .patch = 0 });
    opts.addOption(bool, "enable_debug_extensions", optimize == .debug);
    opts.addOption(bool, "enable_logging", false);
    opts.addOption(bool, "enable_tracy", false);
    opts.addOption(bool, "enable_tracy_callstack", false);
    opts.addOption(bool, "enable_tracy_allocation", false);
    opts.addOption(u32, "tracy_callstack_depth", 0);
    opts.addOption(bool, "value_tracing", false);

    const mod = b.createModule(.{
        .root_source_file = b.path("vendor/zig/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addOptions("build_options", opts);
    if (is_ios) addIosSdkPaths(b, mod, ios_sdk_path, skia_lib_dir);
    if (is_android) addAndroidNdkPaths(mod, ndk_include_dir, ndk_sys_include_dir, ndk_lib_dir, skia_lib_dir);
    return mod;
}

fn detectIosSdkPath(b: *std.Build, is_simulator: bool) []const u8 {
    const sdk_name = if (is_simulator) "iphonesimulator" else "iphoneos";
    var code: u8 = 0;
    const out = b.runAllowFail(&.{
        "/usr/bin/env",
        "DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer",
        "xcrun",
        "--sdk",
        sdk_name,
        "--show-sdk-path",
    }, &code, .ignore) catch "";
    const trimmed = std.mem.trim(u8, out, " \r\n\t");
    if (trimmed.len > 0) return trimmed;
    return if (is_simulator)
        "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator.sdk"
    else
        "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk";
}

fn detectAndroidNdkPath(b: *std.Build) []const u8 {
    if (std.c.getenv("ANDROID_NDK_HOME")) |ndk_z| {
        const ndk = std.mem.span(ndk_z);
        if (ndk.len > 0) return ndk;
    }
    if (std.c.getenv("ANDROID_NDK_ROOT")) |ndk_z| {
        const ndk = std.mem.span(ndk_z);
        if (ndk.len > 0) return ndk;
    }
    if (std.c.getenv("ANDROID_HOME")) |sdk_z| {
        const sdk = std.mem.span(sdk_z);
        const cand1 = b.fmt("{s}/ndk/27.1.12297006", .{sdk});
        if (std.c.access(@ptrCast(b.fmt("{s}\x00", .{cand1}).ptr), 0) == 0) return cand1;
        const cand2 = b.fmt("{s}/ndk/27.0.12077973", .{sdk});
        if (std.c.access(@ptrCast(b.fmt("{s}\x00", .{cand2}).ptr), 0) == 0) return cand2;
    }
    if (std.c.getenv("HOME")) |home_z| {
        const home = std.mem.span(home_z);
        const cand1 = b.fmt("{s}/Library/Android/sdk/ndk/27.1.12297006", .{home});
        if (std.c.access(@ptrCast(b.fmt("{s}\x00", .{cand1}).ptr), 0) == 0) return cand1;
        const cand2 = b.fmt("{s}/Library/Android/sdk/ndk/27.0.12077973", .{home});
        if (std.c.access(@ptrCast(b.fmt("{s}\x00", .{cand2}).ptr), 0) == 0) return cand2;
    }
    return "android-ndk-not-found";
}

fn depExists(rel_z: [:0]const u8) bool {
    return std.c.access(rel_z.ptr, 0) == 0;
}

fn ensureBuildDependencies(
    b: *std.Build,
    cpu_arch: std.Target.Cpu.Arch,
    is_ios: bool,
    is_ios_sim: bool,
    is_windows: bool,
    is_android: bool,
    is_web: bool,
) void {
    const need_zig_src = is_ios or is_android;
    if (!depExists("assets/zig/lib/std/std.zig") or (need_zig_src and !depExists("vendor/zig/src/main.zig"))) {
        std.debug.print("[deps] Preparing Zig 0.17.0 {s}...\n", .{
            if (need_zig_src) "library + compiler source" else "library",
        });
        _ = b.run(&.{
            "python3",
            "scripts/prepare_vendor_zig.py",
            if (need_zig_src) "--compiler-src" else "--lib-only",
        });
    }
    b.dependOnFileMetadata(b.path("assets/zig/lib/std/std.zig"));
    if (need_zig_src) {
        b.dependOnFileMetadata(b.path("vendor/zig/src/main.zig"));
    }

    if (!is_windows and !is_web) {
        if (!depExists("vendor/zsh/Src/init.c") or !depExists("vendor/zsh/zsh_slot_remap.h")) {
            std.debug.print("[deps] Preparing embedded Zsh 5.9...\n", .{});
            _ = b.run(&.{ "python3", "scripts/prepare_vendor_zsh.py" });
        }
        if (!depExists("vendor/toybox/generated/config.h") or !depExists("vendor/toybox/lightning_toybox_shim.c")) {
            std.debug.print("[deps] Preparing embedded Toybox 0.8.15...\n", .{});
            _ = b.run(&.{ "python3", "scripts/prepare_vendor_toybox.py" });
        }
        b.dependOnFileMetadata(b.path("vendor/zsh/Src/init.c"));
        b.dependOnFileMetadata(b.path("vendor/zsh/zsh_slot_remap.h"));
        b.dependOnFileMetadata(b.path("vendor/toybox/generated/config.h"));
        b.dependOnFileMetadata(b.path("vendor/toybox/lightning_toybox_shim.c"));
    }

    if (is_ios) {
        if (is_ios_sim) {
            const sentinel: [:0]const u8 = "vendor/skiasharp/lib/ios-sim/libSkiaSharp.framework/libSkiaSharp";
            if (!depExists(sentinel)) {
                std.debug.print("[deps] Fetching iOS SkiaSharp frameworks...\n", .{});
                _ = b.run(&.{ "bash", "scripts/fetch_ios_skiasharp.sh" });
            }
            b.dependOnFileMetadata(b.path(sentinel));
        } else {
            const sentinel_fw: [:0]const u8 = "vendor/skiasharp/lib/ios-device/libSkiaSharp.framework/libSkiaSharp";
            const sentinel_tbd: [:0]const u8 = "vendor/skiasharp/lib/ios-device/libSystem_ios.tbd";
            if (!depExists(sentinel_fw) or !depExists(sentinel_tbd)) {
                std.debug.print("[deps] Fetching iOS SkiaSharp frameworks...\n", .{});
                _ = b.run(&.{ "bash", "scripts/fetch_ios_skiasharp.sh" });
            }
            b.dependOnFileMetadata(b.path(sentinel_fw));
            b.dependOnFileMetadata(b.path(sentinel_tbd));
        }
    }

    if (is_android) {
        const sentinel: [:0]const u8 = if (cpu_arch == .aarch64)
            "vendor/skiasharp/lib/android-arm64/libSkiaSharp.so"
        else if (cpu_arch == .arm)
            "vendor/skiasharp/lib/android-arm/libSkiaSharp.so"
        else if (cpu_arch == .x86_64)
            "vendor/skiasharp/lib/android-x64/libSkiaSharp.so"
        else
            "vendor/skiasharp/lib/android-x86/libSkiaSharp.so";
        if (!depExists(sentinel)) {
            std.debug.print("[deps] Fetching Android SkiaSharp libraries...\n", .{});
            _ = b.run(&.{ "bash", "scripts/fetch_android_skiasharp.sh" });
        }
        b.dependOnFileMetadata(b.path(sentinel));
    }

    if (is_web) {
        const sentinel: [:0]const u8 = "vendor/skiasharp/lib/web/libSkiaSharp.a";
        if (!depExists(sentinel)) {
            std.debug.print("[deps] Fetching WebAssembly SkiaSharp library...\n", .{});
            _ = b.run(&.{ "bash", "scripts/fetch_web_skiasharp.sh" });
        }
        b.dependOnFileMetadata(b.path(sentinel));
    }
}

fn addIosSdkPaths(b: *std.Build, mod: *std.Build.Module, sdk_path: []const u8, skia_lib_dir: std.Build.LazyPath) void {
    mod.addLibraryPath(skia_lib_dir);
    mod.addSystemFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sdk_path}) });
    mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sdk_path}) });
    mod.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sdk_path}) });
}

fn addAndroidNdkPaths(mod: *std.Build.Module, ndk_include_dir: []const u8, ndk_sys_include_dir: []const u8, ndk_lib_dir: []const u8, skia_lib_dir: std.Build.LazyPath) void {
    mod.addSystemIncludePath(.{ .cwd_relative = ndk_include_dir });
    mod.addSystemIncludePath(.{ .cwd_relative = ndk_sys_include_dir });
    mod.addLibraryPath(.{ .cwd_relative = ndk_lib_dir });
    mod.addLibraryPath(skia_lib_dir);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const hot_wasm_opt = b.option(bool, "hot_wasm", "Enable full-app WebAssembly hot-reload guest on mobile/desktop") orelse false;

    const is_macos = (target.result.os.tag == .macos);
    const is_ios = (target.result.os.tag == .ios);
    const is_ios_sim = is_ios and (target.result.abi == .simulator);
    const is_windows = (target.result.os.tag == .windows);
    const is_android = (target.result.os.tag == .linux) and (target.result.abi == .android or target.result.abi == .androideabi);
    const is_linux = (target.result.os.tag == .linux) and !is_android;
    const is_web = (target.result.os.tag == .emscripten);

    ensureBuildDependencies(b, target.result.cpu.arch, is_ios, is_ios_sim, is_windows, is_android, is_web);

    const ios_sdk_path = if (is_ios) detectIosSdkPath(b, is_ios_sim) else "";

    const ndk_path = if (is_android) detectAndroidNdkPath(b) else "";
    const ndk_target_triple = if (target.result.cpu.arch == .aarch64)
        "aarch64-linux-android"
    else if (target.result.cpu.arch == .arm)
        "arm-linux-androideabi"
    else if (target.result.cpu.arch == .x86_64)
        "x86_64-linux-android"
    else
        "i686-linux-android";
    const ndk_api_level: u32 = 26;
    const ndk_host = "darwin-x86_64";
    const ndk_sysroot = if (is_android) b.fmt("{s}/toolchains/llvm/prebuilt/{s}/sysroot", .{ ndk_path, ndk_host }) else "";
    const ndk_include_dir = if (is_android) b.fmt("{s}/usr/include", .{ndk_sysroot}) else "";
    const ndk_sys_include_dir = if (is_android) b.fmt("{s}/usr/include/{s}", .{ ndk_sysroot, ndk_target_triple }) else "";
    const ndk_lib_dir = if (is_android) b.fmt("{s}/usr/lib/{s}/{d}", .{ ndk_sysroot, ndk_target_triple, ndk_api_level }) else "";

    const android_libc_file: ?std.Build.LazyPath = if (is_android) blk: {
        const wf = b.addWriteFiles();
        const content = b.fmt(
            \\include_dir={s}
            \\sys_include_dir={s}
            \\crt_dir={s}
            \\msvc_lib_dir=
            \\kernel32_lib_dir=
            \\cc_dir={s}
            \\darwin_sdk_dir=
            \\
        , .{ ndk_include_dir, ndk_sys_include_dir, ndk_lib_dir, ndk_lib_dir });
        break :blk wf.add("android_libc.txt", content);
    } else null;

    const skia_lib_dir = if (is_ios)
        (if (is_ios_sim)
            b.path("vendor/skiasharp/lib/ios-sim")
        else
            b.path("vendor/skiasharp/lib/ios-device"))
    else if (is_android)
        (if (target.result.cpu.arch == .aarch64)
            b.path("vendor/skiasharp/lib/android-arm64")
        else if (target.result.cpu.arch == .arm)
            b.path("vendor/skiasharp/lib/android-arm")
        else if (target.result.cpu.arch == .x86_64)
            b.path("vendor/skiasharp/lib/android-x64")
        else
            b.path("vendor/skiasharp/lib/android-x86"))
    else if (is_windows)
        (if (target.result.cpu.arch == .aarch64)
            b.path("vendor/skiasharp/lib/win-arm64")
        else
            b.path("vendor/skiasharp/lib/win-x64"))
    else if (is_linux)
        (if (target.result.cpu.arch == .aarch64)
            b.path("vendor/skiasharp/lib/linux-arm64")
        else if (target.result.cpu.arch == .arm)
            b.path("vendor/skiasharp/lib/linux-arm")
        else
            b.path("vendor/skiasharp/lib/linux-x64"))
    else if (is_web)
        b.path("vendor/skiasharp/lib/web")
    else
        b.path("vendor/skiasharp/lib");

    // ========================================================================
    // 1. Framework Modules (`skia`, `ui`, `platform`)
    // ========================================================================

    // Compile mobile UI/App targets with `.fast` by default even under Xcode `-Doptimize=Debug`
    // so the userspace Linux VM (`ags`/`codex`) and Skia/UI paths run at full speed on iOS/Android.
    const app_target_opt: std.builtin.OptimizeMode = if ((is_ios or is_android) and optimize == .debug) .fast else optimize;

    // Core `skia` module (idiomatic Zig wrapper + direct extern C bindings, zero @cImport)
    const skia_mod = b.addModule("skia", .{
        .root_source_file = b.path("src/skia/root.zig"),
        .target = target,
        .optimize = app_target_opt,
        .link_libc = true,
    });
    if (is_ios) addIosSdkPaths(b, skia_mod, ios_sdk_path, skia_lib_dir);
    if (is_android) addAndroidNdkPaths(skia_mod, ndk_include_dir, ndk_sys_include_dir, ndk_lib_dir, skia_lib_dir);
    skia_mod.addLibraryPath(skia_lib_dir);
    skia_mod.linkSystemLibrary("SkiaSharp", .{});
    if (!is_windows and !is_ios and !is_android and !is_web) {
        skia_mod.addRPath(skia_lib_dir);
    }

    // `ui` module (2-phase input/paint widget toolkit, layout engine, SkTextBlob cache)
    // Only embed the in-process Zig compiler on mobile ports (iOS/Android) where spawning a `zig` subprocess is unavailable.
    const ui_mod = b.addModule("ui", .{
        .root_source_file = b.path("src/ui/root.zig"),
        .target = target,
        .optimize = app_target_opt,
        .imports = &.{
            .{ .name = "skia", .module = skia_mod },
        },
    });
    if (is_ios or is_android) {
        const zig_compiler_mod = createZigCompilerModule(
            b,
            target,
            app_target_opt,
            is_ios,
            ios_sdk_path,
            is_android,
            ndk_include_dir,
            ndk_sys_include_dir,
            ndk_lib_dir,
            skia_lib_dir,
        );
        ui_mod.addImport("zig_compiler", zig_compiler_mod);
    }
    if (is_macos) {
        ui_mod.linkFramework("CoreGraphics", .{});
        ui_mod.linkFramework("CoreFoundation", .{});
        ui_mod.linkFramework("PDFKit", .{});
        ui_mod.linkFramework("AVFoundation", .{});
        ui_mod.linkFramework("CoreMedia", .{});
        ui_mod.linkFramework("CoreVideo", .{});
    } else if (is_ios) {
        addIosSdkPaths(b, ui_mod, ios_sdk_path, skia_lib_dir);
        ui_mod.linkFramework("CoreGraphics", .{});
        ui_mod.linkFramework("CoreFoundation", .{});
        ui_mod.linkFramework("AVFoundation", .{});
        ui_mod.linkFramework("CoreMedia", .{});
        ui_mod.linkFramework("CoreVideo", .{});
    } else if (is_android) {
        addAndroidNdkPaths(ui_mod, ndk_include_dir, ndk_sys_include_dir, ndk_lib_dir, skia_lib_dir);
    }

    // `platform` module (C-ABI plugin boundary, StateStore, dylib hot-loader, OS window hosts)
    // Always optimize `platform` (including the userspace AArch64 CPU VM) in Debug builds so desktop & iOS/Android
    // run Linux guests at full speed, while keeping `platform_tests` at the user's `optimize` mode for safety checks.
    const platform_opt: std.builtin.OptimizeMode = if (optimize == .debug) .fast else optimize;
    const configurePlatformModule = struct {
        fn configure(
            bld: *std.Build,
            mod: *std.Build.Module,
            mac: bool,
            ios: bool,
            ios_sdk: []const u8,
            and_os: bool,
            n_inc: []const u8,
            n_sys: []const u8,
            n_lib: []const u8,
            win: bool,
            skia_dir: std.Build.LazyPath,
        ) void {
            if (mac) {
                mod.linkFramework("Cocoa", .{});
                mod.linkSystemLibrary("objc", .{});
            } else if (ios) {
                addIosSdkPaths(bld, mod, ios_sdk, skia_dir);
                mod.linkFramework("UIKit", .{});
                mod.linkFramework("Foundation", .{});
                mod.linkFramework("Metal", .{});
                mod.linkFramework("QuartzCore", .{});
                mod.linkFramework("CoreFoundation", .{});
                mod.linkFramework("CoreGraphics", .{});
                mod.linkFramework("CoreText", .{});
                mod.linkFramework("AVFoundation", .{});
                mod.linkSystemLibrary("objc", .{});
            } else if (and_os) {
                addAndroidNdkPaths(mod, n_inc, n_sys, n_lib, skia_dir);
                mod.linkSystemLibrary("android", .{});
                mod.linkSystemLibrary("log", .{});
                mod.linkSystemLibrary("EGL", .{});
                mod.linkSystemLibrary("GLESv2", .{});
            } else if (win) {
                mod.linkSystemLibrary("user32", .{});
                mod.linkSystemLibrary("gdi32", .{});
                mod.linkSystemLibrary("comdlg32", .{});
                mod.linkSystemLibrary("dwmapi", .{});
                mod.linkSystemLibrary("ole32", .{});
                mod.linkSystemLibrary("shell32", .{});
                mod.linkSystemLibrary("ws2_32", .{});
            }
        }
    }.configure;

    const platform_mod = b.addModule("platform", .{
        .root_source_file = b.path("src/platform/root.zig"),
        .target = target,
        .optimize = platform_opt,
        .link_libc = true,
        .imports = &.{
            .{ .name = "skia", .module = skia_mod },
        },
    });
    configurePlatformModule(b, platform_mod, is_macos, is_ios, ios_sdk_path, is_android, ndk_include_dir, ndk_sys_include_dir, ndk_lib_dir, is_windows, skia_lib_dir);

    const platform_test_mod = if (platform_opt == optimize) platform_mod else blk: {
        const tm = b.createModule(.{
            .root_source_file = b.path("src/platform/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "skia", .module = skia_mod },
            },
        });
        configurePlatformModule(b, tm, is_macos, is_ios, ios_sdk_path, is_android, ndk_include_dir, ndk_sys_include_dir, ndk_lib_dir, is_windows, skia_lib_dir);
        break :blk tm;
    };
    ui_mod.addImport("platform", platform_mod);
    if (!is_windows and !is_web) {
        const zsh_opt: std.builtin.OptimizeMode = if ((is_ios or is_android) and optimize == .debug) .fast else optimize;
        const zsh_lib = addEmbeddedZshLibrary(
            b,
            target,
            zsh_opt,
            is_ios,
            ios_sdk_path,
            is_android,
            ndk_include_dir,
            ndk_sys_include_dir,
            ndk_lib_dir,
            skia_lib_dir,
        );
        ui_mod.linkLibrary(zsh_lib);
        const toybox_lib = addEmbeddedToyboxLibrary(
            b,
            target,
            zsh_opt,
            is_ios,
            ios_sdk_path,
            is_android,
            ndk_include_dir,
            ndk_sys_include_dir,
            ndk_lib_dir,
            skia_lib_dir,
        );
        ui_mod.linkLibrary(toybox_lib);
        if (is_ios) {
            const install_zsh_lib = b.addInstallArtifact(zsh_lib, .{});
            b.getInstallStep().dependOn(&install_zsh_lib.step);
            const install_toybox_lib = b.addInstallArtifact(toybox_lib, .{});
            b.getInstallStep().dependOn(&install_toybox_lib.step);
        }
    }

    // Lightweight `plugin_sdk` module for standalone `.dylib`/`.dll` editor plugins (zero Skia linkage!)
    const plugin_opt: std.builtin.OptimizeMode = if (optimize == .debug) .fast else optimize;
    const plugin_sdk_mod = b.addModule("plugin_sdk", .{
        .root_source_file = b.path("src/platform/plugin_sdk.zig"),
        .target = target,
        .optimize = plugin_opt,
        .link_libc = true,
    });

    // Main Application Module (`src/app/main.zig`)
    const app_mod = b.createModule(.{
        .root_source_file = b.path("src/app/main.zig"),
        .target = target,
        .optimize = app_target_opt,
        .link_libc = true,
        .imports = &.{
            .{ .name = "skia", .module = skia_mod },
            .{ .name = "ui", .module = ui_mod },
            .{ .name = "platform", .module = platform_mod },
        },
    });
    if (is_ios) addIosSdkPaths(b, app_mod, ios_sdk_path, skia_lib_dir);
    if (is_android) addAndroidNdkPaths(app_mod, ndk_include_dir, ndk_sys_include_dir, ndk_lib_dir, skia_lib_dir);

    // ========================================================================
    // 2. Host Executable (`lightning` / `skia-window`) or Mobile Artifacts
    // ========================================================================
    const window_root_mod = b.createModule(.{
        .root_source_file = b.path("src/window_main.zig"),
        .target = target,
        .optimize = app_target_opt,
        .link_libc = true,
        .imports = if (is_ios or is_android or is_web)
            &.{
                .{ .name = "skia", .module = skia_mod },
                .{ .name = "platform", .module = platform_mod },
                .{ .name = "app", .module = app_mod },
            }
        else
            &.{
                .{ .name = "skia", .module = skia_mod },
                .{ .name = "platform", .module = platform_mod },
            },
    });
    if (is_ios) addIosSdkPaths(b, window_root_mod, ios_sdk_path, skia_lib_dir);
    if (is_android) addAndroidNdkPaths(window_root_mod, ndk_include_dir, ndk_sys_include_dir, ndk_lib_dir, skia_lib_dir);

    const bundled_zig_lib = b.path("assets/zig/lib");

    const extension_specs = [_]struct { name: []const u8, src: []const u8 }{
        .{ .name = "doc_metrics", .src = "plugins/doc_metrics.zig" },
        .{ .name = "cpp_lsp", .src = "plugins/cpp_lsp.zig" },
        .{ .name = "java_lsp", .src = "plugins/java_lsp.zig" },
        .{ .name = "go_lsp", .src = "plugins/go_lsp.zig" },
        .{ .name = "sv_lsp", .src = "plugins/sv_lsp.zig" },
        .{ .name = "zig_lsp", .src = "plugins/zig_lsp.zig" },
        .{ .name = "rust_lsp", .src = "plugins/rust_lsp.zig" },
        .{ .name = "python_lsp", .src = "plugins/python_lsp.zig" },
        .{ .name = "ts_lsp", .src = "plugins/ts_lsp.zig" },
        .{ .name = "hdl_lsp", .src = "plugins/hdl_lsp.zig" },
        .{ .name = "rtl_sim", .src = "plugins/rtl_sim.zig" },
        .{ .name = "hex_inspector", .src = "plugins/hex_inspector.zig" },
        .{ .name = "lldb_debug", .src = "plugins/lldb_debug.zig" },
        .{ .name = "git_lens", .src = "plugins/git_lens.zig" },
        .{ .name = "pdf_reader", .src = "plugins/pdf_reader.zig" },
    };

    // Portable WebAssembly Editor Plugins (`plugins/*.zig` -> `zig-out/wasm-plugins/*.wasm`)
    const wasm_plugins_step = b.step("wasm-plugins", "Compile all 15 editor plugins to portable wasm32-wasi modules in zig-out/wasm-plugins/");
    const wasm_plugin_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });
    const wasm_plugin_sdk_mod = b.addModule("wasm_plugin_sdk", .{
        .root_source_file = b.path("src/platform/plugin_sdk.zig"),
        .target = wasm_plugin_target,
        .optimize = .ReleaseSmall,
        .link_libc = true,
    });
    for (extension_specs) |spec| {
        const wasm_exe = addWasmExtensionPlugin(b, spec.name, spec.src, wasm_plugin_target, .ReleaseSmall, wasm_plugin_sdk_mod);
        const install_wasm = b.addInstallArtifact(wasm_exe, .{
            .dest_dir = .{ .override = .{ .custom = "wasm-plugins" } },
        });
        wasm_plugins_step.dependOn(&install_wasm.step);
        if (is_ios or is_android) {
            b.getInstallStep().dependOn(&install_wasm.step);
        }
    }

    // Full-App WebAssembly Guest (`src/app/wasm_guest.zig` -> `zig-out/wasm/lightning_guest.wasm`)
    const wasm_guest_step = b.step("wasm-guest", "Compile full Lightning IDE to portable wasm32-wasi reactor zig-out/wasm/lightning_guest.wasm");
    const wasm_guest_opt: std.builtin.OptimizeMode = if (optimize == .debug) .fast else optimize;
    const wasm_skia_mod = b.createModule(.{
        .root_source_file = b.path("src/skia/root.zig"),
        .target = wasm_plugin_target,
        .optimize = wasm_guest_opt,
        .link_libc = true,
    });
    const wasm_platform_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/root.zig"),
        .target = wasm_plugin_target,
        .optimize = wasm_guest_opt,
        .link_libc = true,
        .imports = &.{
            .{ .name = "skia", .module = wasm_skia_mod },
        },
    });
    const wasm_ui_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/root.zig"),
        .target = wasm_plugin_target,
        .optimize = wasm_guest_opt,
        .link_libc = true,
        .imports = &.{
            .{ .name = "skia", .module = wasm_skia_mod },
            .{ .name = "platform", .module = wasm_platform_mod },
        },
    });
    const wasm_guest_exe = b.addExecutable(.{
        .name = "lightning_guest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/app/wasm_guest.zig"),
            .target = wasm_plugin_target,
            .optimize = wasm_guest_opt,
            .strip = (wasm_guest_opt != .debug),
            .link_libc = true,
            .imports = &.{
                .{ .name = "skia", .module = wasm_skia_mod },
                .{ .name = "ui", .module = wasm_ui_mod },
                .{ .name = "platform", .module = wasm_platform_mod },
            },
        }),
    });
    wasm_guest_exe.wasi_exec_model = .reactor;
    wasm_guest_exe.entry = .disabled;
    wasm_guest_exe.rdynamic = true;
    wasm_guest_exe.stack_size = 8 * 1024 * 1024;
    const install_wasm_guest = b.addInstallArtifact(wasm_guest_exe, .{
        .dest_dir = .{ .override = .{ .custom = "wasm" } },
    });
    wasm_guest_step.dependOn(&install_wasm_guest.step);
    if (hot_wasm_opt and (is_ios or is_android)) {
        b.getInstallStep().dependOn(&install_wasm_guest.step);
    }

    if (is_android) {
        const android_lib = b.addLibrary(.{
            .name = "lightning",
            .linkage = .dynamic,
            .root_module = window_root_mod,
            .zig_lib_dir = bundled_zig_lib,
        });
        if (android_libc_file) |libc_f| {
            android_lib.setLibCFile(libc_f);
        }
        android_lib.root_module.linkSystemLibrary("android", .{});
        android_lib.root_module.linkSystemLibrary("log", .{});
        android_lib.root_module.linkSystemLibrary("EGL", .{});
        android_lib.root_module.linkSystemLibrary("GLESv2", .{});

        const install_android_lib = b.addInstallArtifact(android_lib, .{});
        b.getInstallStep().dependOn(&install_android_lib.step);

        const jni_arch_dir = if (target.result.cpu.arch == .aarch64)
            "arm64-v8a"
        else if (target.result.cpu.arch == .arm)
            "armeabi-v7a"
        else if (target.result.cpu.arch == .x86_64)
            "x86_64"
        else
            "x86";

        const jni_dest = b.fmt("android/app/src/main/jniLibs/{s}", .{jni_arch_dir});
        const install_jni_lib = b.addInstallFileWithDir(
            android_lib.getEmittedBin(),
            .{ .custom = jni_dest },
            "liblightning.so",
        );
        b.getInstallStep().dependOn(&install_jni_lib.step);
    } else if (is_ios) {
        const window_exe = b.addExecutable(.{
            .name = "lightning",
            .root_module = window_root_mod,
            .zig_lib_dir = bundled_zig_lib,
        });
        window_exe.root_module.linkFramework("UIKit", .{});
        window_exe.root_module.linkFramework("Foundation", .{});
        window_exe.root_module.linkFramework("Metal", .{});
        window_exe.root_module.linkFramework("QuartzCore", .{});
        window_exe.root_module.linkFramework("CoreFoundation", .{});
        window_exe.root_module.linkFramework("CoreGraphics", .{});
        window_exe.root_module.linkFramework("CoreText", .{});
        window_exe.root_module.linkFramework("AVFoundation", .{});
        window_exe.root_module.linkSystemLibrary("objc", .{});
        if (!is_ios_sim) {
            window_exe.root_module.linkSystemLibrary("System_ios", .{});
        }
        window_exe.root_module.addRPath(.{ .cwd_relative = "@executable_path/Frameworks" });
        const install_window_exe = b.addInstallArtifact(window_exe, .{});
        b.getInstallStep().dependOn(&install_window_exe.step);

        // Also emit static library `liblightning_ios.a` so `ios/Lightning.xcodeproj` can link it with Xcode
        const ios_static_mod = b.createModule(.{
            .root_source_file = b.path("src/window_main.zig"),
            .target = target,
            .optimize = app_target_opt,
            .link_libc = true,
            .imports = &.{
                .{ .name = "skia", .module = skia_mod },
                .{ .name = "platform", .module = platform_mod },
                .{ .name = "app", .module = app_mod },
            },
        });
        addIosSdkPaths(b, ios_static_mod, ios_sdk_path, skia_lib_dir);

        const ios_static_lib = b.addLibrary(.{
            .name = "lightning_ios",
            .linkage = .static,
            .root_module = ios_static_mod,
            .zig_lib_dir = bundled_zig_lib,
        });
        ios_static_lib.bundle_compiler_rt = true;
        const install_ios_static = b.addInstallArtifact(ios_static_lib, .{});
        b.getInstallStep().dependOn(&install_ios_static.step);
    } else if (is_web) {
        const web_lib = b.addLibrary(.{
            .name = "lightning_web",
            .linkage = .static,
            .root_module = window_root_mod,
        });
        web_lib.bundle_compiler_rt = true;
        const install_web_lib = b.addInstallArtifact(web_lib, .{});
        b.getInstallStep().dependOn(&install_web_lib.step);
    } else {
        // Desktop Host & Hot-Reloadable Plugins
        const install_dylib = if (is_windows) blk: {
            const win_dll_path = if (target.result.cpu.arch == .aarch64)
                b.path("vendor/skiasharp/lib/win-arm64/libSkiaSharp.dll")
            else
                b.path("vendor/skiasharp/lib/win-x64/libSkiaSharp.dll");
            const inst_bin = b.addInstallBinFile(win_dll_path, "libSkiaSharp.dll");
            const inst_lib = b.addInstallLibFile(win_dll_path, "libSkiaSharp.dll");
            b.getInstallStep().dependOn(&inst_lib.step);
            break :blk inst_bin;
        } else if (is_linux) blk: {
            const linux_so_path = if (target.result.cpu.arch == .aarch64)
                b.path("vendor/skiasharp/lib/linux-arm64/libSkiaSharp.so")
            else if (target.result.cpu.arch == .arm)
                b.path("vendor/skiasharp/lib/linux-arm/libSkiaSharp.so")
            else
                b.path("vendor/skiasharp/lib/linux-x64/libSkiaSharp.so");
            const inst_so = b.addInstallLibFile(linux_so_path, "libSkiaSharp.so");
            const inst_soname = b.addInstallLibFile(linux_so_path, "libSkiaSharp.so.153.0.0");
            b.getInstallStep().dependOn(&inst_soname.step);
            break :blk inst_so;
        } else b.addInstallLibFile(
            b.path("vendor/skiasharp/lib/libSkiaSharp.dylib"),
            "libSkiaSharp.dylib",
        );
        b.getInstallStep().dependOn(&install_dylib.step);

        const window_exe = b.addExecutable(.{
            .name = "lightning",
            .root_module = window_root_mod,
            .zig_lib_dir = bundled_zig_lib,
        });
        if (is_macos) {
            window_exe.root_module.linkFramework("Cocoa", .{});
            window_exe.root_module.linkFramework("Metal", .{});
            window_exe.root_module.linkFramework("QuartzCore", .{});
            window_exe.root_module.linkFramework("CoreFoundation", .{});
            window_exe.root_module.linkFramework("CoreVideo", .{});
            window_exe.root_module.linkSystemLibrary("objc", .{});
            window_exe.root_module.addRPath(.{ .cwd_relative = "@executable_path/../lib" });
        } else if (is_windows) {
            window_exe.subsystem = .windows;
            window_exe.root_module.linkSystemLibrary("user32", .{});
            window_exe.root_module.linkSystemLibrary("gdi32", .{});
            window_exe.root_module.linkSystemLibrary("comdlg32", .{});
            window_exe.root_module.linkSystemLibrary("dwmapi", .{});
            window_exe.root_module.linkSystemLibrary("ole32", .{});
            window_exe.root_module.linkSystemLibrary("shell32", .{});
            window_exe.root_module.linkSystemLibrary("ws2_32", .{});
        } else if (is_linux) {
            window_exe.root_module.addRPath(.{ .cwd_relative = "$ORIGIN/../lib" });
        }
        const install_window_exe = b.addInstallArtifact(window_exe, .{});
        b.getInstallStep().dependOn(&install_window_exe.step);

        // Also install skia-window alias in zig-out/bin for backward compatibility
        const install_window_alias = b.addInstallArtifact(window_exe, .{
            .dest_sub_path = if (is_windows) "skia-window.exe" else "skia-window",
        });
        b.getInstallStep().dependOn(&install_window_alias.step);

        // Main Editor Application (`src/app/main.zig` -> `libeditor_app.dylib`)
        const editor_app_lib = b.addLibrary(.{
            .name = "editor_app",
            .linkage = .dynamic,
            .root_module = app_mod,
            .zig_lib_dir = bundled_zig_lib,
        });
        if (is_macos) {
            editor_app_lib.root_module.addRPath(.{ .cwd_relative = "@loader_path" });
        } else if (is_linux) {
            editor_app_lib.root_module.addRPath(.{ .cwd_relative = "$ORIGIN" });
        } else if (is_windows) {
            editor_app_lib.root_module.linkSystemLibrary("ws2_32", .{});
        }
        const install_editor_app = b.addInstallArtifact(editor_app_lib, .{});
        b.getInstallStep().dependOn(&install_editor_app.step);

        // Native Zig `.dylib` Editor Extensions (`plugins/*.zig` -> `zig-out/plugins/lib*.dylib`)
        const plugins_step = b.step("plugins", "Compile native Zig .dylib editor plugins into zig-out/plugins/");

        const app_step = b.step("app", "Recompile only libeditor_app.dylib for live hot-reloading");
        app_step.dependOn(&install_editor_app.step);

        const run_step = b.step("run", "Run the Lightning application");
        const run_editor_cmd = b.addRunArtifact(window_exe);
        run_editor_cmd.step.dependOn(&install_dylib.step);
        run_editor_cmd.step.dependOn(&install_window_exe.step);
        run_editor_cmd.step.dependOn(&install_editor_app.step);

        for (extension_specs) |spec| {
            const ext_lib = addEditorExtensionPlugin(b, spec.name, spec.src, target, plugin_opt, plugin_sdk_mod);
            const install_ext = b.addInstallArtifact(ext_lib, .{
                .dest_dir = .{ .override = .{ .custom = "plugins" } },
            });
            b.getInstallStep().dependOn(&install_ext.step);
            plugins_step.dependOn(&install_ext.step);
            run_editor_cmd.step.dependOn(&install_ext.step);
        }

        run_editor_cmd.addArgs(&.{ "--dylib", "zig-out/lib/libeditor_app.dylib", "--title", "Lightning" });
        run_editor_cmd.addPassthruArgs();
        run_step.dependOn(&run_editor_cmd.step);

        // Keep `run-window` alias for convenience
        const run_window_step = b.step("run-window", "Run the main Editor application (alias for `run`)");
        run_window_step.dependOn(&run_editor_cmd.step);

        // ====================================================================
        // 4. Dedicated Feature Examples (`examples/`)
        // ====================================================================

        // Example A: Studio Showcase (`examples/studio/main.zig`)
        const studio_lib = addHotReloadPlugin(b, "example_studio", "examples/studio/main.zig", target, optimize, skia_mod, ui_mod, platform_mod);
        const install_studio = b.addInstallArtifact(studio_lib, .{});

        const studio_step = b.step("example-studio", "Recompile only libexample_studio.dylib for hot-reloading");
        studio_step.dependOn(&install_studio.step);

        const run_studio_step = b.step("run-studio", "Run the Studio feature showcase example (animation, scissor, useState)");
        const run_studio_cmd = b.addRunArtifact(window_exe);
        run_studio_cmd.step.dependOn(&install_dylib.step);
        run_studio_cmd.step.dependOn(&install_window_exe.step);
        run_studio_cmd.step.dependOn(&install_studio.step);
        run_studio_cmd.addArgs(&.{ "--dylib", "zig-out/lib/libexample_studio.dylib", "--title", "Example: Zig + Skia Studio" });
        run_studio_cmd.addPassthruArgs();
        run_studio_step.dependOn(&run_studio_cmd.step);

        // Example B: Scrollable Containers (`examples/scrollable/main.zig`)
        const scrollable_lib = addHotReloadPlugin(b, "example_scrollable", "examples/scrollable/main.zig", target, optimize, skia_mod, ui_mod, platform_mod);
        const install_scrollable = b.addInstallArtifact(scrollable_lib, .{});

        const scrollable_step = b.step("example-scrollable", "Recompile only libexample_scrollable.dylib for hot-reloading");
        scrollable_step.dependOn(&install_scrollable.step);

        const run_scrollable_step = b.step("run-scrollable", "Run the Scrollable containers & virtual feed example");
        const run_scrollable_cmd = b.addRunArtifact(window_exe);
        run_scrollable_cmd.step.dependOn(&install_dylib.step);
        run_scrollable_cmd.step.dependOn(&install_window_exe.step);
        run_scrollable_cmd.step.dependOn(&install_scrollable.step);
        run_scrollable_cmd.addArgs(&.{ "--dylib", "zig-out/lib/libexample_scrollable.dylib", "--title", "Example: Scrollable Containers" });
        run_scrollable_cmd.addPassthruArgs();
        run_scrollable_step.dependOn(&run_scrollable_cmd.step);

        // Example C: Headless Raster CLI Demo (`examples/raster_cli/main.zig`)
        const raster_cli_exe = b.addExecutable(.{
            .name = "example-raster-cli",
            .zig_lib_dir = bundled_zig_lib,
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/raster_cli/main.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "skia", .module = skia_mod },
                    .{ .name = "ui", .module = ui_mod },
                    .{ .name = "platform", .module = platform_mod },
                },
            }),
        });
        if (is_macos) {
            raster_cli_exe.root_module.addRPath(.{ .cwd_relative = "@executable_path/../lib" });
        } else if (is_linux) {
            raster_cli_exe.root_module.addRPath(.{ .cwd_relative = "$ORIGIN/../lib" });
        }
        const install_raster_cli = b.addInstallArtifact(raster_cli_exe, .{});

        const run_raster_step = b.step("run-raster-cli", "Run the headless Skia raster PNG encoding CLI example");
        const run_raster_cmd = b.addRunArtifact(raster_cli_exe);
        run_raster_cmd.step.dependOn(&install_dylib.step);
        run_raster_cmd.step.dependOn(&install_raster_cli.step);
        run_raster_cmd.step.dependOn(&install_studio.step);
        run_raster_cmd.step.dependOn(&install_editor_app.step);
        run_raster_cmd.step.dependOn(plugins_step);
        run_raster_cmd.addPassthruArgs();
        run_raster_step.dependOn(&run_raster_cmd.step);

        // Example D: Markdown Renderer Showcase (`examples/markdown/main.zig`)
        const markdown_lib = addHotReloadPlugin(b, "example_markdown", "examples/markdown/main.zig", target, optimize, skia_mod, ui_mod, platform_mod);
        const install_markdown = b.addInstallArtifact(markdown_lib, .{});
        run_raster_cmd.step.dependOn(&install_markdown.step);

        const markdown_step = b.step("example-markdown", "Recompile only libexample_markdown.dylib for hot-reloading");
        markdown_step.dependOn(&install_markdown.step);

        const run_markdown_step = b.step("run-markdown", "Run the Markdown renderer component showcase example");
        const run_markdown_cmd = b.addRunArtifact(window_exe);
        run_markdown_cmd.step.dependOn(&install_dylib.step);
        run_markdown_cmd.step.dependOn(&install_window_exe.step);
        run_markdown_cmd.step.dependOn(&install_markdown.step);
        run_markdown_cmd.addArgs(&.{ "--dylib", "zig-out/lib/libexample_markdown.dylib", "--title", "Example: Markdown Renderer" });
        run_markdown_cmd.addPassthruArgs();
        run_markdown_step.dependOn(&run_markdown_cmd.step);

        // Example E: Text & Code Editor Showcase (`examples/code_editor/main.zig`)
        const code_editor_lib = addHotReloadPlugin(b, "example_code_editor", "examples/code_editor/main.zig", target, optimize, skia_mod, ui_mod, platform_mod);
        const install_code_editor = b.addInstallArtifact(code_editor_lib, .{});

        const code_editor_step = b.step("example-code-editor", "Recompile only libexample_code_editor.dylib for hot-reloading");
        code_editor_step.dependOn(&install_code_editor.step);

        const run_code_editor_step = b.step("run-code-editor", "Run the interactive Text & Code Editor component showcase example");
        const run_code_editor_cmd = b.addRunArtifact(window_exe);
        run_code_editor_cmd.step.dependOn(&install_dylib.step);
        run_code_editor_cmd.step.dependOn(&install_window_exe.step);
        run_code_editor_cmd.step.dependOn(&install_code_editor.step);
        run_code_editor_cmd.addArgs(&.{ "--dylib", "zig-out/lib/libexample_code_editor.dylib", "--title", "Example: Text & Code Editor" });
        run_code_editor_cmd.addPassthruArgs();
        run_code_editor_step.dependOn(&run_code_editor_cmd.step);

        // Example F: Isolated UI Reconciler Showcase (`examples/reconciler/main.zig`)
        const reconciler_lib = addHotReloadPlugin(b, "example_reconciler", "examples/reconciler/main.zig", target, optimize, skia_mod, ui_mod, platform_mod);
        const install_reconciler = b.addInstallArtifact(reconciler_lib, .{});

        const reconciler_step = b.step("example-reconciler", "Recompile only libexample_reconciler.dylib for hot-reloading");
        reconciler_step.dependOn(&install_reconciler.step);

        const run_reconciler_step = b.step("run-reconciler", "Run the isolated Two-Pass Settling & Retained Reconciler workbench");
        const run_reconciler_cmd = b.addRunArtifact(window_exe);
        run_reconciler_cmd.step.dependOn(&install_dylib.step);
        run_reconciler_cmd.step.dependOn(&install_window_exe.step);
        run_reconciler_cmd.step.dependOn(&install_reconciler.step);
        run_reconciler_cmd.addArgs(&.{ "--dylib", "zig-out/lib/libexample_reconciler.dylib", "--title", "Example: UI Reconciler" });
        run_reconciler_cmd.addPassthruArgs();
        run_reconciler_step.dependOn(&run_reconciler_cmd.step);

        // Build all examples step
        const examples_step = b.step("examples", "Compile all example programs and plugins");
        examples_step.dependOn(&install_studio.step);
        examples_step.dependOn(&install_scrollable.step);
        examples_step.dependOn(&install_raster_cli.step);
        examples_step.dependOn(&install_markdown.step);
        examples_step.dependOn(&install_code_editor.step);
        examples_step.dependOn(&install_reconciler.step);

        // ====================================================================
        // 5. Unit Tests (`zig build test`)
        // ====================================================================
        const skia_tests = b.addTest(.{ .root_module = skia_mod, .zig_lib_dir = bundled_zig_lib });
        const run_skia_tests = b.addRunArtifact(skia_tests);

        const ui_tests = b.addTest(.{ .root_module = ui_mod, .zig_lib_dir = bundled_zig_lib });
        const run_ui_tests = b.addRunArtifact(ui_tests);

        const platform_tests = b.addTest(.{ .root_module = platform_test_mod, .zig_lib_dir = bundled_zig_lib });
        const run_platform_tests = b.addRunArtifact(platform_tests);

        const app_tests = b.addTest(.{ .root_module = editor_app_lib.root_module, .zig_lib_dir = bundled_zig_lib });
        const run_app_tests = b.addRunArtifact(app_tests);
        run_app_tests.step.dependOn(&install_editor_app.step);
        run_app_tests.step.dependOn(plugins_step);

        const reconciler_example_tests = b.addTest(.{ .root_module = reconciler_lib.root_module, .zig_lib_dir = bundled_zig_lib });
        const run_reconciler_example_tests = b.addRunArtifact(reconciler_example_tests);

        const debug_protocol_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("plugins/debug_protocol.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .zig_lib_dir = bundled_zig_lib,
        });
        const run_debug_protocol_tests = b.addRunArtifact(debug_protocol_tests);

        const debug_svd_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("plugins/debug_svd.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .zig_lib_dir = bundled_zig_lib,
        });
        const run_debug_svd_tests = b.addRunArtifact(debug_svd_tests);

        const lldb_debug_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("plugins/lldb_debug.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "plugin_sdk", .module = plugin_sdk_mod },
                },
            }),
            .zig_lib_dir = bundled_zig_lib,
        });
        const run_lldb_debug_tests = b.addRunArtifact(lldb_debug_tests);

        const test_step = b.step("test", "Run all framework and app unit tests");
        test_step.dependOn(&run_skia_tests.step);
        test_step.dependOn(&run_ui_tests.step);
        test_step.dependOn(&run_platform_tests.step);
        test_step.dependOn(&run_app_tests.step);
        test_step.dependOn(&run_debug_protocol_tests.step);
        test_step.dependOn(&run_debug_svd_tests.step);
        test_step.dependOn(&run_lldb_debug_tests.step);
        test_step.dependOn(&run_reconciler_example_tests.step);

        const wasm_e2e_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/platform/wasm_e2e_test.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "skia", .module = skia_mod },
                    .{ .name = "platform", .module = platform_mod },
                },
            }),
            .zig_lib_dir = bundled_zig_lib,
        });
        const run_wasm_e2e_tests = b.addRunArtifact(wasm_e2e_tests);
        run_wasm_e2e_tests.step.dependOn(&install_wasm_guest.step);
        run_wasm_e2e_tests.step.dependOn(wasm_plugins_step);

        const test_wasm_step = b.step("test-wasm", "Run full-app + plugin Wasm E2E integration tests");
        test_wasm_step.dependOn(&run_wasm_e2e_tests.step);

        const linux_guest_target = b.resolveTargetQuery(.{
            .cpu_arch = .aarch64,
            .os_tag = .linux,
            .abi = .musl,
        });
        const linux_guest_specs = [_]struct { name: []const u8, src: []const u8 }{
            .{ .name = "vm_reserve_sparse", .src = "tests/linux_vm_guests/vm_reserve_sparse.zig" },
            .{ .name = "proc_and_self_exec", .src = "tests/linux_vm_guests/proc_and_self_exec.zig" },
            .{ .name = "unix_socket_longpath", .src = "tests/linux_vm_guests/unix_socket_longpath.zig" },
            .{ .name = "threads_futex_epoll", .src = "tests/linux_vm_guests/threads_futex_epoll.zig" },
            .{ .name = "tty_vterm_handshake", .src = "tests/linux_vm_guests/tty_vterm_handshake.zig" },
            .{ .name = "cpu_fp_simd", .src = "tests/linux_vm_guests/cpu_fp_simd.zig" },
        };
        const linux_guests_step = b.step("linux-vm-guests", "Cross-compile aarch64-linux-musl guest test ELF binaries");
        for (linux_guest_specs) |gspec| {
            const guest_exe = b.addExecutable(.{
                .name = gspec.name,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(gspec.src),
                    .target = linux_guest_target,
                    .optimize = .safe,
                    .link_libc = true,
                }),
            });
            const install_guest = b.addInstallArtifact(guest_exe, .{
                .dest_dir = .{ .override = .{ .custom = "linux-vm-guests" } },
            });
            linux_guests_step.dependOn(&install_guest.step);
        }

        const linux_vm_e2e_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/ui/linux_vm_e2e_test.zig"),
                .target = target,
                .optimize = platform_opt,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "skia", .module = skia_mod },
                    .{ .name = "ui", .module = ui_mod },
                    .{ .name = "platform", .module = platform_mod },
                },
            }),
            .zig_lib_dir = bundled_zig_lib,
        });
        const run_linux_vm_e2e_tests = b.addRunArtifact(linux_vm_e2e_tests);
        run_linux_vm_e2e_tests.step.dependOn(linux_guests_step);
        const test_linux_vm_step = b.step("test-linux-vm", "Run real aarch64-linux-musl ELF64 guest VM integration tests");
        test_linux_vm_step.dependOn(&run_linux_vm_e2e_tests.step);
        test_step.dependOn(&run_linux_vm_e2e_tests.step);

        const linux_bench_guest_specs = [_]struct { name: []const u8, src: []const u8 }{
            .{ .name = "call_stack_frames", .src = "examples/linux_vm/call_stack_frames.zig" },
            .{ .name = "large_code_dispatch", .src = "examples/linux_vm/large_code_dispatch.zig" },
            .{ .name = "alu_atomics_branch", .src = "examples/linux_vm/alu_atomics_branch.zig" },
            .{ .name = "neon_json_simd", .src = "examples/linux_vm/neon_json_simd.zig" },
            .{ .name = "libc_mem_ops", .src = "examples/linux_vm/libc_mem_ops.zig" },
            .{ .name = "epoll_pipe_rpc", .src = "examples/linux_vm/epoll_pipe_rpc.zig" },
        };
        const linux_bench_guests_step = b.step("linux-vm-bench-guests", "Cross-compile targeted aarch64-linux-musl VM benchmark guest binaries");
        for (linux_bench_guest_specs) |gspec| {
            const bench_guest_exe = b.addExecutable(.{
                .name = gspec.name,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(gspec.src),
                    .target = linux_guest_target,
                    .optimize = .fast,
                    .strip = false,
                    .link_libc = true,
                }),
            });
            const install_bench_guest = b.addInstallArtifact(bench_guest_exe, .{
                .dest_dir = .{ .override = .{ .custom = "linux-vm-bench" } },
            });
            linux_bench_guests_step.dependOn(&install_bench_guest.step);
        }

        const linux_vm_bench_exe = b.addExecutable(.{
            .name = "editor-linux-vm-bench",
            .zig_lib_dir = bundled_zig_lib,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/platform/linux_vm_bench.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "platform", .module = platform_mod },
                },
            }),
        });
        if (is_macos) {
            linux_vm_bench_exe.root_module.addRPath(.{ .cwd_relative = "@executable_path/../lib" });
        } else if (is_linux) {
            linux_vm_bench_exe.root_module.addRPath(.{ .cwd_relative = "$ORIGIN/../lib" });
        }
        const install_linux_vm_bench = b.addInstallArtifact(linux_vm_bench_exe, .{});
        const bench_linux_vm_step = b.step("bench-linux-vm", "Profile userspace AArch64 Linux VM across targeted musl guest workloads");
        const run_linux_vm_bench_cmd = b.addRunArtifact(linux_vm_bench_exe);
        run_linux_vm_bench_cmd.step.dependOn(linux_bench_guests_step);
        run_linux_vm_bench_cmd.step.dependOn(&install_linux_vm_bench.step);
        run_linux_vm_bench_cmd.addPassthruArgs();
        bench_linux_vm_step.dependOn(&run_linux_vm_bench_cmd.step);

        // ====================================================================
        // 6. Automated Performance Benchmarks (`zig build bench` & `zig build microbench`)
        // ====================================================================
        const wasm_bench_exe = b.addExecutable(.{
            .name = "editor-wasm-bench",
            .zig_lib_dir = bundled_zig_lib,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/platform/wasm_bench.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "skia", .module = skia_mod },
                    .{ .name = "platform", .module = platform_mod },
                },
            }),
        });
        if (is_macos) {
            wasm_bench_exe.root_module.addRPath(.{ .cwd_relative = "@executable_path/../lib" });
        } else if (is_linux) {
            wasm_bench_exe.root_module.addRPath(.{ .cwd_relative = "$ORIGIN/../lib" });
        }
        const install_wasm_bench = b.addInstallArtifact(wasm_bench_exe, .{});
        const bench_wasm_step = b.step("bench-wasm", "Benchmark Wasm full-app and plugin execution latency");
        const run_wasm_bench_cmd = b.addRunArtifact(wasm_bench_exe);
        run_wasm_bench_cmd.step.dependOn(&install_dylib.step);
        run_wasm_bench_cmd.step.dependOn(&install_wasm_guest.step);
        run_wasm_bench_cmd.step.dependOn(wasm_plugins_step);
        run_wasm_bench_cmd.step.dependOn(&install_wasm_bench.step);
        run_wasm_bench_cmd.addPassthruArgs();
        bench_wasm_step.dependOn(&run_wasm_bench_cmd.step);
        const microbench_exe = b.addExecutable(.{
            .name = "editor-microbench",
            .zig_lib_dir = bundled_zig_lib,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/bench_main.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "skia", .module = skia_mod },
                    .{ .name = "ui", .module = ui_mod },
                    .{ .name = "platform", .module = platform_mod },
                },
            }),
        });
        if (is_macos) {
            microbench_exe.root_module.addRPath(.{ .cwd_relative = "@executable_path/../lib" });
        } else if (is_linux) {
            microbench_exe.root_module.addRPath(.{ .cwd_relative = "$ORIGIN/../lib" });
        }
        const install_microbench = b.addInstallArtifact(microbench_exe, .{});
        b.getInstallStep().dependOn(&install_microbench.step);

        const microbench_step = b.step("microbench", "Run headless subsystem microbenchmarks (TextCache, Damage, CodeEditor, Layout, I/O)");
        const run_microbench_cmd = b.addRunArtifact(microbench_exe);
        run_microbench_cmd.step.dependOn(&install_dylib.step);
        run_microbench_cmd.step.dependOn(&install_microbench.step);
        run_microbench_cmd.addPassthruArgs();
        microbench_step.dependOn(&run_microbench_cmd.step);

        const bench_step = b.step("bench", "Run scriptable performance benchmark (typing scenario, 300 frames)");
        const run_bench_cmd = b.addRunArtifact(window_exe);
        run_bench_cmd.step.dependOn(&install_dylib.step);
        run_bench_cmd.step.dependOn(&install_window_exe.step);
        run_bench_cmd.step.dependOn(&install_editor_app.step);
        run_bench_cmd.addArgs(&.{
            "--dylib", "zig-out/lib/libeditor_app.dylib",
            "--bench",
            "--frames", "300",
            "--scenario", "typing",
        });
        run_bench_cmd.addPassthruArgs();
        bench_step.dependOn(&run_bench_cmd.step);

        // 7. Apple Instruments Profiler (`zig build xctrace`)
        const xctrace_step = b.step("xctrace", "Record an Apple Instruments Time Profiler trace (zig-out/editor_profile.trace)");
        const run_xctrace_cmd = b.addSystemCommand(&.{
            "sh",
            "-c",
            "rm -rf zig-out/editor_profile.trace && DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun xctrace record --template 'Time Profiler' --output zig-out/editor_profile.trace --launch -- ./zig-out/bin/lightning --dylib zig-out/lib/libeditor_app.dylib --bench --frames 300 --scenario scroll",
        });
        run_xctrace_cmd.step.dependOn(&install_dylib.step);
        run_xctrace_cmd.step.dependOn(&install_window_exe.step);
        run_xctrace_cmd.step.dependOn(&install_editor_app.step);
        xctrace_step.dependOn(&run_xctrace_cmd.step);

        // ====================================================================
        // 8. macOS Packaging (`zig build package` & `zig build bundle`)
        // ====================================================================
        const package_step = b.step("package", "Assemble self-contained macOS Lightning.app bundle, Lightning.dmg, and Lightning-macos.zip");
        const package_cmd = b.addSystemCommand(&.{
            "python3",
            "scripts/package_macos.py",
        });
        package_cmd.step.dependOn(&install_dylib.step);
        package_cmd.step.dependOn(&install_window_exe.step);
        package_cmd.step.dependOn(&install_editor_app.step);
        package_cmd.step.dependOn(plugins_step);
        package_step.dependOn(&package_cmd.step);

        const bundle_step = b.step("bundle", "Alias for `package` (assemble macOS Lightning.app)");
        bundle_step.dependOn(&package_cmd.step);
    }

    // ========================================================================
    // 9. Cross-Compilation Steps (Windows, Linux, iOS, Android)
    // ========================================================================
    const windows_step = b.step("windows", "Cross-compile self-contained Windows x86_64 distribution into zig-out/windows/");
    const windows_cmd = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
        "-Dtarget=x86_64-windows-gnu",
        "--prefix",
        "zig-out/windows",
    });
    windows_step.dependOn(&windows_cmd.step);

    const linux_step = b.step("linux", "Cross-compile self-contained Linux x86_64 distribution into zig-out/linux/");
    const linux_cmd = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
        "-Dtarget=x86_64-linux-gnu",
        "--prefix",
        "zig-out/linux",
    });
    linux_step.dependOn(&linux_cmd.step);

    const linux_armv7_step = b.step("linux-armv7", "Cross-compile self-contained Linux ARMv7 hardfloat distribution into zig-out/linux-armv7/");
    const linux_armv7_cmd = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
        "-Dtarget=arm-linux-gnueabihf",
        "-Dcpu=generic+v7a",
        "--prefix",
        "zig-out/linux-armv7",
    });
    linux_armv7_step.dependOn(&linux_armv7_cmd.step);

    // iOS Cross-Compile, Bundle, Xcode & Simulator Smoke Test Steps
    const ios_sim_step = b.step("ios-sim", "Cross-compile and package Lightning.app for iOS Simulator (aarch64-ios-simulator)");
    const ios_sim_cmd = b.addSystemCommand(&.{
        "bash",
        "scripts/package_ios.sh",
        "sim",
    });
    ios_sim_step.dependOn(&ios_sim_cmd.step);

    const ios_device_step = b.step("ios-device", "Cross-compile and package Lightning.app for iOS Device (aarch64-ios)");
    const ios_device_cmd = b.addSystemCommand(&.{
        "bash",
        "scripts/package_ios.sh",
        "device",
    });
    ios_device_step.dependOn(&ios_device_cmd.step);

    const xcode_sim_step = b.step("xcode-sim", "Build ios/Lightning.xcodeproj via xcodebuild for iOS Simulator");
    const xcode_sim_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        "DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer",
        "xcodebuild",
        "-project",
        "ios/Lightning.xcodeproj",
        "-scheme",
        "Lightning",
        "-sdk",
        "iphonesimulator",
        "-configuration",
        "Debug",
        "CODE_SIGNING_ALLOWED=NO",
        "build",
    });
    xcode_sim_step.dependOn(&xcode_sim_cmd.step);

    const xcode_device_step = b.step("xcode-device", "Build ios/Lightning.xcodeproj via xcodebuild for iOS Device");
    const xcode_device_cmd = b.addSystemCommand(&.{
        "/usr/bin/env",
        "DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer",
        "xcodebuild",
        "-project",
        "ios/Lightning.xcodeproj",
        "-scheme",
        "Lightning",
        "-sdk",
        "iphoneos",
        "-configuration",
        "Debug",
        "build",
    });
    xcode_device_step.dependOn(&xcode_device_cmd.step);

    const test_ios_step = b.step("test-ios", "Build and run Lightning.app in iOS Simulator to verify UIScene, CAMetalLayer, and Skia GPU rendering");
    const test_ios_cmd = b.addSystemCommand(&.{
        "bash",
        "scripts/test_ios_sim.sh",
    });
    test_ios_step.dependOn(&test_ios_cmd.step);

    // Android Cross-Compile & Packaging Steps
    const android_step = b.step("android", "Cross-compile Lightning shared library (liblightning.so) for Android (aarch64-linux-android)");
    const android_cmd = b.addSystemCommand(&.{
        "bash",
        "scripts/package_android.sh",
        "build",
    });
    android_step.dependOn(&android_cmd.step);

    const android_apk_step = b.step("android-apk", "Cross-compile and package debug APK for Android");
    const android_apk_cmd = b.addSystemCommand(&.{
        "bash",
        "scripts/package_android.sh",
        "apk",
    });
    android_apk_step.dependOn(&android_apk_cmd.step);

    const android_run_step = b.step("android-run", "Build, package, install, and run Lightning APK on connected Android device/emulator");
    const android_run_cmd = b.addSystemCommand(&.{
        "bash",
        "scripts/package_android.sh",
        "run",
    });
    android_run_step.dependOn(&android_run_cmd.step);

    // WebAssembly / Emscripten Browser Steps
    const web_step = b.step("web", "Cross-compile and package Lightning WebAssembly bundle into zig-out/web/");
    const web_cmd = b.addSystemCommand(&.{
        "bash",
        "scripts/package_web.sh",
        "build",
    });
    web_step.dependOn(&web_cmd.step);

    const web_serve_step = b.step("web-serve", "Build and serve Lightning WebAssembly bundle on http://localhost:8080");
    const web_serve_cmd = b.addSystemCommand(&.{
        "bash",
        "scripts/package_web.sh",
        "serve",
    });
    web_serve_step.dependOn(&web_serve_cmd.step);

    const fetch_deps_step = b.step("fetch-deps", "Fetch and patch all on-demand vendor & mobile/web dependencies");
    const fetch_zig_cmd = b.addSystemCommand(&.{ "python3", "scripts/prepare_vendor_zig.py", "--compiler-src" });
    const fetch_zsh_cmd = b.addSystemCommand(&.{ "python3", "scripts/prepare_vendor_zsh.py" });
    const fetch_toybox_cmd = b.addSystemCommand(&.{ "python3", "scripts/prepare_vendor_toybox.py" });
    const fetch_ios_skia_cmd = b.addSystemCommand(&.{ "bash", "scripts/fetch_ios_skiasharp.sh" });
    const fetch_android_skia_cmd = b.addSystemCommand(&.{ "bash", "scripts/fetch_android_skiasharp.sh" });
    const fetch_web_skia_cmd = b.addSystemCommand(&.{ "bash", "scripts/fetch_web_skiasharp.sh" });
    fetch_deps_step.dependOn(&fetch_zig_cmd.step);
    fetch_deps_step.dependOn(&fetch_zsh_cmd.step);
    fetch_deps_step.dependOn(&fetch_toybox_cmd.step);
    fetch_deps_step.dependOn(&fetch_ios_skia_cmd.step);
    fetch_deps_step.dependOn(&fetch_android_skia_cmd.step);
    fetch_deps_step.dependOn(&fetch_web_skia_cmd.step);
}

fn addHotReloadPlugin(
    b: *std.Build,
    name: []const u8,
    root_src: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    skia_mod: *std.Build.Module,
    ui_mod: *std.Build.Module,
    platform_mod: *std.Build.Module,
) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = name,
        .linkage = .dynamic,
        .zig_lib_dir = b.path("assets/zig/lib"),
        .root_module = b.createModule(.{
            .root_source_file = b.path(root_src),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "skia", .module = skia_mod },
                .{ .name = "ui", .module = ui_mod },
                .{ .name = "platform", .module = platform_mod },
            },
        }),
    });
    if (target.result.os.tag == .macos) {
        lib.root_module.addRPath(.{ .cwd_relative = "@loader_path" });
    } else if (target.result.os.tag == .linux) {
        lib.root_module.addRPath(.{ .cwd_relative = "$ORIGIN" });
    } else if (target.result.os.tag == .windows) {
        lib.root_module.linkSystemLibrary("ws2_32", .{});
    }
    return lib;
}

fn addEditorExtensionPlugin(
    b: *std.Build,
    name: []const u8,
    root_src: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    plugin_sdk_mod: *std.Build.Module,
) *std.Build.Step.Compile {
    return b.addLibrary(.{
        .name = name,
        .linkage = .dynamic,
        .zig_lib_dir = b.path("assets/zig/lib"),
        .root_module = b.createModule(.{
            .root_source_file = b.path(root_src),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "plugin_sdk", .module = plugin_sdk_mod },
            },
        }),
    });
}

fn addWasmExtensionPlugin(
    b: *std.Build,
    name: []const u8,
    root_src: []const u8,
    wasm_target: std.Build.ResolvedTarget,
    wasm_opt: std.builtin.OptimizeMode,
    wasm_plugin_sdk_mod: *std.Build.Module,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root_src),
            .target = wasm_target,
            .optimize = wasm_opt,
            .strip = (wasm_opt != .debug),
            .link_libc = true,
            .imports = &.{
                .{ .name = "plugin_sdk", .module = wasm_plugin_sdk_mod },
            },
        }),
    });
    exe.wasi_exec_model = .reactor;
    exe.entry = .disabled;
    exe.rdynamic = true;
    exe.stack_size = 1 * 1024 * 1024;
    return exe;
}

fn addEmbeddedZshLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    is_ios: bool,
    ios_sdk_path: []const u8,
    is_android: bool,
    ndk_include_dir: []const u8,
    ndk_sys_include_dir: []const u8,
    ndk_lib_dir: []const u8,
    skia_lib_dir: std.Build.LazyPath,
) *std.Build.Step.Compile {
    const zsh_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_c = .off,
    });
    if (is_ios) {
        addIosSdkPaths(b, zsh_mod, ios_sdk_path, skia_lib_dir);
    } else if (is_android) {
        addAndroidNdkPaths(zsh_mod, ndk_include_dir, ndk_sys_include_dir, ndk_lib_dir, skia_lib_dir);
    }
    zsh_mod.addIncludePath(b.path("vendor/zsh"));
    zsh_mod.addIncludePath(b.path("vendor/zsh/Src"));
    zsh_mod.addIncludePath(b.path("vendor/zsh/Src/Builtins"));
    zsh_mod.addIncludePath(b.path("vendor/zsh/Src/Modules"));
    zsh_mod.addIncludePath(b.path("vendor/zsh/Src/Zle"));

    const core_flags: []const []const u8 = &.{
        "-std=gnu11",
        "-DLIGHTNING_EMBEDDED_ZSH=1",
        "-DHAVE_CONFIG_H=1",
        "-fvisibility=hidden",
        "-fno-sanitize=undefined",
        "-Wno-everything",
        "-include",
        "vendor/zsh/lightning_zsh_shim.h",
    };
    const core_files: []const []const u8 = &.{
        "Src/builtin.c",
        "Src/compat.c",
        "Src/cond.c",
        "Src/context.c",
        "Src/exec.c",
        "Src/glob.c",
        "Src/hashnameddir.c",
        "Src/hashtable.c",
        "Src/hist.c",
        "Src/init.c",
        "Src/input.c",
        "Src/jobs.c",
        "Src/lex.c",
        "Src/linklist.c",
        "Src/loop.c",
        "Src/math.c",
        "Src/mem.c",
        "Src/module.c",
        "Src/openssh_bsd_setres_id.c",
        "Src/options.c",
        "Src/params.c",
        "Src/parse.c",
        "Src/pattern.c",
        "Src/prompt.c",
        "Src/signals.c",
        "Src/signames.c",
        "Src/sort.c",
        "Src/string.c",
        "Src/subst.c",
        "Src/text.c",
        "Src/utils.c",
        "Src/Builtins/rlimits.c",
        "Src/Builtins/sched.c",
        "Src/Modules/datetime.c",
        "Src/Modules/errnames.c",
        "Src/Modules/files.c",
        "Src/Modules/langinfo.c",
        "Src/Modules/mapfile.c",
        "Src/Modules/mathfunc.c",
        "Src/Modules/nearcolor.c",
        "Src/Modules/param_private.c",
        "Src/Modules/parameter.c",
        "Src/Modules/regex.c",
        "Src/Modules/stat.c",
        "Src/Modules/system.c",
        "Src/Modules/termcap.c",
        "Src/Modules/zprof.c",
        "Src/Modules/zselect.c",
        "Src/Modules/zutil.c",
        "Src/Zle/compcore.c",
        "Src/Zle/compctl.c",
        "Src/Zle/complete.c",
        "Src/Zle/complist.c",
        "Src/Zle/compmatch.c",
        "Src/Zle/compresult.c",
        "Src/Zle/computil.c",
        "Src/Zle/deltochar.c",
        "Src/Zle/textobjects.c",
        "Src/Zle/zle_bindings.c",
        "Src/Zle/zle_hist.c",
        "Src/Zle/zle_keymap.c",
        "Src/Zle/zle_main.c",
        "Src/Zle/zle_misc.c",
        "Src/Zle/zle_move.c",
        "Src/Zle/zle_params.c",
        "Src/Zle/zle_refresh.c",
        "Src/Zle/zle_thingy.c",
        "Src/Zle/zle_tricky.c",
        "Src/Zle/zle_utils.c",
        "Src/Zle/zle_vi.c",
        "Src/Zle/zle_word.c",
        "Src/Zle/zleparameter.c",
    };
    for (0..9) |slot_id| {
        const slot_define = b.fmt("-DLIGHTNING_ZSH_SLOT_ID={d}", .{slot_id});
        var slot_core_flags: [9][]const u8 = undefined;
        slot_core_flags[0] = slot_define;
        @memcpy(slot_core_flags[1..], core_flags);
        zsh_mod.addCSourceFiles(.{
            .root = b.path("vendor/zsh"),
            .files = core_files,
            .flags = &slot_core_flags,
        });
        zsh_mod.addCSourceFiles(.{
            .root = b.path("vendor/zsh"),
            .files = &.{"lightning_zsh_shim.c"},
            .flags = &.{
                slot_define,
                "-std=gnu11",
                "-DLIGHTNING_ZSH_SHIM_IMPL=1",
                "-DHAVE_CONFIG_H=1",
                "-fno-sanitize=undefined",
                "-Wall",
                "-Wextra",
            },
        });
    }

    return b.addLibrary(.{
        .name = "zsh_embedded",
        .linkage = .static,
        .root_module = zsh_mod,
    });
}

fn addEmbeddedToyboxLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    is_ios: bool,
    ios_sdk_path: []const u8,
    is_android: bool,
    ndk_include_dir: []const u8,
    ndk_sys_include_dir: []const u8,
    ndk_lib_dir: []const u8,
    skia_lib_dir: std.Build.LazyPath,
) *std.Build.Step.Compile {
    const tb_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_c = .off,
    });
    if (is_ios) {
        addIosSdkPaths(b, tb_mod, ios_sdk_path, skia_lib_dir);
    } else if (is_android) {
        addAndroidNdkPaths(tb_mod, ndk_include_dir, ndk_sys_include_dir, ndk_lib_dir, skia_lib_dir);
    }
    tb_mod.addIncludePath(b.path("vendor/toybox"));

    tb_mod.addCSourceFiles(.{
        .root = b.path("vendor/toybox"),
        .files = &.{"lightning_toybox_shim.c"},
        .flags = &.{
            "-std=gnu11",
            "-funsigned-char",
            "-fvisibility=hidden",
            "-fno-sanitize=undefined",
            "-Wno-unused-parameter",
            "-Wno-macro-redefined",
            "-Wall",
            "-Wextra",
        },
    });

    const core_files: []const []const u8 = &.{
        "main.c",
        "lib/args.c",
        "lib/commas.c",
        "lib/deflate.c",
        "lib/dirtree.c",
        "lib/elf.c",
        "lib/env.c",
        "lib/hash.c",
        "lib/lib.c",
        "lib/llist.c",
        "lib/net.c",
        "lib/password.c",
        "lib/portability.c",
        "lib/tty.c",
        "lib/utf8.c",
        "lib/xwrap.c",
        "toys/lsb/gzip.c",
        "toys/lsb/hostname.c",
        "toys/lsb/md5sum.c",
        "toys/lsb/mktemp.c",
        "toys/lsb/seq.c",
        "toys/other/ascii.c",
        "toys/other/base64.c",
        "toys/other/bzcat.c",
        "toys/other/clear.c",
        "toys/other/count.c",
        "toys/other/dos2unix.c",
        "toys/other/factor.c",
        "toys/other/fmt.c",
        "toys/other/hd.c",
        "toys/other/help.c",
        "toys/other/mcookie.c",
        "toys/other/printenv.c",
        "toys/other/pwgen.c",
        "toys/other/readelf.c",
        "toys/other/readlink.c",
        "toys/other/reset.c",
        "toys/other/rev.c",
        "toys/other/sha3sum.c",
        "toys/other/shred.c",
        "toys/other/shuf.c",
        "toys/other/stat.c",
        "toys/other/tac.c",
        "toys/other/timeout.c",
        "toys/other/truncate.c",
        "toys/other/usleep.c",
        "toys/other/uuidgen.c",
        "toys/other/which.c",
        "toys/other/xxd.c",
        "toys/other/yes.c",
        "toys/pending/awk.c",
        "toys/pending/bc.c",
        "toys/pending/csplit.c",
        "toys/pending/diff.c",
        "toys/pending/expr.c",
        "toys/pending/hexdump.c",
        "toys/pending/tr.c",
        "toys/pending/xzcat.c",
        "toys/posix/basename.c",
        "toys/posix/cal.c",
        "toys/posix/cat.c",
        "toys/posix/chmod.c",
        "toys/posix/cksum.c",
        "toys/posix/cmp.c",
        "toys/posix/comm.c",
        "toys/posix/cp.c",
        "toys/posix/cpio.c",
        "toys/posix/cut.c",
        "toys/posix/date.c",
        "toys/posix/dd.c",
        "toys/posix/df.c",
        "toys/posix/dirname.c",
        "toys/posix/du.c",
        "toys/posix/echo.c",
        "toys/posix/env.c",
        "toys/posix/expand.c",
        "toys/posix/false.c",
        "toys/posix/file.c",
        "toys/posix/find.c",
        "toys/posix/fold.c",
        "toys/posix/getconf.c",
        "toys/posix/grep.c",
        "toys/posix/head.c",
        "toys/posix/id.c",
        "toys/posix/link.c",
        "toys/posix/ln.c",
        "toys/posix/ls.c",
        "toys/posix/mkdir.c",
        "toys/posix/mkfifo.c",
        "toys/posix/nl.c",
        "toys/posix/nohup.c",
        "toys/posix/od.c",
        "toys/posix/paste.c",
        "toys/posix/patch.c",
        "toys/posix/printf.c",
        "toys/posix/pwd.c",
        "toys/posix/rm.c",
        "toys/posix/rmdir.c",
        "toys/posix/sed.c",
        "toys/posix/sleep.c",
        "toys/posix/sort.c",
        "toys/posix/split.c",
        "toys/posix/strings.c",
        "toys/posix/tail.c",
        "toys/posix/tar.c",
        "toys/posix/tee.c",
        "toys/posix/test.c",
        "toys/posix/time.c",
        "toys/posix/touch.c",
        "toys/posix/true.c",
        "toys/posix/tsort.c",
        "toys/posix/tty.c",
        "toys/posix/uname.c",
        "toys/posix/uniq.c",
        "toys/posix/unlink.c",
        "toys/posix/uudecode.c",
        "toys/posix/uuencode.c",
        "toys/posix/wc.c",
        "toys/posix/xargs.c",
    };

    tb_mod.addCSourceFiles(.{
        .root = b.path("vendor/toybox"),
        .files = core_files,
        .flags = &.{
            "-std=gnu11",
            "-funsigned-char",
            "-fvisibility=hidden",
            "-fno-sanitize=undefined",
            "-Wno-unused-parameter",
            "-Wno-sign-compare",
            "-Wno-missing-field-initializers",
            "-Wno-char-subscripts",
            "-Wno-string-plus-int",
            "-Wno-macro-redefined",
            "-Wno-pointer-sign",
            "-Wno-incompatible-pointer-types-discards-qualifiers",
            "-Wno-dangling-else",
            "-Wno-parentheses",
            "-Wno-shift-negative-value",
        },
    });

    return b.addLibrary(.{
        .name = "toybox_embedded",
        .linkage = .static,
        .root_module = tb_mod,
    });
}
