//! Embedded Native C `zsh 5.9` Host & POSIX Worker Bridge (`src/ui/native_zsh.zig`).
//!
//! Runs upstream C `zsh 5.9` natively on a dedicated thread over a `socketpair` PTY
//! (`macOS`, `iOS`, `Linux`, `Android`, `FreeBSD`) without `fork()`, `/dev/ptmx`, or `dlopen()`.
//! Built-in coreutils (`ls`, `grep`, `rg`, `sed`, `awk`, `diff`, `sort`, `uniq`, `sha256sum`,
//! `base64`, `git`, etc.) and IDE commands (`pkg`, `zig`, `wasm`, `wasm-info`, `workspaces`, `ws`)
//! execute directly on native pthreads without invoking the Linux translation VM; only genuine
//! `aarch64-linux` ELF64 binaries (`codex`, `agy`, etc.) run under `platform.linux_arm64_vm`.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const posix_sh = @import("posix_sh.zig");
pub const native_toybox = @import("native_toybox.zig");
const wasm_shell_mod = @import("wasm_shell.zig");

const bundle = platform.bundle;
const fs_util = platform.fs_util;
const agent_pkg = platform.agent_pkg;
const linux_vm = platform.linux_arm64_vm;

pub const is_supported = (builtin.os.tag == .macos or
    builtin.os.tag == .ios or
    builtin.os.tag == .linux or
    builtin.os.tag == .freebsd);

const is_linux = (builtin.os.tag == .linux);
const is_mobile = (builtin.os.tag == .ios) or (is_linux and (builtin.abi == .android or builtin.abi == .androideabi));

const c_shim = if (is_supported) struct {
    pub const O_NONBLOCK: c_int = if (is_linux) 0o4000 else 0x0004;
    pub const F_GETFL: c_int = 3;
    pub const F_SETFL: c_int = 4;
    pub const F_SETFD: c_int = 2;
    pub const FD_CLOEXEC: c_int = 1;
    pub const SHUT_RDWR: c_int = 2;
    pub const WNOHANG: c_int = 1;
    pub const SIGINT_NUM: c_int = 2;
    pub const SIGKILL_NUM: c_int = 9;
    pub const SIGTERM_NUM: c_int = 15;

    pub const LightningZshCallbacks = extern struct {
        ctx: ?*anyopaque,
        spawn_external: ?*const fn (
            ctx: ?*anyopaque,
            prog: [*:0]const u8,
            argv: [*:null]const ?[*:0]const u8,
            envp: [*:null]const ?[*:0]const u8,
            cwd: [*:0]const u8,
            stdin_fd: c_int,
            stdout_fd: c_int,
            stderr_fd: c_int,
            is_fg: c_int,
            out_immediate_errno: *c_int,
        ) callconv(.c) c_int,
        wait_external: ?*const fn (ctx: ?*anyopaque, pid: c_int, status_out: ?*c_int, options: c_int) callconv(.c) c_int,
        send_signal: ?*const fn (ctx: ?*anyopaque, pid: c_int, sig: c_int) callconv(.c) c_int,
        is_canceled: ?*const fn (ctx: ?*anyopaque) callconv(.c) c_int,
    };

    extern "c" fn socketpair(domain: c_int, sock_type: c_int, protocol: c_int, sv: *[2]c_int) c_int;
    extern "c" fn shutdown(fd: c_int, how: c_int) c_int;
    extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
    extern "c" fn nanosleep(req: *const std.c.timespec, rem: ?*std.c.timespec) c_int;

    extern "c" fn pthread_mutex_init(m: *std.c.pthread_mutex_t, attr: ?*const anyopaque) c_int;
    extern "c" fn pthread_mutex_destroy(m: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_mutex_lock(m: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_mutex_unlock(m: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_cond_init(c: *std.c.pthread_cond_t, attr: ?*const anyopaque) c_int;
    extern "c" fn pthread_cond_destroy(c: *std.c.pthread_cond_t) c_int;
    extern "c" fn pthread_cond_wait(c: *std.c.pthread_cond_t, m: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_cond_broadcast(c: *std.c.pthread_cond_t) c_int;
} else struct {};

pub const MAX_ZSH_SLOTS: usize = 9;

const SlotVtable = struct {
    run_session: *const fn (
        argc: c_int,
        argv: [*]?[*:0]u8,
        envp: [*]?[*:0]u8,
        initial_cwd: [*:0]const u8,
        stdin_fd: c_int,
        stdout_fd: c_int,
        stderr_fd: c_int,
        is_tty: c_int,
        rows: c_int,
        cols: c_int,
        tmpdir: ?[*:0]const u8,
        zsh_bin_dir: ?[*:0]const u8,
        callbacks: *const c_shim.LightningZshCallbacks,
    ) callconv(.c) c_int,
    notify_winsize: *const fn (rows: c_int, cols: c_int) callconv(.c) void,
    get_winsize: *const fn (rows: *c_int, cols: *c_int) callconv(.c) void,
    request_interrupt: *const fn () callconv(.c) void,
    request_cancel: *const fn () callconv(.c) void,
    get_is_raw_tty: *const fn () callconv(.c) c_int,
    get_onlcr: *const fn () callconv(.c) c_int,
    get_echo: *const fn () callconv(.c) c_int,
    get_isig: *const fn () callconv(.c) c_int,
    current_cwd: *const fn () callconv(.c) ?[*:0]const u8,
    notify_child_exit: *const fn () callconv(.c) void,
};

fn buildSlotVtable(comptime slot_id: usize) SlotVtable {
    return .{
        .run_session = @extern(*const fn (
            c_int,
            [*]?[*:0]u8,
            [*]?[*:0]u8,
            [*:0]const u8,
            c_int,
            c_int,
            c_int,
            c_int,
            c_int,
            c_int,
            ?[*:0]const u8,
            ?[*:0]const u8,
            *const c_shim.LightningZshCallbacks,
        ) callconv(.c) c_int, .{ .name = std.fmt.comptimePrint("lzsh_s{d}_lightning_zsh_run_session", .{slot_id}) }),
        .notify_winsize = @extern(*const fn (c_int, c_int) callconv(.c) void, .{ .name = std.fmt.comptimePrint("lzsh_s{d}_lightning_zsh_notify_winsize", .{slot_id}) }),
        .get_winsize = @extern(*const fn (*c_int, *c_int) callconv(.c) void, .{ .name = std.fmt.comptimePrint("lzsh_s{d}_lightning_zsh_get_winsize", .{slot_id}) }),
        .request_interrupt = @extern(*const fn () callconv(.c) void, .{ .name = std.fmt.comptimePrint("lzsh_s{d}_lightning_zsh_request_interrupt", .{slot_id}) }),
        .request_cancel = @extern(*const fn () callconv(.c) void, .{ .name = std.fmt.comptimePrint("lzsh_s{d}_lightning_zsh_request_cancel", .{slot_id}) }),
        .get_is_raw_tty = @extern(*const fn () callconv(.c) c_int, .{ .name = std.fmt.comptimePrint("lzsh_s{d}_lightning_zsh_get_is_raw_tty", .{slot_id}) }),
        .get_onlcr = @extern(*const fn () callconv(.c) c_int, .{ .name = std.fmt.comptimePrint("lzsh_s{d}_lightning_zsh_get_onlcr", .{slot_id}) }),
        .get_echo = @extern(*const fn () callconv(.c) c_int, .{ .name = std.fmt.comptimePrint("lzsh_s{d}_lightning_zsh_get_echo", .{slot_id}) }),
        .get_isig = @extern(*const fn () callconv(.c) c_int, .{ .name = std.fmt.comptimePrint("lzsh_s{d}_lightning_zsh_get_isig", .{slot_id}) }),
        .current_cwd = @extern(*const fn () callconv(.c) ?[*:0]const u8, .{ .name = std.fmt.comptimePrint("lzsh_s{d}_lightning_zsh_current_cwd", .{slot_id}) }),
        .notify_child_exit = @extern(*const fn () callconv(.c) void, .{ .name = std.fmt.comptimePrint("lzsh_s{d}_lightning_zsh_notify_child_exit", .{slot_id}) }),
    };
}

const g_slot_vtables: [MAX_ZSH_SLOTS]SlotVtable = if (is_supported) blk: {
    @setEvalBranchQuota(10_000);
    var arr: [MAX_ZSH_SLOTS]SlotVtable = undefined;
    for (0..MAX_ZSH_SLOTS) |i| {
        arr[i] = buildSlotVtable(i);
    }
    break :blk arr;
} else undefined;

var g_slot_claimed: [MAX_ZSH_SLOTS]std.atomic.Value(bool) = @splat(std.atomic.Value(bool).init(false));

fn acquireZshSlot() ?usize {
    for (0..MAX_ZSH_SLOTS) |i| {
        if (g_slot_claimed[i].cmpxchgStrong(false, true, .acq_rel, .monotonic) == null) {
            return i;
        }
    }
    return null;
}

fn releaseZshSlot(slot: usize) void {
    if (slot < MAX_ZSH_SLOTS) {
        g_slot_claimed[slot].store(false, .release);
    }
}

fn sleepMs(ms: u64) void {
    if (comptime !is_supported) return;
    var ts = std.c.timespec{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * 1_000_000),
    };
    _ = c_shim.nanosleep(&ts, null);
}

fn progBaseName(prog: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, prog, '/')) |idx| {
        return prog[idx + 1 ..];
    }
    return prog;
}

const ide_cli_names = [_][]const u8{
    "pkg",
    "zig",
    "wasm",
    "wasm-info",
    "workspaces",
    "ws",
};

fn isIdeCliName(base: []const u8) bool {
    for (ide_cli_names) |nm| {
        if (std.mem.eql(u8, base, nm)) return true;
    }
    return false;
}

pub fn ensureZshEnvironment(home_dir: []const u8, out_bin_dir: *[512:0]u8) [:0]const u8 {
    if (comptime !is_supported) {
        out_bin_dir[0] = 0;
        return out_bin_dir[0..0 :0];
    }
    const alloc = std.heap.c_allocator;
    const home_z = alloc.dupeSentinel(u8, home_dir, 0) catch return blk: {
        out_bin_dir[0] = 0;
        break :blk out_bin_dir[0..0 :0];
    };
    defer alloc.free(home_z);
    _ = fs_util.mkdir(home_z.ptr, 0o755);

    var local_buf: [512:0]u8 = @splat(0);
    if (bundle.bufPrintZ(&local_buf, "{s}/.local", .{home_dir})) |lz| {
        _ = fs_util.mkdir(lz.ptr, 0o755);
    } else |_| {}
    var local_bin_buf: [512:0]u8 = @splat(0);
    if (bundle.bufPrintZ(&local_bin_buf, "{s}/.local/bin", .{home_dir})) |lbz| {
        _ = fs_util.mkdir(lbz.ptr, 0o755);
    } else |_| {}

    const bin_dir = bundle.bufPrintZ(out_bin_dir, "{s}/.zsh-bin", .{home_dir}) catch {
        out_bin_dir[0] = 0;
        return out_bin_dir[0..0 :0];
    };
    _ = fs_util.mkdir(bin_dir.ptr, 0o755);

    native_toybox.seedAppletStubs(bin_dir, writeStubFile);
    for (posix_sh.builtin_command_names) |nm| {
        if (std.mem.eql(u8, nm, ":") or std.mem.eql(u8, nm, "cd") or
            std.mem.eql(u8, nm, "export") or std.mem.eql(u8, nm, "unset")) continue;
        writeStubFile(bin_dir, nm);
    }
    for (ide_cli_names) |nm| {
        writeStubFile(bin_dir, nm);
    }
    writeStubFile(bin_dir, "codex");
    writeStubFile(bin_dir, "agy");
    writeStubFile(bin_dir, "antigravity");

    // Seed default .zshrc only when absent
    var rc_buf: [1024:0]u8 = @splat(0);
    if (bundle.bufPrintZ(&rc_buf, "{s}/.zshrc", .{home_dir})) |rc_z| {
        if (!fs_util.pathExistsOnDisk(rc_z.ptr)) {
            const default_rc =
                \\# Lightning Embedded Zsh Configuration
                \\export PATH="$HOME/.zsh-bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
                \\export TERM="${TERM:-xterm-256color}"
                \\export COLORTERM="${COLORTERM:-truecolor}"
                \\bindkey -e 2>/dev/null || true
                \\setopt PROMPT_SUBST MULTIOS INTERACTIVE_COMMENTS HIST_IGNORE_DUPS
                \\HISTFILE="$HOME/.zsh_history"
                \\HISTSIZE=2000
                \\SAVEHIST=2000
                \\PROMPT='%F{cyan}%1~%f %F{blue}$%f '
                \\if [[ -r "/usr/share/zsh/$ZSH_VERSION/functions/compinit" ]]; then
                \\  autoload -Uz compinit && compinit -u -d "$HOME/.zcompdump" 2>/dev/null
                \\fi
                \\
            ;
            if (std.c.fopen(rc_z.ptr, "wb")) |fp| {
                _ = std.c.fwrite(default_rc.ptr, 1, default_rc.len, fp);
                _ = std.c.fclose(fp);
            }
        }
    } else |_| {}

    return bin_dir;
}

fn writeStubFile(bin_dir: []const u8, name: []const u8) void {
    if (comptime !is_supported) return;
    var pbuf: [1024:0]u8 = @splat(0);
    const pz = bundle.bufPrintZ(&pbuf, "{s}/{s}", .{ bin_dir, name }) catch return;
    if (!fs_util.pathExistsOnDisk(pz.ptr)) {
        const stub = "#!lightning-builtin\n";
        if (std.c.fopen(pz.ptr, "wb")) |fp| {
            _ = std.c.fwrite(stub.ptr, 1, stub.len, fp);
            _ = std.c.fclose(fp);
        }
    }
    _ = c_shim.chmod(pz.ptr, 0o755);
}

const WorkerSlot = struct {
    pid: c_int,
    done: bool = false,
    status: c_int = 0,
    is_fg: bool = false,
    cancel_flag: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    cancel_bool: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cancel_sig: std.atomic.Value(c_int) = std.atomic.Value(c_int).init(0),
    guest_handle: ?*linux_vm.GuestProcessHandle = null,
    thread: ?std.Thread = null,
    stdin_fd: c_int = -1,
    stdout_fd: c_int = -1,
    stderr_fd: c_int = -1,
    cwd: []u8,
    prog: []u8,
    argv: [][]u8,
    envp: [][]u8,
    pool: *WorkerPool,

    fn freePayload(self: *WorkerSlot) void {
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

const FdStreamCtx = struct {
    fd: c_int,
};

fn fdStreamWrite(ctx: ?*anyopaque, data: []const u8) void {
    const sc: *FdStreamCtx = @ptrCast(@alignCast(ctx orelse return));
    if (sc.fd >= 0 and data.len > 0) {
        _ = fs_util.writeAllRaw(sc.fd, data);
    }
}

const WorkerPool = struct {
    mu: std.c.pthread_mutex_t = .{},
    cond: std.c.pthread_cond_t = .{},
    workers: std.ArrayListUnmanaged(*WorkerSlot) = .empty,
    next_pid: c_int = 2000,
    is_tty: bool = false,
    session_canceled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    home_dir: [512:0]u8 = @splat(0),
    bin_dir: [512:0]u8 = @splat(0),
    vtable: *const SlotVtable = undefined,

    fn init(self: *WorkerPool, is_tty: bool, home_dir: []const u8, bin_dir: []const u8, vtable: *const SlotVtable) void {
        _ = c_shim.pthread_mutex_init(&self.mu, null);
        _ = c_shim.pthread_cond_init(&self.cond, null);
        self.is_tty = is_tty;
        self.vtable = vtable;
        const hn = @min(home_dir.len, self.home_dir.len - 1);
        @memcpy(self.home_dir[0..hn], home_dir[0..hn]);
        self.home_dir[hn] = 0;
        const bn = @min(bin_dir.len, self.bin_dir.len - 1);
        @memcpy(self.bin_dir[0..bn], bin_dir[0..bn]);
        self.bin_dir[bn] = 0;
    }

    fn deinit(self: *WorkerPool) void {
        self.cancelAll();
        self.joinAll();
        _ = c_shim.pthread_cond_destroy(&self.cond);
        _ = c_shim.pthread_mutex_destroy(&self.mu);
    }

    fn cancelAll(self: *WorkerPool) void {
        self.session_canceled.store(true, .release);
        _ = c_shim.pthread_mutex_lock(&self.mu);
        for (self.workers.items) |w| {
            w.cancel_sig.store(c_shim.SIGTERM_NUM, .release);
            w.cancel_flag.store(1, .release);
            w.cancel_bool.store(true, .release);
            if (w.guest_handle) |gh| gh.requestCancel();
        }
        _ = c_shim.pthread_cond_broadcast(&self.cond);
        _ = c_shim.pthread_mutex_unlock(&self.mu);
    }

    fn joinAll(self: *WorkerPool) void {
        const alloc = std.heap.c_allocator;
        for (self.workers.items) |w| {
            if (w.thread) |th| th.join();
            w.freePayload();
            alloc.destroy(w);
        }
        self.workers.deinit(alloc);
    }

    fn hasActiveWorkers(self: *WorkerPool) bool {
        _ = c_shim.pthread_mutex_lock(&self.mu);
        defer _ = c_shim.pthread_mutex_unlock(&self.mu);
        for (self.workers.items) |w| {
            if (!w.done) return true;
        }
        return false;
    }

    fn activeForegroundGuest(self: *WorkerPool) ?*linux_vm.GuestProcessHandle {
        _ = c_shim.pthread_mutex_lock(&self.mu);
        defer _ = c_shim.pthread_mutex_unlock(&self.mu);
        for (self.workers.items) |w| {
            if (!w.done and w.is_fg and w.guest_handle != null) return w.guest_handle;
        }
        return null;
    }

    fn notifyWinsizeAll(self: *WorkerPool, rows: u16, cols: u16) void {
        _ = c_shim.pthread_mutex_lock(&self.mu);
        defer _ = c_shim.pthread_mutex_unlock(&self.mu);
        for (self.workers.items) |w| {
            if (!w.done) {
                if (w.guest_handle) |gh| gh.setTtyWinsize(rows, cols);
            }
        }
    }
};

fn resolveZshBinTarget(pool: *WorkerPool, prog: []const u8, argv: [][]u8, out_buf: *[512:0]u8) ?[:0]const u8 {
    const base = progBaseName(prog);
    if (std.mem.eql(u8, base, "codex") or (argv.len > 0 and std.mem.eql(u8, progBaseName(argv[0]), "codex"))) {
        if (agent_pkg.installedBinaryPath(.codex, out_buf)) |p| return p;
    }
    if (std.mem.eql(u8, base, "agy") or std.mem.eql(u8, base, "antigravity")) {
        if (agent_pkg.installedBinaryPath(.agy, out_buf)) |p| return p;
    }
    _ = pool;
    return null;
}

fn readShebang(alloc: std.mem.Allocator, prog_z: [*:0]const u8) ?struct { interp: []u8, arg: ?[]u8 } {
    const fp = std.c.fopen(prog_z, "rb") orelse return null;
    defer _ = std.c.fclose(fp);
    var buf: [256]u8 = undefined;
    const n = std.c.fread(&buf, 1, buf.len, fp);
    if (n < 3 or buf[0] != '#' or buf[1] != '!') return null;
    var line: []const u8 = buf[2..n];
    if (std.mem.indexOfScalar(u8, line, '\n')) |nl| line = line[0..nl];
    line = std.mem.trim(u8, line, " \t\r");
    if (std.mem.startsWith(u8, line, "#!")) return null;
    if (std.mem.eql(u8, line, "lightning-builtin")) return null;
    if (line.len == 0) return null;

    if (std.mem.indexOfAny(u8, line, " \t")) |sp| {
        const interp = alloc.dupe(u8, line[0..sp]) catch return null;
        const rest = std.mem.trim(u8, line[sp + 1 ..], " \t");
        if (rest.len > 0) {
            return .{ .interp = interp, .arg = alloc.dupe(u8, rest) catch null };
        }
        return .{ .interp = interp, .arg = null };
    }
    return .{ .interp = alloc.dupe(u8, line) catch return null, .arg = null };
}

fn runWorkerGuestElf(
    w: *WorkerSlot,
    exe_z: [:0]const u8,
    extra_args: []const []const u8,
    envp: []const []const u8,
) c_int {
    if (comptime !is_supported) return 126;
    _ = agent_pkg.ensureLinuxRootfs();
    var rows_c: c_int = 24;
    var cols_c: c_int = 80;
    w.pool.vtable.get_winsize(&rows_c, &cols_c);
    const rows: u16 = if (rows_c > 0) @intCast(rows_c) else 24;
    const cols: u16 = if (cols_c > 0) @intCast(cols_c) else 80;

    // Transfer stdio fd ownership cleanly to GuestProcessHandle
    const in_fd = w.stdin_fd;
    const out_fd = w.stdout_fd;
    const err_fd = w.stderr_fd;
    w.stdin_fd = -1;
    w.stdout_fd = -1;
    w.stderr_fd = -1;

    // Normalize guest environment: Linux guest AF_UNIX paths require TMPDIR=/tmp (<108 bytes),
    // and Go runtimes need bounded GOMAXPROCS/GOGC inside mobile sandboxes.
    const alloc = std.heap.c_allocator;
    var guest_env = std.ArrayListUnmanaged([]const u8).empty;
    defer guest_env.deinit(alloc);
    var has_gomaxprocs = false;
    var has_gogc = false;
    var has_disable_auto_update = false;
    var home_canon_buf: [1024]u8 = undefined;
    var home_kv_buf: [1040]u8 = undefined;
    for (envp) |kv| {
        if (std.mem.startsWith(u8, kv, "TMPDIR=")) continue;
        if (std.mem.startsWith(u8, kv, "HOME=")) {
            const raw_home = kv["HOME=".len..];
            const canon_home = wasm_shell_mod.WasmShell.canonicalizeExistingDir(raw_home, &home_canon_buf);
            if (std.fmt.bufPrint(&home_kv_buf, "HOME={s}", .{canon_home})) |hkv| {
                guest_env.append(alloc, hkv) catch guest_env.append(alloc, kv) catch {};
                continue;
            } else |_| {}
        }
        if (std.mem.startsWith(u8, kv, "GOMAXPROCS=")) has_gomaxprocs = true;
        if (std.mem.startsWith(u8, kv, "GOGC=")) has_gogc = true;
        if (std.mem.startsWith(u8, kv, "AGY_CLI_DISABLE_AUTO_UPDATE=")) has_disable_auto_update = true;
        guest_env.append(alloc, kv) catch {};
    }
    guest_env.append(alloc, "TMPDIR=/tmp") catch {};
    if (!has_gomaxprocs) guest_env.append(alloc, "GOMAXPROCS=2") catch {};
    if (!has_gogc) guest_env.append(alloc, "GOGC=200") catch {};
    if (!has_disable_auto_update) guest_env.append(alloc, "AGY_CLI_DISABLE_AUTO_UPDATE=1") catch {};

    var cwd_canon_buf: [1024]u8 = undefined;
    const guest_cwd = wasm_shell_mod.WasmShell.canonicalizeExistingDir(w.cwd, &cwd_canon_buf);

    const handle = linux_vm.spawnBackgroundProcess(.{
        .exe_path = exe_z,
        .cwd = guest_cwd,
        .argv = extra_args,
        .envp = guest_env.items,
        .stdin_fd = in_fd,
        .stdout_fd = out_fd,
        .stderr_fd = err_fd,
        .own_stdio_fds = true,
        .is_tty = (w.is_fg and w.pool.is_tty),
        .tty_rows = rows,
        .tty_cols = cols,
        .shell_exec_fn = &posix_sh.runPosixExecHook,
        .can_exec_fn = &posix_sh.canExecCommand,
    }) orelse {
        if (in_fd >= 0) fs_util.closeRaw(in_fd);
        if (out_fd >= 0) fs_util.closeRaw(out_fd);
        if (err_fd >= 0) fs_util.closeRaw(err_fd);
        return 126;
    };

    _ = c_shim.pthread_mutex_lock(&w.pool.mu);
    w.guest_handle = handle;
    _ = c_shim.pthread_mutex_unlock(&w.pool.mu);

    defer {
        _ = c_shim.pthread_mutex_lock(&w.pool.mu);
        w.guest_handle = null;
        _ = c_shim.pthread_mutex_unlock(&w.pool.mu);
        handle.terminate();
    }

    while (true) {
        if (w.cancel_flag.load(.acquire) != 0) {
            handle.requestCancel();
        }
        if (handle.pollExitCode()) |rc| {
            return @intCast(rc);
        }
        sleepMs(5);
    }
}

fn workerThreadMain(w: *WorkerSlot) void {
    const alloc = std.heap.c_allocator;
    const base = progBaseName(w.prog);

    var argv_slices = alloc.alloc([]const u8, w.argv.len) catch {
        workerFinish(w, 127);
        return;
    };
    defer alloc.free(argv_slices);
    for (w.argv, 0..) |a, i| argv_slices[i] = a;

    var envp_slices = alloc.alloc([]const u8, w.envp.len) catch {
        workerFinish(w, 127);
        return;
    };
    defer alloc.free(envp_slices);
    for (w.envp, 0..) |e, i| envp_slices[i] = e;

    var rc: i32 = 127;

    // 1. IDE CLI commands (pkg, zig, wasm, wasm-info, workspaces, ws) on native pthread
    if (isIdeCliName(base)) {
        var sctx = FdStreamCtx{ .fd = w.stdout_fd };
        const stream = platform.StreamWriter{
            .ctx = &sctx,
            .write_fn = fdStreamWrite,
            .cancel_flag = &w.cancel_bool,
        };
        const eff_args = if (argv_slices.len > 0) argv_slices[1..] else &[_][]const u8{};
        rc = wasm_shell_mod.WasmShell.runExternalBuiltinCli(w.cwd, base, eff_args, stream) orelse 127;
        if (std.mem.eql(u8, base, "pkg")) {
            // Re-sync .zsh-bin stubs if user installed/removed codex or agy
            const bin_dir = std.mem.sliceTo(&w.pool.bin_dir, 0);
            if (bin_dir.len > 0) {
                if (agent_pkg.isInstalled(.codex)) writeStubFile(bin_dir, "codex");
                if (agent_pkg.isInstalled(.agy)) {
                    writeStubFile(bin_dir, "agy");
                    writeStubFile(bin_dir, "antigravity");
                }
            }
        }
        workerFinish(w, rc);
        return;
    }

    // 2. Installed Linux ELF64 agent binaries (codex / agy) OR any valid AArch64 Linux ELF64
    var elf_buf: [512:0]u8 = @splat(0);
    var resolved_elf_z: ?[:0]const u8 = resolveZshBinTarget(w.pool, w.prog, w.argv, &elf_buf);
    if (resolved_elf_z == null) {
        const prog_z = alloc.dupeSentinel(u8, w.prog, 0) catch null;
        defer if (prog_z) |pz| alloc.free(pz);
        if (prog_z) |pz| {
            if (agent_pkg.isValidAarch64ElfFileZ(pz.ptr)) {
                if (pz.len < elf_buf.len) {
                    @memcpy(elf_buf[0..pz.len], pz);
                    elf_buf[pz.len] = 0;
                    resolved_elf_z = elf_buf[0..pz.len :0];
                }
            }
        }
    }
    if (resolved_elf_z) |ez| {
        const is_codex = std.mem.eql(u8, base, "codex");
        const is_agy = std.mem.eql(u8, base, "agy") or std.mem.eql(u8, base, "antigravity");
        const eff_args = if (argv_slices.len > 0) argv_slices[1..] else &[_][]const u8{};
        const inject_nodaemon = is_codex and wasm_shell_mod.WasmShell.shouldInjectCodexNoDaemon(ez, eff_args);
        const inject_agy_settings = is_mobile and is_agy and wasm_shell_mod.WasmShell.shouldInjectAgyMobileSettings(eff_args);
        var full_argv = std.ArrayListUnmanaged([]const u8).empty;
        defer full_argv.deinit(alloc);
        full_argv.append(alloc, if (argv_slices.len > 0) argv_slices[0] else ez) catch {};
        if (inject_nodaemon) full_argv.append(alloc, "--no-daemon") catch {};
        if (inject_agy_settings) {
            full_argv.appendSlice(alloc, &.{
                "--settings",
                "{\"enableTerminalSandbox\":false,\"allowNonWorkspaceAccess\":true}",
            }) catch {};
        }
        for (eff_args) |a| full_argv.append(alloc, a) catch {};
        rc = runWorkerGuestElf(w, ez, full_argv.items, envp_slices);
        workerFinish(w, rc);
        return;
    }
    if (std.mem.eql(u8, base, "codex") or std.mem.eql(u8, base, "agy") or std.mem.eql(u8, base, "antigravity")) {
        const pkg_name = if (std.mem.eql(u8, base, "antigravity")) "agy" else base;
        var ebuf: [256]u8 = undefined;
        const emsg = std.fmt.bufPrint(
            &ebuf,
            "zsh: {s} CLI is not installed yet — run 'pkg install {s}' to download it.\n",
            .{ base, pkg_name },
        ) catch "zsh: agent CLI not installed yet — run 'pkg install' to download it.\n";
        if (w.stderr_fd >= 0) _ = fs_util.writeAllRaw(w.stderr_fd, emsg);
        workerFinish(w, 127);
        return;
    }

    // 3. Embedded C Toybox applets on native pthread (fast, POSIX/GNU compatible)
    if (native_toybox.hasApplet(base)) {
        var rows_c: c_int = 24;
        var cols_c: c_int = 80;
        w.pool.vtable.get_winsize(&rows_c, &cols_c);
        rc = native_toybox.run(
            w.cwd,
            argv_slices,
            envp_slices,
            w.stdin_fd,
            w.stdout_fd,
            w.stderr_fd,
            .{
                .is_tty = (w.is_fg and w.pool.is_tty),
                .tty_rows = rows_c,
                .tty_cols = cols_c,
                .cancel_flag = &w.cancel_flag,
                .fallback_exec_fn = &posix_sh.runPosixExecHook,
            },
        );
        workerFinish(w, rc);
        return;
    }

    // 4. Built-in Zig specialized CLIs (rg, curl, git, shasum, open, sh/bash) on native pthread
    const bin_dir = std.mem.sliceTo(&w.pool.bin_dir, 0);
    const in_zsh_bin = (bin_dir.len > 0 and std.mem.startsWith(u8, w.prog, bin_dir));
    if (in_zsh_bin or posix_sh.isKnownBuiltinName(base) or posix_sh.canExecCommand(w.prog)) {
        rc = posix_sh.runPosixExecHook(
            w.cwd,
            w.prog,
            argv_slices,
            envp_slices,
            w.stdin_fd,
            w.stdout_fd,
            w.stderr_fd,
            &w.cancel_flag,
        );
        workerFinish(w, rc);
        return;
    }

    // 5. Executable #! scripts (route sh/bash/env scripts natively via posix_sh)
    const prog_z = alloc.dupeSentinel(u8, w.prog, 0) catch null;
    defer if (prog_z) |pz| alloc.free(pz);
    if (prog_z) |pz| {
        if (readShebang(alloc, pz.ptr)) |sb| {
            defer {
                alloc.free(sb.interp);
                if (sb.arg) |sa| alloc.free(sa);
            }
            var interp = sb.interp;
            var opt_arg = sb.arg;
            if (std.mem.eql(u8, progBaseName(interp), "env")) {
                if (opt_arg) |oa| {
                    interp = oa;
                    opt_arg = null;
                }
            }
            const ibase = progBaseName(interp);
            if (posix_sh.isKnownBuiltinName(ibase)) {
                var sb_argv = std.ArrayListUnmanaged([]const u8).empty;
                defer sb_argv.deinit(alloc);
                sb_argv.append(alloc, interp) catch {};
                if (opt_arg) |oa| {
                    if (!std.mem.eql(u8, interp, oa)) sb_argv.append(alloc, oa) catch {};
                }
                sb_argv.append(alloc, w.prog) catch {};
                if (argv_slices.len > 1) {
                    for (argv_slices[1..]) |a| sb_argv.append(alloc, a) catch {};
                }
                rc = posix_sh.runPosixExecHook(
                    w.cwd,
                    interp,
                    sb_argv.items,
                    envp_slices,
                    w.stdin_fd,
                    w.stdout_fd,
                    w.stderr_fd,
                    &w.cancel_flag,
                );
                workerFinish(w, rc);
                return;
            }
        }
    }

    workerFinish(w, 126);
}

fn workerFinish(w: *WorkerSlot, rc: i32) void {
    if (w.stdin_fd >= 0) {
        fs_util.closeRaw(w.stdin_fd);
        w.stdin_fd = -1;
    }
    if (w.stdout_fd >= 0) {
        fs_util.closeRaw(w.stdout_fd);
        w.stdout_fd = -1;
    }
    if (w.stderr_fd >= 0) {
        fs_util.closeRaw(w.stderr_fd);
        w.stderr_fd = -1;
    }

    const sig = w.cancel_sig.load(.acquire);
    const wait_st: c_int = if (sig != 0)
        (sig & 0x7f)
    else
        ((rc & 0xff) << 8);

    _ = c_shim.pthread_mutex_lock(&w.pool.mu);
    w.status = wait_st;
    w.done = true;
    _ = c_shim.pthread_cond_broadcast(&w.pool.cond);
    _ = c_shim.pthread_mutex_unlock(&w.pool.mu);

    w.pool.vtable.notify_child_exit();
}

fn cbSpawnExternal(
    ctx: ?*anyopaque,
    prog_z: [*:0]const u8,
    argv_c: [*:null]const ?[*:0]const u8,
    envp_c: [*:null]const ?[*:0]const u8,
    cwd_z: [*:0]const u8,
    stdin_fd: c_int,
    stdout_fd: c_int,
    stderr_fd: c_int,
    is_fg: c_int,
    out_immediate_errno: *c_int,
) callconv(.c) c_int {
    if (comptime !is_supported) return -1;
    const pool: *WorkerPool = @ptrCast(@alignCast(ctx orelse return -1));
    const alloc = std.heap.c_allocator;

    const w = alloc.create(WorkerSlot) catch {
        out_immediate_errno.* = 12;
        return -1;
    };

    var argc: usize = 0;
    while (argv_c[argc] != null) : (argc += 1) {}
    const argv_copy = alloc.alloc([]u8, argc) catch {
        alloc.destroy(w);
        out_immediate_errno.* = 12;
        return -1;
    };
    var argv_ok: usize = 0;
    errdefer {
        for (argv_copy[0..argv_ok]) |s| alloc.free(s);
        alloc.free(argv_copy);
    }
    for (0..argc) |i| {
        argv_copy[i] = alloc.dupe(u8, std.mem.span(argv_c[i].?)) catch return -1;
        argv_ok = i + 1;
    }

    var envc: usize = 0;
    while (envp_c[envc] != null) : (envc += 1) {}
    const envp_copy = alloc.alloc([]u8, envc) catch {
        for (argv_copy[0..argv_ok]) |s| alloc.free(s);
        alloc.free(argv_copy);
        alloc.destroy(w);
        out_immediate_errno.* = 12;
        return -1;
    };
    var env_ok: usize = 0;
    for (0..envc) |i| {
        envp_copy[i] = alloc.dupe(u8, std.mem.span(envp_c[i].?)) catch {
            for (envp_copy[0..env_ok]) |s| alloc.free(s);
            alloc.free(envp_copy);
            for (argv_copy) |s| alloc.free(s);
            alloc.free(argv_copy);
            alloc.destroy(w);
            out_immediate_errno.* = 12;
            return -1;
        };
        env_ok = i + 1;
    }

    const cwd_copy = alloc.dupe(u8, std.mem.span(cwd_z)) catch {
        for (envp_copy) |s| alloc.free(s);
        alloc.free(envp_copy);
        for (argv_copy) |s| alloc.free(s);
        alloc.free(argv_copy);
        alloc.destroy(w);
        out_immediate_errno.* = 12;
        return -1;
    };
    const prog_copy = alloc.dupe(u8, std.mem.span(prog_z)) catch {
        alloc.free(cwd_copy);
        for (envp_copy) |s| alloc.free(s);
        alloc.free(envp_copy);
        for (argv_copy) |s| alloc.free(s);
        alloc.free(argv_copy);
        alloc.destroy(w);
        out_immediate_errno.* = 12;
        return -1;
    };

    _ = c_shim.pthread_mutex_lock(&pool.mu);
    const pid = pool.next_pid;
    pool.next_pid += 1;
    w.* = .{
        .pid = pid,
        .is_fg = (is_fg != 0),
        .stdin_fd = stdin_fd,
        .stdout_fd = stdout_fd,
        .stderr_fd = stderr_fd,
        .cwd = cwd_copy,
        .prog = prog_copy,
        .argv = argv_copy,
        .envp = envp_copy,
        .pool = pool,
    };
    pool.workers.append(alloc, w) catch {
        _ = c_shim.pthread_mutex_unlock(&pool.mu);
        w.freePayload();
        alloc.destroy(w);
        out_immediate_errno.* = 12;
        return -1;
    };
    _ = c_shim.pthread_mutex_unlock(&pool.mu);

    const thr = std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, workerThreadMain, .{w}) catch {
        _ = c_shim.pthread_mutex_lock(&pool.mu);
        for (pool.workers.items, 0..) |item, idx| {
            if (item == w) {
                _ = pool.workers.orderedRemove(idx);
                break;
            }
        }
        _ = c_shim.pthread_mutex_unlock(&pool.mu);
        w.freePayload();
        alloc.destroy(w);
        out_immediate_errno.* = 11;
        return -1;
    };

    _ = c_shim.pthread_mutex_lock(&pool.mu);
    w.thread = thr;
    _ = c_shim.pthread_mutex_unlock(&pool.mu);
    return pid;
}

fn cbWaitExternal(ctx: ?*anyopaque, want_pid: c_int, status_out: ?*c_int, options: c_int) callconv(.c) c_int {
    if (comptime !is_supported) return -1;
    const pool: *WorkerPool = @ptrCast(@alignCast(ctx orelse return -1));
    const alloc = std.heap.c_allocator;
    const nohang = (options & c_shim.WNOHANG) != 0;

    _ = c_shim.pthread_mutex_lock(&pool.mu);
    while (true) {
        var any_matching = false;
        var found_idx: ?usize = null;
        for (pool.workers.items, 0..) |w, idx| {
            if (want_pid <= 0 or w.pid == want_pid) {
                any_matching = true;
                if (w.done) {
                    found_idx = idx;
                    break;
                }
            }
        }
        if (found_idx) |idx| {
            const w = pool.workers.orderedRemove(idx);
            const rpid = w.pid;
            const rst = w.status;
            const th = w.thread;
            _ = c_shim.pthread_mutex_unlock(&pool.mu);
            if (th) |t| t.join();
            w.freePayload();
            alloc.destroy(w);
            if (status_out) |sp| sp.* = rst;
            return rpid;
        }
        if (!any_matching) {
            _ = c_shim.pthread_mutex_unlock(&pool.mu);
            return -1;
        }
        if (nohang) {
            _ = c_shim.pthread_mutex_unlock(&pool.mu);
            return 0;
        }
        _ = c_shim.pthread_cond_wait(&pool.cond, &pool.mu);
    }
}

fn cbSendSignal(ctx: ?*anyopaque, pid: c_int, sig: c_int) callconv(.c) c_int {
    if (comptime !is_supported) return 0;
    const pool: *WorkerPool = @ptrCast(@alignCast(ctx orelse return 0));
    _ = c_shim.pthread_mutex_lock(&pool.mu);
    defer _ = c_shim.pthread_mutex_unlock(&pool.mu);
    for (pool.workers.items) |w| {
        if (pid <= 0 or w.pid == pid) {
            if (sig == c_shim.SIGINT_NUM or sig == c_shim.SIGTERM_NUM or sig == c_shim.SIGKILL_NUM) {
                w.cancel_sig.store(sig, .release);
                w.cancel_flag.store(1, .release);
                w.cancel_bool.store(true, .release);
                if (w.guest_handle) |gh| gh.requestCancel();
            }
        }
    }
    return 0;
}

fn cbIsCanceled(ctx: ?*anyopaque) callconv(.c) c_int {
    const pool: *WorkerPool = @ptrCast(@alignCast(ctx orelse return 0));
    return if (pool.session_canceled.load(.acquire)) 1 else 0;
}

fn defaultHomeDir(buf: *[512]u8) []const u8 {
    if (comptime is_mobile) {
        const docs = bundle.getDocumentsRoot();
        return if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
    }
    if (std.c.getenv("HOME")) |hz| {
        const h = std.mem.span(hz);
        if (h.len > 0 and h.len < buf.len) {
            @memcpy(buf[0..h.len], h);
            return buf[0..h.len];
        }
    }
    const docs = bundle.getDocumentsRoot();
    return if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
}

fn resolveTmpDir(home_dir: []const u8, buf: *[512:0]u8) ?[*:0]const u8 {
    if (std.c.getenv("TMPDIR")) |tz| {
        const t = std.mem.span(tz);
        if (t.len > 0 and t.len < buf.len) {
            const trimmed = if (t.len > 1 and t[t.len - 1] == '/') t[0 .. t.len - 1] else t;
            @memcpy(buf[0..trimmed.len], trimmed);
            buf[trimmed.len] = 0;
            return buf.ptr;
        }
    }
    const tz = bundle.bufPrintZ(buf, "{s}/.zsh-tmp", .{home_dir}) catch return null;
    _ = fs_util.mkdir(tz.ptr, 0o755);
    return tz.ptr;
}

fn buildSessionEnv(
    alloc: std.mem.Allocator,
    home_dir: []const u8,
    bin_dir: []const u8,
    tmpdir: ?[*:0]const u8,
) !std.ArrayListUnmanaged(?[*:0]u8) {
    var list = std.ArrayListUnmanaged(?[*:0]u8).empty;
    errdefer {
        for (list.items) |item| if (item) |p| alloc.free(std.mem.span(p));
        list.deinit(alloc);
    }

    const pushKv = struct {
        fn add(a: std.mem.Allocator, l: *std.ArrayListUnmanaged(?[*:0]u8), k: []const u8, v: []const u8) !void {
            const s = try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ k, v }, 0);
            try l.append(a, s.ptr);
        }
    }.add;

    try pushKv(alloc, &list, "HOME", home_dir);
    try pushKv(alloc, &list, "ZDOTDIR", home_dir);
    try pushKv(alloc, &list, "USER", "mobile");
    try pushKv(alloc, &list, "LOGNAME", "mobile");
    try pushKv(alloc, &list, "TERM", "xterm-256color");
    try pushKv(alloc, &list, "COLORTERM", "truecolor");
    try pushKv(alloc, &list, "CLICOLOR", "1");
    try pushKv(alloc, &list, "SHELL", "/bin/zsh");
    try pushKv(alloc, &list, "PROMPT", "%F{cyan}%1~%f %F{blue}$%f ");
    if (tmpdir) |td| {
        try pushKv(alloc, &list, "TMPDIR", std.mem.span(td));
    }

    const docs = bundle.getDocumentsRoot();
    const docs_clean = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
    var pbuf: [1536]u8 = undefined;
    const path_s = std.fmt.bufPrint(&pbuf, "{s}:{s}/.local/bin:/usr/local/bin:/usr/bin:/bin", .{ bin_dir, home_dir }) catch bin_dir;
    try pushKv(alloc, &list, "PATH", path_s);

    var cert_buf: [1024]u8 = undefined;
    const cert_s = std.fmt.bufPrint(&cert_buf, "{s}/.linux-root/etc/ssl/certs/ca-certificates.crt", .{docs_clean}) catch "";
    if (cert_s.len > 0) try pushKv(alloc, &list, "SSL_CERT_FILE", cert_s);
    try pushKv(alloc, &list, "AGY_CLI_DISABLE_AUTO_UPDATE", "1");

    try list.append(alloc, null);
    return list;
}

pub const NativeZshSession = struct {
    slot_idx: usize = 0,
    vtable: *const SlotVtable = undefined,
    host_fd: c_int = -1,
    zsh_fd: c_int = -1,
    pool: WorkerPool = .{},
    zsh_thread: ?std.Thread = null,
    exited: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    exit_code: std.atomic.Value(c_int) = std.atomic.Value(c_int).init(0),
    rows: c_int = 24,
    cols: c_int = 80,
    prev_out_cr: bool = false,
    initial_cwd: [512:0]u8 = @splat(0),
    home_dir: [512:0]u8 = @splat(0),
    bin_dir: [512:0]u8 = @splat(0),
    tmp_dir: [512:0]u8 = @splat(0),
    has_tmp_dir: bool = false,
    echo_buf: [256]u8 = @splat(0),
    echo_len: usize = 0,
    ctrl_c_count: u8 = 0,

    pub fn spawn(
        initial_rows: usize,
        initial_cols: usize,
        initial_cwd_opt: ?[]const u8,
        home_dir_override: ?[]const u8,
    ) ?*NativeZshSession {
        if (comptime !is_supported) return null;
        const slot_idx = acquireZshSlot() orelse return null;

        const alloc = std.heap.c_allocator;
        const sess = alloc.create(NativeZshSession) catch {
            releaseZshSlot(slot_idx);
            return null;
        };
        sess.* = .{
            .slot_idx = slot_idx,
            .vtable = &g_slot_vtables[slot_idx],
            .rows = @intCast(@max(@as(usize, 4), initial_rows)),
            .cols = @intCast(@max(@as(usize, 20), initial_cols)),
        };

        var home_storage: [512]u8 = undefined;
        const home = home_dir_override orelse defaultHomeDir(&home_storage);
        const hn = @min(home.len, sess.home_dir.len - 1);
        @memcpy(sess.home_dir[0..hn], home[0..hn]);
        sess.home_dir[hn] = 0;

        _ = ensureZshEnvironment(sess.home_dir[0..hn], &sess.bin_dir);
        const tmp_p = resolveTmpDir(sess.home_dir[0..hn], &sess.tmp_dir);
        sess.has_tmp_dir = (tmp_p != null);

        const use_cwd = if (initial_cwd_opt) |c| (if (c.len > 0) c else sess.home_dir[0..hn]) else sess.home_dir[0..hn];
        const cn = @min(use_cwd.len, sess.initial_cwd.len - 1);
        @memcpy(sess.initial_cwd[0..cn], use_cwd[0..cn]);
        sess.initial_cwd[cn] = 0;

        var sv: [2]c_int = .{ -1, -1 };
        if (c_shim.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sv) != 0) {
            alloc.destroy(sess);
            releaseZshSlot(slot_idx);
            return null;
        }
        sess.host_fd = sv[0];
        sess.zsh_fd = sv[1];

        const hflags = std.c.fcntl(sess.host_fd, c_shim.F_GETFL, @as(c_int, 0));
        if (hflags >= 0) {
            _ = std.c.fcntl(sess.host_fd, c_shim.F_SETFL, hflags | c_shim.O_NONBLOCK);
        }
        _ = std.c.fcntl(sess.host_fd, c_shim.F_SETFD, c_shim.FD_CLOEXEC);
        _ = std.c.fcntl(sess.zsh_fd, c_shim.F_SETFD, c_shim.FD_CLOEXEC);

        sess.pool.init(true, sess.home_dir[0..hn], std.mem.sliceTo(&sess.bin_dir, 0), sess.vtable);

        const th = std.Thread.spawn(.{ .stack_size = 4 * 1024 * 1024 }, sessionThreadMain, .{sess}) catch {
            fs_util.closeRaw(sess.host_fd);
            fs_util.closeRaw(sess.zsh_fd);
            sess.pool.deinit();
            alloc.destroy(sess);
            releaseZshSlot(slot_idx);
            return null;
        };
        sess.zsh_thread = th;
        return sess;
    }

    fn sessionThreadMain(sess: *NativeZshSession) void {
        if (comptime !is_supported) return;
        const alloc = std.heap.c_allocator;

        const arg0 = alloc.dupeSentinel(u8, "/bin/zsh", 0) catch {
            sess.exited.store(true, .release);
            return;
        };
        const arg1 = alloc.dupeSentinel(u8, "-i", 0) catch {
            alloc.free(arg0);
            sess.exited.store(true, .release);
            return;
        };
        var argv = [_]?[*:0]u8{ arg0.ptr, arg1.ptr, null };
        defer {
            alloc.free(arg0);
            alloc.free(arg1);
        }

        const hn = std.mem.sliceTo(&sess.home_dir, 0);
        const bn = std.mem.sliceTo(&sess.bin_dir, 0);
        const tmp_p: ?[*:0]const u8 = if (sess.has_tmp_dir) sess.tmp_dir[0..std.mem.indexOfScalar(u8, &sess.tmp_dir, 0).? :0].ptr else null;
        var env_list = buildSessionEnv(alloc, hn, bn, tmp_p) catch {
            sess.exited.store(true, .release);
            return;
        };
        defer {
            for (env_list.items) |item| if (item) |p| alloc.free(std.mem.span(p));
            env_list.deinit(alloc);
        }

        const cbs = c_shim.LightningZshCallbacks{
            .ctx = &sess.pool,
            .spawn_external = cbSpawnExternal,
            .wait_external = cbWaitExternal,
            .send_signal = cbSendSignal,
            .is_canceled = cbIsCanceled,
        };

        const rc = sess.vtable.run_session(
            2,
            &argv,
            env_list.items.ptr,
            sess.initial_cwd[0..std.mem.indexOfScalar(u8, &sess.initial_cwd, 0).? :0].ptr,
            sess.zsh_fd,
            sess.zsh_fd,
            sess.zsh_fd,
            1,
            sess.rows,
            sess.cols,
            tmp_p,
            if (bn.len > 0) sess.bin_dir[0..bn.len :0].ptr else null,
            &cbs,
        );
        sess.exit_code.store(rc, .release);
        sess.exited.store(true, .release);
        if (sess.zsh_fd >= 0) {
            _ = c_shim.shutdown(sess.zsh_fd, c_shim.SHUT_RDWR);
            fs_util.closeRaw(sess.zsh_fd);
            sess.zsh_fd = -1;
        }
    }

    pub fn isForegroundGuestRawOutput(self: *NativeZshSession) bool {
        if (self.pool.activeForegroundGuest()) |gh| {
            return gh.isTtyRawOutput();
        }
        return false;
    }

    pub fn hasActiveJob(self: *NativeZshSession) bool {
        return !self.exited.load(.acquire) and self.pool.hasActiveWorkers();
    }

    pub fn currentCwdSlice(self: *const NativeZshSession) []const u8 {
        if (comptime !is_supported) return "";
        if (self.vtable.current_cwd()) |p| {
            return std.mem.span(p);
        }
        return "";
    }

    pub fn notifyResize(self: *NativeZshSession, rows: usize, cols: usize) void {
        if (comptime !is_supported) return;
        const r: c_int = @intCast(@max(@as(usize, 4), rows));
        const c: c_int = @intCast(@max(@as(usize, 20), cols));
        self.rows = r;
        self.cols = c;
        self.vtable.notify_winsize(r, c);
        self.pool.notifyWinsizeAll(@intCast(r), @intCast(c));
    }

    fn writeNonBlockAll(fd: c_int, data: []const u8) void {
        if (comptime !is_supported) return;
        if (fd < 0 or data.len == 0) return;
        var off: usize = 0;
        var tries: usize = 0;
        while (off < data.len and tries < 200) {
            const n = std.c.write(fd, data.ptr + off, data.len - off);
            if (n > 0) {
                off += @intCast(n);
            } else {
                const err = std.c.errno(n);
                if (err == .INTR or err == .AGAIN) {
                    tries += 1;
                    sleepMs(1);
                    continue;
                }
                break;
            }
        }
    }

    fn pushEcho(self: *NativeZshSession, bytes: []const u8) void {
        for (bytes) |b| {
            if (self.echo_len < self.echo_buf.len) {
                self.echo_buf[self.echo_len] = b;
                self.echo_len += 1;
            }
        }
    }

    pub fn writeRawResponse(self: *NativeZshSession, bytes: []const u8) void {
        writeNonBlockAll(self.host_fd, bytes);
    }

    pub fn writeInput(self: *NativeZshSession, bytes: []const u8) void {
        if (comptime !is_supported) return;
        if (bytes.len == 0 or self.host_fd < 0 or self.exited.load(.acquire)) return;

        // If an interactive ELF TUI (codex/agy) owns foreground, forward input cleanly
        if (self.pool.activeForegroundGuest() != null) {
            if (std.mem.indexOfScalar(u8, bytes, 0x03) == null) {
                self.ctrl_c_count = 0;
                writeNonBlockAll(self.host_fd, bytes);
                return;
            }
            for (bytes) |b| {
                if (b == 0x03) {
                    if (self.ctrl_c_count == 0) {
                        self.ctrl_c_count = 1;
                        writeNonBlockAll(self.host_fd, &.{0x03});
                    } else {
                        self.pushEcho("^C\r\n");
                        self.vtable.request_interrupt();
                    }
                } else {
                    writeNonBlockAll(self.host_fd, &.{b});
                }
            }
            return;
        }
        self.ctrl_c_count = 0;

        // When ZLE is active (raw TTY), pass raw keystrokes straight through
        if (self.vtable.get_is_raw_tty() != 0) {
            writeNonBlockAll(self.host_fd, bytes);
            return;
        }

        // Cooked foreground command mode: ISIG + ICRNL + local echo
        const isig = (self.vtable.get_isig() != 0);
        const echo_on = (self.vtable.get_echo() != 0);
        for (bytes) |b| {
            if (isig and b == 0x03) {
                if (echo_on) self.pushEcho("^C\r\n");
                self.vtable.request_interrupt();
            } else if (b == '\r') {
                writeNonBlockAll(self.host_fd, "\n");
                if (echo_on) self.pushEcho("\r\n");
            } else {
                writeNonBlockAll(self.host_fd, &.{b});
                if (echo_on and b >= 0x20 and b < 0x7f) {
                    self.pushEcho(&.{b});
                }
            }
        }
    }

    pub fn pollReadFeed(self: *NativeZshSession, out_buf: []u8) struct { len: usize, eof: bool } {
        if (comptime !is_supported) return .{ .len = 0, .eof = true };
        var written: usize = 0;
        if (self.echo_len > 0) {
            const take = @min(self.echo_len, out_buf.len);
            @memcpy(out_buf[0..take], self.echo_buf[0..take]);
            written += take;
            if (take < self.echo_len) {
                std.mem.copyForwards(u8, self.echo_buf[0 .. self.echo_len - take], self.echo_buf[take..self.echo_len]);
            }
            self.echo_len -= take;
        }
        if (self.host_fd < 0) return .{ .len = written, .eof = true };

        var raw: [2048]u8 = undefined;
        const do_onlcr = (self.vtable.get_onlcr() != 0 and !self.isForegroundGuestRawOutput());
        var eof = false;
        while (written + 2 < out_buf.len) {
            const cap = if (do_onlcr) @min(raw.len, (out_buf.len - written) / 2) else @min(raw.len, out_buf.len - written);
            if (cap == 0) break;
            const n = std.c.read(self.host_fd, &raw, cap);
            if (n > 0) {
                const slice = raw[0..@intCast(n)];
                if (!do_onlcr) {
                    @memcpy(out_buf[written .. written + slice.len], slice);
                    written += slice.len;
                } else {
                    for (slice) |b| {
                        if (b == '\n' and !self.prev_out_cr) {
                            out_buf[written] = '\r';
                            out_buf[written + 1] = '\n';
                            written += 2;
                        } else {
                            out_buf[written] = b;
                            written += 1;
                        }
                        self.prev_out_cr = (b == '\r');
                    }
                }
            } else if (n == 0) {
                eof = true;
                break;
            } else {
                const err = std.c.errno(n);
                if (err == .INTR) continue;
                break;
            }
        }
        if (eof) self.exited.store(true, .release);
        return .{ .len = written, .eof = eof and self.exited.load(.acquire) };
    }

    pub fn shutdownAndFree(self: *NativeZshSession) void {
        if (comptime !is_supported) return;
        const alloc = std.heap.c_allocator;
        const slot_idx = self.slot_idx;
        self.pool.cancelAll();
        self.vtable.request_cancel();
        if (self.host_fd >= 0) {
            _ = c_shim.shutdown(self.host_fd, c_shim.SHUT_RDWR);
            fs_util.closeRaw(self.host_fd);
            self.host_fd = -1;
        }
        if (self.zsh_thread) |th| {
            th.join();
            self.zsh_thread = null;
        }
        if (self.zsh_fd >= 0) {
            fs_util.closeRaw(self.zsh_fd);
            self.zsh_fd = -1;
        }
        self.pool.deinit();
        alloc.destroy(self);
        releaseZshSlot(slot_idx);
    }
};

pub const CaptureResult = struct {
    exit_code: i32,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *CaptureResult, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }
};

fn readAllPipeThread(fd: c_int, out_buf: *std.ArrayListUnmanaged(u8)) void {
    const alloc = std.heap.c_allocator;
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &tmp, tmp.len);
        if (n > 0) {
            out_buf.appendSlice(alloc, tmp[0..@intCast(n)]) catch break;
        } else if (n == 0) {
            break;
        } else {
            if (std.c.errno(n) == .INTR) continue;
            break;
        }
    }
}

/// Executes a non-interactive zsh script in embedded C `zsh 5.9` and captures stdout/stderr/exit code.
pub fn runCommandCapture(
    alloc: std.mem.Allocator,
    script: []const u8,
    cwd_opt: ?[]const u8,
    home_opt: ?[]const u8,
) !CaptureResult {
    if (comptime !is_supported) return error.UnsupportedPlatform;
    var slot_opt = acquireZshSlot();
    while (slot_opt == null) : (slot_opt = acquireZshSlot()) {
        sleepMs(2);
    }
    const slot_idx = slot_opt.?;
    defer releaseZshSlot(slot_idx);
    const vt = &g_slot_vtables[slot_idx];

    const c_alloc = std.heap.c_allocator;
    var home_storage: [512]u8 = undefined;
    const home = home_opt orelse defaultHomeDir(&home_storage);
    var bin_dir_buf: [512:0]u8 = @splat(0);
    const bin_dir = ensureZshEnvironment(home, &bin_dir_buf);
    var tmp_dir_buf: [512:0]u8 = @splat(0);
    const tmp_p = resolveTmpDir(home, &tmp_dir_buf);

    var in_pipe: [2]c_int = .{ -1, -1 };
    var out_pipe: [2]c_int = .{ -1, -1 };
    var err_pipe: [2]c_int = .{ -1, -1 };
    if (std.c.pipe(&in_pipe) != 0) return error.PipeFailed;
    errdefer {
        fs_util.closeRaw(in_pipe[0]);
        fs_util.closeRaw(in_pipe[1]);
    }
    if (std.c.pipe(&out_pipe) != 0) return error.PipeFailed;
    errdefer {
        fs_util.closeRaw(out_pipe[0]);
        fs_util.closeRaw(out_pipe[1]);
    }
    if (std.c.pipe(&err_pipe) != 0) return error.PipeFailed;
    errdefer {
        fs_util.closeRaw(err_pipe[0]);
        fs_util.closeRaw(err_pipe[1]);
    }
    // Immediate EOF on stdin for non-interactive script capture
    fs_util.closeRaw(in_pipe[1]);
    in_pipe[1] = -1;

    var out_list = std.ArrayListUnmanaged(u8).empty;
    var err_list = std.ArrayListUnmanaged(u8).empty;
    errdefer {
        out_list.deinit(c_alloc);
        err_list.deinit(c_alloc);
    }

    const r_out = try std.Thread.spawn(.{}, readAllPipeThread, .{ out_pipe[0], &out_list });
    const r_err = try std.Thread.spawn(.{}, readAllPipeThread, .{ err_pipe[0], &err_list });

    var pool = WorkerPool{};
    pool.init(false, home, bin_dir, vt);
    defer pool.deinit();

    const a0 = try c_alloc.dupeSentinel(u8, "/bin/zsh", 0);
    defer c_alloc.free(a0);
    const a1 = try c_alloc.dupeSentinel(u8, "-f", 0);
    defer c_alloc.free(a1);
    const a2 = try c_alloc.dupeSentinel(u8, "-o", 0);
    defer c_alloc.free(a2);
    const a3 = try c_alloc.dupeSentinel(u8, "multios", 0);
    defer c_alloc.free(a3);
    const a4 = try c_alloc.dupeSentinel(u8, "-c", 0);
    defer c_alloc.free(a4);
    const a5 = try c_alloc.dupeSentinel(u8, script, 0);
    defer c_alloc.free(a5);
    var argv = [_]?[*:0]u8{ a0.ptr, a1.ptr, a2.ptr, a3.ptr, a4.ptr, a5.ptr, null };

    var env_list = try buildSessionEnv(c_alloc, home, bin_dir, tmp_p);
    defer {
        for (env_list.items) |item| if (item) |p| c_alloc.free(std.mem.span(p));
        env_list.deinit(c_alloc);
    }

    const cwd_z = try c_alloc.dupeSentinel(u8, cwd_opt orelse home, 0);
    defer c_alloc.free(cwd_z);

    const cbs = c_shim.LightningZshCallbacks{
        .ctx = &pool,
        .spawn_external = cbSpawnExternal,
        .wait_external = cbWaitExternal,
        .send_signal = cbSendSignal,
        .is_canceled = cbIsCanceled,
    };

    const rc = vt.run_session(
        6,
        &argv,
        env_list.items.ptr,
        cwd_z.ptr,
        in_pipe[0],
        out_pipe[1],
        err_pipe[1],
        0,
        24,
        80,
        tmp_p,
        if (bin_dir.len > 0) bin_dir.ptr else null,
        &cbs,
    );

    fs_util.closeRaw(in_pipe[0]);
    fs_util.closeRaw(out_pipe[1]);
    fs_util.closeRaw(err_pipe[1]);
    r_out.join();
    r_err.join();
    fs_util.closeRaw(out_pipe[0]);
    fs_util.closeRaw(err_pipe[0]);

    const res_out = try alloc.dupe(u8, out_list.items);
    errdefer alloc.free(res_out);
    const res_err = try alloc.dupe(u8, err_list.items);
    out_list.deinit(c_alloc);
    err_list.deinit(c_alloc);

    return .{
        .exit_code = rc,
        .stdout = res_out,
        .stderr = res_err,
    };
}

// ============================================================================
// Unit & E2E Tests
// ============================================================================

test {
    _ = native_toybox;
}

test "native_zsh: multi-stage pipeline and $pipestatus without Linux VM" {
    if (comptime !is_supported) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [512]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &cwd_buf);
    const dir = cwd_buf[0..cwd_len];

    var res = try runCommandCapture(
        alloc,
        "printf 'b\\na\\nc\\nb\\n' | sort | uniq -c | awk '{print $1 \":\" $2}'; echo \"ps=$pipestatus\"",
        dir,
        dir,
    );
    defer res.deinit(alloc);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqualStrings("1:a\n2:b\n1:c\nps=0 0 0 0\n", res.stdout);
}

test "native_zsh: subshell COW, command substitution, and ( exit N ) isolation" {
    if (comptime !is_supported) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sub");
    var cwd_buf: [512]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &cwd_buf);
    const dir = cwd_buf[0..cwd_len];

    var res = try runCommandCapture(
        alloc,
        "x=outer; orig_path=$PATH; y=$(x=inner; cd sub; echo \"$x:${PWD:t}\"); ( x=sub; unset PATH; export LEAK_ENV=bad; cd sub ); ( exit 42 ); rc=$?; p_ok=no; [[ -n $PATH && $PATH == $orig_path && -z $LEAK_ENV ]] && p_ok=yes; echo \"$x|$y|${PWD:t}|$rc|$p_ok\"",
        dir,
        dir,
    );
    defer res.deinit(alloc);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    const parent_base = progBaseName(dir);
    const expected = try std.fmt.allocPrint(alloc, "outer|inner:sub|{s}|42|yes\n", .{parent_base});
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, res.stdout);
}

test "native_zsh: multios, process substitution with diff, sha256sum, and base64" {
    if (comptime !is_supported) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [512]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &cwd_buf);
    const dir = cwd_buf[0..cwd_len];

    var res = try runCommandCapture(
        alloc,
        "echo hello > f1.txt > f2.txt && diff -u f1.txt f2.txt && sha256sum f1.txt > sums && sha256sum -c sums && b64=$(printf 'zsh_ok' | base64 -w 0) && printf '%s' \"$b64\" | base64 -d && diff -u <(printf '1\\n2\\n') <(printf '1\\n3\\n'); echo \"drc=$?\"",
        dir,
        dir,
    );
    defer res.deinit(alloc);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "f1.txt: OK\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "zsh_ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "-2\n+3\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, res.stdout, "drc=1\n"));
}

test "native_zsh: sequential multi-session __zsh_data/__zsh_bss and heap reset" {
    if (comptime !is_supported) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [512]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &cwd_buf);
    const dir = cwd_buf[0..cwd_len];

    var s1 = try runCommandCapture(
        alloc,
        "LEAK_VAR=dirty; leak_fn() { echo bad; }; alias leak_alias=echo; setopt ERR_EXIT; echo s1=$LEAK_VAR",
        dir,
        dir,
    );
    defer s1.deinit(alloc);
    try std.testing.expectEqual(@as(i32, 0), s1.exit_code);
    try std.testing.expectEqualStrings("s1=dirty\n", s1.stdout);

    var s2 = try runCommandCapture(
        alloc,
        "whence leak_fn >/dev/null 2>&1; fn_rc=$?; alias leak_alias >/dev/null 2>&1; al_rc=$?; echo \"var=${LEAK_VAR:-clean} fn=$fn_rc al=$al_rc\"",
        dir,
        dir,
    );
    defer s2.deinit(alloc);
    try std.testing.expectEqual(@as(i32, 0), s2.exit_code);
    try std.testing.expectEqualStrings("var=clean fn=1 al=1\n", s2.stdout);
}

test "native_zsh: interactive VTerm ZLE PTY round-trip, resize, and multi-slot execution" {
    if (comptime !is_supported) return;
    const vterm_mod = @import("vterm.zig");
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [512]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &cwd_buf);
    const dir = cwd_buf[0..cwd_len];

    var vt1 = vterm_mod.VTerm{};
    defer vt1.deinit();
    vt1.setWorkingDir(dir);
    try std.testing.expect(vt1.spawnEmbeddedZshWithHome(24, 80, dir));

    // Concurrent second terminal must also claim an independent native Zsh slot (no WasmShell fallback)
    var vt2 = vterm_mod.VTerm{};
    defer vt2.deinit();
    vt2.setWorkingDir(dir);
    try std.testing.expect(vt2.spawnEmbeddedZshWithHome(24, 80, dir));
    try std.testing.expect(vt1.native_zsh != null);
    try std.testing.expect(vt2.native_zsh != null);
    try std.testing.expect(!vt2.wasm_shell_active);

    // Wait for initial ZLE prompt on both terminals
    var saw_prompt1 = false;
    var saw_prompt2 = false;
    for (0..300) |_| {
        _ = vt1.poll();
        _ = vt2.poll();
        if (vtermContainsText(alloc, &vt1, "$")) saw_prompt1 = true;
        if (vtermContainsText(alloc, &vt2, "$")) saw_prompt2 = true;
        if (saw_prompt1 and saw_prompt2) break;
        sleepMs(10);
    }
    try std.testing.expect(saw_prompt1);
    try std.testing.expect(saw_prompt2);

    // Execute commands concurrently in both Zsh terminals (`ls` via .zsh-bin in vt2, math in vt1)
    vt1.writeInput("echo ZLE_OK_$((6*7))\r");
    vt2.writeInput("ls -a\r");
    var saw_out1 = false;
    var saw_out2 = false;
    for (0..300) |_| {
        _ = vt1.poll();
        _ = vt2.poll();
        if (vtermContainsText(alloc, &vt1, "ZLE_OK_42")) saw_out1 = true;
        if (vtermContainsText(alloc, &vt2, ".zshrc")) saw_out2 = true;
        if (saw_out1 and saw_out2) break;
        sleepMs(10);
    }
    try std.testing.expect(saw_out1);
    try std.testing.expect(saw_out2);

    // Exercise PTY winsize notification + resize on vt1
    vt1.resize(30, 100);
    sleepMs(70);
    vt1.flushPendingResize();
    _ = vt1.poll();

    vt1.writeInput("exit\r");
    vt2.writeInput("exit\r");
    for (0..200) |_| {
        _ = vt1.poll();
        _ = vt2.poll();
        const done1 = if (vt1.native_zsh) |nz| nz.exited.load(.acquire) else true;
        const done2 = if (vt2.native_zsh) |nz| nz.exited.load(.acquire) else true;
        if (done1 and done2) break;
        sleepMs(10);
    }

    // Verify MNT_NOEXEC-tolerant access(X_OK) / stat() allows .zsh-bin stubs (`ls`, `agy`) even if mode lacks +x
    var res_noexec = try runCommandCapture(
        alloc,
        "chmod 644 .zsh-bin/ls .zsh-bin/agy && hash -r && command -v agy >/dev/null && ls -a",
        dir,
        dir,
    );
    defer res_noexec.deinit(alloc);
    try std.testing.expectEqual(@as(i32, 0), res_noexec.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, res_noexec.stdout, ".zshrc") != null);
}

fn vtermContainsText(alloc: std.mem.Allocator, vt: anytype, needle: []const u8) bool {
    const total = vt.totalVirtualRows();
    var line_buf = std.ArrayListUnmanaged(u8).empty;
    defer line_buf.deinit(alloc);
    for (0..total) |vr| {
        line_buf.clearRetainingCapacity();
        const cells = vt.getVirtualRowCells(vr);
        for (0..vt.cols) |col| {
            const ch: u8 = if (cells[col].ch == 0) ' ' else cells[col].ch;
            line_buf.append(alloc, ch) catch return false;
        }
        if (std.mem.indexOf(u8, line_buf.items, needle) != null) return true;
    }
    return false;
}
