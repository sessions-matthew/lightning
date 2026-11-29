//! Entry point for the native window host (`lightning` / `skia-window`).
//! On desktop, supports `--dylib <path>`, `--workspace <dir>` (or positional `<dir>`), and `--title <title>`
//! to launch either the main Editor (`zig-out/lib/libeditor_app.dylib` on macOS,
//! `zig-out/bin/editor_app.dll` on Windows) or any example plugin from any working directory.
//! On iOS (`aarch64-ios` / `aarch64-ios-simulator`) and Android (`*-linux-android*`),
//! links `app` statically and launches `UIApplicationMain` or `ANativeActivity_onCreate`.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const fs_util = platform.fs_util;

const is_ios = (builtin.os.tag == .ios);
const is_android = (builtin.os.tag == .linux) and (builtin.abi == .android or builtin.abi == .androideabi);
const is_web = (builtin.os.tag == .emscripten);

comptime {
    if (is_ios or is_android or is_web) {
        _ = @import("app");
    }
    if (is_web) {
        _ = platform.web_window;
    }
}

/// Android NDK entry point called by android.app.NativeActivity.
pub export fn ANativeActivity_onCreate(
    activity: *anyopaque,
    savedState: ?*anyopaque,
    savedStateSize: usize,
) callconv(.c) void {
    if (comptime is_android) {
        platform.android_window.onCreate(@ptrCast(@alignCast(activity)), savedState, savedStateSize);
    }
}

fn iosPanic(msg: []const u8, _: ?usize) noreturn {
    _ = std.c.write(2, msg.ptr, msg.len);
    _ = std.c.write(2, "\n", 1);
    std.c.abort();
}

pub const panic = if (builtin.os.tag == .ios)
    std.debug.FullPanic(iosPanic)
else
    std.debug.FullPanic(std.debug.defaultPanic);

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .debug => .info,
        .safe, .fast => .info,
        .small => .err,
    },
};

pub const std_options_debug_threaded_io: ?*std.Io.Threaded = if (builtin.os.tag == .ios) null else std.Io.Threaded.global_single_threaded;

const ios_debug_io = struct {
    var stderr_buf: [256]u8 = undefined;
    var stderr_writer: std.Io.File.Writer = .{
        .file = std.Io.File.stderr(),
        .io = io,
        .interface = .{
            .buffer = &stderr_buf,
            .vtable = &.{
                .drain = drainStderr,
            },
        },
    };

    fn drainStderr(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const buffered = w.buffered();
        if (buffered.len > 0) {
            _ = std.c.write(2, buffered.ptr, buffered.len);
            w.end = 0;
        }
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            if (slice.len > 0) {
                _ = std.c.write(2, slice.ptr, slice.len);
                total += slice.len;
            }
        }
        const pattern = data[data.len - 1];
        if (pattern.len > 0) {
            for (0..splat) |_| {
                _ = std.c.write(2, pattern.ptr, pattern.len);
                total += pattern.len;
            }
        }
        return total;
    }

    fn lockStderr(_: ?*anyopaque, terminal_mode: ?std.Io.Terminal.Mode) std.Io.Cancelable!std.Io.LockedStderr {
        return .{
            .file_writer = &stderr_writer,
            .terminal_mode = terminal_mode orelse .no_color,
        };
    }

    fn unlockStderr(_: ?*anyopaque) void {
        stderr_writer.interface.flush() catch {};
    }

    fn swapCancelProtection(_: ?*anyopaque, new: std.Io.CancelProtection) std.Io.CancelProtection {
        return new;
    }

    const vtable: std.Io.VTable = blk: {
        var vt = std.Io.failing.vtable.*;
        vt.lockStderr = lockStderr;
        vt.unlockStderr = unlockStderr;
        vt.swapCancelProtection = swapCancelProtection;
        break :blk vt;
    };

    const io: std.Io = .{
        .userdata = null,
        .vtable = &vtable,
    };
};

pub const std_options_debug_io: std.Io = if (builtin.os.tag == .ios)
    ios_debug_io.io
else
    std.Io.Threaded.global_single_threaded.io();

/// C-ABI entry point callable from Xcode's `ios/Lightning/main.m` when linking `liblightning_ios.a`.
pub export fn lightning_ios_main(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
    var dylib_path: [*:0]const u8 = fs_util.DefaultAppLibPath;
    var title: [*:0]const u8 = "Lightning";
    var max_frames: ?usize = null;
    var screenshot_path: ?[]const u8 = null;

    const count: usize = @intCast(@max(0, argc));
    var i: usize = 1;
    while (i < count) : (i += 1) {
        const arg = std.mem.sliceTo(argv[i], 0);
        if (std.mem.eql(u8, arg, "--dylib") and i + 1 < count) {
            dylib_path = argv[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--title") and i + 1 < count) {
            title = argv[i + 1];
            i += 1;
        } else if ((std.mem.eql(u8, arg, "--frames") or std.mem.eql(u8, arg, "--max-frames")) and i + 1 < count) {
            max_frames = std.fmt.parseInt(usize, std.mem.sliceTo(argv[i + 1], 0), 10) catch null;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--screenshot") and i + 1 < count) {
            screenshot_path = std.mem.sliceTo(argv[i + 1], 0);
            i += 1;
        }
    }

    platform.window_host.run(.{
        .title = title,
        .width = 1280,
        .height = 720,
        .dylib_path = dylib_path,
        .max_frames = max_frames,
        .screenshot_path = screenshot_path,
    }) catch return 1;
    return 0;
}

pub export fn skorepad_ios_main(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
    return lightning_ios_main(argc, argv);
}

fn expandHomePath(arena: std.mem.Allocator, raw: []const u8) ![:0]const u8 {
    if (std.mem.startsWith(u8, raw, "~/") or std.mem.eql(u8, raw, "~")) {
        const home_opt = fs_util.getenv("HOME") orelse fs_util.getenv("USERPROFILE");
        if (home_opt) |home_z| {
            const home = std.mem.sliceTo(home_z, 0);
            const rest = if (raw.len > 1) raw[1..] else "";
            return std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ home, rest }, 0);
        }
    }
    return std.fmt.allocPrintSentinel(arena, "{s}", .{raw}, 0);
}

/// Resolves `raw_dylib` to an absolute path so that running `skia-window` from any directory
/// (or switching workspaces at runtime via `chdir`) always finds and hot-reloads the `.dylib`/`.dll`.
fn resolveDylibAbsolutePath(arena: std.mem.Allocator, raw_dylib: []const u8) ![:0]const u8 {
    const expanded = try expandHomePath(arena, raw_dylib);

    // 1. Check relative to current working directory first
    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (fs_util.realpath(expanded.ptr, &resolved_buf)) |res_z| {
        if (fs_util.pathExistsOnDisk(res_z)) {
            return std.fmt.allocPrintSentinel(arena, "{s}", .{std.mem.sliceTo(res_z, 0)}, 0);
        }
    }

    // 2. Resolve relative to the running `skia-window` executable (`<exe_dir>/<basename>`, `<exe_dir>/../lib/<basename>`, or `<exe_dir>/../../<raw>`)
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    var exe_len: u32 = exe_buf.len;
    if (fs_util._NSGetExecutablePath(&exe_buf, &exe_len) == 0) {
        var exe_real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const exe_slice = if (fs_util.realpath(@ptrCast(&exe_buf), &exe_real_buf)) |rz|
            std.mem.sliceTo(rz, 0)
        else
            std.mem.sliceTo(exe_buf[0..], 0);

        if (std.fs.path.dirname(exe_slice)) |exe_dir| {
            const base_name = std.fs.path.basename(raw_dylib);
            const cand_bin = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ exe_dir, base_name }, 0);
            if (fs_util.realpath(cand_bin.ptr, &resolved_buf)) |res_z| {
                if (fs_util.pathExistsOnDisk(res_z)) {
                    return std.fmt.allocPrintSentinel(arena, "{s}", .{std.mem.sliceTo(res_z, 0)}, 0);
                }
            }
            const cand_lib = try std.fmt.allocPrintSentinel(arena, "{s}/../lib/{s}", .{ exe_dir, base_name }, 0);
            if (fs_util.realpath(cand_lib.ptr, &resolved_buf)) |res_z| {
                if (fs_util.pathExistsOnDisk(res_z)) {
                    return std.fmt.allocPrintSentinel(arena, "{s}", .{std.mem.sliceTo(res_z, 0)}, 0);
                }
            }
            const cand_root = try std.fmt.allocPrintSentinel(arena, "{s}/../../{s}", .{ exe_dir, raw_dylib }, 0);
            if (fs_util.realpath(cand_root.ptr, &resolved_buf)) |res_z| {
                if (fs_util.pathExistsOnDisk(res_z)) {
                    return std.fmt.allocPrintSentinel(arena, "{s}", .{std.mem.sliceTo(res_z, 0)}, 0);
                }
            }
        }
    }

    return expanded;
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

fn desktopMain(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var dylib_raw: []const u8 = std.mem.sliceTo(fs_util.DefaultAppLibPath, 0);
    var wasm_raw: ?[]const u8 = null;
    var hot_wasm: bool = false;
    var workspace_arg: ?[]const u8 = null;
    var empty_workspace: bool = false;
    var title: [:0]const u8 = "Lightning";
    var max_frames: ?usize = null;
    var bench: bool = false;
    var metrics_json_path: ?[]const u8 = null;
    var trace_path: ?[]const u8 = null;
    var scenario: ?[]const u8 = null;
    var screenshot_path: ?[]const u8 = null;
    var stall_panic_ms: ?u32 = null;
    var stall_warn_ms: ?u32 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--attach")) {
            var target_opt: ?[]const u8 = null;
            var cmd_start: usize = i + 1;
            if (cmd_start < args.len) {
                const first = args[cmd_start];
                if (std.mem.eql(u8, first, "list") or
                    isAllDigits(first) or
                    std.mem.startsWith(u8, first, "/") or
                    std.mem.endsWith(u8, first, ".sock"))
                {
                    target_opt = first;
                    cmd_start += 1;
                } else if (std.mem.eql(u8, first, "auto")) {
                    target_opt = null;
                    cmd_start += 1;
                }
            }
            var cmd_buf: std.ArrayList(u8) = .empty;
            defer cmd_buf.deinit(arena);
            for (args[cmd_start..], 0..) |tok, tidx| {
                if (tidx > 0) try cmd_buf.append(arena, ' ');
                try cmd_buf.appendSlice(arena, tok);
            }
            const cmd_slice = if (cmd_buf.items.len > 0) cmd_buf.items else "status";
            try platform.profiler.runAttachCli(arena, target_opt, cmd_slice);
            return;
        } else if (std.mem.eql(u8, args[i], "--frames") and i + 1 < args.len) {
            max_frames = try std.fmt.parseInt(usize, args[i + 1], 10);
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--screenshot") and i + 1 < args.len) {
            screenshot_path = args[i + 1];
            i += 1;
        } else if ((std.mem.eql(u8, args[i], "--dylib") or std.mem.eql(u8, args[i], "--lib")) and i + 1 < args.len) {
            dylib_raw = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--wasm") and i + 1 < args.len) {
            wasm_raw = args[i + 1];
            hot_wasm = true;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--hot-wasm")) {
            hot_wasm = true;
            if (wasm_raw == null) wasm_raw = "zig-out/wasm/lightning_guest.wasm";
        } else if ((std.mem.eql(u8, args[i], "--workspace") or std.mem.eql(u8, args[i], "-C")) and i + 1 < args.len) {
            workspace_arg = args[i + 1];
            empty_workspace = false;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--empty-workspace") or std.mem.eql(u8, args[i], "--new-window")) {
            empty_workspace = true;
            workspace_arg = null;
        } else if (std.mem.eql(u8, args[i], "--title") and i + 1 < args.len) {
            title = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--bench")) {
            bench = true;
        } else if (std.mem.eql(u8, args[i], "--metrics-json") and i + 1 < args.len) {
            metrics_json_path = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--trace") and i + 1 < args.len) {
            trace_path = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--scenario") and i + 1 < args.len) {
            scenario = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--stall-panic-ms") and i + 1 < args.len) {
            stall_panic_ms = try std.fmt.parseInt(u32, args[i + 1], 10);
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--stall-warn-ms") and i + 1 < args.len) {
            stall_warn_ms = try std.fmt.parseInt(u32, args[i + 1], 10);
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--no-stall-watchdog")) {
            stall_panic_ms = 0;
            stall_warn_ms = 0;
        } else if (std.mem.eql(u8, args[i], "--help") or std.mem.eql(u8, args[i], "-h")) {
            std.debug.print(
                \\Usage: lightning [options] [workspace_dir]
                \\
                \\Options:
                \\  --workspace, -C <dir>   Open workspace directory on startup (or pass <dir> positionally)
                \\  --empty-workspace       Open window with no workspace folder initially loaded
                \\  --dylib <path>          Path to plugin .dylib/.dll (default: {s})
                \\  --wasm <path>           Run full app inside Wasm VM from <path> (enables live reload + sync)
                \\  --hot-wasm              Run zig-out/wasm/lightning_guest.wasm in Wasm VM with live reload
                \\  --title <string>        Window title
                \\  --frames <N>            Exit after rendering N frames (useful for headless CI/profiling)
                \\  --bench                 Run in automated benchmark mode (outputs ASCII summary on exit)
                \\  --metrics-json <path>   Export machine-readable frame performance metrics to JSON file
                \\  --trace <path>          Export Chrome/Perfetto JSON trace event file (view in ui.perfetto.dev)
                \\  --scenario <name>       Run scripted synthetic input scenario: typing | scroll | idle
                \\  --stall-panic-ms <ms>   Abort & dump crash state bundle after a render stall (default: 1000, 0 disables)
                \\  --stall-warn-ms <ms>    Dump slow-frame diagnostic JSON above threshold (default: 250, 0 disables)
                \\  --no-stall-watchdog     Disable render stall watchdog and slow-frame dumps
                \\  --attach [pid] [cmd]    Connect to a running editor instance to debug live performance:
                \\                            status | metrics | frames [N] | trace start | trace stop [path] |
                \\                            overlay [on|off|toggle] | watchdog [panic [warn]] | dump-state |
                \\                            redraw | reset | list | help
                \\  -h, --help              Show this help message
                \\
            , .{fs_util.DefaultAppLibPath});
            return;
        } else if (args[i].len > 0 and args[i][0] != '-' and workspace_arg == null) {
            workspace_arg = args[i];
        }
    }

    const dylib_path = try resolveDylibAbsolutePath(arena, dylib_raw);
    const wasm_path: ?[:0]const u8 = if (wasm_raw) |w| try resolveDylibAbsolutePath(arena, w) else null;

    var initial_workspace: ?[]const u8 = null;
    if (workspace_arg) |ws_raw| {
        const ws_expanded = try expandHomePath(arena, ws_raw);
        var ws_resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const ws_resolved = if (fs_util.realpath(ws_expanded.ptr, &ws_resolved_buf)) |rz|
            try arena.dupe(u8, std.mem.sliceTo(rz, 0))
        else
            ws_expanded;
        initial_workspace = ws_resolved;
        if (fs_util.chdir(ws_expanded.ptr) != 0) {
            std.debug.print("Warning: could not chdir to workspace '{s}'\n", .{ws_expanded});
        }
    }

    try platform.window_host.run(.{
        .title = title.ptr,
        .width = 1080,
        .height = 700,
        .dylib_path = dylib_path.ptr,
        .wasm_path = if (wasm_path) |wp| wp.ptr else null,
        .hot_wasm = hot_wasm,
        .max_frames = max_frames,
        .bench = bench,
        .metrics_json_path = metrics_json_path,
        .trace_path = trace_path,
        .scenario = scenario,
        .screenshot_path = screenshot_path,
        .empty_workspace = empty_workspace,
        .initial_workspace = initial_workspace,
        .stall_panic_ms = stall_panic_ms,
        .stall_warn_ms = stall_warn_ms,
    });
}

pub const main = if (is_ios) struct {
    pub fn main(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
        return lightning_ios_main(argc, argv);
    }
}.main else if (is_web) struct {
    pub fn main() void {}
}.main else desktopMain;

comptime {
    if (is_ios and builtin.output_mode == .Exe) {
        @export(&main, .{ .name = "main" });
    }
}
