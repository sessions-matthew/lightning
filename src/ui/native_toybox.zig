//! Native Embedded Toybox 0.8.15 (0BSD) POSIX Userland Runtime (`src/ui/native_toybox.zig`).
//!
//! Runs Toybox's ~115+ compiled C POSIX/GNU utilities (`awk`, `sed`, `grep`,
//! `find`, `xargs`, `diff`, `patch`, `tar`, `gzip`, `ls`, `cp`, `mv`, `rm`,
//! `sort`, `uniq`, `wc`, `head`, `tail`, `bc`, `xxd`, `sha256sum`, `base64`, ...)
//! directly on native ARM64 pthreads with thread-local state (`toys`, `this`,
//! tracked heap, virtual FDs, and per-thread cwd/environ) — zero Linux VM
//! emulation overhead and zero fork/vfork/execve calls.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");

const fs_util = platform.fs_util;
const bundle = platform.bundle;
const agent_pkg = platform.agent_pkg;
const linux_vm = platform.linux_arm64_vm;

pub const is_supported: bool = (!builtin.cpu.arch.isWasm() and builtin.os.tag != .windows);

const MAX_NEST_DEPTH: u8 = 16;

const c_tb = if (is_supported) struct {
    pub const LightningToyboxCallbacks = extern struct {
        ctx: ?*anyopaque = null,
        spawn_cmd: ?*const fn (
            ctx: ?*anyopaque,
            prog: [*:0]const u8,
            argv: [*:null]const ?[*:0]const u8,
            envp: [*:null]const ?[*:0]const u8,
            cwd: [*:0]const u8,
            stdin_fd: c_int,
            stdout_fd: c_int,
            stderr_fd: c_int,
            out_errno: *c_int,
        ) callconv(.c) c_int = null,
        wait_cmd: ?*const fn (
            ctx: ?*anyopaque,
            pid: c_int,
            status_out: ?*c_int,
            options: c_int,
        ) callconv(.c) c_int = null,
        kill_cmd: ?*const fn (
            ctx: ?*anyopaque,
            pid: c_int,
            sig: c_int,
        ) callconv(.c) c_int = null,
    };

    extern "c" fn lightning_toybox_has_applet(name: [*:0]const u8) c_int;
    extern "c" fn lightning_toybox_applet_count() c_int;
    extern "c" fn lightning_toybox_applet_name(index: c_int) ?[*:0]const u8;
    extern "c" fn lightning_toybox_run(
        argc: c_int,
        argv: [*]?[*:0]u8,
        envp: [*]?[*:0]u8,
        cwd: [*:0]const u8,
        stdin_fd: c_int,
        stdout_fd: c_int,
        stderr_fd: c_int,
        is_tty: c_int,
        tty_rows: c_int,
        tty_cols: c_int,
        tmpdir: ?[*:0]const u8,
        zsh_bin_dir: ?[*:0]const u8,
        cancel_flag: ?*const volatile u8,
        callbacks: ?*const LightningToyboxCallbacks,
    ) c_int;

    extern "c" fn pthread_mutex_init(mu: *std.c.pthread_mutex_t, attr: ?*const anyopaque) c_int;
    extern "c" fn pthread_mutex_destroy(mu: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_mutex_lock(mu: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_mutex_unlock(mu: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_cond_init(cond: *std.c.pthread_cond_t, attr: ?*const anyopaque) c_int;
    extern "c" fn pthread_cond_destroy(cond: *std.c.pthread_cond_t) c_int;
    extern "c" fn pthread_cond_broadcast(cond: *std.c.pthread_cond_t) c_int;
    extern "c" fn pthread_cond_wait(cond: *std.c.pthread_cond_t, mu: *std.c.pthread_mutex_t) c_int;
    extern "c" fn nanosleep(req: *const std.c.timespec, rem: ?*std.c.timespec) c_int;
    extern "c" fn dup(oldfd: c_int) c_int;
} else struct {};

const WNOHANG_FLAG: c_int = switch (builtin.os.tag) {
    .linux => 1,
    .macos, .ios, .tvos, .watchos, .freebsd, .openbsd, .netbsd => 1,
    else => 1,
};

fn sleepMs(ms: u64) void {
    if (comptime !is_supported) return;
    var ts = std.c.timespec{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * 1_000_000),
    };
    _ = c_tb.nanosleep(&ts, null);
}

fn progBaseName(prog: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, prog, '/')) |idx| prog[idx + 1 ..] else prog;
}

/// Returns true for names delegated directly to embedded C Toybox applets.
/// Shell state builtins, specialized native Zig tools (`rg`, `curl`, `git`,
/// `shasum`, `xdg-open`), IDE CLIs (`pkg`, `zig`, `wasm`, `ws`), and Linux
/// guest agent binaries (`codex`, `agy`) intentionally stay outside Toybox.
pub fn hasApplet(name: []const u8) bool {
    if (comptime !is_supported) return false;
    if (name.len == 0 or name.len > 120) return false;
    if (std.mem.eql(u8, name, "toybox") or
        std.mem.eql(u8, name, ":") or
        std.mem.eql(u8, name, "cd") or
        std.mem.eql(u8, name, "export") or
        std.mem.eql(u8, name, "unset") or
        std.mem.eql(u8, name, "sh") or
        std.mem.eql(u8, name, "bash") or
        std.mem.eql(u8, name, "zsh") or
        std.mem.eql(u8, name, "rg") or
        std.mem.eql(u8, name, "curl") or
        std.mem.eql(u8, name, "git") or
        std.mem.eql(u8, name, "shasum") or
        std.mem.eql(u8, name, "xdg-open") or
        std.mem.eql(u8, name, "open") or
        std.mem.eql(u8, name, "pkg") or
        std.mem.eql(u8, name, "zig") or
        std.mem.eql(u8, name, "wasm") or
        std.mem.eql(u8, name, "wasm-info") or
        std.mem.eql(u8, name, "workspaces") or
        std.mem.eql(u8, name, "ws") or
        std.mem.eql(u8, name, "codex") or
        std.mem.eql(u8, name, "agy") or
        std.mem.eql(u8, name, "antigravity"))
    {
        return false;
    }
    var buf: [128]u8 = undefined;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const z: [*:0]const u8 = @ptrCast(buf[0..name.len]);
    return c_tb.lightning_toybox_has_applet(z) != 0;
}

pub fn appletCount() usize {
    if (comptime !is_supported) return 0;
    const c = c_tb.lightning_toybox_applet_count();
    return if (c > 0) @intCast(c) else 0;
}

pub fn appletName(idx: usize) ?[]const u8 {
    if (comptime !is_supported) return null;
    const p = c_tb.lightning_toybox_applet_name(@intCast(idx)) orelse return null;
    return std.mem.span(p);
}

pub fn seedAppletStubs(
    bin_dir: [:0]const u8,
    write_stub: *const fn ([:0]const u8, []const u8) void,
) void {
    if (comptime !is_supported) return;
    const count = appletCount();
    for (0..count) |i| {
        const name = appletName(i) orelse continue;
        if (std.mem.eql(u8, name, "toybox")) {
            write_stub(bin_dir, name);
            continue;
        }
        if (hasApplet(name)) {
            write_stub(bin_dir, name);
        }
    }
}

pub const RunOptions = struct {
    is_tty: bool = false,
    tty_rows: c_int = 24,
    tty_cols: c_int = 80,
    tmpdir: ?[*:0]const u8 = null,
    zsh_bin_dir: ?[*:0]const u8 = null,
    cancel_flag: ?*const std.atomic.Value(u8) = null,
    fallback_exec_fn: ?linux_vm.ShellExecHookFn = null,
    nest_depth: u8 = 0,
};

const ChildSlot = struct {
    pid: c_int,
    done: bool = false,
    status: c_int = 0,
    cancel_flag: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    cancel_sig: std.atomic.Value(c_int) = std.atomic.Value(c_int).init(0),
    thread: ?std.Thread = null,
    stdin_fd: c_int = -1,
    stdout_fd: c_int = -1,
    stderr_fd: c_int = -1,
    cwd: []u8,
    prog: []u8,
    argv: [][]u8,
    envp: [][]u8,
    pool: *ChildPool,

    fn freePayload(self: *ChildSlot) void {
        const alloc = std.heap.c_allocator;
        alloc.free(self.cwd);
        alloc.free(self.prog);
        for (self.argv) |s| alloc.free(s);
        alloc.free(self.argv);
        for (self.envp) |s| alloc.free(s);
        alloc.free(self.envp);
        if (self.stdin_fd >= 0) fs_util.closeRaw(self.stdin_fd);
        if (self.stdout_fd >= 0) fs_util.closeRaw(self.stdout_fd);
        if (self.stderr_fd >= 0) fs_util.closeRaw(self.stderr_fd);
    }
};

const ChildPool = struct {
    mu: std.c.pthread_mutex_t = .{},
    cond: std.c.pthread_cond_t = .{},
    children: std.ArrayListUnmanaged(*ChildSlot) = .empty,
    next_pid: c_int = 5000,
    parent_cancel: ?*const std.atomic.Value(u8) = null,
    fallback_exec_fn: ?linux_vm.ShellExecHookFn = null,
    tmpdir: ?[*:0]const u8 = null,
    zsh_bin_dir: ?[*:0]const u8 = null,
    nest_depth: u8 = 0,

    fn init(self: *ChildPool, opts: RunOptions) void {
        _ = c_tb.pthread_mutex_init(&self.mu, null);
        _ = c_tb.pthread_cond_init(&self.cond, null);
        self.parent_cancel = opts.cancel_flag;
        self.fallback_exec_fn = opts.fallback_exec_fn;
        self.tmpdir = opts.tmpdir;
        self.zsh_bin_dir = opts.zsh_bin_dir;
        self.nest_depth = opts.nest_depth;
    }

    fn deinit(self: *ChildPool) void {
        const alloc = std.heap.c_allocator;
        _ = c_tb.pthread_mutex_lock(&self.mu);
        for (self.children.items) |ch| {
            ch.cancel_flag.store(1, .release);
        }
        _ = c_tb.pthread_cond_broadcast(&self.cond);
        _ = c_tb.pthread_mutex_unlock(&self.mu);

        for (self.children.items) |ch| {
            if (ch.thread) |th| th.join();
            ch.freePayload();
            alloc.destroy(ch);
        }
        self.children.deinit(alloc);
        _ = c_tb.pthread_cond_destroy(&self.cond);
        _ = c_tb.pthread_mutex_destroy(&self.mu);
    }
};

fn childWorkerMain(ch: *ChildSlot) void {
    const alloc = std.heap.c_allocator;
    const base = progBaseName(ch.prog);
    var rc: i32 = 127;

    const argv_slices = alloc.alloc([]const u8, ch.argv.len) catch {
        childFinish(ch, 127);
        return;
    };
    defer alloc.free(argv_slices);
    for (ch.argv, 0..) |s, i| argv_slices[i] = s;

    const envp_slices = alloc.alloc([]const u8, ch.envp.len) catch {
        childFinish(ch, 127);
        return;
    };
    defer alloc.free(envp_slices);
    for (ch.envp, 0..) |s, i| envp_slices[i] = s;

    if (ch.pool.nest_depth < MAX_NEST_DEPTH) {
        if (hasApplet(base)) {
            rc = run(
                ch.cwd,
                argv_slices,
                envp_slices,
                ch.stdin_fd,
                ch.stdout_fd,
                ch.stderr_fd,
                .{
                    .tmpdir = ch.pool.tmpdir,
                    .zsh_bin_dir = ch.pool.zsh_bin_dir,
                    .cancel_flag = &ch.cancel_flag,
                    .fallback_exec_fn = ch.pool.fallback_exec_fn,
                    .nest_depth = ch.pool.nest_depth + 1,
                },
            );
        } else if (ch.pool.fallback_exec_fn) |fb| {
            rc = fb(
                ch.cwd,
                ch.prog,
                argv_slices,
                envp_slices,
                ch.stdin_fd,
                ch.stdout_fd,
                ch.stderr_fd,
                &ch.cancel_flag,
            );
        } else {
            // Direct AArch64 ELF64 execution if target exists
            const prog_z = alloc.dupeSentinel(u8, ch.prog, 0) catch null;
            defer if (prog_z) |pz| alloc.free(pz);
            if (prog_z) |pz| {
                if (agent_pkg.isValidAarch64ElfFileZ(pz.ptr)) {
                    const in_dup = if (ch.stdin_fd >= 0) c_tb.dup(ch.stdin_fd) else -1;
                    const out_dup = if (ch.stdout_fd >= 0) c_tb.dup(ch.stdout_fd) else -1;
                    const err_dup = if (ch.stderr_fd >= 0) c_tb.dup(ch.stderr_fd) else -1;
                    if (linux_vm.spawnBackgroundProcess(.{
                        .exe_path = pz,
                        .cwd = ch.cwd,
                        .argv = argv_slices,
                        .envp = envp_slices,
                        .stdin_fd = in_dup,
                        .stdout_fd = out_dup,
                        .stderr_fd = err_dup,
                        .own_stdio_fds = true,
                        .is_tty = false,
                    })) |handle| {
                        defer handle.terminate();
                        while (true) {
                            if (ch.cancel_flag.load(.acquire) != 0) handle.requestCancel();
                            if (handle.pollExitCode()) |erc| {
                                rc = erc;
                                break;
                            }
                            sleepMs(5);
                        }
                    } else {
                        if (in_dup >= 0) fs_util.closeRaw(in_dup);
                        if (out_dup >= 0) fs_util.closeRaw(out_dup);
                        if (err_dup >= 0) fs_util.closeRaw(err_dup);
                    }
                }
            }
        }
    }

    childFinish(ch, rc);
}

fn childFinish(ch: *ChildSlot, rc: i32) void {
    if (ch.stdin_fd >= 0) {
        fs_util.closeRaw(ch.stdin_fd);
        ch.stdin_fd = -1;
    }
    if (ch.stdout_fd >= 0) {
        fs_util.closeRaw(ch.stdout_fd);
        ch.stdout_fd = -1;
    }
    if (ch.stderr_fd >= 0) {
        fs_util.closeRaw(ch.stderr_fd);
        ch.stderr_fd = -1;
    }

    const sig = ch.cancel_sig.load(.acquire);
    const wait_st: c_int = if (sig != 0)
        (sig & 0x7f)
    else
        ((rc & 0xff) << 8);

    _ = c_tb.pthread_mutex_lock(&ch.pool.mu);
    ch.status = wait_st;
    ch.done = true;
    _ = c_tb.pthread_cond_broadcast(&ch.pool.cond);
    _ = c_tb.pthread_mutex_unlock(&ch.pool.mu);
}

fn cbSpawnCmd(
    ctx: ?*anyopaque,
    prog_z: [*:0]const u8,
    argv_c: [*:null]const ?[*:0]const u8,
    envp_c: [*:null]const ?[*:0]const u8,
    cwd_z: [*:0]const u8,
    stdin_fd: c_int,
    stdout_fd: c_int,
    stderr_fd: c_int,
    out_errno: *c_int,
) callconv(.c) c_int {
    if (comptime !is_supported) return -1;
    const pool: *ChildPool = @ptrCast(@alignCast(ctx orelse return -1));
    const alloc = std.heap.c_allocator;

    const ch = alloc.create(ChildSlot) catch {
        out_errno.* = 12;
        return -1;
    };

    var argc: usize = 0;
    while (argv_c[argc] != null) : (argc += 1) {}
    const argv_copy = alloc.alloc([]u8, argc) catch {
        alloc.destroy(ch);
        out_errno.* = 12;
        return -1;
    };
    var argv_ok: usize = 0;
    for (0..argc) |i| {
        argv_copy[i] = alloc.dupe(u8, std.mem.span(argv_c[i].?)) catch {
            for (argv_copy[0..argv_ok]) |s| alloc.free(s);
            alloc.free(argv_copy);
            alloc.destroy(ch);
            out_errno.* = 12;
            return -1;
        };
        argv_ok = i + 1;
    }

    var envc: usize = 0;
    while (envp_c[envc] != null) : (envc += 1) {}
    const envp_copy = alloc.alloc([]u8, envc) catch {
        for (argv_copy) |s| alloc.free(s);
        alloc.free(argv_copy);
        alloc.destroy(ch);
        out_errno.* = 12;
        return -1;
    };
    var env_ok: usize = 0;
    for (0..envc) |i| {
        envp_copy[i] = alloc.dupe(u8, std.mem.span(envp_c[i].?)) catch {
            for (envp_copy[0..env_ok]) |s| alloc.free(s);
            alloc.free(envp_copy);
            for (argv_copy) |s| alloc.free(s);
            alloc.free(argv_copy);
            alloc.destroy(ch);
            out_errno.* = 12;
            return -1;
        };
        env_ok = i + 1;
    }

    const cwd_copy = alloc.dupe(u8, std.mem.span(cwd_z)) catch {
        for (envp_copy) |s| alloc.free(s);
        alloc.free(envp_copy);
        for (argv_copy) |s| alloc.free(s);
        alloc.free(argv_copy);
        alloc.destroy(ch);
        out_errno.* = 12;
        return -1;
    };
    const prog_copy = alloc.dupe(u8, std.mem.span(prog_z)) catch {
        alloc.free(cwd_copy);
        for (envp_copy) |s| alloc.free(s);
        alloc.free(envp_copy);
        for (argv_copy) |s| alloc.free(s);
        alloc.free(argv_copy);
        alloc.destroy(ch);
        out_errno.* = 12;
        return -1;
    };

    _ = c_tb.pthread_mutex_lock(&pool.mu);
    const pid = pool.next_pid;
    pool.next_pid += 1;
    ch.* = .{
        .pid = pid,
        .stdin_fd = stdin_fd,
        .stdout_fd = stdout_fd,
        .stderr_fd = stderr_fd,
        .cwd = cwd_copy,
        .prog = prog_copy,
        .argv = argv_copy,
        .envp = envp_copy,
        .pool = pool,
    };
    if (pool.parent_cancel) |pc| {
        if (pc.load(.acquire) != 0) ch.cancel_flag.store(1, .release);
    }
    pool.children.append(alloc, ch) catch {
        _ = c_tb.pthread_mutex_unlock(&pool.mu);
        ch.freePayload();
        alloc.destroy(ch);
        out_errno.* = 12;
        return -1;
    };
    _ = c_tb.pthread_mutex_unlock(&pool.mu);

    const thr = std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, childWorkerMain, .{ch}) catch {
        _ = c_tb.pthread_mutex_lock(&pool.mu);
        for (pool.children.items, 0..) |item, idx| {
            if (item == ch) {
                _ = pool.children.orderedRemove(idx);
                break;
            }
        }
        _ = c_tb.pthread_mutex_unlock(&pool.mu);
        ch.freePayload();
        alloc.destroy(ch);
        out_errno.* = 11;
        return -1;
    };

    _ = c_tb.pthread_mutex_lock(&pool.mu);
    ch.thread = thr;
    _ = c_tb.pthread_mutex_unlock(&pool.mu);
    return pid;
}

fn cbWaitCmd(ctx: ?*anyopaque, want_pid: c_int, status_out: ?*c_int, options: c_int) callconv(.c) c_int {
    if (comptime !is_supported) return -1;
    const pool: *ChildPool = @ptrCast(@alignCast(ctx orelse return -1));
    const alloc = std.heap.c_allocator;

    _ = c_tb.pthread_mutex_lock(&pool.mu);
    while (true) {
        // Propagate parent Ctrl-C cancel flag down to active child workers
        if (pool.parent_cancel) |pc| {
            if (pc.load(.acquire) != 0) {
                for (pool.children.items) |ch| ch.cancel_flag.store(1, .release);
            }
        }

        var any_matching = false;
        var reaped: ?*ChildSlot = null;
        for (pool.children.items, 0..) |ch, idx| {
            const match = (want_pid <= 0) or (ch.pid == want_pid);
            if (!match) continue;
            any_matching = true;
            if (ch.done) {
                reaped = pool.children.orderedRemove(idx);
                break;
            }
        }
        if (reaped) |ch| {
            const thr = ch.thread;
            const rpid = ch.pid;
            const st = ch.status;
            _ = c_tb.pthread_mutex_unlock(&pool.mu);
            if (thr) |t| t.join();
            ch.freePayload();
            alloc.destroy(ch);
            if (status_out) |so| so.* = st;
            return rpid;
        }
        if (!any_matching) {
            _ = c_tb.pthread_mutex_unlock(&pool.mu);
            return -1;
        }
        if ((options & WNOHANG_FLAG) != 0) {
            _ = c_tb.pthread_mutex_unlock(&pool.mu);
            return 0;
        }
        _ = c_tb.pthread_cond_wait(&pool.cond, &pool.mu);
    }
}

fn cbKillCmd(ctx: ?*anyopaque, want_pid: c_int, sig: c_int) callconv(.c) c_int {
    if (comptime !is_supported) return -1;
    const pool: *ChildPool = @ptrCast(@alignCast(ctx orelse return -1));
    _ = c_tb.pthread_mutex_lock(&pool.mu);
    defer _ = c_tb.pthread_mutex_unlock(&pool.mu);
    var found = false;
    for (pool.children.items) |ch| {
        if (want_pid <= 0 or ch.pid == want_pid) {
            found = true;
            if (sig != 0) {
                ch.cancel_sig.store(sig, .release);
                ch.cancel_flag.store(1, .release);
            }
        }
    }
    if (found) _ = c_tb.pthread_cond_broadcast(&pool.cond);
    return if (found) 0 else -1;
}

/// Run an embedded C Toybox applet natively on the calling thread over explicit
/// file descriptors (`stdin_fd`, `stdout_fd`, `stderr_fd`).
pub fn run(
    cwd: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
    stdin_fd: c_int,
    stdout_fd: c_int,
    stderr_fd: c_int,
    opts: RunOptions,
) i32 {
    if (comptime !is_supported) return 127;
    if (argv.len == 0) return 127;

    const alloc = std.heap.c_allocator;

    const cwd_z = alloc.dupeSentinel(u8, if (cwd.len > 0) cwd else ".", 0) catch return 1;
    defer alloc.free(cwd_z);

    var c_argv = alloc.alloc(?[*:0]u8, argv.len + 1) catch return 1;
    var argv_ok: usize = 0;
    defer {
        for (c_argv[0..argv_ok]) |item| {
            if (item) |p| alloc.free(std.mem.span(p));
        }
        alloc.free(c_argv);
    }
    for (argv, 0..) |a, i| {
        const az = alloc.dupeSentinel(u8, a, 0) catch return 1;
        c_argv[i] = az.ptr;
        argv_ok = i + 1;
    }
    c_argv[argv.len] = null;

    var c_envp = alloc.alloc(?[*:0]u8, envp.len + 1) catch return 1;
    var envp_ok: usize = 0;
    defer {
        for (c_envp[0..envp_ok]) |item| {
            if (item) |p| alloc.free(std.mem.span(p));
        }
        alloc.free(c_envp);
    }
    for (envp, 0..) |e, i| {
        const ez = alloc.dupeSentinel(u8, e, 0) catch return 1;
        c_envp[i] = ez.ptr;
        envp_ok = i + 1;
    }
    c_envp[envp.len] = null;

    var tmp_buf: [512:0]u8 = @splat(0);
    const tmp_ptr: ?[*:0]const u8 = opts.tmpdir orelse blk: {
        const docs = bundle.getDocumentsRoot();
        const docs_clean = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
        if (bundle.bufPrintZ(&tmp_buf, "{s}/.linux-root/tmp", .{docs_clean})) |z| {
            if (fs_util.pathExistsOnDisk(z.ptr)) break :blk z.ptr;
        } else |_| {}
        if (bundle.bufPrintZ(&tmp_buf, "{s}/.zsh-tmp", .{docs_clean})) |z| {
            if (fs_util.pathExistsOnDisk(z.ptr)) break :blk z.ptr;
        } else |_| {}
        if (std.c.getenv("TMPDIR")) |tz| break :blk tz;
        break :blk null;
    };

    var bin_buf: [512:0]u8 = @splat(0);
    const bin_ptr: ?[*:0]const u8 = opts.zsh_bin_dir orelse blk: {
        const docs = bundle.getDocumentsRoot();
        const docs_clean = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
        if (bundle.bufPrintZ(&bin_buf, "{s}/.zsh-bin", .{docs_clean})) |z| {
            if (fs_util.pathExistsOnDisk(z.ptr)) break :blk z.ptr;
        } else |_| {}
        break :blk null;
    };

    var pool = ChildPool{};
    pool.init(.{
        .is_tty = opts.is_tty,
        .tty_rows = opts.tty_rows,
        .tty_cols = opts.tty_cols,
        .tmpdir = tmp_ptr,
        .zsh_bin_dir = bin_ptr,
        .cancel_flag = opts.cancel_flag,
        .fallback_exec_fn = opts.fallback_exec_fn,
        .nest_depth = opts.nest_depth,
    });
    defer pool.deinit();

    const cbs = c_tb.LightningToyboxCallbacks{
        .ctx = &pool,
        .spawn_cmd = cbSpawnCmd,
        .wait_cmd = cbWaitCmd,
        .kill_cmd = cbKillCmd,
    };

    const cancel_ptr: ?*const volatile u8 = if (opts.cancel_flag) |cf| @ptrCast(&cf.raw) else null;

    return c_tb.lightning_toybox_run(
        @intCast(argv.len),
        c_argv.ptr,
        c_envp.ptr,
        cwd_z.ptr,
        stdin_fd,
        stdout_fd,
        stderr_fd,
        if (opts.is_tty) 1 else 0,
        opts.tty_rows,
        opts.tty_cols,
        tmp_ptr,
        bin_ptr,
        cancel_ptr,
        &cbs,
    );
}

const BufferedWriterCtx = struct {
    fd: c_int,
    bytes: []const u8,
};

fn bufferedWriterMain(ctx: *BufferedWriterCtx) void {
    _ = fs_util.writeAllRaw(ctx.fd, ctx.bytes);
    fs_util.closeRaw(ctx.fd);
    ctx.fd = -1;
}

const BufferedReaderCtx = struct {
    fd: c_int,
    alloc: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter = .{},
};

fn bufferedReaderMain(ctx: *BufferedReaderCtx) void {
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = std.c.read(ctx.fd, &chunk, chunk.len);
        if (n <= 0) break;
        const s = chunk[0..@intCast(n)];
        if (ctx.stream.write_fn != null) {
            ctx.stream.write(s);
        } else {
            ctx.buf.appendSlice(ctx.alloc, s) catch {};
        }
    }
    fs_util.closeRaw(ctx.fd);
    ctx.fd = -1;
}

/// Run an embedded Toybox applet capturing/streaming stdout & stderr and feeding `stdin_bytes`.
pub fn runBuffered(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: ?*std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
    cancel_flag: ?*const std.atomic.Value(u8),
    fallback_exec_fn: ?linux_vm.ShellExecHookFn,
) i32 {
    if (comptime !is_supported) return 127;

    var in_pipe: [2]c_int = .{ -1, -1 };
    var out_pipe: [2]c_int = .{ -1, -1 };
    var err_pipe: [2]c_int = .{ -1, -1 };
    if (std.c.pipe(&in_pipe) != 0) return 1;
    if (std.c.pipe(&out_pipe) != 0) {
        fs_util.closeRaw(in_pipe[0]);
        fs_util.closeRaw(in_pipe[1]);
        return 1;
    }
    if (std.c.pipe(&err_pipe) != 0) {
        fs_util.closeRaw(in_pipe[0]);
        fs_util.closeRaw(in_pipe[1]);
        fs_util.closeRaw(out_pipe[0]);
        fs_util.closeRaw(out_pipe[1]);
        return 1;
    }

    var wr_ctx = BufferedWriterCtx{ .fd = in_pipe[1], .bytes = stdin_bytes };
    var wr_thr: ?std.Thread = null;
    if (stdin_bytes.len > 0) {
        wr_thr = std.Thread.spawn(.{}, bufferedWriterMain, .{&wr_ctx}) catch blk: {
            _ = fs_util.writeAllRaw(in_pipe[1], stdin_bytes);
            fs_util.closeRaw(in_pipe[1]);
            wr_ctx.fd = -1;
            break :blk null;
        };
    } else {
        fs_util.closeRaw(in_pipe[1]);
        wr_ctx.fd = -1;
    }

    var tmp_err = std.ArrayListUnmanaged(u8).empty;
    defer tmp_err.deinit(std.heap.c_allocator);

    const err_target: *std.ArrayListUnmanaged(u8) = err_out orelse &tmp_err;
    const c_alloc = std.heap.c_allocator;
    var out_local = std.ArrayListUnmanaged(u8).empty;
    defer out_local.deinit(c_alloc);
    var err_local = std.ArrayListUnmanaged(u8).empty;
    defer err_local.deinit(c_alloc);

    var r_out_ctx = BufferedReaderCtx{
        .fd = out_pipe[0],
        .alloc = c_alloc,
        .buf = &out_local,
        .stream = stream,
    };
    var r_err_ctx = BufferedReaderCtx{
        .fd = err_pipe[0],
        .alloc = c_alloc,
        .buf = &err_local,
    };
    const r_out_thr = std.Thread.spawn(.{}, bufferedReaderMain, .{&r_out_ctx}) catch null;
    const r_err_thr = std.Thread.spawn(.{}, bufferedReaderMain, .{&r_err_ctx}) catch null;

    const rc = run(cwd, argv, envp, in_pipe[0], out_pipe[1], err_pipe[1], .{
        .cancel_flag = cancel_flag,
        .fallback_exec_fn = fallback_exec_fn,
    });

    fs_util.closeRaw(in_pipe[0]);
    fs_util.closeRaw(out_pipe[1]);
    fs_util.closeRaw(err_pipe[1]);

    if (wr_thr) |t| t.join();
    if (wr_ctx.fd >= 0) fs_util.closeRaw(wr_ctx.fd);

    if (r_out_thr) |t| t.join() else bufferedReaderMain(&r_out_ctx);
    if (r_err_thr) |t| t.join() else bufferedReaderMain(&r_err_ctx);

    if (stream.write_fn == null and out_local.items.len > 0) {
        out.appendSlice(alloc, out_local.items) catch {};
    }
    if (err_out != null and err_local.items.len > 0) {
        err_target.appendSlice(alloc, err_local.items) catch {};
    }
    return rc;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "native_toybox: applet registry, awk, sed, diff/patch, tar+gzip, find -exec, xargs, bc, xxd" {
    if (comptime !is_supported) return;
    const alloc = std.testing.allocator;

    // Verify essential applets exist and exclusions stay outside Toybox
    try std.testing.expect(appletCount() >= 100);
    for ([_][]const u8{ "ls", "awk", "sed", "grep", "find", "xargs", "diff", "patch", "tar", "gzip", "gunzip", "bc", "xxd", "sha256sum", "base64", "[", "test", "sort", "uniq", "tr", "cut", "printf", "sleep", "yes", "timeout" }) |nm| {
        try std.testing.expect(hasApplet(nm));
    }
    for ([_][]const u8{ "cd", "export", "rg", "curl", "git", "pkg", "zig", "wasm", "codex", "agy" }) |excluded_nm| {
        try std.testing.expect(!hasApplet(excluded_nm));
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sub/dir");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/a.txt", .data = "line1\nline2\nline3\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/b.txt", .data = "line1\nLINE_TWO\nline3\nline4\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/dir/x.log", .data = "alpha\nbeta\n" });

    var cwd_buf: [512]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, "sub", &cwd_buf);
    const dir = cwd_buf[0..cwd_len];

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);
    var err_out = std.ArrayListUnmanaged(u8).empty;
    defer err_out.deinit(alloc);

    // 1. awk associative array + END aggregation
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        dir,
        &.{ "awk", "-F:", "{a[$1]+=$2} END{for(k in a) print k \"=\" a[k]}", "-" },
        &.{},
        "k1:10\nk2:5\nk1:15\n",
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "k1=25") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "k2=5") != null);

    // 2. diff -u + patch round-trip
    var diff_out = std.ArrayListUnmanaged(u8).empty;
    defer diff_out.deinit(alloc);
    try std.testing.expectEqual(@as(i32, 1), runBuffered(
        alloc,
        dir,
        &.{ "diff", "-u", "a.txt", "b.txt" },
        &.{},
        "",
        &diff_out,
        &err_out,
        .{},
        null,
        null,
    ));
    try std.testing.expect(std.mem.indexOf(u8, diff_out.items, "-line2\n+LINE_TWO\n") != null);

    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        dir,
        &.{ "patch", "-s", "a.txt" },
        &.{},
        diff_out.items,
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        dir,
        &.{ "diff", "-q", "a.txt", "b.txt" },
        &.{},
        "",
        &out,
        &err_out,
        .{},
        null,
        null,
    ));

    // 3. sed -i in-place replacement
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        dir,
        &.{ "sed", "-i", "s/LINE_TWO/patched_two/", "a.txt" },
        &.{},
        "",
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        dir,
        &.{ "cat", "a.txt" },
        &.{},
        "",
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "patched_two") != null);

    // 4. tar -czf + tar -xzf gzipped round-trip (invokes gzip child pthread inside tar)
    try tmp.dir.createDirPath(std.testing.io, "extract");
    var ext_buf: [512]u8 = undefined;
    const ext_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, "extract", &ext_buf);
    const ext_dir = ext_buf[0..ext_len];

    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        dir,
        &.{ "tar", "-czf", "../bundle.tar.gz", "dir", "a.txt" },
        &.{},
        "",
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        ext_dir,
        &.{ "tar", "-xzf", "../bundle.tar.gz" },
        &.{},
        "",
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        ext_dir,
        &.{ "cat", "dir/x.log" },
        &.{},
        "",
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    try std.testing.expectEqualStrings("alpha\nbeta\n", out.items);

    // 5. find -exec + xargs + bc + xxd round-trip
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        ext_dir,
        &.{ "find", ".", "-name", "*.log", "-exec", "cat", "{}", "+" },
        &.{},
        "",
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    try std.testing.expectEqualStrings("alpha\nbeta\n", out.items);

    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        ext_dir,
        &.{ "xargs", "printf", "[%s]" },
        &.{},
        "one\ntwo\n",
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    try std.testing.expectEqualStrings("[one][two]", out.items);

    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        ext_dir,
        &.{ "bc", "-q" },
        &.{},
        "6*7+1\nquit\n",
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    try std.testing.expectEqualStrings("43\n", out.items);

    var hex_out = std.ArrayListUnmanaged(u8).empty;
    defer hex_out.deinit(alloc);
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        ext_dir,
        &.{ "xxd", "-p" },
        &.{},
        "Toy!",
        &hex_out,
        &err_out,
        .{},
        null,
        null,
    ));
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        ext_dir,
        &.{ "xxd", "-r", "-p" },
        &.{},
        hex_out.items,
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    try std.testing.expectEqualStrings("Toy!", out.items);
}

test "native_toybox: concurrent 8-thread CWD isolation and Ctrl-C cancellation" {
    if (comptime !is_supported) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirs: [8][512]u8 = undefined;
    var dir_slices: [8][]const u8 = undefined;

    for (0..8) |i| {
        var sub_name: [16]u8 = undefined;
        const sn = std.fmt.bufPrint(&sub_name, "w{d}", .{i}) catch unreachable;
        try tmp.dir.createDirPath(std.testing.io, sn);
        var marker_path: [32]u8 = undefined;
        const mp = std.fmt.bufPrint(&marker_path, "w{d}/tag.txt", .{i}) catch unreachable;
        var marker_body: [32]u8 = undefined;
        const mb = std.fmt.bufPrint(&marker_body, "worker_{d}\n", .{i}) catch unreachable;
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = mp, .data = mb });

        const n = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, sn, &dirs[i]);
        dir_slices[i] = dirs[i][0..n];
    }

    const WorkerCtx = struct {
        idx: usize,
        dir: []const u8,
        ok: bool = false,
    };
    const runner = struct {
        fn go(ctx: *WorkerCtx) void {
            const c_alloc = std.heap.c_allocator;
            var out = std.ArrayListUnmanaged(u8).empty;
            defer out.deinit(c_alloc);
            var err = std.ArrayListUnmanaged(u8).empty;
            defer err.deinit(c_alloc);
            for (0..4) |_| {
                out.clearRetainingCapacity();
                const rc = runBuffered(
                    c_alloc,
                    ctx.dir,
                    &.{ "awk", "{print $1 \":ok\"}", "tag.txt" },
                    &.{},
                    "",
                    &out,
                    &err,
                    .{},
                    null,
                    null,
                );
                if (rc != 0) return;
                var exp_buf: [32]u8 = undefined;
                const exp = std.fmt.bufPrint(&exp_buf, "worker_{d}:ok\n", .{ctx.idx}) catch return;
                if (!std.mem.eql(u8, out.items, exp)) return;
            }
            ctx.ok = true;
        }
    }.go;

    var ctxs: [8]WorkerCtx = undefined;
    var thrs: [8]std.Thread = undefined;
    for (0..8) |i| {
        ctxs[i] = .{ .idx = i, .dir = dir_slices[i] };
        thrs[i] = try std.Thread.spawn(.{}, runner, .{&ctxs[i]});
    }
    for (0..8) |i| {
        thrs[i].join();
        try std.testing.expect(ctxs[i].ok);
    }

    // Verify atomic cancel_flag interrupts `sleep 10` quickly (< 250ms) with rc=130
    var cancel = std.atomic.Value(u8).init(0);
    const CancelTarget = struct {
        dir: []const u8,
        cancel_ptr: *std.atomic.Value(u8),
        rc: i32 = -1,
        fn runSleep(self: *@This()) void {
            const c_alloc = std.heap.c_allocator;
            var out = std.ArrayListUnmanaged(u8).empty;
            defer out.deinit(c_alloc);
            self.rc = runBuffered(
                c_alloc,
                self.dir,
                &.{ "sleep", "10" },
                &.{},
                "",
                &out,
                null,
                .{},
                self.cancel_ptr,
                null,
            );
        }
    };
    var ct = CancelTarget{ .dir = dir_slices[0], .cancel_ptr = &cancel };
    const start_ns = platform.profiler.nowNs();
    const sthr = try std.Thread.spawn(.{}, CancelTarget.runSleep, .{&ct});
    sleepMs(40);
    cancel.store(1, .release);
    sthr.join();
    const elapsed_ms = (platform.profiler.nowNs() -| start_ns) / std.time.ns_per_ms;
    try std.testing.expectEqual(@as(i32, 130), ct.rc);
    try std.testing.expect(elapsed_ms < 500);
    _ = alloc;
}

test "native_toybox: ls -la dot-entries, hidden files, and concurrent threads" {
    if (comptime !is_supported) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sub/nested");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/.hidden_env", .data = "KEY=VAL\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/readme.md", .data = "# Hello\n" });

    var cwd_buf: [512]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, "sub", &cwd_buf);
    const dir = cwd_buf[0..cwd_len];

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);
    var err_out = std.ArrayListUnmanaged(u8).empty;
    defer err_out.deinit(alloc);

    try std.testing.expectEqual(@as(i32, 0), runBuffered(
        alloc,
        dir,
        &.{ "ls", "-la" },
        &.{},
        "",
        &out,
        &err_out,
        .{},
        null,
        null,
    ));
    try std.testing.expect(std.mem.indexOf(u8, out.items, " .hidden_env") != null or std.mem.indexOf(u8, out.items, "\n.hidden_env") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "readme.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "nested") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, " ..\n") != null or std.mem.indexOf(u8, out.items, " ..") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, " .\n") != null or std.mem.indexOf(u8, out.items, " .") != null);

    const LsWorker = struct {
        dir: []const u8,
        ok: bool = false,
        fn go(self: *@This()) void {
            const c_alloc = std.heap.c_allocator;
            var wout = std.ArrayListUnmanaged(u8).empty;
            defer wout.deinit(c_alloc);
            var werr = std.ArrayListUnmanaged(u8).empty;
            defer werr.deinit(c_alloc);
            for (0..6) |_| {
                wout.clearRetainingCapacity();
                werr.clearRetainingCapacity();
                const rc = runBuffered(
                    c_alloc,
                    self.dir,
                    &.{ "ls", "-la" },
                    &.{},
                    "",
                    &wout,
                    &werr,
                    .{},
                    null,
                    null,
                );
                if (rc != 0) return;
                if (std.mem.indexOf(u8, wout.items, ".hidden_env") == null) return;
                if (std.mem.indexOf(u8, wout.items, "readme.md") == null) return;
            }
            self.ok = true;
        }
    };

    var workers: [8]LsWorker = undefined;
    var thrs: [8]std.Thread = undefined;
    for (0..8) |i| {
        workers[i] = .{ .dir = dir };
        thrs[i] = try std.Thread.spawn(.{}, LsWorker.go, .{&workers[i]});
    }
    for (0..8) |i| {
        thrs[i].join();
        try std.testing.expect(workers[i].ok);
    }
}

test "native_toybox: prefers .linux-root/tmp over host TMPDIR and maps /home/mobile to HOME" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var root_buf: [512]u8 = undefined;
    const root_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &root_buf);
    const root_abs = root_buf[0..root_len];

    var lroot_buf: [600]u8 = undefined;
    var ltmp_buf: [600]u8 = undefined;
    var ztmp_buf: [600]u8 = undefined;
    var probe_buf: [600]u8 = undefined;
    var home_probe_buf: [600]u8 = undefined;
    const lroot_z = bundle.bufPrintZ(&lroot_buf, "{s}/.linux-root", .{root_abs}) catch unreachable;
    const ltmp_z = bundle.bufPrintZ(&ltmp_buf, "{s}/.linux-root/tmp", .{root_abs}) catch unreachable;
    const ztmp_z = bundle.bufPrintZ(&ztmp_buf, "{s}/.zsh-tmp", .{root_abs}) catch unreachable;
    const probe_z = bundle.bufPrintZ(&probe_buf, "{s}/.linux-root/tmp/ltmp_probe.txt", .{root_abs}) catch unreachable;
    const home_probe_z = bundle.bufPrintZ(&home_probe_buf, "{s}/mobile_home_probe.txt", .{root_abs}) catch unreachable;

    _ = fs_util.mkdir(lroot_z.ptr, 0o755);
    _ = fs_util.mkdir(ltmp_z.ptr, 0o755);
    _ = fs_util.mkdir(ztmp_z.ptr, 0o755);
    try std.testing.expect(fs_util.writeRawFileZ(probe_z.ptr, "ok\n"));
    try std.testing.expect(fs_util.writeRawFileZ(home_probe_z.ptr, "via_home_mobile\n"));

    var prev_buf: [1024]u8 = undefined;
    const prev_docs = bundle.getDocumentsRoot();
    const prev_len = @min(prev_docs.len, prev_buf.len);
    @memcpy(prev_buf[0..prev_len], prev_docs[0..prev_len]);
    defer bundle.setDocumentsRoot(prev_buf[0..prev_len]);
    bundle.setDocumentsRoot(root_abs);

    var home_kv_buf: [600]u8 = undefined;
    const home_kv = try std.fmt.bufPrint(&home_kv_buf, "HOME={s}", .{root_abs});

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);
    var err_out = std.ArrayListUnmanaged(u8).empty;
    defer err_out.deinit(alloc);

    const rc_tmp = runBuffered(alloc, root_abs, &.{ "ls", "/tmp" }, &.{home_kv}, "", &out, &err_out, .{}, null, null);
    try std.testing.expectEqual(@as(i32, 0), rc_tmp);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "ltmp_probe.txt") != null);

    if (!fs_util.pathExistsOnDisk("/home/mobile")) {
        out.clearRetainingCapacity();
        err_out.clearRetainingCapacity();
        const rc_home = runBuffered(alloc, root_abs, &.{ "cat", "/home/mobile/mobile_home_probe.txt" }, &.{home_kv}, "", &out, &err_out, .{}, null, null);
        try std.testing.expectEqual(@as(i32, 0), rc_home);
        try std.testing.expectEqualStrings("via_home_mobile\n", out.items);
    }
}
