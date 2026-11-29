//! End-to-End Tests for Userspace Linux `aarch64-linux-musl` Guest Interpreter (`src/ui/linux_vm_e2e_test.zig`).
//!
//! Compiles and executes real static-musl Zig ELF64 binaries (`tests/linux_vm_guests/*.zig`)
//! under a >100-character simulated iOS container `Documents` root to verify:
//!   1. Sparse `PROT_NONE` reservations + selective commit (`vm_reserve_sparse`)
//!   2. `/proc/<pid>/stat`, `/proc/self/exe`, `vfork`+`execve` (`proc_and_self_exec`)
//!   3. Long iOS-path `AF_UNIX` sockets bypassing Darwin 104B `sun_path` limit (`unix_socket_longpath`)
//!   4. `std.Thread` + TLS + atomics + futex + eventfd + epoll + flock/fcntl (`threads_futex_epoll`)
//!   5. Two-pass `VTerm` + `WasmShell` interactive TTY handshake (`tty_vterm_handshake`)
//!   6. Compiler & asm ARMv8.0 FP/ASIMD instructions (`cpu_fp_simd`)

const std = @import("std");
const builtin = @import("builtin");
const skia = @import("skia");
const platform = @import("platform");
const ui = @import("ui");

const bundle = platform.bundle;
const fs_util = platform.fs_util;
const agent_pkg = platform.agent_pkg;
const linux_vm = platform.linux_arm64_vm;

const IosDocsSandbox = struct {
    tmp_dir: std.testing.TmpDir,
    old_docs_buf: [1024]u8 = undefined,
    old_docs_len: usize = 0,
    sim_docs_buf: [1024]u8 = undefined,
    sim_docs_len: usize = 0,

    fn init() !IosDocsSandbox {
        var self = IosDocsSandbox{
            .tmp_dir = std.testing.tmpDir(.{}),
        };
        errdefer self.tmp_dir.cleanup();

        const old = bundle.getDocumentsRoot();
        self.old_docs_len = @min(old.len, self.old_docs_buf.len);
        @memcpy(self.old_docs_buf[0..self.old_docs_len], old[0..self.old_docs_len]);

        var abs_buf: [512]u8 = undefined;
        const abs_len = try std.Io.Dir.realPathFile(self.tmp_dir.dir, std.testing.io, ".", &abs_buf);
        const base = abs_buf[0..abs_len];
        const rel = "ios_container_1A4D8119-B94A-4BAA-82C9-D1A12204170E/Data/Documents";
        if (!fs_util.mkdirRecursiveInDir(base, rel)) return error.MkdirFailed;

        const sim = try std.fmt.bufPrint(&self.sim_docs_buf, "{s}/{s}", .{ base, rel });
        self.sim_docs_len = sim.len;
        if (sim.len < 96) return error.PathTooShortForIosSim;

        bundle.setDocumentsRoot(sim);
        if (!agent_pkg.ensureLinuxRootfs()) return error.RootfsFailed;
        return self;
    }

    fn docsSlice(self: *const IosDocsSandbox) []const u8 {
        return self.sim_docs_buf[0..self.sim_docs_len];
    }

    fn deinit(self: *IosDocsSandbox) void {
        bundle.setDocumentsRoot(self.old_docs_buf[0..self.old_docs_len]);
        self.tmp_dir.cleanup();
    }
};

fn runGuestBinary(exe_path: []const u8, docs_root: []const u8, out_buf: []u8) !struct { code: i32, out: []const u8 } {
    if (comptime (builtin.os.tag == .windows or builtin.cpu.arch.isWasm())) return error.UnsupportedPlatform;

    var pfds_out: [2]c_int = .{ -1, -1 };
    if (std.c.pipe(&pfds_out) != 0) return error.PipeFailed;
    defer {
        fs_util.closeRaw(pfds_out[0]);
        fs_util.closeRaw(pfds_out[1]);
    }

    var home_buf: [1100]u8 = undefined;
    const env_home = try std.fmt.bufPrint(&home_buf, "HOME={s}", .{docs_root});
    var path_buf: [1200]u8 = undefined;
    const env_path = try std.fmt.bufPrint(&path_buf, "PATH={s}/.linux-root/usr/bin:{s}/.linux-root/bin:/usr/bin:/bin", .{ docs_root, docs_root });
    const argv = [_][]const u8{exe_path};
    const envp = [_][]const u8{
        env_home,
        "TMPDIR=/tmp",
        env_path,
        "TERM=xterm-256color",
    };

    const handle = linux_vm.spawnBackgroundProcess(.{
        .exe_path = exe_path,
        .cwd = docs_root,
        .argv = &argv,
        .envp = &envp,
        .stdin_fd = -1,
        .stdout_fd = pfds_out[1],
        .stderr_fd = pfds_out[1],
        .own_stdio_fds = true,
        .is_tty = false,
        .shell_exec_fn = &ui.posix_sh.runPosixExecHook,
        .can_exec_fn = &ui.posix_sh.canExecCommand,
    }) orelse return error.SpawnFailed;
    pfds_out[1] = -1;

    const o_nonblock: c_int = if (builtin.os.tag == .linux) 0o4000 else 0x0004;
    _ = std.c.fcntl(pfds_out[0], std.c.F.SETFL, o_nonblock);

    var out_len: usize = 0;
    const ts = std.c.timespec{ .sec = 0, .nsec = 5_000_000 };
    var exited: ?i32 = null;
    for (0..2000) |_| { // up to 10s
        while (out_len < out_buf.len) {
            const n = std.c.read(pfds_out[0], out_buf[out_len..].ptr, out_buf.len - out_len);
            if (n > 0) {
                out_len += @intCast(n);
            } else break;
        }
        if (handle.pollExitCode()) |rc| {
            while (out_len < out_buf.len) {
                const n = std.c.read(pfds_out[0], out_buf[out_len..].ptr, out_buf.len - out_len);
                if (n <= 0) break;
                out_len += @intCast(n);
            }
            exited = rc;
            break;
        }
        _ = std.c.nanosleep(&ts, null);
    }
    handle.terminate();
    const rc = exited orelse return error.GuestTimedOut;
    if (rc != 0) {
        const f = linux_vm.getLastUnhandledFault();
        std.debug.print("[linux-vm-e2e] {s} exited rc={d} fault={s} pc=0x{x} inst=0x{x:0>8} out={s}\n", .{
            exe_path,
            rc,
            @tagName(f.kind),
            f.pc,
            f.inst,
            out_buf[0..out_len],
        });
    }
    return .{ .code = rc, .out = out_buf[0..out_len] };
}

test "linux-vm-e2e: sparse PROT_NONE mmap reservation & commit (vm_reserve_sparse)" {
    if (comptime (builtin.os.tag == .windows or builtin.cpu.arch.isWasm())) return;
    var sb = try IosDocsSandbox.init();
    defer sb.deinit();

    var out_buf: [4096]u8 = undefined;
    const res = try runGuestBinary("zig-out/linux-vm-guests/vm_reserve_sparse", sb.docsSlice(), &out_buf);
    try std.testing.expectEqual(@as(i32, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.out, "PASS vm_reserve_sparse") != null);
}

test "linux-vm-e2e: /proc/<pid>/stat, /proc/self/exe, vfork+execve, and wait4 (proc_and_self_exec)" {
    if (comptime (builtin.os.tag == .windows or builtin.cpu.arch.isWasm())) return;
    var sb = try IosDocsSandbox.init();
    defer sb.deinit();

    var out_buf: [4096]u8 = undefined;
    const res = try runGuestBinary("zig-out/linux-vm-guests/proc_and_self_exec", sb.docsSlice(), &out_buf);
    try std.testing.expectEqual(@as(i32, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.out, "PASS proc_and_self_exec") != null);
}

test "linux-vm-e2e: AF_UNIX socket bind/connect with >104-byte host iOS path (unix_socket_longpath)" {
    if (comptime (builtin.os.tag == .windows or builtin.cpu.arch.isWasm())) return;
    var sb = try IosDocsSandbox.init();
    defer sb.deinit();

    var out_buf: [4096]u8 = undefined;
    const res = try runGuestBinary("zig-out/linux-vm-guests/unix_socket_longpath", sb.docsSlice(), &out_buf);
    try std.testing.expectEqual(@as(i32, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.out, "PASS unix_socket_longpath") != null);
}

test "linux-vm-e2e: std.Thread TLS, futex, eventfd, epoll, and flock/fcntl (threads_futex_epoll)" {
    if (comptime (builtin.os.tag == .windows or builtin.cpu.arch.isWasm())) return;
    var sb = try IosDocsSandbox.init();
    defer sb.deinit();

    var out_buf: [4096]u8 = undefined;
    const res = try runGuestBinary("zig-out/linux-vm-guests/threads_futex_epoll", sb.docsSlice(), &out_buf);
    try std.testing.expectEqual(@as(i32, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.out, "PASS threads_futex_epoll") != null);
}

test "linux-vm-e2e: ARMv8.0 FP & AdvSIMD instructions (cpu_fp_simd)" {
    if (comptime (builtin.os.tag == .windows or builtin.cpu.arch.isWasm())) return;
    var sb = try IosDocsSandbox.init();
    defer sb.deinit();

    var out_buf: [4096]u8 = undefined;
    const res = try runGuestBinary("zig-out/linux-vm-guests/cpu_fp_simd", sb.docsSlice(), &out_buf);
    try std.testing.expectEqual(@as(i32, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.out, "PASS cpu_fp_simd") != null);
}

test "linux-vm-e2e: interactive VTerm + WasmShell TTY handshake (tty_vterm_handshake)" {
    if (comptime (builtin.os.tag == .windows or builtin.cpu.arch.isWasm())) return;
    var sb = try IosDocsSandbox.init();
    defer sb.deinit();

    var cwd_buf: [512]u8 = undefined;
    const cwd = fs_util.getcwd(&cwd_buf, cwd_buf.len) orelse return error.GetCwdFailed;
    const cwd_s = std.mem.span(cwd);

    var cmd_buf: [768]u8 = undefined;
    const cmd = try std.fmt.bufPrint(&cmd_buf, "linux-run {s}/zig-out/linux-vm-guests/tty_vterm_handshake\r", .{cwd_s});

    const surface = try skia.Surface.initRasterN32Premul(800, 420);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try skia.Font.init(null, 13.0);
    defer font.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 800.0, .height = 420.0 };
    pctx.bindHostStores(&store, &snap);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var uic = ui.Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
        .platform_ctx = &pctx,
    };
    defer uic.deinit();

    var vt = ui.VTerm.init();
    defer vt.deinit();
    vt.enableWasmShell();
    vt.writeInput(cmd);

    var settled = false;
    const ts = std.c.timespec{ .sec = 0, .nsec = 5_000_000 };
    for (0..1200) |_| { // up to 6s
        _ = arena.reset(.retain_capacity);
        uic.beginPass(.input, arena.allocator(), surface.canvas(), ui.Rect.xywh(0, 0, 800, 420), 0, 0, false, false, false);
        _ = ui.vterm_mod.render(&uic, "linux_vm_tty_test", 800, 420, &vt, font);
        uic.endPass();

        uic.clip_damage = uic.dirty_rect;
        uic.beginPass(.paint, arena.allocator(), surface.canvas(), ui.Rect.xywh(0, 0, 800, 420), 0, 0, false, false, false);
        _ = ui.vterm_mod.render(&uic, "linux_vm_tty_test", 800, 420, &vt, font);
        uic.endPass();

        if (!vt.wasm_shell.isBusy()) {
            settled = true;
            break;
        }
        _ = std.c.nanosleep(&ts, null);
    }

    try std.testing.expect(settled);
    try std.testing.expectEqual(@as(i32, 0), vt.wasm_shell.last_exit_code);
    try std.testing.expect(!vt.in_alt_screen);
    vt.selectAll();
    const screen_text = vt.copySelectionAlloc(arena.allocator()) orelse "";
    try std.testing.expect(std.mem.indexOf(u8, screen_text, "PASS tty_vterm_handshake") != null);
}

fn parseHubJsonPorts(raw: []const u8, http_port: *u16, csrf_buf: *[96]u8) ?[]const u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    const port_val = obj.get("httpPort") orelse obj.get("port") orelse return null;
    if (port_val != .integer or port_val.integer <= 0 or port_val.integer > 65535) return null;
    const csrf_val = obj.get("csrfToken") orelse obj.get("csrf_token") orelse return null;
    if (csrf_val != .string or csrf_val.string.len == 0 or csrf_val.string.len > csrf_buf.len) return null;
    http_port.* = @intCast(port_val.integer);
    @memcpy(csrf_buf[0..csrf_val.string.len], csrf_val.string);
    return csrf_buf[0..csrf_val.string.len];
}

test "linux-vm-e2e: optional live upstream agy --hub loopback RPC startup (LIGHTNING_SMOKE_AGY_ELF)" {
    if (comptime (builtin.os.tag == .windows or builtin.cpu.arch.isWasm())) return;
    const agy_z = std.c.getenv("LIGHTNING_SMOKE_AGY_ELF") orelse return;
    const agy_path = std.mem.span(agy_z);
    if (agy_path.len == 0) return;

    var sb = try IosDocsSandbox.init();
    defer sb.deinit();
    const docs = sb.docsSlice();

    var env_home_b: [1100]u8 = undefined;
    var env_path_b: [1200]u8 = undefined;
    var env_cert_b: [1100]u8 = undefined;
    const env_home = try std.fmt.bufPrint(&env_home_b, "HOME={s}", .{docs});
    const env_path = try std.fmt.bufPrint(&env_path_b, "PATH={s}/.local/bin:/usr/local/bin:/usr/bin:/bin", .{docs});
    const env_cert = try std.fmt.bufPrint(&env_cert_b, "SSL_CERT_FILE={s}/.linux-root/etc/ssl/certs/ca-certificates.crt", .{docs});

    const handle = linux_vm.spawnBackgroundProcess(.{
        .exe_path = agy_path,
        .cwd = docs,
        .argv = &.{
            agy_path,
            "--hub",
            "--hub-port=0",
            "--dangerously-skip-permissions",
            "--settings",
            "{\"enableTerminalSandbox\":false,\"toolPermission\":\"always-proceed\"}",
        },
        .envp = &.{
            "AGY_ENABLE_HUB=1",
            "GOMAXPROCS=2",
            "GOGC=200",
            env_home,
            env_path,
            env_cert,
            "TMPDIR=/tmp",
            "SHELL=/bin/zsh",
            "USER=mobile",
            "LOGNAME=mobile",
            "TERM=xterm-256color",
        },
        .stdin_fd = -1,
        .stdout_fd = -1,
        .stderr_fd = -1,
        .shell_exec_fn = &ui.posix_sh.runPosixExecHook,
        .can_exec_fn = &ui.posix_sh.canExecCommand,
    }) orelse return error.SpawnFailed;
    defer handle.terminate();

    var daemon_dir_buf: [1100:0]u8 = @splat(0);
    const daemon_dir_z = try std.fmt.bufPrintSentinel(&daemon_dir_buf, "{s}/.gemini/antigravity-cli/daemon", .{docs}, 0);

    var http_port: u16 = 0;
    var csrf_buf: [96]u8 = undefined;
    var csrf: []const u8 = "";
    const ts = std.c.timespec{ .sec = 0, .nsec = 25_000_000 };
    for (0..1200) |_| { // up to 30s for Go runtime + HTTP hub startup under interpreter
        if (!handle.isAlive()) return error.HubExitedEarly;
        if (fs_util.opendir(daemon_dir_z.ptr)) |dp| {
            defer _ = fs_util.closedir(dp);
            while (fs_util.readdir(dp)) |ent| {
                const nm = fs_util.direntName(ent);
                if (std.mem.startsWith(u8, nm, "hub_") and std.mem.endsWith(u8, nm, ".json")) {
                    var jf_buf: [1200:0]u8 = @splat(0);
                    const jf_z = std.fmt.bufPrintSentinel(&jf_buf, "{s}/{s}", .{ daemon_dir_z, nm }, 0) catch continue;
                    if (bundle.readFileAllocZ(std.heap.c_allocator, jf_z.ptr)) |raw| {
                        defer std.heap.c_allocator.free(raw);
                        if (parseHubJsonPorts(raw, &http_port, &csrf_buf)) |tok| {
                            csrf = tok;
                            break;
                        }
                    } else |_| {}
                }
            }
        }
        if (http_port > 0) break;
        _ = std.c.nanosleep(&ts, null);
    }
    try std.testing.expect(http_port > 0);
    try std.testing.expect(csrf.len > 0);

    const sock_fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    try std.testing.expect(sock_fd >= 0);
    defer _ = std.c.close(sock_fd);

    const sa = if (builtin.os.tag == .linux) extern struct {
        sin_family: u16 = std.posix.AF.INET,
        sin_port: u16,
        sin_addr: u32,
        sin_zero: [8]u8 = @splat(0),
    } else extern struct {
        sin_len: u8 = 16,
        sin_family: u8 = std.posix.AF.INET,
        sin_port: u16,
        sin_addr: u32,
        sin_zero: [8]u8 = @splat(0),
    };
    const addr = sa{
        .sin_port = std.mem.nativeToBig(u16, http_port),
        .sin_addr = std.mem.nativeToBig(u32, 0x7f000001),
    };
    try std.testing.expectEqual(@as(c_int, 0), std.c.connect(sock_fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))));

    var req_buf: [512]u8 = undefined;
    const req = try std.fmt.bufPrint(
        &req_buf,
        "POST /exa.language_server_pb.LanguageServerService/GetCascadeModelConfigData HTTP/1.1\r\n" ++
            "Host: 127.0.0.1:{d}\r\n" ++
            "Content-Type: application/json\r\n" ++
            "x-codeium-csrf-token: {s}\r\n" ++
            "Content-Length: 2\r\n" ++
            "Connection: close\r\n\r\n{{}}",
        .{ http_port, csrf },
    );
    try std.testing.expectEqual(@as(isize, @intCast(req.len)), std.c.write(sock_fd, req.ptr, req.len));

    var resp_buf: [2048]u8 = undefined;
    const rn = std.c.read(sock_fd, &resp_buf, resp_buf.len);
    try std.testing.expect(rn > 12);
    try std.testing.expect(std.mem.startsWith(u8, resp_buf[0..@intCast(rn)], "HTTP/1.1 "));
    try std.testing.expect(handle.isAlive());
}

fn runInteractiveAgentTuiSmoke(
    comptime label: []const u8,
    bin_name: []const u8,
    src_path: []const u8,
    launch_cmd: []const u8,
    max_iters: usize,
    require_alt_screen: bool,
    require_active_job: bool,
    markers: []const []const u8,
) !void {
    const test_c = struct {
        extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
    };

    var sb = try IosDocsSandbox.init();
    defer sb.deinit();
    const docs = sb.docsSlice();

    var bin_dir_buf: [1100:0]u8 = @splat(0);
    _ = fs_util.mkdirRecursiveInDir(docs, ".local/bin");
    _ = std.fmt.bufPrintSentinel(&bin_dir_buf, "{s}/.local/bin/{s}", .{ docs, bin_name }, 0) catch return error.NameTooLong;
    var src_z_buf: [1100:0]u8 = @splat(0);
    const src_z = std.fmt.bufPrintSentinel(&src_z_buf, "{s}", .{src_path}, 0) catch return error.NameTooLong;
    {
        const in_fp = std.c.fopen(src_z.ptr, "rb") orelse return error.OpenSrcFailed;
        defer _ = std.c.fclose(in_fp);
        const out_fp = std.c.fopen(&bin_dir_buf, "wb") orelse return error.OpenDstFailed;
        defer _ = std.c.fclose(out_fp);
        var copy_buf: [65536]u8 = undefined;
        while (true) {
            const rn = std.c.fread(&copy_buf, 1, copy_buf.len, in_fp);
            if (rn == 0) break;
            if (std.c.fwrite(&copy_buf, 1, rn, out_fp) != rn) return error.WriteDstFailed;
        }
    }
    _ = test_c.chmod(&bin_dir_buf, 0o755);

    const surface = try skia.Surface.initRasterN32Premul(900, 520);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try skia.Font.init(null, 13.0);
    defer font.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 900.0, .height = 520.0 };
    pctx.bindHostStores(&store, &snap);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var uic = ui.Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
        .platform_ctx = &pctx,
    };
    defer uic.deinit();

    var vt = ui.VTerm.init();
    defer vt.deinit();
    vt.setWorkingDir(docs);
    try std.testing.expect(vt.spawnEmbeddedZshWithHome(28, 100, docs));

    var saw_prompt = false;
    var saw_active_job = false;
    var rendered_tui = false;
    const ts = std.c.timespec{ .sec = 0, .nsec = 20_000_000 };
    for (0..max_iters) |_| {
        _ = arena.reset(.retain_capacity);
        uic.beginPass(.input, arena.allocator(), surface.canvas(), ui.Rect.xywh(0, 0, 900, 520), 0, 0, false, false, false);
        _ = ui.vterm_mod.render(&uic, label, 900, 520, &vt, font);
        uic.endPass();

        uic.clip_damage = uic.dirty_rect;
        uic.beginPass(.paint, arena.allocator(), surface.canvas(), ui.Rect.xywh(0, 0, 900, 520), 0, 0, false, false, false);
        _ = ui.vterm_mod.render(&uic, label, 900, 520, &vt, font);
        uic.endPass();

        if (!saw_prompt) {
            vt.selectAll();
            const txt = vt.copySelectionAlloc(arena.allocator()) orelse "";
            if (std.mem.indexOf(u8, txt, "$") != null or std.mem.indexOf(u8, txt, "%") != null) {
                saw_prompt = true;
                vt.clearSelection();
                vt.writeInput(launch_cmd);
            }
        } else {
            if (vt.native_zsh) |nz| {
                if (nz.hasActiveJob()) {
                    saw_active_job = true;
                } else if (require_active_job and saw_active_job) {
                    return error.InteractiveJobExitedPrematurely;
                }
            }
            if ((!require_active_job or saw_active_job) and (!require_alt_screen or vt.in_alt_screen)) {
                vt.selectAll();
                const txt = vt.copySelectionAlloc(arena.allocator()) orelse "";
                var matched_marker = !require_alt_screen and vt.in_alt_screen;
                if (!matched_marker) {
                    for (markers) |m| {
                        if (std.mem.indexOf(u8, txt, m) != null) {
                            matched_marker = true;
                            break;
                        }
                    }
                }
                if (matched_marker) {
                    rendered_tui = true;
                    break;
                }
            }
        }
        _ = std.c.nanosleep(&ts, null);
    }

    try std.testing.expect(saw_prompt);
    if (require_active_job) {
        try std.testing.expect(saw_active_job);
        try std.testing.expect(vt.native_zsh.?.hasActiveJob());
    }
    try std.testing.expect(rendered_tui);
}

test "linux-vm-e2e: optional live upstream interactive agy TUI in NativeZsh + VTerm (LIGHTNING_SMOKE_AGY_ELF)" {
    if (comptime (builtin.os.tag == .windows or builtin.cpu.arch.isWasm())) return;
    if (comptime !ui.native_zsh_mod.is_supported) return;
    const agy_z = std.c.getenv("LIGHTNING_SMOKE_AGY_ELF") orelse return;
    const agy_src = std.mem.span(agy_z);
    if (agy_src.len == 0) return;

    try runInteractiveAgentTuiSmoke(
        "linux_vm_agy_tui_test",
        "agy",
        agy_src,
        "agy --settings '{\"enableTerminalSandbox\":false,\"allowNonWorkspaceAccess\":true}'\r",
        1000,
        true,
        false,
        &.{ "Antigravity", "Welcome", "Signing" },
    );
}

test "linux-vm-e2e: optional live upstream interactive codex TUI in NativeZsh + VTerm (LIGHTNING_SMOKE_CODEX_ELF)" {
    if (comptime (builtin.os.tag == .windows or builtin.cpu.arch.isWasm())) return;
    if (comptime !ui.native_zsh_mod.is_supported) return;
    const codex_z = std.c.getenv("LIGHTNING_SMOKE_CODEX_ELF") orelse return;
    const codex_src = std.mem.span(codex_z);
    if (codex_src.len == 0) return;

    try runInteractiveAgentTuiSmoke(
        "linux_vm_codex_tui_test",
        "codex",
        codex_src,
        "codex\r",
        1250,
        false,
        true,
        &.{ "Codex", "Sign in", "OpenAI", "ChatGPT", "model", "context" },
    );
}

test "linux-vm-e2e: virtual PTY fallback executes /dev/ptmx + SCM_RIGHTS + vfork /bin/sh -c 'ls -la' end-to-end" {
    if (comptime (builtin.os.tag == .windows or builtin.cpu.arch.isWasm())) return;
    platform.linux_syscalls.setForceVirtualPtyForTesting(true);
    defer platform.linux_syscalls.setForceVirtualPtyForTesting(false);

    var sb = try IosDocsSandbox.init();
    defer sb.deinit();

    var out_buf: [4096]u8 = undefined;
    const res = try runGuestBinary("zig-out/linux-vm-guests/proc_and_self_exec", sb.docsSlice(), &out_buf);
    try std.testing.expectEqual(@as(i32, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.out, "PASS proc_and_self_exec") != null);
}
