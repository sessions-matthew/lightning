//! Pure-Zig Userspace POSIX Shell & Core Utilities (`src/ui/posix_sh.zig`).
//!
//! Provides an in-process `/bin/sh` interpreter and built-in POSIX toolchain
//! (`rg`, `grep`, `find`, `sed`, `head`, `tail`, `nl`, `wc`, `sort`, `uniq`, `cut`,
//! `tr`, `tee`, `xargs`, `ls`, `cat`, `mkdir`, `rm`, `cp`, `mv`, `touch`, `chmod`,
//! `ln`, `stat`, `realpath`, `curl`, `tar`, `xdg-open`, read-only `git`, and
//! nested ELF64 execution via `platform.linux_arm64_vm`).
//!
//! Used both by:
//! 1. Guest Linux CLI tools (`codex`, `agy`) via `ShellExecHookFn` when they
//!    invoke `vfork` + `execve("/bin/sh", ...)` inside the iOS sandbox.
//! 2. Interactive `WasmShell` / `VTerm` for POSIX pipelines, `$VAR`, `$(...)`,
//!    and CLI utilities on mobile platforms.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const native_toybox = @import("native_toybox.zig");

const fs_util = platform.fs_util;
const bundle = platform.bundle;
const http_fetch = platform.http_fetch;
const agent_pkg = platform.agent_pkg;
const linux_vm = platform.linux_arm64_vm;

const is_windows = (builtin.os.tag == .windows);
const is_linux = (builtin.os.tag == .linux);
const is_wasm = builtin.cpu.arch.isWasm();

const sh_c = if (!is_windows and !is_wasm) struct {
    pub const PollFd = extern struct {
        fd: c_int,
        events: i16,
        revents: i16 = 0,
    };
    extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
    extern "c" fn symlink(target: [*:0]const u8, linkpath: [*:0]const u8) c_int;
    extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
    extern "c" fn nanosleep(req: *const std.c.timespec, rem: ?*std.c.timespec) c_int;
    extern "c" fn poll(fds: [*]PollFd, nfds: c_ulong, timeout: c_int) c_int;
    extern "c" fn time(tloc: ?*anyopaque) i64;
} else struct {
    extern "c" fn time(tloc: ?*anyopaque) i64;
};

pub const FallbackCmdFn = *const fn (
    cwd: []const u8,
    cmd: []const u8,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) ?i32;

pub const EnvEntry = struct {
    key: []u8,
    val: []u8,
};

pub const ShellState = struct {
    cwd_buf: [512]u8 = @splat(0),
    cwd_len: usize = 0,
    env: std.ArrayListUnmanaged(EnvEntry) = .empty,
    last_exit_code: i32 = 0,
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    cancel_flag_u8: ?*const std.atomic.Value(u8) = null,
    fallback_fn: ?FallbackCmdFn = null,
    allow_nested_elf: bool = true,
    nest_depth: u8 = 0,
    stdin_fd: c_int = -1,
    stdout_fd: c_int = -1,
    stderr_fd: c_int = -1,
    exited: bool = false,

    pub fn deinit(self: *ShellState, alloc: std.mem.Allocator) void {
        for (self.env.items) |e| {
            alloc.free(e.key);
            alloc.free(e.val);
        }
        self.env.deinit(alloc);
    }

    pub fn setCwd(self: *ShellState, dir: []const u8) void {
        if (dir.len == 0 or std.mem.eql(u8, dir, ".")) {
            var tmp: [512]u8 = undefined;
            if (fs_util.getcwd(&tmp, tmp.len)) |p| {
                const s = std.mem.sliceTo(p, 0);
                const n = @min(s.len, self.cwd_buf.len - 1);
                @memcpy(self.cwd_buf[0..n], s[0..n]);
                self.cwd_buf[n] = 0;
                self.cwd_len = n;
                return;
            }
            self.cwd_buf[0] = '.';
            self.cwd_buf[1] = 0;
            self.cwd_len = 1;
            return;
        }
        const n = @min(dir.len, self.cwd_buf.len - 1);
        @memcpy(self.cwd_buf[0..n], dir[0..n]);
        self.cwd_buf[n] = 0;
        self.cwd_len = n;
    }

    pub fn cwdSlice(self: *const ShellState) []const u8 {
        if (self.cwd_len > 0) return self.cwd_buf[0..self.cwd_len];
        return ".";
    }

    pub fn setEnv(self: *ShellState, alloc: std.mem.Allocator, k: []const u8, v: []const u8) void {
        if (k.len == 0) return;
        for (self.env.items) |*e| {
            if (std.mem.eql(u8, e.key, k)) {
                const nv = alloc.dupe(u8, v) catch return;
                alloc.free(e.val);
                e.val = nv;
                return;
            }
        }
        const nk = alloc.dupe(u8, k) catch return;
        const nv = alloc.dupe(u8, v) catch {
            alloc.free(nk);
            return;
        };
        self.env.append(alloc, .{ .key = nk, .val = nv }) catch {
            alloc.free(nk);
            alloc.free(nv);
        };
    }

    pub fn unsetEnv(self: *ShellState, alloc: std.mem.Allocator, k: []const u8) void {
        var i: usize = 0;
        while (i < self.env.items.len) : (i += 1) {
            if (std.mem.eql(u8, self.env.items[i].key, k)) {
                const e = self.env.orderedRemove(i);
                alloc.free(e.key);
                alloc.free(e.val);
                return;
            }
        }
    }

    pub fn getEnv(self: *const ShellState, k: []const u8) ?[]const u8 {
        var i: usize = self.env.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.env.items[i].key, k)) return self.env.items[i].val;
        }
        return null;
    }

    pub fn isCanceled(self: *const ShellState) bool {
        if (self.cancel_flag) |cf| if (cf.load(.acquire)) return true;
        if (self.cancel_flag_u8) |cf8| if (cf8.load(.acquire) != 0) return true;
        return false;
    }
};

// ============================================================================
// Guest Linux VM Hooks (`ShellExecHookFn` & `CanExecHookFn`)
// ============================================================================

fn shellProgBase(prog: []const u8) []const u8 {
    return std.fs.path.basename(prog);
}

fn isShellInterpreterName(base: []const u8) bool {
    return std.mem.eql(u8, base, "sh") or
        std.mem.eql(u8, base, "bash") or
        std.mem.eql(u8, base, "dash") or
        std.mem.eql(u8, base, "zsh") or
        std.mem.eql(u8, base, "ash");
}

pub const builtin_command_names = [_][]const u8{
    "sh",       "bash",     "dash",     "zsh",      "ash",      "env",
    "command",  "which",    "true",     "false",    ":",        "echo",
    "printf",   "test",     "[",        "pwd",      "cd",       "ls",
    "cat",      "head",     "tail",     "nl",       "wc",       "sort",
    "uniq",     "cut",      "tr",       "tee",      "xargs",    "mkdir",
    "rmdir",    "rm",       "cp",       "mv",       "touch",    "chmod",
    "ln",       "stat",     "readlink", "realpath", "dirname",  "basename",
    "uname",    "whoami",   "id",       "date",     "sleep",    "seq",
    "rg",       "grep",     "egrep",    "fgrep",    "find",     "sed",
    "awk",      "diff",     "sha256sum","shasum",   "base64",
    "tar",      "curl",     "xdg-open", "open",     "git",      "export",
    "unset",    "exit",     "timeout",  "nohup",
};

pub fn isKnownBuiltinName(base: []const u8) bool {
    if (native_toybox.is_supported and native_toybox.hasApplet(base)) return true;
    for (builtin_command_names) |n| {
        if (std.mem.eql(u8, base, n)) return true;
    }
    return false;
}

pub fn canExecCommand(prog: []const u8) bool {
    const base = shellProgBase(prog);
    if (isKnownBuiltinName(base)) return true;
    if (std.mem.eql(u8, base, "codex") and agent_pkg.isInstalled(.codex)) return true;
    if ((std.mem.eql(u8, base, "agy") or std.mem.eql(u8, base, "antigravity")) and agent_pkg.isInstalled(.agy)) return true;
    var pbuf: [512:0]u8 = @splat(0);
    if (resolveExecutablePath(prog, &pbuf)) |p| {
        if (agent_pkg.isValidAarch64ElfFileZ(p.ptr)) return true;
    }
    return false;
}

fn resolveExecutablePath(prog: []const u8, out_buf: *[512:0]u8) ?[:0]const u8 {
    if (prog.len == 0) return null;
    if (std.mem.indexOfScalar(u8, prog, '/') != null) {
        if (prog.len >= out_buf.len) return null;
        @memcpy(out_buf[0..prog.len], prog);
        out_buf[prog.len] = 0;
        if (fs_util.pathExistsOnDisk(out_buf)) return out_buf[0..prog.len :0];
        // Check under Documents/.linux-root or Documents/.local/bin
        var lbin: [1024]u8 = undefined;
        const bin_dir = agent_pkg.localBinDir(&lbin);
        const base = shellProgBase(prog);
        if (std.fmt.bufPrint(out_buf[0 .. out_buf.len - 1], "{s}/{s}", .{ bin_dir, base })) |s| {
            out_buf[s.len] = 0;
            if (fs_util.pathExistsOnDisk(out_buf)) return out_buf[0..s.len :0];
        } else |_| {}
        return null;
    }
    const base = shellProgBase(prog);
    if (std.mem.eql(u8, base, "codex")) {
        return agent_pkg.installedBinaryPath(.codex, out_buf);
    }
    if (std.mem.eql(u8, base, "agy") or std.mem.eql(u8, base, "antigravity")) {
        return agent_pkg.installedBinaryPath(.agy, out_buf);
    }
    var lbin: [1024]u8 = undefined;
    const bin_dir = agent_pkg.localBinDir(&lbin);
    if (std.fmt.bufPrint(out_buf[0 .. out_buf.len - 1], "{s}/{s}", .{ bin_dir, base })) |s| {
        out_buf[s.len] = 0;
        if (fs_util.pathExistsOnDisk(out_buf)) return out_buf[0..s.len :0];
    } else |_| {}
    return null;
}

fn readFdLimitedAlloc(alloc: std.mem.Allocator, fd: c_int, max_bytes: usize) []u8 {
    if (comptime (is_windows or is_wasm)) {
        return &.{};
    } else {
        if (fd < 0) return &.{};
    var out = std.ArrayListUnmanaged(u8).empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < max_bytes) {
        const want = @min(buf.len, max_bytes - out.items.len);
        const n = std.c.read(fd, &buf, want);
        if (n > 0) {
            out.appendSlice(alloc, buf[0..@intCast(n)]) catch break;
        } else if (n == 0) {
            break;
        } else {
            const err = std.c.errno(n);
            if (err == .INTR) continue;
            if (err == .AGAIN) {
                sleepMs(2);
                continue;
            }
            break;
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
    }
}

pub fn runPosixExecHook(
    cwd: []const u8,
    prog: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
    stdin_fd: c_int,
    stdout_fd: c_int,
    stderr_fd: c_int,
    cancel_flag: *const std.atomic.Value(u8),
) i32 {
    const alloc = std.heap.c_allocator;
    var sh = ShellState{
        .cancel_flag_u8 = cancel_flag,
        .stdin_fd = stdin_fd,
        .stdout_fd = stdout_fd,
        .stderr_fd = stderr_fd,
    };
    defer sh.deinit(alloc);
    sh.setCwd(cwd);

    // Seed sensible defaults then apply caller envp
    const docs = bundle.getDocumentsRoot();
    const docs_clean = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
    sh.setEnv(alloc, "HOME", docs_clean);
    sh.setEnv(alloc, "TERM", "xterm-256color");
    sh.setEnv(alloc, "SHELL", "/bin/sh");
    var path_buf: [1200]u8 = undefined;
    const def_path = std.fmt.bufPrint(&path_buf, "{s}/.local/bin:/usr/local/bin:/usr/bin:/bin", .{docs_clean}) catch "/usr/local/bin:/usr/bin:/bin";
    sh.setEnv(alloc, "PATH", def_path);

    for (envp) |kv| {
        if (std.mem.indexOfScalar(u8, kv, '=')) |eq| {
            sh.setEnv(alloc, kv[0..eq], kv[eq + 1 ..]);
        }
    }

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);
    var err_out = std.ArrayListUnmanaged(u8).empty;
    defer err_out.deinit(alloc);

    const base = shellProgBase(prog);
    if (native_toybox.is_supported and
        !isShellInterpreterName(base) and
        !std.mem.eql(u8, base, "command") and
        !std.mem.eql(u8, base, "which") and
        native_toybox.hasApplet(base))
    {
        var env_list = std.ArrayListUnmanaged([]const u8).empty;
        defer {
            for (env_list.items) |s| alloc.free(s);
            env_list.deinit(alloc);
        }
        for (sh.env.items) |e| {
            const kv = std.fmt.allocPrint(alloc, "{s}={s}", .{ e.key, e.val }) catch continue;
            env_list.append(alloc, kv) catch alloc.free(kv);
        }
        const effective_argv: []const []const u8 = if (argv.len > 0) argv else &.{prog};
        return native_toybox.run(
            cwd,
            effective_argv,
            env_list.items,
            stdin_fd,
            stdout_fd,
            stderr_fd,
            .{
                .cancel_flag = cancel_flag,
                .fallback_exec_fn = &runPosixExecHook,
            },
        );
    }

    var rc: i32 = 127;

    if (isShellInterpreterName(base)) {
        const eff_args = if (argv.len > 0) argv[1..] else &.{};
        rc = execShellCmd(alloc, &sh, eff_args, "", &out, &err_out);
    } else {
        const eff_args = if (argv.len > 0) argv[1..] else &.{};
        const stdin_bytes: []const u8 = if (stdin_fd >= 0 and needsStdinForCmd(base, eff_args))
            readFdLimitedAlloc(alloc, stdin_fd, 4 * 1024 * 1024)
        else
            &.{};
        defer if (stdin_bytes.len > 0) alloc.free(stdin_bytes);

        rc = execSingleCommand(alloc, &sh, base, prog, eff_args, stdin_bytes, &out, &err_out, .{});
    }

    if (stdout_fd >= 0 and out.items.len > 0) _ = fs_util.writeAllRaw(stdout_fd, out.items);
    if (stderr_fd >= 0 and err_out.items.len > 0) _ = fs_util.writeAllRaw(stderr_fd, err_out.items);
    return rc;
}

fn needsStdinForCmd(base: []const u8, args: []const []const u8) bool {
    if (std.mem.eql(u8, base, "tee") or
        std.mem.eql(u8, base, "xargs") or
        std.mem.eql(u8, base, "sh") or
        std.mem.eql(u8, base, "bash"))
    {
        return true;
    }
    if (std.mem.eql(u8, base, "diff")) {
        for (args) |a| {
            if (std.mem.eql(u8, a, "-")) return true;
        }
        return false;
    }
    if (std.mem.eql(u8, base, "awk")) {
        var saw_prog = false;
        var has_files = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            if (std.mem.eql(u8, a, "-")) return true;
            if (std.mem.eql(u8, a, "-F") or std.mem.eql(u8, a, "-v")) {
                i += 1;
                continue;
            }
            if (std.mem.eql(u8, a, "-f")) {
                saw_prog = true;
                i += 1;
                continue;
            }
            if (std.mem.startsWith(u8, a, "-f")) {
                saw_prog = true;
                continue;
            }
            if (a.len > 1 and a[0] == '-') continue;
            if (!saw_prog) {
                saw_prog = true;
            } else {
                has_files = true;
            }
        }
        return !has_files;
    }
    if (std.mem.eql(u8, base, "sha256sum") or
        std.mem.eql(u8, base, "shasum") or
        std.mem.eql(u8, base, "base64"))
    {
        var has_file = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            if (std.mem.eql(u8, a, "-")) return true;
            if (std.mem.eql(u8, a, "-a") or std.mem.eql(u8, a, "-w") or
                std.mem.eql(u8, a, "-b") or std.mem.eql(u8, a, "-i") or
                std.mem.eql(u8, a, "--wrap") or std.mem.eql(u8, a, "--break"))
            {
                if (std.mem.eql(u8, a, "-i")) has_file = true;
                i += 1;
                continue;
            }
            if (a.len > 1 and a[0] == '-') continue;
            has_file = true;
        }
        return !has_file;
    }
    if (std.mem.eql(u8, base, "tr")) return true;
    const is_stream_filter = std.mem.eql(u8, base, "cat") or
        std.mem.eql(u8, base, "grep") or
        std.mem.eql(u8, base, "egrep") or
        std.mem.eql(u8, base, "fgrep") or
        std.mem.eql(u8, base, "rg") or
        std.mem.eql(u8, base, "sed") or
        std.mem.eql(u8, base, "head") or
        std.mem.eql(u8, base, "tail") or
        std.mem.eql(u8, base, "nl") or
        std.mem.eql(u8, base, "wc") or
        std.mem.eql(u8, base, "sort") or
        std.mem.eql(u8, base, "uniq") or
        std.mem.eql(u8, base, "cut");
    if (!is_stream_filter) return false;

    const is_search = std.mem.eql(u8, base, "grep") or
        std.mem.eql(u8, base, "egrep") or
        std.mem.eql(u8, base, "fgrep") or
        std.mem.eql(u8, base, "rg") or
        std.mem.eql(u8, base, "sed");
    var saw_script = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-")) return true;
        if (is_search and (std.mem.eql(u8, a, "-e") or std.mem.eql(u8, a, "-f") or std.mem.eql(u8, a, "-m"))) {
            if (std.mem.eql(u8, a, "-e") or std.mem.eql(u8, a, "-f")) saw_script = true;
            i += 1;
            continue;
        }
        if (!is_search and (std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "-c") or
            std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "-f") or
            std.mem.eql(u8, a, "-t") or std.mem.eql(u8, a, "-k")))
        {
            i += 1;
            continue;
        }
        if (a.len > 1 and a[0] == '-') continue;
        if (is_search and !saw_script) {
            saw_script = true;
            continue;
        }
        return false;
    }
    return true;
}

// ============================================================================
// Shell Parser, Variable/Subshell Expansion, Pipelines & Redirections
// ============================================================================

const ChainOp = enum { none, semi, and_op, or_op };

const ChainSeg = struct {
    text: []const u8,
    next_op: ChainOp,
};

const RedirMode = enum { none, trunc, append };

const ParsedCmd = struct {
    assigns: std.ArrayListUnmanaged(EnvEntry) = .empty,
    words: std.ArrayListUnmanaged([]u8) = .empty,
    stdin_file: ?[]u8 = null,
    stdout_file: ?[]u8 = null,
    stdout_mode: RedirMode = .none,
    stderr_file: ?[]u8 = null,
    stderr_mode: RedirMode = .none,
    stderr_to_stdout: bool = false,
    stdout_to_stderr: bool = false,

    fn deinit(self: *ParsedCmd, alloc: std.mem.Allocator) void {
        for (self.assigns.items) |a| {
            alloc.free(a.key);
            alloc.free(a.val);
        }
        self.assigns.deinit(alloc);
        for (self.words.items) |w| alloc.free(w);
        self.words.deinit(alloc);
        if (self.stdin_file) |f| alloc.free(f);
        if (self.stdout_file) |f| alloc.free(f);
        if (self.stderr_file) |f| alloc.free(f);
    }
};

pub fn runShellLine(
    alloc: std.mem.Allocator,
    sh: *ShellState,
    script: []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: ?*std.ArrayListUnmanaged(u8),
    stream_opt: ?platform.StreamWriter,
) i32 {
    var local_err = std.ArrayListUnmanaged(u8).empty;
    defer local_err.deinit(alloc);
    const err_target = err_out orelse &local_err;

    var rc: i32 = sh.last_exit_code;
    var segs = splitChainTopLevel(alloc, script) catch return 1;
    defer segs.deinit(alloc);

    var idx: usize = 0;
    while (idx < segs.items.len) : (idx += 1) {
        if (sh.isCanceled()) {
            rc = 130;
            break;
        }
        const seg = std.mem.trim(u8, segs.items[idx].text, " \t\r\n");
        if (seg.len > 0) {
            rc = runPipeline(alloc, sh, seg, if (idx == 0) stdin_bytes else "", out, err_target, stream_opt);
            sh.last_exit_code = rc;
            if (sh.exited) break;
        }
        const op = segs.items[idx].next_op;
        if (op == .and_op and rc != 0) {
            // Skip until an `or_op` or `;` starts a fallback arm
            while (idx + 1 < segs.items.len and segs.items[idx].next_op == .and_op) : (idx += 1) {}
            if (idx >= segs.items.len or segs.items[idx].next_op == .semi) continue;
        } else if (op == .or_op and rc == 0) {
            while (idx + 1 < segs.items.len and segs.items[idx].next_op == .or_op) : (idx += 1) {}
        }
    }

    if (err_out == null and local_err.items.len > 0) {
        out.appendSlice(alloc, local_err.items) catch {};
    }
    return rc;
}

fn splitChainTopLevel(alloc: std.mem.Allocator, input: []const u8) !std.ArrayListUnmanaged(ChainSeg) {
    var list = std.ArrayListUnmanaged(ChainSeg).empty;
    var i: usize = 0;
    var start: usize = 0;
    var quote: u8 = 0;
    var sub_depth: usize = 0;

    while (i < input.len) {
        const ch = input[i];
        if (quote == '\'') {
            if (ch == '\'') quote = 0;
            i += 1;
            continue;
        }
        if (ch == '\\' and i + 1 < input.len) {
            i += 2;
            continue;
        }
        if (quote == '"') {
            if (ch == '$' and i + 1 < input.len and input[i + 1] == '(') {
                sub_depth += 1;
                i += 2;
                continue;
            }
            if (ch == ')' and sub_depth > 0) sub_depth -= 1;
            if (ch == '"' and sub_depth == 0) quote = 0;
            i += 1;
            continue;
        }
        if (ch == '\'' or ch == '"') {
            quote = ch;
            i += 1;
            continue;
        }
        if (ch == '$' and i + 1 < input.len and input[i + 1] == '(') {
            sub_depth += 1;
            i += 2;
            continue;
        }
        if (ch == ')' and sub_depth > 0) {
            sub_depth -= 1;
            i += 1;
            continue;
        }
        if (sub_depth == 0) {
            if (ch == '#' and (i == start or std.ascii.isWhitespace(input[i - 1]))) {
                // Comment to end of line
                try list.append(alloc, .{ .text = input[start..i], .next_op = .semi });
                while (i < input.len and input[i] != '\n') : (i += 1) {}
                if (i < input.len) i += 1;
                start = i;
                continue;
            }
            if (ch == ';' or ch == '\n') {
                try list.append(alloc, .{ .text = input[start..i], .next_op = .semi });
                i += 1;
                start = i;
                continue;
            }
            if (ch == '&' and i + 1 < input.len and input[i + 1] == '&') {
                try list.append(alloc, .{ .text = input[start..i], .next_op = .and_op });
                i += 2;
                start = i;
                continue;
            }
            if (ch == '|' and i + 1 < input.len and input[i + 1] == '|') {
                try list.append(alloc, .{ .text = input[start..i], .next_op = .or_op });
                i += 2;
                start = i;
                continue;
            }
        }
        i += 1;
    }
    if (start <= input.len) {
        try list.append(alloc, .{ .text = input[start..input.len], .next_op = .none });
    }
    return list;
}

fn splitPipelineStages(alloc: std.mem.Allocator, seg: []const u8) !std.ArrayListUnmanaged([]const u8) {
    var list = std.ArrayListUnmanaged([]const u8).empty;
    var i: usize = 0;
    var start: usize = 0;
    var quote: u8 = 0;
    var sub_depth: usize = 0;

    while (i < seg.len) {
        const ch = seg[i];
        if (quote == '\'') {
            if (ch == '\'') quote = 0;
            i += 1;
            continue;
        }
        if (ch == '\\' and i + 1 < seg.len) {
            i += 2;
            continue;
        }
        if (quote == '"') {
            if (ch == '$' and i + 1 < seg.len and seg[i + 1] == '(') {
                sub_depth += 1;
                i += 2;
                continue;
            }
            if (ch == ')' and sub_depth > 0) sub_depth -= 1;
            if (ch == '"' and sub_depth == 0) quote = 0;
            i += 1;
            continue;
        }
        if (ch == '\'' or ch == '"') {
            quote = ch;
            i += 1;
            continue;
        }
        if (ch == '$' and i + 1 < seg.len and seg[i + 1] == '(') {
            sub_depth += 1;
            i += 2;
            continue;
        }
        if (ch == ')' and sub_depth > 0) {
            sub_depth -= 1;
            i += 1;
            continue;
        }
        if (sub_depth == 0 and ch == '|') {
            if (i > 0 and (seg[i - 1] == '>' or seg[i - 1] == '<')) {
                i += 1;
                continue;
            }
            try list.append(alloc, seg[start..i]);
            i += 1;
            start = i;
            continue;
        }
        i += 1;
    }
    try list.append(alloc, seg[start..]);
    return list;
}

fn runPipeline(
    alloc: std.mem.Allocator,
    sh: *ShellState,
    seg: []const u8,
    initial_stdin: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream_opt: ?platform.StreamWriter,
) i32 {
    var stages = splitPipelineStages(alloc, seg) catch return 1;
    defer stages.deinit(alloc);

    var pipe_in: []u8 = &.{};
    defer if (pipe_in.len > 0) alloc.free(pipe_in);

    var last_rc: i32 = 0;
    for (stages.items, 0..) |stage_raw, si| {
        if (sh.isCanceled()) return 130;
        const is_first = (si == 0);
        const is_last = (si + 1 == stages.items.len);

        const stage_in: []const u8 = if (is_first) initial_stdin else pipe_in;
        var stage_out = std.ArrayListUnmanaged(u8).empty;
        errdefer stage_out.deinit(alloc);
        var stage_err = std.ArrayListUnmanaged(u8).empty;
        defer stage_err.deinit(alloc);

        var cmd = parseCommandTokens(alloc, sh, stage_raw) catch return 1;
        defer cmd.deinit(alloc);

        // Determine stdin source (command `<` overrides pipe)
        var file_stdin: []u8 = &.{};
        defer if (file_stdin.len > 0) alloc.free(file_stdin);
        if (cmd.stdin_file) |sf| {
            var rbuf: [1024]u8 = undefined;
            if (resolvePathZ(sh.cwdSlice(), sf, &rbuf)) |pz| {
                file_stdin = readFileAlloc(alloc, pz.ptr, 8 * 1024 * 1024) catch &.{};
            }
        }
        const effective_in = if (cmd.stdin_file != null) file_stdin else stage_in;

        // Pure variable assignments (no command word)
        if (cmd.words.items.len == 0) {
            for (cmd.assigns.items) |a| {
                sh.setEnv(alloc, a.key, a.val);
            }
            last_rc = 0;
            stage_out.deinit(alloc);
            if (!is_last) {
                if (pipe_in.len > 0) alloc.free(pipe_in);
                pipe_in = &.{};
            }
            continue;
        }

        // Handle inline assignments temporarily unless builtin mutates parent shell
        const cmd_word = cmd.words.items[0];
        const cmd_base = shellProgBase(cmd_word);
        const argv = cmd.words.items[1..];

        var saved_env = std.ArrayListUnmanaged(?[]u8).empty;
        defer {
            for (cmd.assigns.items, 0..) |a, ai| {
                if (ai < saved_env.items.len) {
                    if (saved_env.items[ai]) |old_v| {
                        sh.setEnv(alloc, a.key, old_v);
                        alloc.free(old_v);
                    } else {
                        sh.unsetEnv(alloc, a.key);
                    }
                }
            }
            saved_env.deinit(alloc);
        }
        for (cmd.assigns.items) |a| {
            const prev = if (sh.getEnv(a.key)) |pv| alloc.dupe(u8, pv) catch null else null;
            saved_env.append(alloc, prev) catch {};
            sh.setEnv(alloc, a.key, a.val);
        }

        const use_stream = is_last and cmd.stdout_file == null and cmd.stdout_mode == .none;
        const pass_stream: platform.StreamWriter = if (use_stream) (stream_opt orelse platform.StreamWriter{ .cancel_flag = sh.cancel_flag }) else .{ .cancel_flag = sh.cancel_flag };

        last_rc = execSingleCommand(alloc, sh, cmd_base, cmd_word, argv, effective_in, &stage_out, &stage_err, pass_stream);

        if (cmd.stderr_to_stdout) {
            stage_out.appendSlice(alloc, stage_err.items) catch {};
            stage_err.clearRetainingCapacity();
        }
        if (cmd.stdout_to_stderr) {
            stage_err.appendSlice(alloc, stage_out.items) catch {};
            stage_out.clearRetainingCapacity();
        }

        // Write stderr redirection or emit to parent err_out
        if (cmd.stderr_file) |ef| {
            if (!std.mem.eql(u8, ef, "/dev/null")) {
                _ = writeRedirFile(sh.cwdSlice(), ef, cmd.stderr_mode == .append, stage_err.items);
            }
        } else if (stage_err.items.len > 0) {
            err_out.appendSlice(alloc, stage_err.items) catch {};
        }

        // Write stdout redirection or feed next stage / parent out
        if (cmd.stdout_file) |of| {
            if (!std.mem.eql(u8, of, "/dev/null")) {
                if (!writeRedirFile(sh.cwdSlice(), of, cmd.stdout_mode == .append, stage_out.items)) {
                    last_rc = 1;
                }
            }
            stage_out.deinit(alloc);
            if (!is_last) {
                if (pipe_in.len > 0) alloc.free(pipe_in);
                pipe_in = &.{};
            }
        } else if (is_last) {
            if (pass_stream.write_fn == null and stage_out.items.len > 0) {
                out.appendSlice(alloc, stage_out.items) catch {};
            }
            stage_out.deinit(alloc);
        } else {
            if (pipe_in.len > 0) alloc.free(pipe_in);
            pipe_in = stage_out.toOwnedSlice(alloc) catch &.{};
        }
    }
    return last_rc;
}

fn writeRedirFile(cwd: []const u8, path: []const u8, append_mode: bool, data: []const u8) bool {
    var pbuf: [1024]u8 = undefined;
    const pz = resolvePathZ(cwd, path, &pbuf) orelse return false;
    const mode: [*:0]const u8 = if (append_mode) "ab" else "wb";
    const fp = std.c.fopen(pz.ptr, mode) orelse return false;
    defer _ = std.c.fclose(fp);
    if (data.len > 0) {
        _ = std.c.fwrite(data.ptr, 1, data.len, fp);
    }
    return true;
}

const RawTok = struct {
    text: []u8,
    quoted: bool,
};

fn parseCommandTokens(alloc: std.mem.Allocator, sh: *ShellState, raw: []const u8) !ParsedCmd {
    var parsed = ParsedCmd{};
    errdefer parsed.deinit(alloc);

    var toks = std.ArrayListUnmanaged(RawTok).empty;
    defer {
        for (toks.items) |t| alloc.free(t.text);
        toks.deinit(alloc);
    }

    var i: usize = 0;
    while (i < raw.len) {
        while (i < raw.len and std.ascii.isWhitespace(raw[i])) : (i += 1) {}
        if (i >= raw.len) break;

        // Check standalone or attached redirection operators at start of word: `<`, `>`, `>>`, `1>`, `1>>`, `2>`, `2>>`, `&>`, `2>&1`, `1>&2`
        if (!std.ascii.isWhitespace(raw[i])) {
            if (std.mem.startsWith(u8, raw[i..], "2>&1")) {
                i += 4;
                parsed.stderr_to_stdout = true;
                continue;
            }
            if (std.mem.startsWith(u8, raw[i..], "1>&2") or std.mem.startsWith(u8, raw[i..], ">&2")) {
                i += if (raw[i] == '1') @as(usize, 4) else 3;
                parsed.stdout_to_stderr = true;
                continue;
            }
            if (raw[i] == '>' or raw[i] == '<' or
                (i + 1 < raw.len and (raw[i] == '1' or raw[i] == '2' or raw[i] == '&') and raw[i + 1] == '>'))
            {
                const op_tok = try alloc.dupe(u8, consumeRedirOp(raw, &i));
                try toks.append(alloc, .{ .text = op_tok, .quoted = false });
                continue;
            }
        }

        var word_buf = std.ArrayListUnmanaged(u8).empty;
        errdefer word_buf.deinit(alloc);
        var was_quoted = false;

        while (i < raw.len and !std.ascii.isWhitespace(raw[i])) {
            const ch = raw[i];
            if (ch == '>' or ch == '<') break;
            if ((ch == '1' or ch == '2') and i + 1 < raw.len and raw[i + 1] == '>' and word_buf.items.len == 0) break;

            if (ch == '\'') {
                was_quoted = true;
                i += 1;
                const s = i;
                while (i < raw.len and raw[i] != '\'') : (i += 1) {}
                try word_buf.appendSlice(alloc, raw[s..i]);
                if (i < raw.len and raw[i] == '\'') i += 1;
            } else if (ch == '"') {
                was_quoted = true;
                i += 1;
                while (i < raw.len and raw[i] != '"') {
                    if (raw[i] == '\\' and i + 1 < raw.len) {
                        const nx = raw[i + 1];
                        if (nx == '"' or nx == '\\' or nx == '$' or nx == '`') {
                            try word_buf.append(alloc, nx);
                            i += 2;
                            continue;
                        }
                    }
                    if (raw[i] == '$' or raw[i] == '`') {
                        try expandDollarOrBacktick(alloc, sh, raw, &i, &word_buf);
                        continue;
                    }
                    try word_buf.append(alloc, raw[i]);
                    i += 1;
                }
                if (i < raw.len and raw[i] == '"') i += 1;
            } else if (ch == '\\' and i + 1 < raw.len) {
                was_quoted = true;
                try word_buf.append(alloc, raw[i + 1]);
                i += 2;
            } else if (ch == '$' or ch == '`') {
                try expandDollarOrBacktick(alloc, sh, raw, &i, &word_buf);
            } else if (ch == '~' and word_buf.items.len == 0 and (i + 1 == raw.len or raw[i + 1] == '/' or std.ascii.isWhitespace(raw[i + 1]))) {
                const home = sh.getEnv("HOME") orelse bundle.getDocumentsRoot();
                const hc = if (home.len > 1 and home[home.len - 1] == '/') home[0 .. home.len - 1] else home;
                try word_buf.appendSlice(alloc, hc);
                i += 1;
            } else {
                try word_buf.append(alloc, ch);
                i += 1;
            }
        }

        const owned = try word_buf.toOwnedSlice(alloc);
        try toks.append(alloc, .{ .text = owned, .quoted = was_quoted });
    }

    // Consume redirections and leading VAR=VAL assignments
    var ti: usize = 0;
    while (ti < toks.items.len) : (ti += 1) {
        const tok = toks.items[ti];
        if (!tok.quoted) {
            if (std.mem.eql(u8, tok.text, "2>&1")) {
                parsed.stderr_to_stdout = true;
                continue;
            }
            if (std.mem.eql(u8, tok.text, "1>&2") or std.mem.eql(u8, tok.text, ">&2")) {
                parsed.stdout_to_stderr = true;
                continue;
            }
            if (std.mem.eql(u8, tok.text, "<") and ti + 1 < toks.items.len) {
                ti += 1;
                if (parsed.stdin_file) |f| alloc.free(f);
                parsed.stdin_file = try alloc.dupe(u8, toks.items[ti].text);
                continue;
            }
            if ((std.mem.eql(u8, tok.text, ">") or std.mem.eql(u8, tok.text, "1>")) and ti + 1 < toks.items.len) {
                ti += 1;
                if (parsed.stdout_file) |f| alloc.free(f);
                parsed.stdout_file = try alloc.dupe(u8, toks.items[ti].text);
                parsed.stdout_mode = .trunc;
                continue;
            }
            if ((std.mem.eql(u8, tok.text, ">>") or std.mem.eql(u8, tok.text, "1>>")) and ti + 1 < toks.items.len) {
                ti += 1;
                if (parsed.stdout_file) |f| alloc.free(f);
                parsed.stdout_file = try alloc.dupe(u8, toks.items[ti].text);
                parsed.stdout_mode = .append;
                continue;
            }
            if (std.mem.eql(u8, tok.text, "2>") and ti + 1 < toks.items.len) {
                ti += 1;
                if (parsed.stderr_file) |f| alloc.free(f);
                parsed.stderr_file = try alloc.dupe(u8, toks.items[ti].text);
                parsed.stderr_mode = .trunc;
                continue;
            }
            if (std.mem.eql(u8, tok.text, "2>>") and ti + 1 < toks.items.len) {
                ti += 1;
                if (parsed.stderr_file) |f| alloc.free(f);
                parsed.stderr_file = try alloc.dupe(u8, toks.items[ti].text);
                parsed.stderr_mode = .append;
                continue;
            }
            if (std.mem.eql(u8, tok.text, "&>") and ti + 1 < toks.items.len) {
                ti += 1;
                if (parsed.stdout_file) |f| alloc.free(f);
                parsed.stdout_file = try alloc.dupe(u8, toks.items[ti].text);
                parsed.stdout_mode = .trunc;
                parsed.stderr_to_stdout = true;
                continue;
            }
        }
        if (parsed.words.items.len == 0 and !tok.quoted) {
            if (std.mem.indexOfScalar(u8, tok.text, '=')) |eq| {
                if (isValidVarName(tok.text[0..eq])) {
                    try parsed.assigns.append(alloc, .{
                        .key = try alloc.dupe(u8, tok.text[0..eq]),
                        .val = try alloc.dupe(u8, tok.text[eq + 1 ..]),
                    });
                    continue;
                }
            }
        }
        try parsed.words.append(alloc, try alloc.dupe(u8, tok.text));
    }

    return parsed;
}

fn consumeRedirOp(raw: []const u8, i: *usize) []const u8 {
    const start = i.*;
    if (raw[i.*] == '1' or raw[i.*] == '2' or raw[i.*] == '&') i.* += 1;
    if (i.* < raw.len and (raw[i.*] == '>' or raw[i.*] == '<')) {
        const ch = raw[i.*];
        i.* += 1;
        if (i.* < raw.len and raw[i.*] == ch) i.* += 1;
    }
    return raw[start..i.*];
}

fn isValidVarName(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_') return false;
    for (s[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    }
    return true;
}

fn expandDollarOrBacktick(
    alloc: std.mem.Allocator,
    sh: *ShellState,
    raw: []const u8,
    i: *usize,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    if (raw[i.*] == '`') {
        i.* += 1;
        const s = i.*;
        while (i.* < raw.len and raw[i.*] != '`') : (i.* += 1) {}
        const sub = raw[s..i.*];
        if (i.* < raw.len and raw[i.*] == '`') i.* += 1;
        try runSubshellCapture(alloc, sh, sub, out);
        return;
    }

    // '$'
    if (i.* + 1 >= raw.len) {
        try out.append(alloc, '$');
        i.* += 1;
        return;
    }
    const nx = raw[i.* + 1];
    if (nx == '(') {
        i.* += 2;
        const start = i.*;
        var depth: usize = 1;
        var q: u8 = 0;
        while (i.* < raw.len and depth > 0) {
            const c = raw[i.*];
            if (q == '\'') {
                if (c == '\'') q = 0;
            } else if (c == '\\' and i.* + 1 < raw.len) {
                i.* += 1;
            } else if (q == '"') {
                if (c == '"') q = 0;
            } else if (c == '\'' or c == '"') {
                q = c;
            } else if (c == '(') {
                depth += 1;
            } else if (c == ')') {
                depth -= 1;
                if (depth == 0) break;
            }
            i.* += 1;
        }
        const sub = raw[start..i.*];
        if (i.* < raw.len and raw[i.*] == ')') i.* += 1;
        try runSubshellCapture(alloc, sh, sub, out);
        return;
    }

    if (nx == '?') {
        i.* += 2;
        var num_buf: [16]u8 = undefined;
        const s = std.fmt.bufPrint(&num_buf, "{d}", .{sh.last_exit_code}) catch "0";
        try out.appendSlice(alloc, s);
        return;
    }
    if (nx == '$') {
        i.* += 2;
        try out.appendSlice(alloc, "1001");
        return;
    }
    if (nx == '{') {
        i.* += 2;
        const start = i.*;
        while (i.* < raw.len and raw[i.*] != '}') : (i.* += 1) {}
        const inner = raw[start..i.*];
        if (i.* < raw.len and raw[i.*] == '}') i.* += 1;
        if (std.mem.indexOf(u8, inner, ":-")) |sep| {
            const val = lookupShellVar(sh, inner[0..sep]);
            if (val != null and val.?.len > 0) {
                try out.appendSlice(alloc, val.?);
            } else {
                try out.appendSlice(alloc, inner[sep + 2 ..]);
            }
        } else if (std.mem.indexOf(u8, inner, ":+")) |sep| {
            const val = lookupShellVar(sh, inner[0..sep]);
            if (val != null and val.?.len > 0) {
                try out.appendSlice(alloc, inner[sep + 2 ..]);
            }
        } else if (lookupShellVar(sh, inner)) |v| {
            try out.appendSlice(alloc, v);
        }
        return;
    }

    if (std.ascii.isAlphabetic(nx) or nx == '_') {
        i.* += 1;
        const start = i.*;
        while (i.* < raw.len and (std.ascii.isAlphanumeric(raw[i.*]) or raw[i.*] == '_')) : (i.* += 1) {}
        if (lookupShellVar(sh, raw[start..i.*])) |v| {
            try out.appendSlice(alloc, v);
        }
        return;
    }

    try out.append(alloc, '$');
    i.* += 1;
}

fn lookupShellVar(sh: *const ShellState, key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, key, "PWD")) return sh.cwdSlice();
    if (sh.getEnv(key)) |v| return v;
    if (std.mem.eql(u8, key, "HOME")) return bundle.getDocumentsRoot();
    if (std.mem.eql(u8, key, "?")) return null;
    if (key.len > 0 and key.len < 120) {
        var kbuf: [128]u8 = undefined;
        @memcpy(kbuf[0..key.len], key);
        kbuf[key.len] = 0;
        const kz: [*:0]const u8 = @ptrCast(kbuf[0..key.len]);
        if (fs_util.getenv(kz)) |hv| return std.mem.sliceTo(hv, 0);
    }
    return null;
}

fn runSubshellCapture(
    alloc: std.mem.Allocator,
    sh: *ShellState,
    sub_script: []const u8,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    if (sh.nest_depth >= 6) return;
    sh.nest_depth += 1;
    defer sh.nest_depth -= 1;

    var sub_out = std.ArrayListUnmanaged(u8).empty;
    defer sub_out.deinit(alloc);
    const prev_exited = sh.exited;
    sh.exited = false;
    defer sh.exited = prev_exited;
    _ = runShellLine(alloc, sh, sub_script, "", &sub_out, null, null);
    var end = sub_out.items.len;
    while (end > 0 and (sub_out.items[end - 1] == '\n' or sub_out.items[end - 1] == '\r')) : (end -= 1) {}
    try out.appendSlice(alloc, sub_out.items[0..end]);
}

// ============================================================================
// Command Dispatcher
// ============================================================================

fn execSingleCommand(
    alloc: std.mem.Allocator,
    sh: *ShellState,
    cmd_base: []const u8,
    raw_cmd: []const u8,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) i32 {
    if (sh.isCanceled()) return 130;

    if (std.mem.eql(u8, cmd_base, "true") or std.mem.eql(u8, cmd_base, ":")) return 0;
    if (std.mem.eql(u8, cmd_base, "false")) return 1;
    if (std.mem.eql(u8, cmd_base, "exit")) {
        const code = if (argv.len > 0) (std.fmt.parseInt(i32, argv[0], 10) catch sh.last_exit_code) else sh.last_exit_code;
        sh.last_exit_code = code;
        sh.exited = true;
        return code;
    }
    if (isShellInterpreterName(cmd_base)) return execShellCmd(alloc, sh, argv, stdin_bytes, out, err_out);
    if (std.mem.eql(u8, cmd_base, "env")) return execEnvCmd(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "nohup")) {
        if (argv.len > 0) return execSingleCommand(alloc, sh, shellProgBase(argv[0]), argv[0], argv[1..], stdin_bytes, out, err_out, stream);
        return 0;
    }
    if (std.mem.eql(u8, cmd_base, "command") or std.mem.eql(u8, cmd_base, "which")) {
        return execWhichCmd(alloc, argv, out);
    }
    if (std.mem.eql(u8, cmd_base, "export")) {
        for (argv) |a| {
            if (std.mem.indexOfScalar(u8, a, '=')) |eq| {
                sh.setEnv(alloc, a[0..eq], a[eq + 1 ..]);
            }
        }
        return 0;
    }
    if (std.mem.eql(u8, cmd_base, "unset")) {
        for (argv) |a| sh.unsetEnv(alloc, a);
        return 0;
    }
    if (std.mem.eql(u8, cmd_base, "pwd")) {
        appendStr(alloc, out, stream, sh.cwdSlice());
        appendStr(alloc, out, stream, "\n");
        return 0;
    }
    if (std.mem.eql(u8, cmd_base, "cd")) return cmdCd(alloc, sh, argv, err_out);
    if (native_toybox.is_supported and native_toybox.hasApplet(cmd_base)) {
        return execToyboxBuiltin(alloc, sh, cmd_base, argv, stdin_bytes, out, err_out, stream);
    }
    if (std.mem.eql(u8, cmd_base, "timeout")) {
        // timeout [opts] SECS CMD...
        var idx: usize = 0;
        while (idx < argv.len and std.mem.startsWith(u8, argv[idx], "-")) : (idx += 1) {}
        if (idx + 1 < argv.len) {
            return execSingleCommand(alloc, sh, shellProgBase(argv[idx + 1]), argv[idx + 1], argv[idx + 2 ..], stdin_bytes, out, err_out, stream);
        }
        return 1;
    }
    if (std.mem.eql(u8, cmd_base, "echo")) return cmdEcho(alloc, argv, out, stream);
    if (std.mem.eql(u8, cmd_base, "printf")) return cmdPrintf(alloc, argv, out, stream);
    if (std.mem.eql(u8, cmd_base, "test") or std.mem.eql(u8, cmd_base, "[")) return cmdTest(sh, cmd_base, argv);
    if (std.mem.eql(u8, cmd_base, "ls")) return cmdLs(alloc, sh, argv, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "cat")) return cmdCat(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "head")) return cmdHead(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "tail")) return cmdTail(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "nl")) return cmdNl(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "wc")) return cmdWc(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "sort")) return cmdSort(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "uniq")) return cmdUniq(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "cut")) return cmdCut(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "tr")) return cmdTr(alloc, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "tee")) return cmdTee(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "xargs")) return cmdXargs(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "mkdir")) return cmdMkdir(alloc, sh, argv, err_out);
    if (std.mem.eql(u8, cmd_base, "rmdir")) return cmdRmdir(alloc, sh, argv, err_out);
    if (std.mem.eql(u8, cmd_base, "rm")) return cmdRm(alloc, sh, argv, err_out);
    if (std.mem.eql(u8, cmd_base, "cp")) return cmdCp(alloc, sh, argv, err_out);
    if (std.mem.eql(u8, cmd_base, "mv")) return cmdMv(alloc, sh, argv, err_out);
    if (std.mem.eql(u8, cmd_base, "touch")) return cmdTouch(alloc, sh, argv, err_out);
    if (std.mem.eql(u8, cmd_base, "chmod")) return cmdChmod(sh, argv);
    if (std.mem.eql(u8, cmd_base, "ln")) return cmdLn(alloc, sh, argv, err_out);
    if (std.mem.eql(u8, cmd_base, "stat")) return cmdStat(alloc, sh, argv, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "readlink") or std.mem.eql(u8, cmd_base, "realpath")) return cmdRealpath(alloc, sh, argv, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "dirname")) {
        for (argv) |a| {
            appendStr(alloc, out, stream, std.fs.path.dirname(a) orelse ".");
            appendStr(alloc, out, stream, "\n");
        }
        return if (argv.len == 0) 1 else 0;
    }
    if (std.mem.eql(u8, cmd_base, "basename")) {
        if (argv.len == 0) return 1;
        var b = std.fs.path.basename(argv[0]);
        if (argv.len >= 2 and std.mem.endsWith(u8, b, argv[1])) {
            b = b[0 .. b.len - argv[1].len];
        }
        appendStr(alloc, out, stream, b);
        appendStr(alloc, out, stream, "\n");
        return 0;
    }
    if (std.mem.eql(u8, cmd_base, "uname")) return cmdUname(alloc, argv, out, stream);
    if (std.mem.eql(u8, cmd_base, "whoami")) {
        appendStr(alloc, out, stream, "mobile\n");
        return 0;
    }
    if (std.mem.eql(u8, cmd_base, "id")) {
        appendStr(alloc, out, stream, "uid=1000(mobile) gid=1000(mobile) groups=1000(mobile)\n");
        return 0;
    }
    if (std.mem.eql(u8, cmd_base, "date")) return cmdDate(alloc, argv, out, stream);
    if (std.mem.eql(u8, cmd_base, "sleep")) return cmdSleep(sh, argv);
    if (std.mem.eql(u8, cmd_base, "seq")) return cmdSeq(alloc, argv, out, stream);
    if (std.mem.eql(u8, cmd_base, "rg")) return cmdRg(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "grep") or std.mem.eql(u8, cmd_base, "egrep") or std.mem.eql(u8, cmd_base, "fgrep")) {
        return cmdGrep(alloc, sh, cmd_base, argv, stdin_bytes, out, err_out, stream);
    }
    if (std.mem.eql(u8, cmd_base, "find")) return cmdFind(alloc, sh, argv, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "sed")) return cmdSed(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "awk")) return cmdAwk(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "diff")) return cmdDiff(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "sha256sum") or std.mem.eql(u8, cmd_base, "shasum")) {
        return cmdShaSum(alloc, sh, cmd_base, argv, stdin_bytes, out, err_out, stream);
    }
    if (std.mem.eql(u8, cmd_base, "base64")) return cmdBase64(alloc, sh, argv, stdin_bytes, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "tar")) return cmdTar(alloc, sh, argv, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "curl")) return cmdCurl(alloc, sh, argv, out, err_out, stream);
    if (std.mem.eql(u8, cmd_base, "xdg-open") or std.mem.eql(u8, cmd_base, "open")) {
        if (argv.len > 0 and http_fetch.openExternalUrl(argv[0])) return 0;
        appendStr(alloc, err_out, .{}, "xdg-open: failed to open URL\n");
        return 1;
    }
    if (std.mem.eql(u8, cmd_base, "git")) return cmdGit(alloc, sh, argv, out, err_out, stream);

    if (sh.fallback_fn) |fb| {
        if (fb(sh.cwdSlice(), raw_cmd, argv, stdin_bytes, out, err_out, stream)) |rc| {
            return rc;
        }
    }

    if (sh.allow_nested_elf and sh.nest_depth < 6) {
        var elf_buf: [512:0]u8 = @splat(0);
        if (resolveExecutablePath(raw_cmd, &elf_buf)) |ez| {
            if (agent_pkg.isValidAarch64ElfFileZ(ez.ptr)) {
                return execNestedElf(alloc, sh, ez, argv, stdin_bytes, out, err_out, stream);
            }
        }
    }

    appendFmt(alloc, err_out, .{}, "{s}: command not found\n", .{cmd_base});
    return 127;
}

fn execToyboxBuiltin(
    alloc: std.mem.Allocator,
    sh: *ShellState,
    cmd_base: []const u8,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) i32 {
    if (comptime !native_toybox.is_supported) return 127;
    const c_alloc = std.heap.c_allocator;

    var full_argv = std.ArrayListUnmanaged([]const u8).empty;
    defer full_argv.deinit(c_alloc);
    full_argv.append(c_alloc, cmd_base) catch return 1;
    for (argv) |a| full_argv.append(c_alloc, a) catch return 1;

    var env_list = std.ArrayListUnmanaged([]const u8).empty;
    defer {
        for (env_list.items) |s| c_alloc.free(s);
        env_list.deinit(c_alloc);
    }
    var has_home = false;
    var has_path = false;
    var has_term = false;
    for (sh.env.items) |e| {
        if (std.mem.eql(u8, e.key, "HOME")) has_home = true;
        if (std.mem.eql(u8, e.key, "PATH")) has_path = true;
        if (std.mem.eql(u8, e.key, "TERM")) has_term = true;
        const kv = std.fmt.allocPrint(c_alloc, "{s}={s}", .{ e.key, e.val }) catch continue;
        env_list.append(c_alloc, kv) catch c_alloc.free(kv);
    }
    const docs = bundle.getDocumentsRoot();
    const docs_clean = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
    if (!has_home) {
        if (std.fmt.allocPrint(c_alloc, "HOME={s}", .{docs_clean})) |kv| {
            env_list.append(c_alloc, kv) catch c_alloc.free(kv);
        } else |_| {}
    }
    if (!has_path) {
        if (std.fmt.allocPrint(c_alloc, "PATH={s}/.zsh-bin:{s}/.local/bin:/usr/local/bin:/usr/bin:/bin", .{ docs_clean, docs_clean })) |kv| {
            env_list.append(c_alloc, kv) catch c_alloc.free(kv);
        } else |_| {}
    }
    if (!has_term) {
        if (c_alloc.dupe(u8, "TERM=xterm-256color")) |kv| {
            env_list.append(c_alloc, kv) catch c_alloc.free(kv);
        } else |_| {}
    }

    return native_toybox.runBuffered(
        alloc,
        sh.cwdSlice(),
        full_argv.items,
        env_list.items,
        stdin_bytes,
        out,
        err_out,
        stream,
        sh.cancel_flag_u8,
        &runPosixExecHook,
    );
}

fn appendStr(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter, s: []const u8) void {
    if (s.len == 0) return;
    if (stream.write_fn != null) {
        stream.write(s);
    } else {
        out.appendSlice(alloc, s) catch {};
    }
}

fn appendFmt(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter, comptime fmt: []const u8, args: anytype) void {
    var tmp: [2048]u8 = undefined;
    if (std.fmt.bufPrint(&tmp, fmt, args)) |s| {
        appendStr(alloc, out, stream, s);
    } else |_| {
        const s = std.fmt.allocPrint(alloc, fmt, args) catch return;
        defer alloc.free(s);
        appendStr(alloc, out, stream, s);
    }
}

fn flushShellIo(sh: *const ShellState, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8)) void {
    if (sh.stdout_fd >= 0 and out.items.len > 0) {
        _ = fs_util.writeAllRaw(sh.stdout_fd, out.items);
        out.clearRetainingCapacity();
    }
    if (sh.stderr_fd >= 0 and err_out.items.len > 0) {
        _ = fs_util.writeAllRaw(sh.stderr_fd, err_out.items);
        err_out.clearRetainingCapacity();
    }
}

fn execShellInteractiveFd(
    alloc: std.mem.Allocator,
    sh: *ShellState,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
) i32 {
    if (comptime (is_windows or is_wasm)) return 0;
    var line_buf = std.ArrayListUnmanaged(u8).empty;
    defer line_buf.deinit(alloc);
    var chunk: [4096]u8 = undefined;
    var last_rc: i32 = 0;

    while (!sh.exited) {
        if (sh.isCanceled()) return 130;
        var pfd = [1]sh_c.PollFd{.{ .fd = sh.stdin_fd, .events = 0x0001 }};
        const prc = sh_c.poll(&pfd, 1, 50);
        if (prc < 0) {
            const err = std.c._errno().*;
            if (err == 4) continue; // EINTR
            break;
        }
        if (prc == 0) continue;
        const n = std.c.read(sh.stdin_fd, &chunk, chunk.len);
        if (n == 0) break;
        if (n < 0) {
            const err = std.c.errno(n);
            if (err == .INTR or err == .AGAIN) continue;
            break;
        }
        line_buf.appendSlice(alloc, chunk[0..@intCast(n)]) catch break;
        while (std.mem.indexOfAny(u8, line_buf.items, "\r\n")) |eol| {
            const line = line_buf.items[0..eol];
            const delim = line_buf.items[eol];
            const consume = if (delim == '\r' and eol + 1 < line_buf.items.len and line_buf.items[eol + 1] == '\n') eol + 2 else eol + 1;
            if (line.len > 0) {
                last_rc = runShellLine(alloc, sh, line, "", out, err_out, null);
                flushShellIo(sh, out, err_out);
            }
            const rem = line_buf.items.len - consume;
            if (rem > 0) std.mem.copyForwards(u8, line_buf.items[0..rem], line_buf.items[consume..]);
            line_buf.shrinkRetainingCapacity(rem);
            if (sh.exited) break;
        }
    }

    if (!sh.exited and line_buf.items.len > 0) {
        last_rc = runShellLine(alloc, sh, line_buf.items, "", out, err_out, null);
        flushShellIo(sh, out, err_out);
    }
    return if (sh.exited) sh.last_exit_code else last_rc;
}

fn execShellCmd(
    alloc: std.mem.Allocator,
    sh: *ShellState,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
) i32 {
    if (sh.nest_depth >= 6) return 1;
    sh.nest_depth += 1;
    defer sh.nest_depth -= 1;

    var cmd_str: ?[]const u8 = null;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "+o")) {
            if (i + 1 < argv.len) i += 1;
            continue;
        } else if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "-lc") or std.mem.eql(u8, a, "-ec") or std.mem.eql(u8, a, "-cl")) {
            if (i + 1 < argv.len) {
                cmd_str = argv[i + 1];
                break;
            }
        } else if (std.mem.startsWith(u8, a, "-") and std.mem.indexOfScalar(u8, a, 'c') != null and !std.mem.startsWith(u8, a, "--")) {
            if (i + 1 < argv.len) {
                cmd_str = argv[i + 1];
                break;
            }
        } else if (!std.mem.startsWith(u8, a, "-")) {
            var pbuf: [1024]u8 = undefined;
            if (resolvePathZ(sh.cwdSlice(), a, &pbuf)) |pz| {
                const script = readFileAlloc(alloc, pz.ptr, 2 * 1024 * 1024) catch {
                    appendFmt(alloc, err_out, .{}, "sh: {s}: No such file or directory\n", .{a});
                    return 127;
                };
                defer alloc.free(script);
                return runShellLine(alloc, sh, script, stdin_bytes, out, err_out, null);
            }
            return 127;
        }
    }

    if (cmd_str) |s| {
        return runShellLine(alloc, sh, s, stdin_bytes, out, err_out, null);
    }
    if (stdin_bytes.len > 0) {
        return runShellLine(alloc, sh, stdin_bytes, "", out, err_out, null);
    }
    if (comptime (!is_windows and !is_wasm)) {
        if (sh.stdin_fd >= 0) {
            return execShellInteractiveFd(alloc, sh, out, err_out);
        }
    }
    return 0;
}

fn execEnvCmd(
    alloc: std.mem.Allocator,
    sh: *ShellState,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) i32 {
    var i: usize = 0;
    var sub_sh = ShellState{
        .cancel_flag = sh.cancel_flag,
        .fallback_fn = sh.fallback_fn,
        .allow_nested_elf = sh.allow_nested_elf,
        .nest_depth = sh.nest_depth,
    };
    defer sub_sh.deinit(alloc);
    sub_sh.setCwd(sh.cwdSlice());

    var clear_env = false;
    while (i < argv.len and std.mem.eql(u8, argv[i], "-i")) : (i += 1) clear_env = true;
    if (!clear_env) {
        for (sh.env.items) |e| sub_sh.setEnv(alloc, e.key, e.val);
    }
    while (i < argv.len) : (i += 1) {
        if (std.mem.indexOfScalar(u8, argv[i], '=')) |eq| {
            sub_sh.setEnv(alloc, argv[i][0..eq], argv[i][eq + 1 ..]);
        } else break;
    }
    if (i >= argv.len) {
        for (sub_sh.env.items) |e| {
            appendFmt(alloc, out, stream, "{s}={s}\n", .{ e.key, e.val });
        }
        return 0;
    }
    return execSingleCommand(alloc, &sub_sh, shellProgBase(argv[i]), argv[i], argv[i + 1 ..], stdin_bytes, out, err_out, stream);
}

fn execWhichCmd(alloc: std.mem.Allocator, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8)) i32 {
    var i: usize = 0;
    var silent = false;
    while (i < argv.len and std.mem.startsWith(u8, argv[i], "-")) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "-s")) silent = true;
    }
    if (i >= argv.len) return 1;
    var all_ok = true;
    for (argv[i..]) |name| {
        const base = shellProgBase(name);
        var ebuf: [512:0]u8 = @splat(0);
        if (resolveExecutablePath(name, &ebuf)) |ez| {
            if (!silent) {
                out.appendSlice(alloc, ez) catch {};
                out.append(alloc, '\n') catch {};
            }
        } else if (isKnownBuiltinName(base)) {
            if (!silent) {
                out.appendSlice(alloc, "/usr/bin/") catch {};
                out.appendSlice(alloc, base) catch {};
                out.append(alloc, '\n') catch {};
            }
        } else {
            all_ok = false;
        }
    }
    return if (all_ok) 0 else 1;
}

fn execNestedElf(
    alloc: std.mem.Allocator,
    sh: *ShellState,
    exe_z: [:0]const u8,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) i32 {
    if (comptime (is_windows or is_wasm)) return 126 else {
    var pfds_out: [2]c_int = .{ -1, -1 };
    var pfds_in: [2]c_int = .{ -1, -1 };
    if (std.c.pipe(&pfds_out) != 0) return 126;
    defer {
        fs_util.closeRaw(pfds_out[0]);
        fs_util.closeRaw(pfds_out[1]);
    }
    if (stdin_bytes.len > 0) {
        if (std.c.pipe(&pfds_in) == 0) {
            _ = fs_util.writeAllRaw(pfds_in[1], stdin_bytes);
            fs_util.closeRaw(pfds_in[1]);
            pfds_in[1] = -1;
        }
    }
    defer if (pfds_in[0] >= 0) fs_util.closeRaw(pfds_in[0]);

    var full_argv = std.ArrayListUnmanaged([]const u8).empty;
    defer full_argv.deinit(alloc);
    full_argv.append(alloc, exe_z) catch return 126;
    for (argv) |a| full_argv.append(alloc, a) catch return 126;

    var env_strs = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (env_strs.items) |s| alloc.free(s);
        env_strs.deinit(alloc);
    }
    var envp = std.ArrayListUnmanaged([]const u8).empty;
    defer envp.deinit(alloc);
    var home_canon_buf: [4096]u8 = @splat(0);
    for (sh.env.items) |e| {
        var val_slice: []const u8 = e.val;
        if (std.mem.eql(u8, e.key, "HOME") and e.val.len > 0 and e.val.len < 1024) {
            var hz: [1024:0]u8 = @splat(0);
            @memcpy(hz[0..e.val.len], e.val);
            hz[e.val.len] = 0;
            if (fs_util.realpath(&hz, &home_canon_buf)) |rp| {
                val_slice = std.mem.sliceTo(rp, 0);
            }
        }
        const kv = std.fmt.allocPrint(alloc, "{s}={s}", .{ e.key, val_slice }) catch continue;
        env_strs.append(alloc, kv) catch {
            alloc.free(kv);
            continue;
        };
        envp.append(alloc, kv) catch {};
    }

    var cwd_canon_buf: [4096]u8 = @splat(0);
    const raw_cwd = sh.cwdSlice();
    var cwd_z: [1024:0]u8 = @splat(0);
    const guest_cwd: []const u8 = if (raw_cwd.len > 0 and raw_cwd.len < cwd_z.len) blk: {
        @memcpy(cwd_z[0..raw_cwd.len], raw_cwd);
        cwd_z[raw_cwd.len] = 0;
        if (fs_util.realpath(&cwd_z, &cwd_canon_buf)) |rp| {
            break :blk std.mem.sliceTo(rp, 0);
        }
        break :blk raw_cwd;
    } else raw_cwd;

    const handle = linux_vm.spawnBackgroundProcess(.{
        .exe_path = exe_z,
        .cwd = guest_cwd,
        .argv = full_argv.items,
        .envp = envp.items,
        .stdin_fd = if (pfds_in[0] >= 0) pfds_in[0] else -1,
        .stdout_fd = pfds_out[1],
        .stderr_fd = pfds_out[1],
        .own_stdio_fds = true,
        .shell_exec_fn = &runPosixExecHook,
        .can_exec_fn = &canExecCommand,
    }) orelse return 126;

    pfds_out[1] = -1;
    pfds_in[0] = -1;

    const o_nonblock: c_int = if (is_linux) 0o4000 else 0x0004;
    _ = std.c.fcntl(pfds_out[0], std.c.F.SETFL, o_nonblock);
    var rbuf: [4096]u8 = undefined;
    var exit_code: i32 = 0;
    while (true) {
        if (sh.isCanceled()) {
            handle.terminate();
            exit_code = 130;
            break;
        }
        const rn = std.c.read(pfds_out[0], &rbuf, rbuf.len);
        if (rn > 0) {
            const sl = rbuf[0..@intCast(rn)];
            if (stream.write_fn != null) {
                stream.write(sl);
            } else {
                out.appendSlice(alloc, sl) catch {};
            }
            continue;
        }
        if (handle.pollExitCode()) |rc| {
            // Drain any remaining bytes
            while (true) {
                const dn = std.c.read(pfds_out[0], &rbuf, rbuf.len);
                if (dn <= 0) break;
                const sl = rbuf[0..@intCast(dn)];
                if (stream.write_fn != null) {
                    stream.write(sl);
                } else {
                    out.appendSlice(alloc, sl) catch {};
                }
            }
            handle.terminate();
            exit_code = rc;
            break;
        }
        sleepMs(5);
    }
    _ = err_out;
    return exit_code;
    }
}

// ============================================================================
// Core POSIX File & Stream Utilities
// ============================================================================

fn resolvePathZ(cwd: []const u8, raw_path: []const u8, out_buf: *[1024]u8) ?[:0]u8 {
    var p = raw_path;
    if (p.len == 0 or std.mem.eql(u8, p, ".")) {
        return bundle.bufPrintZ(out_buf, "{s}", .{cwd}) catch null;
    }
    if (std.mem.eql(u8, p, "~") or std.mem.eql(u8, p, "~/")) {
        const docs = bundle.getDocumentsRoot();
        const dc = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
        return bundle.bufPrintZ(out_buf, "{s}", .{dc}) catch null;
    }
    if (std.mem.startsWith(u8, p, "~/")) {
        const docs = bundle.getDocumentsRoot();
        const dc = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
        return bundle.bufPrintZ(out_buf, "{s}/{s}", .{ dc, p[2..] }) catch null;
    }
    if (std.mem.eql(u8, p, "/tmp") or std.mem.startsWith(u8, p, "/tmp/")) {
        const docs = bundle.getDocumentsRoot();
        const dc = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
        var root_probe: [1024]u8 = undefined;
        if (bundle.bufPrintZ(&root_probe, "{s}/.linux-root", .{dc})) |rz| {
            if (fs_util.isDirectoryOnDisk(rz.ptr)) {
                return bundle.bufPrintZ(out_buf, "{s}/.linux-root{s}", .{ dc, p }) catch null;
            }
        } else |_| {}
    }
    if (std.mem.eql(u8, p, "/home/mobile") or std.mem.startsWith(u8, p, "/home/mobile/")) {
        const docs = bundle.getDocumentsRoot();
        const dc = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
        const tail = p["/home/mobile".len..];
        return bundle.bufPrintZ(out_buf, "{s}{s}", .{ dc, tail }) catch null;
    }
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (p.len == 0) return bundle.bufPrintZ(out_buf, "{s}", .{cwd}) catch null;

    if (fs_util.isAbsolutePath(p)) {
        return bundle.bufPrintZ(out_buf, "{s}", .{p}) catch null;
    }
    if (std.mem.eql(u8, cwd, ".")) {
        return bundle.bufPrintZ(out_buf, "{s}", .{p}) catch null;
    }
    if (std.mem.eql(u8, cwd, "/")) {
        return bundle.bufPrintZ(out_buf, "/{s}", .{p}) catch null;
    }
    return bundle.bufPrintZ(out_buf, "{s}/{s}", .{ cwd, p }) catch null;
}

fn readFileAlloc(alloc: std.mem.Allocator, path_z: [*:0]const u8, max_bytes: usize) ![]u8 {
    const fp = std.c.fopen(path_z, "rb") orelse return error.OpenFailed;
    defer _ = std.c.fclose(fp);
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    var buf: [16384]u8 = undefined;
    while (out.items.len < max_bytes) {
        const want = @min(buf.len, max_bytes - out.items.len);
        const n = std.c.fread(&buf, 1, want, fp);
        if (n == 0) break;
        try out.appendSlice(alloc, buf[0..n]);
    }
    return out.toOwnedSlice(alloc);
}

fn cmdCd(alloc: std.mem.Allocator, sh: *ShellState, argv: []const []const u8, err_out: *std.ArrayListUnmanaged(u8)) i32 {
    const target = if (argv.len > 0) argv[0] else "~";
    var rbuf: [1024]u8 = undefined;
    const pz = resolvePathZ(sh.cwdSlice(), target, &rbuf) orelse {
        appendStr(alloc, err_out, .{}, "cd: path too long\n");
        return 1;
    };
    var real_buf: [1024]u8 = undefined;
    const canon_z = if (fs_util.realpath(pz.ptr, &real_buf)) |rp| std.mem.sliceTo(rp, 0) else pz;
    var canon_nt: [1024:0]u8 = @splat(0);
    const cn = @min(canon_z.len, canon_nt.len - 1);
    @memcpy(canon_nt[0..cn], canon_z[0..cn]);
    canon_nt[cn] = 0;

    if (!fs_util.isDirectoryOnDisk(&canon_nt)) {
        appendFmt(alloc, err_out, .{}, "cd: no such directory: {s}\n", .{target});
        return 1;
    }
    sh.setCwd(canon_nt[0..cn]);
    return 0;
}

fn cmdEcho(alloc: std.mem.Allocator, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var no_nl = false;
    var interpret_esc = false;
    var idx: usize = 0;
    while (idx < argv.len) : (idx += 1) {
        const a = argv[idx];
        if (std.mem.eql(u8, a, "-n")) {
            no_nl = true;
        } else if (std.mem.eql(u8, a, "-e")) {
            interpret_esc = true;
        } else if (std.mem.eql(u8, a, "-E")) {
            interpret_esc = false;
        } else if (std.mem.eql(u8, a, "-ne") or std.mem.eql(u8, a, "-en")) {
            no_nl = true;
            interpret_esc = true;
        } else break;
    }
    for (argv[idx..], 0..) |a, ai| {
        if (ai > 0) appendStr(alloc, out, stream, " ");
        if (interpret_esc) {
            appendEscapedStr(alloc, a, out, stream);
        } else {
            appendStr(alloc, out, stream, a);
        }
    }
    if (!no_nl) appendStr(alloc, out, stream, "\n");
    return 0;
}

fn appendEscapedStr(alloc: std.mem.Allocator, s: []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) void {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            const nx = s[i + 1];
            const byte: ?u8 = switch (nx) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '\\' => '\\',
                'a' => 0x07,
                'b' => 0x08,
                'e' => 0x1B,
                else => null,
            };
            if (byte) |b| {
                appendStr(alloc, out, stream, &.{b});
                i += 2;
                continue;
            }
            if (nx == 'x' and i + 3 < s.len) {
                if (std.fmt.parseInt(u8, s[i + 2 .. i + 4], 16)) |hv| {
                    appendStr(alloc, out, stream, &.{hv});
                    i += 4;
                    continue;
                } else |_| {}
            }
        }
        appendStr(alloc, out, stream, s[i .. i + 1]);
        i += 1;
    }
}

fn cmdPrintf(alloc: std.mem.Allocator, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    if (argv.len == 0) return 1;
    const fmt = argv[0];
    var arg_idx: usize = 1;
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] == '\\' and i + 1 < fmt.len) {
            var tmp_i: usize = 0;
            const ch = fmt[i + 1];
            const mapped: ?u8 = switch (ch) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '\\' => '\\',
                else => null,
            };
            _ = &tmp_i;
            if (mapped) |b| {
                appendStr(alloc, out, stream, &.{b});
                i += 2;
                continue;
            }
        }
        if (fmt[i] == '%' and i + 1 < fmt.len) {
            if (fmt[i + 1] == '%') {
                appendStr(alloc, out, stream, "%");
                i += 2;
                continue;
            }
            var j = i + 1;
            while (j < fmt.len and (std.ascii.isDigit(fmt[j]) or fmt[j] == '-' or fmt[j] == '.' or fmt[j] == '+')) : (j += 1) {}
            if (j < fmt.len) {
                const spec = fmt[j];
                const arg_val = if (arg_idx < argv.len) blk: {
                    const v = argv[arg_idx];
                    arg_idx += 1;
                    break :blk v;
                } else "";
                switch (spec) {
                    's' => appendStr(alloc, out, stream, arg_val),
                    'd', 'i' => {
                        const n = std.fmt.parseInt(i64, arg_val, 0) catch 0;
                        appendFmt(alloc, out, stream, "{d}", .{n});
                    },
                    'u' => {
                        const n = std.fmt.parseInt(u64, arg_val, 0) catch 0;
                        appendFmt(alloc, out, stream, "{d}", .{n});
                    },
                    'x' => {
                        const n = std.fmt.parseInt(u64, arg_val, 0) catch 0;
                        appendFmt(alloc, out, stream, "{x}", .{n});
                    },
                    'X' => {
                        const n = std.fmt.parseInt(u64, arg_val, 0) catch 0;
                        appendFmt(alloc, out, stream, "{X}", .{n});
                    },
                    else => appendStr(alloc, out, stream, fmt[i .. j + 1]),
                }
                i = j + 1;
                continue;
            }
        }
        appendStr(alloc, out, stream, fmt[i .. i + 1]);
        i += 1;
    }
    return 0;
}

fn cmdTest(sh: *const ShellState, cmd_base: []const u8, raw_argv: []const []const u8) i32 {
    var args = raw_argv;
    if (std.mem.eql(u8, cmd_base, "[") and args.len > 0 and std.mem.eql(u8, args[args.len - 1], "]")) {
        args = args[0 .. args.len - 1];
    }
    const ok = evalTestExpr(sh, args);
    return if (ok) 0 else 1;
}

fn evalTestExpr(sh: *const ShellState, args: []const []const u8) bool {
    if (args.len == 0) return false;
    if (std.mem.eql(u8, args[0], "!")) return !evalTestExpr(sh, args[1..]);
    for (args, 0..) |a, idx| {
        if (std.mem.eql(u8, a, "-o") and idx > 0 and idx + 1 < args.len) {
            return evalTestExpr(sh, args[0..idx]) or evalTestExpr(sh, args[idx + 1 ..]);
        }
    }
    for (args, 0..) |a, idx| {
        if (std.mem.eql(u8, a, "-a") and idx > 0 and idx + 1 < args.len) {
            return evalTestExpr(sh, args[0..idx]) and evalTestExpr(sh, args[idx + 1 ..]);
        }
    }
    if (args.len == 1) return args[0].len > 0;
    if (args.len == 2) {
        const op = args[0];
        const arg = args[1];
        if (std.mem.eql(u8, op, "-z")) return arg.len == 0;
        if (std.mem.eql(u8, op, "-n")) return arg.len > 0;
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), arg, &pbuf) orelse return false;
        if (std.mem.eql(u8, op, "-e") or std.mem.eql(u8, op, "-r") or std.mem.eql(u8, op, "-w")) return fs_util.pathExistsOnDisk(pz.ptr);
        if (std.mem.eql(u8, op, "-f")) return fs_util.pathExistsOnDisk(pz.ptr) and !fs_util.isDirectoryOnDisk(pz.ptr);
        if (std.mem.eql(u8, op, "-d")) return fs_util.isDirectoryOnDisk(pz.ptr);
        if (std.mem.eql(u8, op, "-s")) return (fs_util.regularFileSizeOnDisk(pz.ptr) orelse 0) > 0;
        if (std.mem.eql(u8, op, "-x")) return fs_util.isExecutableFileOnDisk(pz.ptr) or fs_util.isDirectoryOnDisk(pz.ptr);
        return false;
    }
    if (args.len == 3) {
        const lhs = args[0];
        const op = args[1];
        const rhs = args[2];
        if (std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "==")) return std.mem.eql(u8, lhs, rhs);
        if (std.mem.eql(u8, op, "!=")) return !std.mem.eql(u8, lhs, rhs);
        const ln = std.fmt.parseInt(i64, lhs, 10) catch return false;
        const rn = std.fmt.parseInt(i64, rhs, 10) catch return false;
        if (std.mem.eql(u8, op, "-eq")) return ln == rn;
        if (std.mem.eql(u8, op, "-ne")) return ln != rn;
        if (std.mem.eql(u8, op, "-lt")) return ln < rn;
        if (std.mem.eql(u8, op, "-le")) return ln <= rn;
        if (std.mem.eql(u8, op, "-gt")) return ln > rn;
        if (std.mem.eql(u8, op, "-ge")) return ln >= rn;
    }
    return false;
}

fn cmdLs(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var show_all = false;
    var long_fmt = false;
    var one_per_line = false;
    var rec = false;
    var targets = std.ArrayListUnmanaged([]const u8).empty;
    defer targets.deinit(alloc);

    for (argv) |a| {
        if (a.len > 1 and a[0] == '-') {
            for (a[1..]) |ch| switch (ch) {
                'a', 'A' => show_all = true,
                'l' => long_fmt = true,
                '1' => one_per_line = true,
                'R' => rec = true,
                else => {},
            };
        } else {
            targets.append(alloc, a) catch {};
        }
    }
    if (targets.items.len == 0) targets.append(alloc, ".") catch {};

    var rc: i32 = 0;
    for (targets.items, 0..) |t, ti| {
        if (targets.items.len > 1) appendFmt(alloc, out, stream, "{s}:\n", .{t});
        if (!lsDirOrFile(alloc, sh.cwdSlice(), t, show_all, long_fmt, one_per_line, rec, out, err_out, stream, 0)) rc = 2;
        if (ti + 1 < targets.items.len) appendStr(alloc, out, stream, "\n");
    }
    return rc;
}

fn lsDirOrFile(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    target: []const u8,
    show_all: bool,
    long_fmt: bool,
    one_per_line: bool,
    rec: bool,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
    depth: usize,
) bool {
    var pbuf: [1024]u8 = undefined;
    const pz = resolvePathZ(cwd, target, &pbuf) orelse return false;
    if (!fs_util.pathExistsOnDisk(pz.ptr)) {
        appendFmt(alloc, err_out, .{}, "ls: {s}: No such file or directory\n", .{target});
        return false;
    }
    if (!fs_util.isDirectoryOnDisk(pz.ptr)) {
        const sz = fs_util.regularFileSizeOnDisk(pz.ptr) orelse 0;
        if (long_fmt) {
            appendFmt(alloc, out, stream, "-rw-r--r--  1 mobile mobile {d:8} {s}\n", .{ sz, target });
        } else {
            appendFmt(alloc, out, stream, "{s}\n", .{target});
        }
        return true;
    }

    const dirp = fs_util.opendir(pz.ptr) orelse {
        appendFmt(alloc, err_out, .{}, "ls: cannot open directory {s}\n", .{target});
        return false;
    };
    defer _ = fs_util.closedir(dirp);

    var names = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }
    while (fs_util.readdir(dirp)) |ent| {
        const name = fs_util.direntName(ent);
        if (!show_all and std.mem.startsWith(u8, name, ".")) continue;
        names.append(alloc, alloc.dupe(u8, name) catch continue) catch {};
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    var subdirs = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (subdirs.items) |s| alloc.free(s);
        subdirs.deinit(alloc);
    }

    for (names.items) |name| {
        var child_buf: [1024]u8 = undefined;
        const cz = bundle.bufPrintZ(&child_buf, "{s}/{s}", .{ pz, name }) catch continue;
        const is_dir = fs_util.isDirectoryOnDisk(cz.ptr);
        if (long_fmt) {
            const sz = if (is_dir) @as(usize, 4096) else (fs_util.regularFileSizeOnDisk(cz.ptr) orelse 0);
            const perm: []const u8 = if (is_dir) "drwxr-xr-x" else if (fs_util.isExecutableFileOnDisk(cz.ptr)) "-rwxr-xr-x" else "-rw-r--r--";
            appendFmt(alloc, out, stream, "{s}  1 mobile mobile {d:8} {s}{s}\n", .{ perm, sz, name, if (is_dir) "/" else "" });
        } else if (one_per_line) {
            appendFmt(alloc, out, stream, "{s}{s}\n", .{ name, if (is_dir) "/" else "" });
        } else {
            appendFmt(alloc, out, stream, "{s}{s}  ", .{ name, if (is_dir) "/" else "" });
        }
        if (rec and is_dir and depth < 8 and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) {
            subdirs.append(alloc, alloc.dupe(u8, name) catch continue) catch {};
        }
    }
    if (!long_fmt and !one_per_line and names.items.len > 0) appendStr(alloc, out, stream, "\n");

    for (subdirs.items) |sd| {
        var sub_buf: [1024]u8 = undefined;
        const sub_target = std.fmt.bufPrint(&sub_buf, "{s}/{s}", .{ target, sd }) catch continue;
        appendFmt(alloc, out, stream, "\n{s}:\n", .{sub_target});
        _ = lsDirOrFile(alloc, cwd, sub_target, show_all, long_fmt, one_per_line, rec, out, err_out, stream, depth + 1);
    }
    return true;
}

fn collectInputSources(
    alloc: std.mem.Allocator,
    sh: *const ShellState,
    paths: []const []const u8,
    stdin_bytes: []const u8,
    err_out: *std.ArrayListUnmanaged(u8),
) ![]u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    errdefer buf.deinit(alloc);
    if (paths.len == 0) {
        try buf.appendSlice(alloc, stdin_bytes);
        return buf.toOwnedSlice(alloc);
    }
    for (paths) |p| {
        if (std.mem.eql(u8, p, "-")) {
            try buf.appendSlice(alloc, stdin_bytes);
            continue;
        }
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), p, &pbuf) orelse continue;
        const data = readFileAlloc(alloc, pz.ptr, 8 * 1024 * 1024) catch {
            appendFmt(alloc, err_out, .{}, "{s}: No such file or directory\n", .{p});
            return error.MissingFile;
        };
        defer alloc.free(data);
        try buf.appendSlice(alloc, data);
    }
    return buf.toOwnedSlice(alloc);
}

fn cmdCat(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var line_num = false;
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);
    for (argv) |a| {
        if (std.mem.eql(u8, a, "-n")) {
            line_num = true;
        } else if (std.mem.eql(u8, a, "-") or !std.mem.startsWith(u8, a, "-")) {
            paths.append(alloc, a) catch {};
        }
    }
    const data = collectInputSources(alloc, sh, paths.items, stdin_bytes, err_out) catch return 1;
    defer alloc.free(data);
    if (!line_num) {
        appendStr(alloc, out, stream, data);
        return 0;
    }
    var it = std.mem.splitScalar(u8, data, '\n');
    var ln: usize = 1;
    while (it.next()) |line| {
        if (it.peek() == null and line.len == 0) break;
        appendFmt(alloc, out, stream, "{d:6}\t{s}\n", .{ ln, line });
        ln += 1;
    }
    return 0;
}

fn cmdHead(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var count: usize = 10;
    var byte_mode = false;
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-n") and i + 1 < argv.len) {
            i += 1;
            count = std.fmt.parseInt(usize, argv[i], 10) catch 10;
        } else if (std.mem.eql(u8, a, "-c") and i + 1 < argv.len) {
            i += 1;
            byte_mode = true;
            count = std.fmt.parseInt(usize, argv[i], 10) catch 10;
        } else if (a.len >= 2 and a[0] == '-' and std.ascii.isDigit(a[1])) {
            count = std.fmt.parseInt(usize, a[1..], 10) catch 10;
        } else if (!std.mem.startsWith(u8, a, "-") or std.mem.eql(u8, a, "-")) {
            paths.append(alloc, a) catch {};
        }
    }
    const data = collectInputSources(alloc, sh, paths.items, stdin_bytes, err_out) catch return 1;
    defer alloc.free(data);
    if (byte_mode) {
        appendStr(alloc, out, stream, data[0..@min(count, data.len)]);
        return 0;
    }
    var lines_seen: usize = 0;
    var end: usize = 0;
    for (data, 0..) |ch, idx| {
        if (ch == '\n') {
            lines_seen += 1;
            end = idx + 1;
            if (lines_seen >= count) break;
        }
    }
    if (lines_seen < count) end = data.len;
    appendStr(alloc, out, stream, data[0..end]);
    return 0;
}

fn cmdTail(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var count: usize = 10;
    var from_start_line: ?usize = null;
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-n") and i + 1 < argv.len) {
            i += 1;
            if (std.mem.startsWith(u8, argv[i], "+")) {
                from_start_line = std.fmt.parseInt(usize, argv[i][1..], 10) catch 1;
            } else {
                count = std.fmt.parseInt(usize, argv[i], 10) catch 10;
            }
        } else if (a.len >= 2 and a[0] == '-' and std.ascii.isDigit(a[1])) {
            count = std.fmt.parseInt(usize, a[1..], 10) catch 10;
        } else if (!std.mem.startsWith(u8, a, "-") or std.mem.eql(u8, a, "-")) {
            paths.append(alloc, a) catch {};
        }
    }
    const data = collectInputSources(alloc, sh, paths.items, stdin_bytes, err_out) catch return 1;
    defer alloc.free(data);

    if (from_start_line) |start_ln| {
        var ln: usize = 1;
        var pos: usize = 0;
        while (pos < data.len and ln < start_ln) : (pos += 1) {
            if (data[pos] == '\n') ln += 1;
        }
        appendStr(alloc, out, stream, data[pos..]);
        return 0;
    }

    if (count == 0 or data.len == 0) return 0;
    var pos: usize = data.len;
    if (pos > 0 and data[pos - 1] == '\n') pos -= 1;
    var found: usize = 0;
    while (pos > 0) : (pos -= 1) {
        if (data[pos - 1] == '\n') {
            found += 1;
            if (found >= count) {
                appendStr(alloc, out, stream, data[pos..]);
                return 0;
            }
        }
    }
    appendStr(alloc, out, stream, data);
    return 0;
}

fn cmdNl(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var all_lines = false;
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);
    for (argv) |a| {
        if (std.mem.eql(u8, a, "-ba")) {
            all_lines = true;
        } else if (!std.mem.startsWith(u8, a, "-")) {
            paths.append(alloc, a) catch {};
        }
    }
    const data = collectInputSources(alloc, sh, paths.items, stdin_bytes, err_out) catch return 1;
    defer alloc.free(data);
    var it = std.mem.splitScalar(u8, data, '\n');
    var ln: usize = 1;
    while (it.next()) |line| {
        if (it.peek() == null and line.len == 0) break;
        if (!all_lines and std.mem.trim(u8, line, " \t\r").len == 0) {
            appendStr(alloc, out, stream, "       \t\n");
        } else {
            appendFmt(alloc, out, stream, "{d:6}\t{s}\n", .{ ln, line });
            ln += 1;
        }
    }
    return 0;
}

fn cmdWc(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var opt_l = false;
    var opt_w = false;
    var opt_c = false;
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);
    for (argv) |a| {
        if (a.len > 1 and a[0] == '-') {
            for (a[1..]) |ch| switch (ch) {
                'l' => opt_l = true,
                'w' => opt_w = true,
                'c' => opt_c = true,
                else => {},
            };
        } else {
            paths.append(alloc, a) catch {};
        }
    }
    if (!opt_l and !opt_w and !opt_c) {
        opt_l = true;
        opt_w = true;
        opt_c = true;
    }

    if (paths.items.len == 0) {
        const counts = countBytesWordsLines(stdin_bytes);
        printWcLine(alloc, opt_l, opt_w, opt_c, counts.lines, counts.words, counts.bytes, "", out, stream);
        return 0;
    }

    var tot_l: usize = 0;
    var tot_w: usize = 0;
    var tot_c: usize = 0;
    for (paths.items) |p| {
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), p, &pbuf) orelse continue;
        const data = readFileAlloc(alloc, pz.ptr, 8 * 1024 * 1024) catch {
            appendFmt(alloc, err_out, .{}, "wc: {s}: No such file\n", .{p});
            return 1;
        };
        defer alloc.free(data);
        const counts = countBytesWordsLines(data);
        tot_l += counts.lines;
        tot_w += counts.words;
        tot_c += counts.bytes;
        printWcLine(alloc, opt_l, opt_w, opt_c, counts.lines, counts.words, counts.bytes, p, out, stream);
    }
    if (paths.items.len > 1) {
        printWcLine(alloc, opt_l, opt_w, opt_c, tot_l, tot_w, tot_c, "total", out, stream);
    }
    return 0;
}

fn countBytesWordsLines(data: []const u8) struct { lines: usize, words: usize, bytes: usize } {
    var lines: usize = 0;
    var words: usize = 0;
    var in_word = false;
    for (data) |ch| {
        if (ch == '\n') lines += 1;
        if (std.ascii.isWhitespace(ch)) {
            in_word = false;
        } else if (!in_word) {
            in_word = true;
            words += 1;
        }
    }
    return .{ .lines = lines, .words = words, .bytes = data.len };
}

fn printWcLine(alloc: std.mem.Allocator, l: bool, w: bool, c: bool, nl: usize, nw: usize, nc: usize, name: []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) void {
    const only_one = (@as(u8, @intFromBool(l)) + @as(u8, @intFromBool(w)) + @as(u8, @intFromBool(c))) == 1;
    if (only_one and name.len == 0) {
        const v = if (l) nl else if (w) nw else nc;
        appendFmt(alloc, out, stream, "{d}\n", .{v});
        return;
    }
    if (l) appendFmt(alloc, out, stream, "{d:>7} ", .{nl});
    if (w) appendFmt(alloc, out, stream, "{d:>7} ", .{nw});
    if (c) appendFmt(alloc, out, stream, "{d:>7} ", .{nc});
    if (name.len > 0) appendStr(alloc, out, stream, name);
    appendStr(alloc, out, stream, "\n");
}

fn splitLinesList(alloc: std.mem.Allocator, data: []const u8) !std.ArrayListUnmanaged([]const u8) {
    var list = std.ArrayListUnmanaged([]const u8).empty;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (it.peek() == null and line.len == 0) break;
        try list.append(alloc, line);
    }
    return list;
}

fn cmdSort(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var reverse = false;
    var unique = false;
    var numeric = false;
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);
    for (argv) |a| {
        if (a.len > 1 and a[0] == '-') {
            for (a[1..]) |ch| switch (ch) {
                'r' => reverse = true,
                'u' => unique = true,
                'n' => numeric = true,
                else => {},
            };
        } else {
            paths.append(alloc, a) catch {};
        }
    }
    const data = collectInputSources(alloc, sh, paths.items, stdin_bytes, err_out) catch return 1;
    defer alloc.free(data);
    var lines = splitLinesList(alloc, data) catch return 1;
    defer lines.deinit(alloc);

    const Ctx = struct { rev: bool, num: bool };
    std.mem.sort([]const u8, lines.items, Ctx{ .rev = reverse, .num = numeric }, struct {
        fn lt(ctx: Ctx, a: []const u8, b: []const u8) bool {
            const less = if (ctx.num) blk: {
                const na = parseLeadingFloat(a);
                const nb = parseLeadingFloat(b);
                break :blk if (na != nb) na < nb else std.mem.lessThan(u8, a, b);
            } else std.mem.lessThan(u8, a, b);
            return if (ctx.rev) !less else less;
        }
    }.lt);

    var prev: ?[]const u8 = null;
    for (lines.items) |l| {
        if (unique and prev != null and std.mem.eql(u8, prev.?, l)) continue;
        prev = l;
        appendStr(alloc, out, stream, l);
        appendStr(alloc, out, stream, "\n");
    }
    return 0;
}

fn parseLeadingFloat(s: []const u8) f64 {
    const t = std.mem.trimStart(u8, s, " \t");
    var end: usize = 0;
    while (end < t.len and (std.ascii.isDigit(t[end]) or t[end] == '-' or t[end] == '.' or t[end] == '+')) : (end += 1) {}
    if (end == 0) return 0;
    return std.fmt.parseFloat(f64, t[0..end]) catch 0;
}

fn cmdUniq(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var count_mode = false;
    var dup_only = false;
    var uniq_only = false;
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);
    for (argv) |a| {
        if (a.len > 1 and a[0] == '-') {
            for (a[1..]) |ch| switch (ch) {
                'c' => count_mode = true,
                'd' => dup_only = true,
                'u' => uniq_only = true,
                else => {},
            };
        } else {
            paths.append(alloc, a) catch {};
        }
    }
    const data = collectInputSources(alloc, sh, paths.items, stdin_bytes, err_out) catch return 1;
    defer alloc.free(data);
    var lines = splitLinesList(alloc, data) catch return 1;
    defer lines.deinit(alloc);

    var i: usize = 0;
    while (i < lines.items.len) {
        var j = i + 1;
        while (j < lines.items.len and std.mem.eql(u8, lines.items[i], lines.items[j])) : (j += 1) {}
        const cnt = j - i;
        const emit = (!dup_only and !uniq_only) or (dup_only and cnt > 1) or (uniq_only and cnt == 1);
        if (emit) {
            if (count_mode) {
                appendFmt(alloc, out, stream, "{d:7} {s}\n", .{ cnt, lines.items[i] });
            } else {
                appendStr(alloc, out, stream, lines.items[i]);
                appendStr(alloc, out, stream, "\n");
            }
        }
        i = j;
    }
    return 0;
}

fn cmdCut(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var delim: u8 = '\t';
    var field_spec: ?[]const u8 = null;
    var char_spec: ?[]const u8 = null;
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-d") and i + 1 < argv.len) {
            i += 1;
            if (argv[i].len > 0) delim = argv[i][0];
        } else if (std.mem.startsWith(u8, a, "-d") and a.len > 2) {
            delim = a[2];
        } else if (std.mem.eql(u8, a, "-f") and i + 1 < argv.len) {
            i += 1;
            field_spec = argv[i];
        } else if (std.mem.startsWith(u8, a, "-f") and a.len > 2) {
            field_spec = a[2..];
        } else if (std.mem.eql(u8, a, "-c") and i + 1 < argv.len) {
            i += 1;
            char_spec = argv[i];
        } else if (std.mem.startsWith(u8, a, "-c") and a.len > 2) {
            char_spec = a[2..];
        } else if (!std.mem.startsWith(u8, a, "-")) {
            paths.append(alloc, a) catch {};
        }
    }

    const data = collectInputSources(alloc, sh, paths.items, stdin_bytes, err_out) catch return 1;
    defer alloc.free(data);
    var lines = splitLinesList(alloc, data) catch return 1;
    defer lines.deinit(alloc);

    for (lines.items) |line| {
        if (char_spec) |cs| {
            const rng = parseCutRange(cs, line.len);
            if (rng.start <= rng.end and rng.start <= line.len) {
                const s = rng.start -| 1;
                const e = @min(rng.end, line.len);
                appendStr(alloc, out, stream, line[s..e]);
            }
            appendStr(alloc, out, stream, "\n");
        } else if (field_spec) |fs| {
            const rng = parseCutRange(fs, 1024);
            var fit = std.mem.splitScalar(u8, line, delim);
            var fi: usize = 1;
            var printed = false;
            while (fit.next()) |field| : (fi += 1) {
                if (fi >= rng.start and fi <= rng.end) {
                    if (printed) appendStr(alloc, out, stream, &.{delim});
                    appendStr(alloc, out, stream, field);
                    printed = true;
                }
            }
            appendStr(alloc, out, stream, "\n");
        } else {
            appendStr(alloc, out, stream, line);
            appendStr(alloc, out, stream, "\n");
        }
    }
    return 0;
}

fn parseCutRange(spec: []const u8, max_end: usize) struct { start: usize, end: usize } {
    if (std.mem.indexOfScalar(u8, spec, '-')) |dash| {
        const s = if (dash == 0) 1 else (std.fmt.parseInt(usize, spec[0..dash], 10) catch 1);
        const e = if (dash + 1 == spec.len) max_end else (std.fmt.parseInt(usize, spec[dash + 1 ..], 10) catch max_end);
        return .{ .start = @max(1, s), .end = e };
    }
    const exact = std.fmt.parseInt(usize, spec, 10) catch 1;
    return .{ .start = exact, .end = exact };
}

fn cmdTr(alloc: std.mem.Allocator, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var del_mode = false;
    var squeeze = false;
    var idx: usize = 0;
    while (idx < argv.len and std.mem.startsWith(u8, argv[idx], "-")) : (idx += 1) {
        for (argv[idx][1..]) |ch| switch (ch) {
            'd' => del_mode = true,
            's' => squeeze = true,
            else => {},
        };
    }
    if (idx >= argv.len) {
        appendStr(alloc, err_out, .{}, "tr: missing operand\n");
        return 1;
    }
    var set1 = std.ArrayListUnmanaged(u8).empty;
    defer set1.deinit(alloc);
    expandTrSet(alloc, argv[idx], &set1);
    var set2 = std.ArrayListUnmanaged(u8).empty;
    defer set2.deinit(alloc);
    if (idx + 1 < argv.len) expandTrSet(alloc, argv[idx + 1], &set2);

    var prev_sq: ?u8 = null;
    for (stdin_bytes) |ch| {
        const found_idx = std.mem.indexOfScalar(u8, set1.items, ch);
        if (del_mode) {
            if (found_idx != null) continue;
        }
        var out_ch = ch;
        if (!del_mode and found_idx != null and set2.items.len > 0) {
            const mi = @min(found_idx.?, set2.items.len - 1);
            out_ch = set2.items[mi];
        }
        if (squeeze) {
            const check_set = if (set2.items.len > 0) set2.items else set1.items;
            if (prev_sq != null and prev_sq.? == out_ch and std.mem.indexOfScalar(u8, check_set, out_ch) != null) continue;
            prev_sq = out_ch;
        }
        appendStr(alloc, out, stream, &.{out_ch});
    }
    return 0;
}

fn expandTrSet(alloc: std.mem.Allocator, spec: []const u8, out: *std.ArrayListUnmanaged(u8)) void {
    var i: usize = 0;
    while (i < spec.len) {
        if (spec[i] == '\\' and i + 1 < spec.len) {
            const b: u8 = switch (spec[i + 1]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '\\' => '\\',
                else => spec[i + 1],
            };
            out.append(alloc, b) catch {};
            i += 2;
        } else if (i + 2 < spec.len and spec[i + 1] == '-') {
            var c: u16 = spec[i];
            const end: u16 = spec[i + 2];
            while (c <= end) : (c += 1) {
                out.append(alloc, @intCast(c)) catch {};
            }
            i += 3;
        } else {
            out.append(alloc, spec[i]) catch {};
            i += 1;
        }
    }
}

fn cmdTee(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var append_mode = false;
    var rc: i32 = 0;
    for (argv) |a| {
        if (std.mem.eql(u8, a, "-a")) {
            append_mode = true;
            continue;
        }
        if (!writeRedirFile(sh.cwdSlice(), a, append_mode, stdin_bytes)) {
            appendFmt(alloc, err_out, .{}, "tee: {s}: write failed\n", .{a});
            rc = 1;
        }
    }
    appendStr(alloc, out, stream, stdin_bytes);
    return rc;
}

fn cmdXargs(alloc: std.mem.Allocator, sh: *ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var nul_sep = false;
    var replace_str: ?[]const u8 = null;
    var idx: usize = 0;
    while (idx < argv.len and std.mem.startsWith(u8, argv[idx], "-")) : (idx += 1) {
        const a = argv[idx];
        if (std.mem.eql(u8, a, "-0")) {
            nul_sep = true;
        } else if (std.mem.eql(u8, a, "-I") and idx + 1 < argv.len) {
            idx += 1;
            replace_str = argv[idx];
        } else if (std.mem.startsWith(u8, a, "-I") and a.len > 2) {
            replace_str = a[2..];
        } else if (std.mem.eql(u8, a, "-n") and idx + 1 < argv.len) {
            idx += 1;
        }
    }
    const base_cmd = if (idx < argv.len) argv[idx] else "echo";
    const base_args = if (idx + 1 < argv.len) argv[idx + 1 ..] else &[_][]const u8{};

    var items = std.ArrayListUnmanaged([]const u8).empty;
    defer items.deinit(alloc);
    if (nul_sep) {
        var it = std.mem.splitScalar(u8, stdin_bytes, 0);
        while (it.next()) |it_s| {
            if (it_s.len > 0) items.append(alloc, it_s) catch {};
        }
    } else {
        var it = std.mem.tokenizeAny(u8, stdin_bytes, " \t\r\n");
        while (it.next()) |it_s| items.append(alloc, it_s) catch {};
    }
    if (items.items.len == 0) return 0;

    if (replace_str) |rep| {
        var rc: i32 = 0;
        for (items.items) |item| {
            var full_args = std.ArrayListUnmanaged([]const u8).empty;
            defer full_args.deinit(alloc);
            for (base_args) |ba| {
                full_args.append(alloc, if (std.mem.eql(u8, ba, rep)) item else ba) catch {};
            }
            const crc = execSingleCommand(alloc, sh, shellProgBase(base_cmd), base_cmd, full_args.items, "", out, err_out, stream);
            if (crc != 0) rc = crc;
        }
        return rc;
    }

    var full_args = std.ArrayListUnmanaged([]const u8).empty;
    defer full_args.deinit(alloc);
    for (base_args) |ba| full_args.append(alloc, ba) catch {};
    for (items.items) |it_s| full_args.append(alloc, it_s) catch {};
    return execSingleCommand(alloc, sh, shellProgBase(base_cmd), base_cmd, full_args.items, "", out, err_out, stream);
}

fn cmdMkdir(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, err_out: *std.ArrayListUnmanaged(u8)) i32 {
    var parents = false;
    var rc: i32 = 0;
    for (argv) |a| {
        if (std.mem.eql(u8, a, "-p")) {
            parents = true;
            continue;
        }
        if (std.mem.startsWith(u8, a, "-")) continue;
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), a, &pbuf) orelse {
            rc = 1;
            continue;
        };
        if (parents) {
            if (!mkdirRecursiveAbs(pz)) {
                appendFmt(alloc, err_out, .{}, "mkdir: cannot create {s}\n", .{a});
                rc = 1;
            }
        } else if (fs_util.mkdir(pz.ptr, 0o755) != 0) {
            appendFmt(alloc, err_out, .{}, "mkdir: cannot create {s}\n", .{a});
            rc = 1;
        }
    }
    return rc;
}

fn mkdirRecursiveAbs(path: []const u8) bool {
    if (path.len == 0) return false;
    var buf: [1024:0]u8 = @splat(0);
    const n = @min(path.len, buf.len - 1);
    @memcpy(buf[0..n], path[0..n]);
    buf[n] = 0;

    var i: usize = 1;
    while (i <= n) : (i += 1) {
        if (i == n or buf[i] == '/') {
            const saved = buf[i];
            buf[i] = 0;
            if (i > 0 and !fs_util.isDirectoryOnDisk(&buf)) {
                _ = fs_util.mkdir(&buf, 0o755);
            }
            buf[i] = saved;
        }
    }
    return fs_util.isDirectoryOnDisk(&buf);
}

fn cmdRmdir(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, err_out: *std.ArrayListUnmanaged(u8)) i32 {
    var rc: i32 = 0;
    for (argv) |a| {
        if (std.mem.startsWith(u8, a, "-")) continue;
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), a, &pbuf) orelse continue;
        if (fs_util.rmdir(pz.ptr) != 0) {
            appendFmt(alloc, err_out, .{}, "rmdir: failed to remove {s}\n", .{a});
            rc = 1;
        }
    }
    return rc;
}

fn cmdRm(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, err_out: *std.ArrayListUnmanaged(u8)) i32 {
    var rec = false;
    var force = false;
    var rc: i32 = 0;
    for (argv) |a| {
        if (a.len > 1 and a[0] == '-') {
            for (a[1..]) |ch| switch (ch) {
                'r', 'R' => rec = true,
                'f' => force = true,
                else => {},
            };
            continue;
        }
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), a, &pbuf) orelse continue;
        if (!fs_util.pathExistsOnDisk(pz.ptr)) {
            if (!force) {
                appendFmt(alloc, err_out, .{}, "rm: {s}: No such file or directory\n", .{a});
                rc = 1;
            }
            continue;
        }
        if (fs_util.isDirectoryOnDisk(pz.ptr)) {
            if (!rec) {
                appendFmt(alloc, err_out, .{}, "rm: {s}: is a directory\n", .{a});
                rc = 1;
                continue;
            }
            if (!removeRecursiveAbs(pz.ptr, 0) and !force) rc = 1;
        } else if (fs_util.unlink(pz.ptr) != 0 and !force) {
            appendFmt(alloc, err_out, .{}, "rm: cannot remove {s}\n", .{a});
            rc = 1;
        }
    }
    return rc;
}

fn removeRecursiveAbs(path_z: [*:0]const u8, depth: usize) bool {
    if (depth > 32) return false;
    const path = std.mem.sliceTo(path_z, 0);
    if (fs_util.isDirectoryOnDisk(path_z)) {
        const dirp = fs_util.opendir(path_z) orelse return false;
        while (fs_util.readdir(dirp)) |ent| {
            const name = fs_util.direntName(ent);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            var cbuf: [1024]u8 = undefined;
            const cz = bundle.bufPrintZ(&cbuf, "{s}/{s}", .{ path, name }) catch continue;
            _ = removeRecursiveAbs(cz.ptr, depth + 1);
        }
        _ = fs_util.closedir(dirp);
        return fs_util.rmdir(path_z) == 0;
    }
    return fs_util.unlink(path_z) == 0;
}

fn cmdCp(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, err_out: *std.ArrayListUnmanaged(u8)) i32 {
    var rec = false;
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);
    for (argv) |a| {
        if (std.mem.eql(u8, a, "-r") or std.mem.eql(u8, a, "-R") or std.mem.eql(u8, a, "-rf")) {
            rec = true;
        } else if (!std.mem.startsWith(u8, a, "-")) {
            paths.append(alloc, a) catch {};
        }
    }
    if (paths.items.len < 2) {
        appendStr(alloc, err_out, .{}, "cp: missing file operand\n");
        return 1;
    }
    const dst = paths.items[paths.items.len - 1];
    var dst_buf: [1024]u8 = undefined;
    const dst_z = resolvePathZ(sh.cwdSlice(), dst, &dst_buf) orelse return 1;
    const dst_is_dir = fs_util.isDirectoryOnDisk(dst_z.ptr);

    var rc: i32 = 0;
    for (paths.items[0 .. paths.items.len - 1]) |src| {
        var src_buf: [1024]u8 = undefined;
        const src_z = resolvePathZ(sh.cwdSlice(), src, &src_buf) orelse continue;
        var eff_dst_buf: [1024]u8 = undefined;
        const eff_dst_z = if (dst_is_dir)
            bundle.bufPrintZ(&eff_dst_buf, "{s}/{s}", .{ dst_z, std.fs.path.basename(src) }) catch continue
        else
            dst_z;

        if (!copyPathRecursive(src_z.ptr, eff_dst_z.ptr, rec, 0)) {
            appendFmt(alloc, err_out, .{}, "cp: failed copying {s} -> {s}\n", .{ src, dst });
            rc = 1;
        }
    }
    return rc;
}

fn copyPathRecursive(src_z: [*:0]const u8, dst_z: [*:0]const u8, rec: bool, depth: usize) bool {
    if (depth > 32) return false;
    if (fs_util.isDirectoryOnDisk(src_z)) {
        if (!rec) return false;
        const dst_sl = std.mem.sliceTo(dst_z, 0);
        if (!mkdirRecursiveAbs(dst_sl)) return false;
        const src_sl = std.mem.sliceTo(src_z, 0);
        const dirp = fs_util.opendir(src_z) orelse return false;
        defer _ = fs_util.closedir(dirp);
        while (fs_util.readdir(dirp)) |ent| {
            const name = fs_util.direntName(ent);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            var sbuf: [1024]u8 = undefined;
            var dbuf: [1024]u8 = undefined;
            const sz = bundle.bufPrintZ(&sbuf, "{s}/{s}", .{ src_sl, name }) catch continue;
            const dz = bundle.bufPrintZ(&dbuf, "{s}/{s}", .{ dst_sl, name }) catch continue;
            if (!copyPathRecursive(sz.ptr, dz.ptr, true, depth + 1)) return false;
        }
        return true;
    }
    return fs_util.copyFileAtomic(src_z, dst_z);
}

fn cmdMv(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, err_out: *std.ArrayListUnmanaged(u8)) i32 {
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);
    for (argv) |a| {
        if (!std.mem.startsWith(u8, a, "-")) paths.append(alloc, a) catch {};
    }
    if (paths.items.len < 2) return 1;
    const dst = paths.items[paths.items.len - 1];
    var dst_buf: [1024]u8 = undefined;
    const dst_z = resolvePathZ(sh.cwdSlice(), dst, &dst_buf) orelse return 1;
    const dst_is_dir = fs_util.isDirectoryOnDisk(dst_z.ptr);
    var rc: i32 = 0;
    for (paths.items[0 .. paths.items.len - 1]) |src| {
        var src_buf: [1024]u8 = undefined;
        const src_z = resolvePathZ(sh.cwdSlice(), src, &src_buf) orelse continue;
        var eff_buf: [1024]u8 = undefined;
        const eff_z = if (dst_is_dir)
            bundle.bufPrintZ(&eff_buf, "{s}/{s}", .{ dst_z, std.fs.path.basename(src) }) catch continue
        else
            dst_z;
        if (fs_util.rename(src_z.ptr, eff_z.ptr) != 0) {
            appendFmt(alloc, err_out, .{}, "mv: failed moving {s} -> {s}\n", .{ src, dst });
            rc = 1;
        }
    }
    return rc;
}

fn cmdTouch(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, err_out: *std.ArrayListUnmanaged(u8)) i32 {
    var rc: i32 = 0;
    for (argv) |a| {
        if (std.mem.startsWith(u8, a, "-")) continue;
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), a, &pbuf) orelse continue;
        if (fs_util.pathExistsOnDisk(pz.ptr)) continue;
        if (!fs_util.writeRawFileZ(pz.ptr, "")) {
            appendFmt(alloc, err_out, .{}, "touch: cannot create {s}\n", .{a});
            rc = 1;
        }
    }
    return rc;
}

fn cmdChmod(sh: *const ShellState, argv: []const []const u8) i32 {
    if (comptime (is_windows or is_wasm)) return 0 else {
    if (argv.len < 2) return 1;
    const mode_str = argv[0];
    const mode = std.fmt.parseInt(c_uint, mode_str, 8) catch 0o755;
    for (argv[1..]) |p| {
        if (std.mem.startsWith(u8, p, "-")) continue;
        var pbuf: [1024]u8 = undefined;
        if (resolvePathZ(sh.cwdSlice(), p, &pbuf)) |pz| {
            _ = sh_c.chmod(pz.ptr, mode);
        }
    }
    return 0;
    }
}

fn cmdLn(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, err_out: *std.ArrayListUnmanaged(u8)) i32 {
    if (comptime (is_windows or is_wasm)) return 1 else {
    var sym = false;
    var force = false;
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);
    for (argv) |a| {
        if (a.len > 1 and a[0] == '-') {
            for (a[1..]) |ch| switch (ch) {
                's' => sym = true,
                'f' => force = true,
                else => {},
            };
        } else {
            paths.append(alloc, a) catch {};
        }
    }
    if (paths.items.len < 2) return 1;
    var dbuf: [1024]u8 = undefined;
    const dz = resolvePathZ(sh.cwdSlice(), paths.items[1], &dbuf) orelse return 1;
    if (force) _ = fs_util.unlink(dz.ptr);
    if (sym) {
        var tbuf: [1024]u8 = undefined;
        const tz = bundle.bufPrintZ(&tbuf, "{s}", .{paths.items[0]}) catch return 1;
        if (sh_c.symlink(tz.ptr, dz.ptr) != 0) {
            appendFmt(alloc, err_out, .{}, "ln: failed creating symlink {s}\n", .{paths.items[1]});
            return 1;
        }
        return 0;
    }
    return 1;
    }
}

fn cmdStat(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var rc: i32 = 0;
    for (argv) |a| {
        if (std.mem.startsWith(u8, a, "-")) continue;
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), a, &pbuf) orelse continue;
        if (!fs_util.pathExistsOnDisk(pz.ptr)) {
            appendFmt(alloc, err_out, .{}, "stat: cannot stat {s}\n", .{a});
            rc = 1;
            continue;
        }
        const is_dir = fs_util.isDirectoryOnDisk(pz.ptr);
        const sz = fs_util.regularFileSizeOnDisk(pz.ptr) orelse 4096;
        appendFmt(alloc, out, stream, "  File: {s}\n  Size: {d}\tType: {s}\n", .{
            a,
            sz,
            if (is_dir) "directory" else "regular file",
        });
    }
    return rc;
}

fn cmdRealpath(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var rc: i32 = 0;
    for (argv) |a| {
        if (std.mem.startsWith(u8, a, "-")) continue;
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), a, &pbuf) orelse {
            rc = 1;
            continue;
        };
        var rbuf: [1024]u8 = undefined;
        if (fs_util.realpath(pz.ptr, &rbuf)) |rp| {
            appendStr(alloc, out, stream, std.mem.sliceTo(rp, 0));
            appendStr(alloc, out, stream, "\n");
        } else {
            appendFmt(alloc, err_out, .{}, "realpath: {s}: No such file or directory\n", .{a});
            rc = 1;
        }
    }
    return rc;
}

fn cmdUname(alloc: std.mem.Allocator, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    if (argv.len == 0) {
        appendStr(alloc, out, stream, "Linux\n");
        return 0;
    }
    for (argv) |a| {
        if (std.mem.eql(u8, a, "-a")) {
            appendStr(alloc, out, stream, "Linux localhost 6.6.0-lightning #1 SMP aarch64 GNU/Linux\n");
            return 0;
        } else if (std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "-p")) {
            appendStr(alloc, out, stream, "aarch64\n");
            return 0;
        } else if (std.mem.eql(u8, a, "-r")) {
            appendStr(alloc, out, stream, "6.6.0-lightning\n");
            return 0;
        } else if (std.mem.eql(u8, a, "-n")) {
            appendStr(alloc, out, stream, "localhost\n");
            return 0;
        }
    }
    appendStr(alloc, out, stream, "Linux\n");
    return 0;
}

fn cmdDate(alloc: std.mem.Allocator, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    const now = sh_c.time(null);
    for (argv) |a| {
        if (std.mem.eql(u8, a, "+%s")) {
            appendFmt(alloc, out, stream, "{d}\n", .{now});
            return 0;
        }
    }
    const sec_day: i64 = @mod(now, 86400);
    const hh: i64 = @divTrunc(sec_day, 3600);
    const mm: i64 = @divTrunc(@mod(sec_day, 3600), 60);
    const ss: i64 = @mod(sec_day, 60);
    const days: i64 = @divTrunc(now, 86400);
    const ymd = epochDaysToYmd(days);
    appendFmt(alloc, out, stream, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC\n", .{
        ymd.y, ymd.m, ymd.d,
        @as(u32, @intCast(@max(0, hh))),
        @as(u32, @intCast(@max(0, mm))),
        @as(u32, @intCast(@max(0, ss))),
    });
    return 0;
}

fn epochDaysToYmd(days_since_1970: i64) struct { y: i32, m: u8, d: u8 } {
    const z = days_since_1970 + 719468;
    const era = if (z >= 0) @divTrunc(z, 146097) else @divTrunc(z - 146096, 146097);
    const doe: u32 = @intCast(z - era * 146097);
    const yoe: u32 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    var y: i32 = @intCast(@as(i64, yoe) + era * 400);
    const doy: u32 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u32 = (5 * doy + 2) / 153;
    const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    if (m <= 2) y += 1;
    return .{ .y = y, .m = m, .d = d };
}

fn cmdSleep(sh: *const ShellState, argv: []const []const u8) i32 {
    if (argv.len == 0) return 0;
    const secs = std.fmt.parseFloat(f64, argv[0]) catch 0.0;
    const total_ms: i64 = @intFromFloat(@min(@max(secs * 1000.0, 0.0), 60000.0));
    var elapsed: i64 = 0;
    while (elapsed < total_ms) {
        if (sh.isCanceled()) return 130;
        const step = @min(@as(i64, 25), total_ms - elapsed);
        sleepMs(@intCast(step));
        elapsed += step;
    }
    return 0;
}

fn sleepMs(ms: u32) void {
    if (comptime (!is_windows and !is_wasm)) {
        var req = std.c.timespec{
            .sec = @intCast(ms / 1000),
            .nsec = @intCast(@as(u64, ms % 1000) * 1_000_000),
        };
        _ = sh_c.nanosleep(&req, null);
    }
}

fn cmdSeq(alloc: std.mem.Allocator, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var first: i64 = 1;
    var step: i64 = 1;
    var last: i64 = 1;
    if (argv.len == 1) {
        last = std.fmt.parseInt(i64, argv[0], 10) catch return 1;
    } else if (argv.len == 2) {
        first = std.fmt.parseInt(i64, argv[0], 10) catch return 1;
        last = std.fmt.parseInt(i64, argv[1], 10) catch return 1;
    } else if (argv.len >= 3) {
        first = std.fmt.parseInt(i64, argv[0], 10) catch return 1;
        step = std.fmt.parseInt(i64, argv[1], 10) catch return 1;
        last = std.fmt.parseInt(i64, argv[2], 10) catch return 1;
    } else return 1;
    if (step == 0) return 1;
    var cur = first;
    var count: usize = 0;
    while ((if (step > 0) cur <= last else cur >= last) and count < 100000) : ({
        cur += step;
        count += 1;
    }) {
        appendFmt(alloc, out, stream, "{d}\n", .{cur});
    }
    return 0;
}

// ============================================================================
// Pattern Matching, Globbing, `rg`, `grep`, `find`, `sed`
// ============================================================================

fn globMatch(pat: []const u8, text: []const u8, icase: bool) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;
    while (ti < text.len) {
        if (pi < pat.len and (pat[pi] == '?' or eqChar(pat[pi], text[ti], icase))) {
            pi += 1;
            ti += 1;
        } else if (pi < pat.len and pat[pi] == '*') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while (pi < pat.len and pat[pi] == '*') : (pi += 1) {}
    return pi == pat.len;
}

fn eqChar(a: u8, b: u8, icase: bool) bool {
    return if (icase) std.ascii.toLower(a) == std.ascii.toLower(b) else a == b;
}

/// Lightweight regex/literal line matcher supporting `|`, `^`, `$`, `.`, `*`, `+`, `?`, `[abc]`, `\b`, `\.`, `\s`, `\w`, `\d`.
fn lineMatchesPattern(line: []const u8, raw_pat: []const u8, fixed: bool, icase: bool, word_boundary: bool) bool {
    if (fixed) {
        return findSubstring(line, raw_pat, icase, word_boundary) != null;
    }
    // Split top-level `|` alternations (not escaped `\|`)
    var start: usize = 0;
    var i: usize = 0;
    while (i <= raw_pat.len) : (i += 1) {
        if (i < raw_pat.len and raw_pat[i] == '\\') {
            i += 1;
            continue;
        }
        if (i == raw_pat.len or raw_pat[i] == '|') {
            if (regexMatchAlt(line, raw_pat[start..i], icase, word_boundary)) return true;
            start = i + 1;
        }
    }
    return false;
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn findSubstring(hay: []const u8, needle: []const u8, icase: bool, word_boundary: bool) ?usize {
    if (needle.len == 0) return 0;
    if (hay.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |nc, k| {
            if (!eqChar(hay[i + k], nc, icase)) {
                ok = false;
                break;
            }
        }
        if (ok) {
            if (word_boundary) {
                const left_ok = (i == 0) or !isWordChar(hay[i - 1]);
                const right_ok = (i + needle.len == hay.len) or !isWordChar(hay[i + needle.len]);
                if (!left_ok or !right_ok) continue;
            }
            return i;
        }
    }
    return null;
}

fn regexMatchAlt(line: []const u8, pat: []const u8, icase: bool, word_boundary: bool) bool {
    if (pat.len == 0) return true;
    // Fast path when pattern has no regex metacharacters
    var has_meta = false;
    for (pat) |c| {
        if (c == '^' or c == '$' or c == '.' or c == '*' or c == '+' or c == '?' or c == '[' or c == '\\' or c == '(') {
            has_meta = true;
            break;
        }
    }
    if (!has_meta) return findSubstring(line, pat, icase, word_boundary) != null;

    var p = pat;
    var anchor_start = false;
    if (p.len > 0 and p[0] == '^') {
        anchor_start = true;
        p = p[1..];
    }
    if (anchor_start) {
        return regexMatchHere(line, 0, p, icase, word_boundary);
    }
    var pos: usize = 0;
    while (pos <= line.len) : (pos += 1) {
        if (regexMatchHere(line, pos, p, icase, word_boundary)) {
            if (!word_boundary or pos == 0 or !isWordChar(line[pos - 1])) return true;
        }
    }
    return false;
}

fn regexAtomLen(pat: []const u8) usize {
    if (pat.len == 0) return 0;
    if (pat[0] == '\\' and pat.len >= 2) return 2;
    if (pat[0] == '[') {
        var k: usize = 1;
        if (k < pat.len and pat[k] == ']') k += 1;
        while (k < pat.len and pat[k] != ']') : (k += 1) {}
        return if (k < pat.len) k + 1 else 1;
    }
    return 1;
}

fn regexMatchAtom(ch: u8, atom: []const u8, icase: bool) bool {
    if (atom.len == 1 and atom[0] == '.') return true;
    if (atom.len == 2 and atom[0] == '\\') {
        return switch (atom[1]) {
            'd' => std.ascii.isDigit(ch),
            's' => std.ascii.isWhitespace(ch),
            'w' => isWordChar(ch),
            'D' => !std.ascii.isDigit(ch),
            'S' => !std.ascii.isWhitespace(ch),
            'W' => !isWordChar(ch),
            else => eqChar(ch, atom[1], icase),
        };
    }
    if (atom.len >= 2 and atom[0] == '[' and atom[atom.len - 1] == ']') {
        var inner = atom[1 .. atom.len - 1];
        var neg = false;
        if (inner.len > 0 and inner[0] == '^') {
            neg = true;
            inner = inner[1..];
        }
        var hit = false;
        var k: usize = 0;
        while (k < inner.len) {
            if (k + 2 < inner.len and inner[k + 1] == '-') {
                if ((ch >= inner[k] and ch <= inner[k + 2]) or (icase and std.ascii.toLower(ch) >= std.ascii.toLower(inner[k]) and std.ascii.toLower(ch) <= std.ascii.toLower(inner[k + 2]))) {
                    hit = true;
                    break;
                }
                k += 3;
            } else {
                if (eqChar(ch, inner[k], icase)) {
                    hit = true;
                    break;
                }
                k += 1;
            }
        }
        return if (neg) !hit else hit;
    }
    return eqChar(ch, atom[0], icase);
}

fn regexMatchHere(line: []const u8, pos: usize, pat: []const u8, icase: bool, word_boundary: bool) bool {
    if (pat.len == 0) {
        return !word_boundary or pos == line.len or !isWordChar(line[pos]);
    }
    if (pat.len == 1 and pat[0] == '$') {
        return pos == line.len;
    }
    if (pat.len >= 2 and (pat[0] == '\\' and pat[1] == 'b')) {
        const at_b = (pos == 0) or (pos == line.len) or (isWordChar(line[pos - 1]) != isWordChar(line[pos]));
        if (!at_b) return false;
        return regexMatchHere(line, pos, pat[2..], icase, word_boundary);
    }
    // Strip grouping parens `(...)` trivially without quantifier
    if (pat[0] == '(' or pat[0] == ')') {
        return regexMatchHere(line, pos, pat[1..], icase, word_boundary);
    }
    const alen = regexAtomLen(pat);
    const atom = pat[0..alen];
    if (alen < pat.len) {
        const q = pat[alen];
        if (q == '*' or q == '+' or q == '?') {
            const min_rep: usize = if (q == '+') 1 else 0;
            const max_rep: usize = if (q == '?') 1 else (line.len - pos);
            var matched: usize = 0;
            while (matched < max_rep and pos + matched < line.len and regexMatchAtom(line[pos + matched], atom, icase)) : (matched += 1) {}
            var take = matched;
            while (true) {
                if (take >= min_rep and regexMatchHere(line, pos + take, pat[alen + 1 ..], icase, word_boundary)) return true;
                if (take == min_rep or take == 0) break;
                take -= 1;
            }
            return false;
        }
    }
    if (pos < line.len and regexMatchAtom(line[pos], atom, icase)) {
        return regexMatchHere(line, pos + 1, pat[alen..], icase, word_boundary);
    }
    return false;
}

const SearchOpts = struct {
    pattern: ?[]const u8 = null,
    icase: bool = false,
    fixed: bool = false,
    word: bool = false,
    invert: bool = false,
    line_numbers: bool = true,
    files_with_matches: bool = false,
    files_only_mode: bool = false,
    count_only: bool = false,
    with_filename: ?bool = null,
    no_heading: bool = false,
    hidden: bool = false,
    before_ctx: usize = 0,
    after_ctx: usize = 0,
    max_count: usize = 0,
    glob_filter: ?[]const u8 = null,
    recursive: bool = true,
    vimgrep: bool = false,
    max_columns: usize = 0,
    max_columns_preview: bool = false,
    smart_case: bool = false,
};

fn findMatchColumn1Based(line: []const u8, raw_pat: []const u8, fixed: bool, icase: bool, word_boundary: bool) usize {
    if (fixed) {
        return (findSubstring(line, raw_pat, icase, word_boundary) orelse 0) + 1;
    }
    if (raw_pat.len > 0 and raw_pat[0] == '^') return 1;
    const limit = @min(line.len, 4096);
    var end: usize = 0;
    var found_end: ?usize = null;
    while (end <= limit) : (end += 1) {
        if (word_boundary and end < line.len and isWordChar(line[end])) continue;
        if (lineMatchesPattern(line[0..end], raw_pat, false, icase, word_boundary)) {
            found_end = end;
            break;
        }
    }
    const e = found_end orelse return 1;
    var best_start: usize = 0;
    var s: usize = 0;
    while (s <= e) : (s += 1) {
        if (word_boundary and s > 0 and isWordChar(line[s - 1])) continue;
        if (lineMatchesPattern(line[s..e], raw_pat, false, icase, word_boundary)) {
            best_start = s;
        }
    }
    return best_start + 1;
}

fn shouldSkipDefaultDir(name: []const u8, hidden: bool) bool {
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return true;
    if (std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, ".worktrees"))
    {
        return true;
    }
    if (!hidden and std.mem.startsWith(u8, name, ".")) return true;
    return false;
}

fn isRgExtraValueFlag(flag: []const u8) bool {
    return std.mem.eql(u8, flag, "-t") or std.mem.eql(u8, flag, "--type") or
        std.mem.eql(u8, flag, "-T") or std.mem.eql(u8, flag, "--type-not") or
        std.mem.eql(u8, flag, "--type-add") or
        std.mem.eql(u8, flag, "-j") or std.mem.eql(u8, flag, "--threads") or
        std.mem.eql(u8, flag, "-f") or std.mem.eql(u8, flag, "--file") or
        std.mem.eql(u8, flag, "--ignore-file") or
        std.mem.eql(u8, flag, "--max-filesize") or
        std.mem.eql(u8, flag, "-d") or std.mem.eql(u8, flag, "--max-depth") or
        std.mem.eql(u8, flag, "--sort") or std.mem.eql(u8, flag, "--sortr") or
        std.mem.eql(u8, flag, "--path-separator") or
        std.mem.eql(u8, flag, "--field-match-separator") or
        std.mem.eql(u8, flag, "--field-context-separator") or
        std.mem.eql(u8, flag, "--context-separator") or
        std.mem.eql(u8, flag, "-E") or std.mem.eql(u8, flag, "--encoding") or
        std.mem.eql(u8, flag, "-r") or std.mem.eql(u8, flag, "--replace");
}

fn cmdRg(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var opts = SearchOpts{ .no_heading = true };
    var pos_args = std.ArrayListUnmanaged([]const u8).empty;
    defer pos_args.deinit(alloc);

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            while (i < argv.len) : (i += 1) {
                pos_args.append(alloc, argv[i]) catch {};
            }
            break;
        } else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) {
            appendStr(alloc, out, stream, "ripgrep 14.1.0 (lightning-builtin)\n");
            return 0;
        } else if (std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "--line-number")) {
            opts.line_numbers = true;
        } else if (std.mem.eql(u8, a, "-N") or std.mem.eql(u8, a, "--no-line-number")) {
            opts.line_numbers = false;
        } else if (std.mem.eql(u8, a, "-i") or std.mem.eql(u8, a, "--ignore-case")) {
            opts.icase = true;
            opts.smart_case = false;
        } else if (std.mem.eql(u8, a, "-s") or std.mem.eql(u8, a, "--case-sensitive")) {
            opts.icase = false;
            opts.smart_case = false;
        } else if (std.mem.eql(u8, a, "-S") or std.mem.eql(u8, a, "--smart-case")) {
            opts.smart_case = true;
        } else if (std.mem.eql(u8, a, "-F") or std.mem.eql(u8, a, "--fixed-strings")) {
            opts.fixed = true;
        } else if (std.mem.eql(u8, a, "-w") or std.mem.eql(u8, a, "--word-regexp")) {
            opts.word = true;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--invert-match")) {
            opts.invert = true;
        } else if (std.mem.eql(u8, a, "-l") or std.mem.eql(u8, a, "--files-with-matches")) {
            opts.files_with_matches = true;
        } else if (std.mem.eql(u8, a, "--files")) {
            opts.files_only_mode = true;
        } else if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "--count")) {
            opts.count_only = true;
        } else if (std.mem.eql(u8, a, "--hidden") or std.mem.eql(u8, a, "--no-ignore") or std.mem.eql(u8, a, "-u")) {
            opts.hidden = true;
        } else if (std.mem.eql(u8, a, "--no-heading")) {
            opts.no_heading = true;
        } else if (std.mem.eql(u8, a, "--vimgrep")) {
            opts.vimgrep = true;
            opts.line_numbers = true;
            opts.with_filename = true;
        } else if (std.mem.eql(u8, a, "--max-columns-preview")) {
            opts.max_columns_preview = true;
        } else if (std.mem.eql(u8, a, "-H") or std.mem.eql(u8, a, "--with-filename")) {
            opts.with_filename = true;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--no-filename")) {
            opts.with_filename = false;
        } else if (std.mem.startsWith(u8, a, "--color")) {
            continue;
        } else if ((std.mem.eql(u8, a, "-e") or std.mem.eql(u8, a, "--regexp")) and i + 1 < argv.len) {
            i += 1;
            opts.pattern = argv[i];
        } else if (std.mem.startsWith(u8, a, "--regexp=")) {
            opts.pattern = a["--regexp=".len..];
        } else if ((std.mem.eql(u8, a, "-g") or std.mem.eql(u8, a, "--glob") or std.mem.eql(u8, a, "--iglob")) and i + 1 < argv.len) {
            i += 1;
            opts.glob_filter = argv[i];
        } else if (std.mem.startsWith(u8, a, "--glob=")) {
            opts.glob_filter = a["--glob=".len..];
        } else if (std.mem.startsWith(u8, a, "--iglob=")) {
            opts.glob_filter = a["--iglob=".len..];
        } else if ((std.mem.eql(u8, a, "-M") or std.mem.eql(u8, a, "--max-columns")) and i + 1 < argv.len) {
            i += 1;
            opts.max_columns = std.fmt.parseInt(usize, argv[i], 10) catch 0;
        } else if (std.mem.startsWith(u8, a, "--max-columns=")) {
            opts.max_columns = std.fmt.parseInt(usize, a["--max-columns=".len..], 10) catch 0;
        } else if ((std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--context")) and i + 1 < argv.len) {
            i += 1;
            const c = std.fmt.parseInt(usize, argv[i], 10) catch 2;
            opts.before_ctx = c;
            opts.after_ctx = c;
        } else if (std.mem.startsWith(u8, a, "--context=")) {
            const c = std.fmt.parseInt(usize, a["--context=".len..], 10) catch 2;
            opts.before_ctx = c;
            opts.after_ctx = c;
        } else if ((std.mem.eql(u8, a, "-A") or std.mem.eql(u8, a, "--after-context")) and i + 1 < argv.len) {
            i += 1;
            opts.after_ctx = std.fmt.parseInt(usize, argv[i], 10) catch 2;
        } else if (std.mem.startsWith(u8, a, "--after-context=")) {
            opts.after_ctx = std.fmt.parseInt(usize, a["--after-context=".len..], 10) catch 2;
        } else if ((std.mem.eql(u8, a, "-B") or std.mem.eql(u8, a, "--before-context")) and i + 1 < argv.len) {
            i += 1;
            opts.before_ctx = std.fmt.parseInt(usize, argv[i], 10) catch 2;
        } else if (std.mem.startsWith(u8, a, "--before-context=")) {
            opts.before_ctx = std.fmt.parseInt(usize, a["--before-context=".len..], 10) catch 2;
        } else if ((std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "--max-count")) and i + 1 < argv.len) {
            i += 1;
            opts.max_count = std.fmt.parseInt(usize, argv[i], 10) catch 0;
        } else if (std.mem.startsWith(u8, a, "--max-count=")) {
            opts.max_count = std.fmt.parseInt(usize, a["--max-count=".len..], 10) catch 0;
        } else if (isRgExtraValueFlag(a)) {
            if (i + 1 < argv.len) i += 1;
        } else if (a.len > 2 and a[0] == '-' and a[1] != '-') {
            var ci: usize = 1;
            while (ci < a.len) : (ci += 1) {
                const ch = a[ci];
                switch (ch) {
                    'n' => opts.line_numbers = true,
                    'N' => opts.line_numbers = false,
                    'i' => {
                        opts.icase = true;
                        opts.smart_case = false;
                    },
                    's' => {
                        opts.icase = false;
                        opts.smart_case = false;
                    },
                    'S' => opts.smart_case = true,
                    'F' => opts.fixed = true,
                    'w' => opts.word = true,
                    'v' => opts.invert = true,
                    'l' => opts.files_with_matches = true,
                    'c' => opts.count_only = true,
                    'H' => opts.with_filename = true,
                    'h' => opts.with_filename = false,
                    'u' => opts.hidden = true,
                    'V' => {
                        appendStr(alloc, out, stream, "ripgrep 14.1.0 (lightning-builtin)\n");
                        return 0;
                    },
                    'e', 'g', 'm', 'M', 'A', 'B', 'C', 't', 'T', 'j', 'f', 'd', 'E', 'r' => {
                        const val: []const u8 = if (ci + 1 < a.len)
                            a[ci + 1 ..]
                        else if (i + 1 < argv.len) blk: {
                            i += 1;
                            break :blk argv[i];
                        } else break;
                        switch (ch) {
                            'e' => opts.pattern = val,
                            'g' => opts.glob_filter = val,
                            'm' => opts.max_count = std.fmt.parseInt(usize, val, 10) catch 0,
                            'M' => opts.max_columns = std.fmt.parseInt(usize, val, 10) catch 0,
                            'A' => opts.after_ctx = std.fmt.parseInt(usize, val, 10) catch 2,
                            'B' => opts.before_ctx = std.fmt.parseInt(usize, val, 10) catch 2,
                            'C' => {
                                const c = std.fmt.parseInt(usize, val, 10) catch 2;
                                opts.before_ctx = c;
                                opts.after_ctx = c;
                            },
                            else => {},
                        }
                        break;
                    },
                    else => {},
                }
            }
        } else if (std.mem.startsWith(u8, a, "-") and a.len > 1) {
            // Skip unknown flags cleanly
        } else {
            pos_args.append(alloc, a) catch {};
        }
    }

    var search_paths = std.ArrayListUnmanaged([]const u8).empty;
    defer search_paths.deinit(alloc);

    if (opts.files_only_mode) {
        for (pos_args.items) |pa| search_paths.append(alloc, pa) catch {};
        if (search_paths.items.len == 0) search_paths.append(alloc, ".") catch {};
    } else {
        var pi: usize = 0;
        if (opts.pattern == null) {
            if (pos_args.items.len == 0) {
                appendStr(alloc, err_out, .{}, "rg: missing pattern\n");
                return 2;
            }
            opts.pattern = pos_args.items[0];
            pi = 1;
        }
        if (opts.smart_case and !opts.icase) {
            if (opts.pattern) |pat| {
                var has_upper = false;
                for (pat) |ch| {
                    if (ch >= 'A' and ch <= 'Z') {
                        has_upper = true;
                        break;
                    }
                }
                if (!has_upper) opts.icase = true;
            }
        }
        while (pi < pos_args.items.len) : (pi += 1) search_paths.append(alloc, pos_args.items[pi]) catch {};
        if (search_paths.items.len == 0) {
            if (stdin_bytes.len > 0) {
                const hits = searchBuffer(alloc, &opts, "", stdin_bytes, false, out, stream);
                return if (hits > 0) 0 else 1;
            }
            search_paths.append(alloc, ".") catch {};
        }
    }

    var total_hits: usize = 0;
    for (search_paths.items) |sp| {
        if (sh.isCanceled()) return 130;
        if (std.mem.eql(u8, sp, "-")) {
            total_hits += searchBuffer(alloc, &opts, "-", stdin_bytes, opts.with_filename orelse false, out, stream);
            continue;
        }
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), sp, &pbuf) orelse continue;
        if (fs_util.isDirectoryOnDisk(pz.ptr)) {
            total_hits += searchDirTree(alloc, sh, &opts, pz, sp, true, out, stream, 0);
        } else {
            const show_fn = opts.with_filename orelse (search_paths.items.len > 1);
            total_hits += searchSingleFile(alloc, &opts, pz.ptr, sp, show_fn, out, stream);
        }
    }
    return if (total_hits > 0) 0 else 1;
}

fn cmdGrep(alloc: std.mem.Allocator, sh: *const ShellState, cmd_base: []const u8, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var opts = SearchOpts{
        .line_numbers = false,
        .fixed = std.mem.eql(u8, cmd_base, "fgrep"),
        .recursive = false,
        .hidden = true,
    };
    var pos_args = std.ArrayListUnmanaged([]const u8).empty;
    defer pos_args.deinit(alloc);
    var quiet = false;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-e") and i + 1 < argv.len) {
            i += 1;
            opts.pattern = argv[i];
        } else if (std.mem.eql(u8, a, "-m") and i + 1 < argv.len) {
            i += 1;
            opts.max_count = std.fmt.parseInt(usize, argv[i], 10) catch 0;
        } else if (a.len > 1 and a[0] == '-' and !std.mem.startsWith(u8, a, "--")) {
            for (a[1..]) |ch| switch (ch) {
                'r', 'R' => opts.recursive = true,
                'n' => opts.line_numbers = true,
                'i' => opts.icase = true,
                'v' => opts.invert = true,
                'l' => opts.files_with_matches = true,
                'c' => opts.count_only = true,
                'w' => opts.word = true,
                'F' => opts.fixed = true,
                'E' => opts.fixed = false,
                'q' => quiet = true,
                'h' => opts.with_filename = false,
                'H' => opts.with_filename = true,
                else => {},
            };
        } else if (!std.mem.startsWith(u8, a, "-")) {
            pos_args.append(alloc, a) catch {};
        }
    }

    var pi: usize = 0;
    if (opts.pattern == null) {
        if (pos_args.items.len == 0) {
            appendStr(alloc, err_out, .{}, "grep: missing pattern\n");
            return 2;
        }
        opts.pattern = pos_args.items[0];
        pi = 1;
    }
    const targets = pos_args.items[pi..];
    var hits: usize = 0;
    var dummy_out = std.ArrayListUnmanaged(u8).empty;
    defer dummy_out.deinit(alloc);
    const dest_out = if (quiet) &dummy_out else out;
    const dest_stream: platform.StreamWriter = if (quiet) .{} else stream;

    if (targets.len == 0) {
        if (opts.recursive) {
            var pbuf: [1024]u8 = undefined;
            if (resolvePathZ(sh.cwdSlice(), ".", &pbuf)) |pz| {
                hits += searchDirTree(alloc, sh, &opts, pz, ".", true, dest_out, dest_stream, 0);
            }
        } else {
            hits += searchBuffer(alloc, &opts, "", stdin_bytes, opts.with_filename orelse false, dest_out, dest_stream);
        }
    } else {
        for (targets) |t| {
            var pbuf: [1024]u8 = undefined;
            const pz = resolvePathZ(sh.cwdSlice(), t, &pbuf) orelse continue;
            if (fs_util.isDirectoryOnDisk(pz.ptr)) {
                if (opts.recursive) hits += searchDirTree(alloc, sh, &opts, pz, t, true, dest_out, dest_stream, 0);
            } else {
                const show_fn = opts.with_filename orelse (targets.len > 1);
                hits += searchSingleFile(alloc, &opts, pz.ptr, t, show_fn, dest_out, dest_stream);
            }
        }
    }
    return if (hits > 0) 0 else 1;
}

fn searchDirTree(
    alloc: std.mem.Allocator,
    sh: *const ShellState,
    opts: *const SearchOpts,
    abs_dir_z: []const u8,
    disp_prefix: []const u8,
    show_fn: bool,
    out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
    depth: usize,
) usize {
    if (depth > 20 or sh.isCanceled()) return 0;
    var az: [1024:0]u8 = @splat(0);
    const n = @min(abs_dir_z.len, az.len - 1);
    @memcpy(az[0..n], abs_dir_z[0..n]);
    az[n] = 0;
    const dirp = fs_util.opendir(&az) orelse return 0;
    defer _ = fs_util.closedir(dirp);

    var hits: usize = 0;
    while (fs_util.readdir(dirp)) |ent| {
        if (sh.isCanceled()) break;
        const name = fs_util.direntName(ent);
        if (shouldSkipDefaultDir(name, opts.hidden)) continue;

        var cbuf: [1024]u8 = undefined;
        const cz = bundle.bufPrintZ(&cbuf, "{s}/{s}", .{ abs_dir_z, name }) catch continue;
        var dbuf: [1024]u8 = undefined;
        const dpath = if (std.mem.eql(u8, disp_prefix, "."))
            bundle.bufPrintZ(&dbuf, "{s}", .{name}) catch continue
        else
            bundle.bufPrintZ(&dbuf, "{s}/{s}", .{ disp_prefix, name }) catch continue;

        if (fs_util.isDirectoryOnDisk(cz.ptr)) {
            hits += searchDirTree(alloc, sh, opts, cz, dpath, show_fn, out, stream, depth + 1);
        } else {
            if (opts.glob_filter) |gf| {
                const negated = std.mem.startsWith(u8, gf, "!");
                const pat = if (negated) gf[1..] else gf;
                const matched = globMatch(pat, name, false) or globMatch(pat, dpath, false);
                if (if (negated) matched else !matched) continue;
            }
            if (opts.files_only_mode) {
                appendFmt(alloc, out, stream, "{s}\n", .{dpath});
                hits += 1;
            } else {
                hits += searchSingleFile(alloc, opts, cz.ptr, dpath, opts.with_filename orelse show_fn, out, stream);
            }
        }
    }
    return hits;
}

fn searchSingleFile(
    alloc: std.mem.Allocator,
    opts: *const SearchOpts,
    abs_z: [*:0]const u8,
    disp: []const u8,
    show_fn: bool,
    out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) usize {
    const data = readFileAlloc(alloc, abs_z, 2 * 1024 * 1024) catch return 0;
    defer alloc.free(data);
    if (data.len > 0 and fs_util.isBinaryContent(data[0..@min(data.len, 1024)])) return 0;
    return searchBuffer(alloc, opts, disp, data, show_fn, out, stream);
}

fn searchBuffer(
    alloc: std.mem.Allocator,
    opts: *const SearchOpts,
    disp: []const u8,
    data: []const u8,
    show_fn: bool,
    out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) usize {
    const pat = opts.pattern orelse return 0;
    var lines = splitLinesList(alloc, data) catch return 0;
    defer lines.deinit(alloc);

    var hit_count: usize = 0;
    var last_printed: ?usize = null;

    for (lines.items, 0..) |line, idx| {
        const clean_line = if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
        const m = lineMatchesPattern(clean_line, pat, opts.fixed, opts.icase, opts.word);
        const is_hit = if (opts.invert) !m else m;
        if (!is_hit) continue;

        hit_count += 1;
        if (opts.files_with_matches) {
            appendFmt(alloc, out, stream, "{s}\n", .{disp});
            return 1;
        }
        if (opts.count_only) {
            if (opts.max_count > 0 and hit_count >= opts.max_count) break;
            continue;
        }

        const start_ctx = idx -| opts.before_ctx;
        const end_ctx = @min(lines.items.len - 1, idx + opts.after_ctx);
        if (last_printed != null and start_ctx > last_printed.? + 1 and (opts.before_ctx > 0 or opts.after_ctx > 0)) {
            appendStr(alloc, out, stream, "--\n");
        }
        var k = if (last_printed) |lp| @max(start_ctx, lp + 1) else start_ctx;
        while (k <= end_ctx) : (k += 1) {
            const sep: u8 = if (k == idx) ':' else '-';
            const lstr = if (lines.items[k].len > 0 and lines.items[k][lines.items[k].len - 1] == '\r')
                lines.items[k][0 .. lines.items[k].len - 1]
            else
                lines.items[k];
            const over_max_cols = (opts.max_columns > 0 and lstr.len > opts.max_columns);
            const lstr_out: []const u8 = if (over_max_cols)
                (if (opts.max_columns_preview) lstr[0..opts.max_columns] else "[Omitted long line with matches]")
            else
                lstr;
            const omit_suffix: []const u8 = if (over_max_cols and opts.max_columns_preview) " [... omitted]" else "";

            if (opts.vimgrep) {
                if (k == idx) {
                    const col = findMatchColumn1Based(clean_line, pat, opts.fixed, opts.icase, opts.word);
                    const v_disp = if (disp.len > 0) disp else "-";
                    appendFmt(alloc, out, stream, "{s}:{d}:{d}:{s}{s}\n", .{ v_disp, idx + 1, col, lstr_out, omit_suffix });
                }
            } else if (show_fn and disp.len > 0) {
                if (opts.line_numbers) {
                    appendFmt(alloc, out, stream, "{s}{c}{d}{c}{s}{s}\n", .{ disp, sep, k + 1, sep, lstr_out, omit_suffix });
                } else {
                    appendFmt(alloc, out, stream, "{s}{c}{s}{s}\n", .{ disp, sep, lstr_out, omit_suffix });
                }
            } else {
                if (opts.line_numbers) {
                    appendFmt(alloc, out, stream, "{d}{c}{s}{s}\n", .{ k + 1, sep, lstr_out, omit_suffix });
                } else {
                    appendFmt(alloc, out, stream, "{s}{s}\n", .{ lstr_out, omit_suffix });
                }
            }
            last_printed = k;
        }
        if (opts.max_count > 0 and hit_count >= opts.max_count) break;
    }

    if (opts.count_only and hit_count > 0) {
        if (show_fn and disp.len > 0) {
            appendFmt(alloc, out, stream, "{s}:{d}\n", .{ disp, hit_count });
        } else {
            appendFmt(alloc, out, stream, "{d}\n", .{hit_count});
        }
    }
    return hit_count;
}

const MaxFindPreds = 16;

const FindPredKind = enum {
    name,
    iname,
    path,
    ipath,
    file_type,
};

const FindPred = struct {
    negated: bool = false,
    kind: FindPredKind,
    arg: []const u8,

    fn matches(self: FindPred, disp: []const u8, is_dir: bool) bool {
        const raw = switch (self.kind) {
            .name => globMatch(self.arg, std.fs.path.basename(disp), false),
            .iname => globMatch(self.arg, std.fs.path.basename(disp), true),
            .path => globMatch(self.arg, disp, false),
            .ipath => globMatch(self.arg, disp, true),
            .file_type => if (self.arg.len > 0) switch (self.arg[0]) {
                'd' => is_dir,
                'f' => !is_dir,
                else => true,
            } else true,
        };
        return if (self.negated) !raw else raw;
    }
};

fn cmdFind(alloc: std.mem.Allocator, sh: *ShellState, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var start_paths = std.ArrayListUnmanaged([]const u8).empty;
    defer start_paths.deinit(alloc);
    var preds_buf: [MaxFindPreds]FindPred = undefined;
    var preds_len: usize = 0;
    var pending_not = false;
    var parsing_paths = true;
    var max_depth: usize = 32;
    var min_depth: usize = 0;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (parsing_paths and !std.mem.startsWith(u8, a, "-") and !std.mem.eql(u8, a, "!") and !std.mem.eql(u8, a, "(") and !std.mem.eql(u8, a, ")")) {
            start_paths.append(alloc, a) catch {};
            continue;
        }
        parsing_paths = false;
        if (std.mem.eql(u8, a, "-not") or std.mem.eql(u8, a, "!")) {
            pending_not = !pending_not;
        } else if (std.mem.eql(u8, a, "-a") or std.mem.eql(u8, a, "-and") or std.mem.eql(u8, a, "-print")) {
            pending_not = false;
        } else if (std.mem.eql(u8, a, "-name") and i + 1 < argv.len) {
            i += 1;
            if (preds_len < preds_buf.len) {
                preds_buf[preds_len] = .{ .negated = pending_not, .kind = .name, .arg = argv[i] };
                preds_len += 1;
            }
            pending_not = false;
        } else if (std.mem.eql(u8, a, "-iname") and i + 1 < argv.len) {
            i += 1;
            if (preds_len < preds_buf.len) {
                preds_buf[preds_len] = .{ .negated = pending_not, .kind = .iname, .arg = argv[i] };
                preds_len += 1;
            }
            pending_not = false;
        } else if ((std.mem.eql(u8, a, "-path") or std.mem.eql(u8, a, "-wholename")) and i + 1 < argv.len) {
            i += 1;
            if (preds_len < preds_buf.len) {
                preds_buf[preds_len] = .{ .negated = pending_not, .kind = .path, .arg = argv[i] };
                preds_len += 1;
            }
            pending_not = false;
        } else if ((std.mem.eql(u8, a, "-ipath") or std.mem.eql(u8, a, "-iwholename")) and i + 1 < argv.len) {
            i += 1;
            if (preds_len < preds_buf.len) {
                preds_buf[preds_len] = .{ .negated = pending_not, .kind = .ipath, .arg = argv[i] };
                preds_len += 1;
            }
            pending_not = false;
        } else if (std.mem.eql(u8, a, "-type") and i + 1 < argv.len) {
            i += 1;
            if (argv[i].len > 0 and preds_len < preds_buf.len) {
                preds_buf[preds_len] = .{ .negated = pending_not, .kind = .file_type, .arg = argv[i] };
                preds_len += 1;
            }
            pending_not = false;
        } else if (std.mem.eql(u8, a, "-maxdepth") and i + 1 < argv.len) {
            i += 1;
            max_depth = std.fmt.parseInt(usize, argv[i], 10) catch 32;
            pending_not = false;
        } else if (std.mem.eql(u8, a, "-mindepth") and i + 1 < argv.len) {
            i += 1;
            min_depth = std.fmt.parseInt(usize, argv[i], 10) catch 0;
            pending_not = false;
        } else {
            pending_not = false;
        }
    }
    if (start_paths.items.len == 0) start_paths.append(alloc, ".") catch {};

    const preds = preds_buf[0..preds_len];
    for (start_paths.items) |sp| {
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), sp, &pbuf) orelse continue;
        if (!fs_util.pathExistsOnDisk(pz.ptr)) {
            appendFmt(alloc, err_out, .{}, "find: '{s}': No such file or directory\n", .{sp});
            return 1;
        }
        walkFind(alloc, sh, pz, sp, preds, min_depth, max_depth, 0, out, stream);
    }
    return 0;
}

fn walkFind(
    alloc: std.mem.Allocator,
    sh: *const ShellState,
    abs_z: []const u8,
    disp: []const u8,
    preds: []const FindPred,
    min_depth: usize,
    max_depth: usize,
    depth: usize,
    out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) void {
    if (sh.isCanceled()) return;
    var az: [1024:0]u8 = @splat(0);
    const n = @min(abs_z.len, az.len - 1);
    @memcpy(az[0..n], abs_z[0..n]);
    az[n] = 0;

    const is_dir = fs_util.isDirectoryOnDisk(&az);
    if (depth >= min_depth) {
        var matched = true;
        for (preds) |p| {
            if (!p.matches(disp, is_dir)) {
                matched = false;
                break;
            }
        }
        if (matched) {
            appendStr(alloc, out, stream, disp);
            appendStr(alloc, out, stream, "\n");
        }
    }

    if (!is_dir or depth >= max_depth) return;
    const dirp = fs_util.opendir(&az) orelse return;
    defer _ = fs_util.closedir(dirp);
    while (fs_util.readdir(dirp)) |ent| {
        const name = fs_util.direntName(ent);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        var cbuf: [1024]u8 = undefined;
        const cz = bundle.bufPrintZ(&cbuf, "{s}/{s}", .{ abs_z, name }) catch continue;
        var dbuf: [1024]u8 = undefined;
        const dpath = if (std.mem.endsWith(u8, disp, "/"))
            bundle.bufPrintZ(&dbuf, "{s}{s}", .{ disp, name }) catch continue
        else
            bundle.bufPrintZ(&dbuf, "{s}/{s}", .{ disp, name }) catch continue;
        walkFind(alloc, sh, cz, dpath, preds, min_depth, max_depth, depth + 1, out, stream);
    }
}

fn cmdSed(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, stdin_bytes: []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var quiet = false;
    var in_place = false;
    var exprs = std.ArrayListUnmanaged([]const u8).empty;
    defer exprs.deinit(alloc);
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    defer paths.deinit(alloc);

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-n")) {
            quiet = true;
        } else if (std.mem.eql(u8, a, "-i") or std.mem.startsWith(u8, a, "-i")) {
            in_place = true;
        } else if (std.mem.eql(u8, a, "-e") and i + 1 < argv.len) {
            i += 1;
            exprs.append(alloc, argv[i]) catch {};
        } else if (!std.mem.startsWith(u8, a, "-") or std.mem.eql(u8, a, "-")) {
            if (exprs.items.len == 0) {
                exprs.append(alloc, a) catch {};
            } else {
                paths.append(alloc, a) catch {};
            }
        }
    }

    if (exprs.items.len == 0) return 1;

    if (in_place and paths.items.len > 0) {
        for (paths.items) |p| {
            var pbuf: [1024]u8 = undefined;
            const pz = resolvePathZ(sh.cwdSlice(), p, &pbuf) orelse continue;
            const src = readFileAlloc(alloc, pz.ptr, 8 * 1024 * 1024) catch return 1;
            defer alloc.free(src);
            var res_out = std.ArrayListUnmanaged(u8).empty;
            defer res_out.deinit(alloc);
            applySedScripts(alloc, src, exprs.items, quiet, &res_out, .{});
            if (!fs_util.writeSliceToDiskAtomic(pz.ptr, res_out.items)) return 1;
        }
        return 0;
    }

    const data = collectInputSources(alloc, sh, paths.items, stdin_bytes, err_out) catch return 1;
    defer alloc.free(data);
    applySedScripts(alloc, data, exprs.items, quiet, out, stream);
    return 0;
}

fn applySedScripts(
    alloc: std.mem.Allocator,
    data: []const u8,
    exprs: []const []const u8,
    quiet: bool,
    out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) void {
    var lines = splitLinesList(alloc, data) catch return;
    defer lines.deinit(alloc);

    for (lines.items, 0..) |raw_line, idx| {
        const lnum = idx + 1;
        var cur = alloc.dupe(u8, raw_line) catch continue;
        defer alloc.free(cur);
        var deleted = false;
        var printed = false;

        for (exprs) |full_expr| {
            var e_it = std.mem.splitScalar(u8, full_expr, ';');
            while (e_it.next()) |raw_e| {
                const e = std.mem.trim(u8, raw_e, " \t");
                if (e.len == 0) continue;
                if (std.mem.startsWith(u8, e, "s") and e.len >= 4) {
                    const delim = e[1];
                    const rest = e[2..];
                    if (splitSedSub(rest, delim)) |sub| {
                        const maybe_res = sedSubstitute(alloc, cur, sub.pat, sub.repl, sub.global, sub.icase) catch null;
                        if (maybe_res) |res| {
                            alloc.free(cur);
                            cur = res;
                            if (sub.print_flag) {
                                appendStr(alloc, out, stream, cur);
                                appendStr(alloc, out, stream, "\n");
                                printed = true;
                            }
                        }
                    }
                } else if (parseSedRange(e, lnum, raw_line)) |act| {
                    if (act == 'p') {
                        appendStr(alloc, out, stream, cur);
                        appendStr(alloc, out, stream, "\n");
                        printed = true;
                    } else if (act == 'd') {
                        deleted = true;
                    }
                }
            }
        }
        if (!quiet and !deleted and !printed) {
            appendStr(alloc, out, stream, cur);
            appendStr(alloc, out, stream, "\n");
        }
    }
}

fn splitSedSub(rest: []const u8, delim: u8) ?struct { pat: []const u8, repl: []const u8, global: bool, icase: bool, print_flag: bool } {
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '\\' and i + 1 < rest.len) {
            i += 1;
            continue;
        }
        if (rest[i] == delim) break;
    }
    if (i >= rest.len) return null;
    const pat = rest[0..i];
    i += 1;
    const r_start = i;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '\\' and i + 1 < rest.len) {
            i += 1;
            continue;
        }
        if (rest[i] == delim) break;
    }
    const repl = rest[r_start..i];
    const flags = if (i < rest.len) rest[i + 1 ..] else "";
    return .{
        .pat = pat,
        .repl = repl,
        .global = std.mem.indexOfScalar(u8, flags, 'g') != null,
        .icase = std.mem.indexOfScalar(u8, flags, 'i') != null or std.mem.indexOfScalar(u8, flags, 'I') != null,
        .print_flag = std.mem.indexOfScalar(u8, flags, 'p') != null,
    };
}

fn sedSubstitute(alloc: std.mem.Allocator, line: []const u8, pat: []const u8, repl: []const u8, global: bool, icase: bool) !?[]u8 {
    if (pat.len == 0) return null;
    if (std.mem.eql(u8, pat, "^")) {
        return try std.fmt.allocPrint(alloc, "{s}{s}", .{ repl, line });
    }
    if (std.mem.eql(u8, pat, "$")) {
        return try std.fmt.allocPrint(alloc, "{s}{s}", .{ line, repl });
    }
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    var replaced = false;
    while (pos <= line.len) {
        if (pos + pat.len <= line.len and findSubstring(line[pos..], pat, icase, false) != null) {
            const rel = findSubstring(line[pos..], pat, icase, false).?;
            try out.appendSlice(alloc, line[pos .. pos + rel]);
            try out.appendSlice(alloc, repl);
            pos += rel + pat.len;
            replaced = true;
            if (!global) break;
        } else break;
    }
    if (!replaced) {
        out.deinit(alloc);
        return null;
    }
    try out.appendSlice(alloc, line[pos..]);
    return try out.toOwnedSlice(alloc);
}

fn parseSedRange(e: []const u8, lnum: usize, line: []const u8) ?u8 {
    if (e.len < 2) return null;
    const act = e[e.len - 1];
    if (act != 'p' and act != 'd') return null;
    const addr = e[0 .. e.len - 1];
    if (addr.len >= 2 and addr[0] == '/' and addr[addr.len - 1] == '/') {
        return if (lineMatchesPattern(line, addr[1 .. addr.len - 1], false, false, false)) act else null;
    }
    if (std.mem.indexOfScalar(u8, addr, ',')) |comma| {
        const s = std.fmt.parseInt(usize, addr[0..comma], 10) catch return null;
        const end = std.fmt.parseInt(usize, addr[comma + 1 ..], 10) catch return null;
        return if (lnum >= s and lnum <= end) act else null;
    }
    const exact = std.fmt.parseInt(usize, addr, 10) catch return null;
    return if (lnum == exact) act else null;
}

// ============================================================================
// `tar`, `curl`
// ============================================================================

fn cmdTar(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var extract = false;
    var list = false;
    var file_path: ?[]const u8 = null;
    var dest_dir: []const u8 = ".";
    var strip: u32 = 0;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-C") and i + 1 < argv.len) {
            i += 1;
            dest_dir = argv[i];
        } else if (std.mem.eql(u8, a, "-f") and i + 1 < argv.len) {
            i += 1;
            file_path = argv[i];
        } else if (std.mem.startsWith(u8, a, "--strip-components=")) {
            strip = std.fmt.parseInt(u32, a["--strip-components=".len..], 10) catch 0;
        } else if (std.mem.startsWith(u8, a, "-")) {
            if (std.mem.indexOfScalar(u8, a, 'x') != null) extract = true;
            if (std.mem.indexOfScalar(u8, a, 't') != null) list = true;
            if (std.mem.indexOfScalar(u8, a, 'f') != null and i + 1 < argv.len) {
                i += 1;
                file_path = argv[i];
            }
        } else if (i == 0) {
            if (std.mem.indexOfScalar(u8, a, 'x') != null) extract = true;
            if (std.mem.indexOfScalar(u8, a, 't') != null) list = true;
            if (std.mem.indexOfScalar(u8, a, 'f') != null and i + 1 < argv.len) {
                i += 1;
                file_path = argv[i];
            }
        }
    }
    const fp = file_path orelse {
        appendStr(alloc, err_out, .{}, "tar: missing archive file (-f)\n");
        return 1;
    };
    var pbuf: [1024]u8 = undefined;
    const pz = resolvePathZ(sh.cwdSlice(), fp, &pbuf) orelse return 1;
    if (list) {
        const listed = http_fetch.listTarGzFileAlloc(alloc, pz.ptr) catch {
            appendFmt(alloc, err_out, .{}, "tar: failed listing {s}\n", .{fp});
            return 1;
        };
        defer alloc.free(listed);
        appendStr(alloc, out, stream, listed);
        return 0;
    }
    if (extract) {
        var dbuf: [1024]u8 = undefined;
        const dz = resolvePathZ(sh.cwdSlice(), dest_dir, &dbuf) orelse return 1;
        _ = mkdirRecursiveAbs(dz);
        _ = http_fetch.extractTarGzFile(alloc, pz.ptr, dz.ptr, strip) catch {
            appendFmt(alloc, err_out, .{}, "tar: failed extracting {s}\n", .{fp});
            return 1;
        };
        return 0;
    }
    return 1;
}

fn cmdCurl(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var method: []const u8 = "GET";
    var out_file: ?[]const u8 = null;
    var remote_name = false;
    var fail_on_http = false;
    var head_only = false;
    var body_data: ?[]const u8 = null;
    var url_opt: ?[]const u8 = null;
    var headers = std.ArrayListUnmanaged(http_fetch.HttpHeader).empty;
    defer headers.deinit(alloc);

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if ((std.mem.eql(u8, a, "-X") or std.mem.eql(u8, a, "--request")) and i + 1 < argv.len) {
            i += 1;
            method = argv[i];
        } else if ((std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--output")) and i + 1 < argv.len) {
            i += 1;
            out_file = argv[i];
        } else if (std.mem.eql(u8, a, "-O")) {
            remote_name = true;
        } else if (std.mem.eql(u8, a, "-f") or std.mem.eql(u8, a, "--fail")) {
            fail_on_http = true;
        } else if (std.mem.eql(u8, a, "-I") or std.mem.eql(u8, a, "--head")) {
            head_only = true;
            method = "HEAD";
        } else if ((std.mem.eql(u8, a, "-H") or std.mem.eql(u8, a, "--header")) and i + 1 < argv.len) {
            i += 1;
            if (std.mem.indexOfScalar(u8, argv[i], ':')) |col| {
                headers.append(alloc, .{
                    .name = std.mem.trim(u8, argv[i][0..col], " "),
                    .value = std.mem.trim(u8, argv[i][col + 1 ..], " "),
                }) catch {};
            }
        } else if ((std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "--data") or std.mem.eql(u8, a, "--data-raw")) and i + 1 < argv.len) {
            i += 1;
            body_data = argv[i];
            if (std.mem.eql(u8, method, "GET")) method = "POST";
        } else if (!std.mem.startsWith(u8, a, "-")) {
            url_opt = a;
        }
    }

    const url = url_opt orelse {
        appendStr(alloc, err_out, .{}, "curl: missing URL\n");
        return 3;
    };
    const opts = http_fetch.HttpRequestOptions{
        .method = method,
        .headers = headers.items,
        .body = body_data,
    };

    if (out_file != null or remote_name) {
        const target = out_file orelse std.fs.path.basename(url);
        var pbuf: [1024]u8 = undefined;
        const pz = resolvePathZ(sh.cwdSlice(), target, &pbuf) orelse return 23;
        const code = http_fetch.downloadToFile(url, pz.ptr, opts, .{ .cancel_flag = sh.cancel_flag }) catch {
            appendFmt(alloc, err_out, .{}, "curl: failed downloading {s}\n", .{url});
            return 7;
        };
        if (fail_on_http and code >= 400) return 22;
        return 0;
    }

    var resp = http_fetch.fetchBytesAlloc(alloc, url, opts, .{ .cancel_flag = sh.cancel_flag }) catch {
        appendFmt(alloc, err_out, .{}, "curl: request failed for {s}\n", .{url});
        return 7;
    };
    defer resp.deinit();
    if (head_only) {
        appendFmt(alloc, out, stream, "HTTP/1.1 {d}\r\n\r\n", .{resp.status_code});
    } else {
        appendStr(alloc, out, stream, resp.body);
    }
    if (fail_on_http and resp.status_code >= 400) return 22;
    return 0;
}

// ============================================================================
// Pure-Zig Read-Only `git` (rev-parse, branch, status, log, diff, show)
// ============================================================================

fn cmdGit(alloc: std.mem.Allocator, sh: *const ShellState, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var base_dir: []const u8 = sh.cwdSlice();
    var base_buf: [1024]u8 = undefined;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "-C") and i + 1 < argv.len) {
            i += 1;
            if (resolvePathZ(base_dir, argv[i], &base_buf)) |bz| base_dir = bz;
        } else if (std.mem.eql(u8, argv[i], "--git-dir") and i + 1 < argv.len) {
            i += 1;
        } else if (std.mem.eql(u8, argv[i], "--no-pager")) {
            continue;
        } else break;
    }
    if (i >= argv.len) {
        appendStr(alloc, err_out, .{}, "usage: git [-C <path>] <rev-parse|branch|status|log|diff|show>\n");
        return 1;
    }
    const sub = argv[i];
    const rest = argv[i + 1 ..];

    var root_buf: [1024]u8 = undefined;
    var gdir_buf: [1024]u8 = undefined;
    var cdir_buf: [1024]u8 = undefined;
    const repo = findGitRoot(base_dir, &root_buf, &gdir_buf, &cdir_buf) orelse {
        appendStr(alloc, err_out, .{}, "fatal: not a git repository (or any of the parent directories): .git\n");
        return 128;
    };

    if (std.mem.eql(u8, sub, "rev-parse")) return gitRevParse(alloc, repo.root, repo.git_dir, repo.common_dir, rest, out, err_out, stream);
    if (std.mem.eql(u8, sub, "branch")) return gitBranch(alloc, repo.git_dir, repo.common_dir, rest, out, stream);
    if (std.mem.eql(u8, sub, "status")) return gitStatus(alloc, repo.root, repo.git_dir, repo.common_dir, rest, out, stream);
    if (std.mem.eql(u8, sub, "log")) return gitLog(alloc, repo.git_dir, repo.common_dir, rest, out, stream);
    if (std.mem.eql(u8, sub, "diff")) return gitDiff(alloc, repo.root, repo.git_dir, repo.common_dir, rest, out, stream);
    if (std.mem.eql(u8, sub, "show")) return gitShow(alloc, repo.git_dir, repo.common_dir, rest, out, stream);

    appendFmt(alloc, err_out, .{}, "git: unsupported subcommand '{s}' in mobile read-only mode\n", .{sub});
    return 1;
}

fn resolveGitCommonDir(git_dir: []const u8, cdir_buf: *[1024]u8) []const u8 {
    var cd_path_buf: [1024]u8 = undefined;
    const cd_z = bundle.bufPrintZ(&cd_path_buf, "{s}/commondir", .{git_dir}) catch return git_dir;
    if (readFileAlloc(std.heap.c_allocator, cd_z.ptr, 1024)) |cdata| {
        defer std.heap.c_allocator.free(cdata);
        const tr = std.mem.trim(u8, cdata, " \t\r\n");
        if (tr.len > 0) {
            if (resolvePathZ(git_dir, tr, cdir_buf)) |rz| {
                var rb: [1024]u8 = undefined;
                if (fs_util.realpath(rz.ptr, &rb)) |rp| {
                    const s = std.mem.sliceTo(rp, 0);
                    return bundle.bufPrintZ(cdir_buf, "{s}", .{s}) catch rz;
                }
                return rz;
            }
        }
    } else |_| {}
    return git_dir;
}

fn findGitRoot(start_dir: []const u8, root_buf: *[1024]u8, gdir_buf: *[1024]u8, cdir_buf: *[1024]u8) ?struct { root: []const u8, git_dir: []const u8, common_dir: []const u8 } {
    var cur_nt: [1024:0]u8 = @splat(0);
    const n = @min(start_dir.len, cur_nt.len - 1);
    @memcpy(cur_nt[0..n], start_dir[0..n]);
    cur_nt[n] = 0;
    var real_buf: [1024]u8 = undefined;
    const start_real = if (fs_util.realpath(&cur_nt, &real_buf)) |rp| std.mem.sliceTo(rp, 0) else start_dir;

    var cur_len: usize = @min(start_real.len, root_buf.len - 1);
    @memcpy(root_buf[0..cur_len], start_real[0..cur_len]);

    var depth: usize = 0;
    while (depth < 24) : (depth += 1) {
        const cur = root_buf[0..cur_len];
        const gz = bundle.bufPrintZ(gdir_buf, "{s}/.git", .{cur}) catch return null;
        if (fs_util.isDirectoryOnDisk(gz.ptr)) {
            return .{ .root = cur, .git_dir = gz, .common_dir = gz };
        }
        // Check worktree `.git` file (`gitdir: ...`)
        if (fs_util.pathExistsOnDisk(gz.ptr)) {
            const fdata = readFileAlloc(std.heap.c_allocator, gz.ptr, 2048) catch null;
            if (fdata) |fd_s| {
                defer std.heap.c_allocator.free(fd_s);
                const tr = std.mem.trim(u8, fd_s, " \t\r\n");
                if (std.mem.startsWith(u8, tr, "gitdir:")) {
                    const gd = std.mem.trim(u8, tr["gitdir:".len..], " \t");
                    const resolved = resolvePathZ(cur, gd, gdir_buf) orelse return null;
                    return .{ .root = cur, .git_dir = resolved, .common_dir = resolveGitCommonDir(resolved, cdir_buf) };
                }
            }
        }
        const parent = std.fs.path.dirname(cur) orelse break;
        if (parent.len >= cur_len) break;
        std.mem.copyForwards(u8, root_buf[0..parent.len], parent);
        cur_len = parent.len;
    }
    return null;
}

fn readGitHead(alloc: std.mem.Allocator, git_dir: []const u8, common_dir: []const u8) struct { branch: []u8, oid: [40]u8, has_oid: bool } {
    var out_oid: [40]u8 = @splat('0');
    var hbuf: [1024]u8 = undefined;
    const hz = bundle.bufPrintZ(&hbuf, "{s}/HEAD", .{git_dir}) catch return .{ .branch = alloc.dupe(u8, "HEAD") catch &.{}, .oid = out_oid, .has_oid = false };
    const head_raw = readFileAlloc(alloc, hz.ptr, 1024) catch return .{ .branch = alloc.dupe(u8, "HEAD") catch &.{}, .oid = out_oid, .has_oid = false };
    defer alloc.free(head_raw);
    const tr = std.mem.trim(u8, head_raw, " \t\r\n");

    if (std.mem.startsWith(u8, tr, "ref:")) {
        const ref_path = std.mem.trim(u8, tr["ref:".len..], " \t");
        const branch_name = if (std.mem.startsWith(u8, ref_path, "refs/heads/")) ref_path["refs/heads/".len..] else ref_path;
        var rbuf: [1024]u8 = undefined;
        var oid_buf: [40]u8 = undefined;
        const ok = resolveGitRef(alloc, git_dir, ref_path, &oid_buf, &rbuf) or
            resolveGitRef(alloc, common_dir, ref_path, &oid_buf, &rbuf);
        return .{ .branch = alloc.dupe(u8, branch_name) catch &.{}, .oid = if (ok) oid_buf else out_oid, .has_oid = ok };
    }
    if (tr.len >= 40) {
        @memcpy(&out_oid, tr[0..40]);
        return .{ .branch = alloc.dupe(u8, "HEAD") catch &.{}, .oid = out_oid, .has_oid = true };
    }
    return .{ .branch = alloc.dupe(u8, "HEAD") catch &.{}, .oid = out_oid, .has_oid = false };
}

fn resolveGitRef(alloc: std.mem.Allocator, git_dir: []const u8, ref_path: []const u8, oid_out: *[40]u8, tmp_buf: *[1024]u8) bool {
    const rz = bundle.bufPrintZ(tmp_buf, "{s}/{s}", .{ git_dir, ref_path }) catch return false;
    if (readFileAlloc(alloc, rz.ptr, 256)) |rdata| {
        defer alloc.free(rdata);
        const tr = std.mem.trim(u8, rdata, " \t\r\n");
        if (tr.len >= 40) {
            @memcpy(oid_out, tr[0..40]);
            return true;
        }
    } else |_| {}

    const pz = bundle.bufPrintZ(tmp_buf, "{s}/packed-refs", .{git_dir}) catch return false;
    const pdata = readFileAlloc(alloc, pz.ptr, 1024 * 1024) catch return false;
    defer alloc.free(pdata);
    var it = std.mem.splitScalar(u8, pdata, '\n');
    while (it.next()) |line| {
        if (line.len < 42 or line[0] == '#' or line[0] == '^') continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[41..], " \t\r"), ref_path)) {
            @memcpy(oid_out, line[0..40]);
            return true;
        }
    }
    return false;
}

fn gitRevParse(alloc: std.mem.Allocator, root: []const u8, git_dir: []const u8, common_dir: []const u8, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), err_out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var abbrev = false;
    for (argv) |a| {
        if (std.mem.eql(u8, a, "--is-inside-work-tree")) {
            appendStr(alloc, out, stream, "true\n");
        } else if (std.mem.eql(u8, a, "--show-toplevel")) {
            appendFmt(alloc, out, stream, "{s}\n", .{root});
        } else if (std.mem.eql(u8, a, "--git-dir")) {
            appendFmt(alloc, out, stream, "{s}\n", .{git_dir});
        } else if (std.mem.eql(u8, a, "--abbrev-ref")) {
            abbrev = true;
        } else if (std.mem.eql(u8, a, "HEAD") or std.mem.eql(u8, a, "@")) {
            const h = readGitHead(alloc, git_dir, common_dir);
            defer alloc.free(h.branch);
            if (abbrev) {
                appendFmt(alloc, out, stream, "{s}\n", .{h.branch});
            } else if (h.has_oid) {
                appendFmt(alloc, out, stream, "{s}\n", .{h.oid[0..]});
            } else {
                appendStr(alloc, err_out, .{}, "fatal: ambiguous argument 'HEAD'\n");
                return 128;
            }
        }
    }
    return 0;
}

fn gitBranch(alloc: std.mem.Allocator, git_dir: []const u8, common_dir: []const u8, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    const h = readGitHead(alloc, git_dir, common_dir);
    defer alloc.free(h.branch);
    for (argv) |a| {
        if (std.mem.eql(u8, a, "--show-current")) {
            if (!std.mem.eql(u8, h.branch, "HEAD")) appendFmt(alloc, out, stream, "{s}\n", .{h.branch});
            return 0;
        }
    }
    var hdir_buf: [1024]u8 = undefined;
    const hdir_z = bundle.bufPrintZ(&hdir_buf, "{s}/refs/heads", .{common_dir}) catch return 0;
    var branches = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (branches.items) |b| alloc.free(b);
        branches.deinit(alloc);
    }
    collectGitBranches(alloc, hdir_z, "", &branches);
    if (branches.items.len == 0 and !std.mem.eql(u8, h.branch, "HEAD")) {
        branches.append(alloc, alloc.dupe(u8, h.branch) catch return 0) catch {};
    }
    std.mem.sort([]u8, branches.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    for (branches.items) |b| {
        const cur = std.mem.eql(u8, b, h.branch);
        appendFmt(alloc, out, stream, "{s} {s}\n", .{ if (cur) "*" else " ", b });
    }
    return 0;
}

fn collectGitBranches(alloc: std.mem.Allocator, abs_dir: []const u8, prefix: []const u8, out: *std.ArrayListUnmanaged([]u8)) void {
    var az: [1024:0]u8 = @splat(0);
    const n = @min(abs_dir.len, az.len - 1);
    @memcpy(az[0..n], abs_dir[0..n]);
    az[n] = 0;
    const dirp = fs_util.opendir(&az) orelse return;
    defer _ = fs_util.closedir(dirp);
    while (fs_util.readdir(dirp)) |ent| {
        const name = fs_util.direntName(ent);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        var cbuf: [1024]u8 = undefined;
        const cz = bundle.bufPrintZ(&cbuf, "{s}/{s}", .{ abs_dir, name }) catch continue;
        var rel_buf: [512]u8 = undefined;
        const rel = if (prefix.len == 0)
            std.fmt.bufPrint(&rel_buf, "{s}", .{name}) catch continue
        else
            std.fmt.bufPrint(&rel_buf, "{s}/{s}", .{ prefix, name }) catch continue;
        if (fs_util.isDirectoryOnDisk(cz.ptr)) {
            collectGitBranches(alloc, cz, rel, out);
        } else {
            out.append(alloc, alloc.dupe(u8, rel) catch continue) catch {};
        }
    }
}

const GitIndexEntry = struct {
    size: u32,
    sha1: [20]u8,
    path: []u8,
};

fn parseGitIndex(alloc: std.mem.Allocator, git_dir: []const u8) !std.ArrayListUnmanaged(GitIndexEntry) {
    var list = std.ArrayListUnmanaged(GitIndexEntry).empty;
    errdefer {
        for (list.items) |e| alloc.free(e.path);
        list.deinit(alloc);
    }
    var ibuf: [1024]u8 = undefined;
    const iz = bundle.bufPrintZ(&ibuf, "{s}/index", .{git_dir}) catch return list;
    const bytes = readFileAlloc(alloc, iz.ptr, 16 * 1024 * 1024) catch return list;
    defer alloc.free(bytes);
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "DIRC")) return list;
    const version = std.mem.readInt(u32, bytes[4..8], .big);
    const count = std.mem.readInt(u32, bytes[8..12], .big);

    var pos: usize = 12;
    for (0..count) |_| {
        if (pos + 62 > bytes.len) break;
        const entry_start = pos;
        const fsize = std.mem.readInt(u32, bytes[pos + 36 ..][0..4], .big);
        var sha1: [20]u8 = undefined;
        @memcpy(&sha1, bytes[pos + 40 .. pos + 60]);
        const flags = std.mem.readInt(u16, bytes[pos + 60 ..][0..2], .big);
        pos += 62;
        if (version >= 3 and (flags & 0x4000) != 0) pos += 2;
        const n_end = std.mem.indexOfScalarPos(u8, bytes, pos, 0) orelse break;
        const pslice = bytes[pos..n_end];
        try list.append(alloc, .{
            .size = fsize,
            .sha1 = sha1,
            .path = try alloc.dupe(u8, pslice),
        });
        const rec_len = (n_end - entry_start) + 1;
        const pad_len = (rec_len + 7) & ~@as(usize, 7);
        pos = entry_start + pad_len;
    }
    return list;
}

fn computeGitBlobSha1(data: []const u8) [20]u8 {
    var hdr_buf: [64]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "blob {d}\x00", .{data.len}) catch "blob 0\x00";
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(hdr);
    hasher.update(data);
    var out: [20]u8 = undefined;
    hasher.final(&out);
    return out;
}

const WorkStatus = enum { clean, modified, deleted };

fn gitStatus(alloc: std.mem.Allocator, root: []const u8, git_dir: []const u8, common_dir: []const u8, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var short_fmt = false;
    var show_branch = false;
    for (argv) |a| {
        if (std.mem.eql(u8, a, "--porcelain") or std.mem.eql(u8, a, "-s") or std.mem.eql(u8, a, "--short")) {
            short_fmt = true;
        } else if (std.mem.eql(u8, a, "-sb") or std.mem.eql(u8, a, "-b") or std.mem.eql(u8, a, "--branch")) {
            short_fmt = true;
            show_branch = true;
        }
    }

    const head = readGitHead(alloc, git_dir, common_dir);
    defer alloc.free(head.branch);
    if (show_branch) {
        appendFmt(alloc, out, stream, "## {s}\n", .{head.branch});
    } else if (!short_fmt) {
        appendFmt(alloc, out, stream, "On branch {s}\n", .{head.branch});
    }

    var idx_entries = parseGitIndex(alloc, git_dir) catch return 1;
    defer {
        for (idx_entries.items) |e| alloc.free(e.path);
        idx_entries.deinit(alloc);
    }

    var tracked = std.StringHashMapUnmanaged(GitIndexEntry).empty;
    defer tracked.deinit(alloc);
    var mod_list = std.ArrayListUnmanaged(struct { st: WorkStatus, path: []const u8 }).empty;
    defer mod_list.deinit(alloc);

    for (idx_entries.items) |e| {
        tracked.put(alloc, e.path, e) catch {};
        var pbuf: [1024]u8 = undefined;
        const pz = bundle.bufPrintZ(&pbuf, "{s}/{s}", .{ root, e.path }) catch continue;
        if (!fs_util.pathExistsOnDisk(pz.ptr)) {
            mod_list.append(alloc, .{ .st = .deleted, .path = e.path }) catch {};
            continue;
        }
        const fbytes = readFileAlloc(alloc, pz.ptr, 8 * 1024 * 1024) catch continue;
        defer alloc.free(fbytes);
        const actual = computeGitBlobSha1(fbytes);
        if (!std.mem.eql(u8, &actual, &e.sha1)) {
            mod_list.append(alloc, .{ .st = .modified, .path = e.path }) catch {};
        }
    }

    var untracked = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (untracked.items) |u| alloc.free(u);
        untracked.deinit(alloc);
    }
    collectUntracked(alloc, root, "", &tracked, &untracked, 0);

    for (mod_list.items) |m| {
        const code = if (m.st == .deleted) " D" else " M";
        if (short_fmt) {
            appendFmt(alloc, out, stream, "{s} {s}\n", .{ code, m.path });
        } else {
            appendFmt(alloc, out, stream, "\t{s}:   {s}\n", .{ if (m.st == .deleted) "deleted" else "modified", m.path });
        }
    }
    for (untracked.items) |u| {
        if (short_fmt) {
            appendFmt(alloc, out, stream, "?? {s}\n", .{u});
        } else {
            appendFmt(alloc, out, stream, "\tuntracked: {s}\n", .{u});
        }
    }
    if (!short_fmt and mod_list.items.len == 0 and untracked.items.len == 0) {
        appendStr(alloc, out, stream, "nothing to commit, working tree clean\n");
    }
    return 0;
}

fn collectUntracked(
    alloc: std.mem.Allocator,
    root: []const u8,
    rel_prefix: []const u8,
    tracked: *const std.StringHashMapUnmanaged(GitIndexEntry),
    out: *std.ArrayListUnmanaged([]u8),
    depth: usize,
) void {
    if (depth > 16) return;
    var dbuf: [1024]u8 = undefined;
    const dz = if (rel_prefix.len == 0)
        bundle.bufPrintZ(&dbuf, "{s}", .{root}) catch return
    else
        bundle.bufPrintZ(&dbuf, "{s}/{s}", .{ root, rel_prefix }) catch return;
    const dirp = fs_util.opendir(dz.ptr) orelse return;
    defer _ = fs_util.closedir(dirp);
    while (fs_util.readdir(dirp)) |ent| {
        const name = fs_util.direntName(ent);
        if (shouldSkipDefaultDir(name, false)) continue;
        var rbuf: [1024]u8 = undefined;
        const rel = if (rel_prefix.len == 0)
            std.fmt.bufPrint(&rbuf, "{s}", .{name}) catch continue
        else
            std.fmt.bufPrint(&rbuf, "{s}/{s}", .{ rel_prefix, name }) catch continue;
        var fbuf: [1024]u8 = undefined;
        const fz = bundle.bufPrintZ(&fbuf, "{s}/{s}", .{ dz, name }) catch continue;
        if (fs_util.isDirectoryOnDisk(fz.ptr)) {
            collectUntracked(alloc, root, rel, tracked, out, depth + 1);
        } else if (!tracked.contains(rel)) {
            out.append(alloc, alloc.dupe(u8, rel) catch continue) catch {};
        }
    }
}

fn readGitObjectAlloc(alloc: std.mem.Allocator, git_dir: []const u8, hex40: []const u8) !struct { kind: []u8, body: []u8, raw_buf: []u8 } {
    if (hex40.len < 40) return error.InvalidOid;
    var obuf: [1024]u8 = undefined;
    const oz = bundle.bufPrintZ(&obuf, "{s}/objects/{s}/{s}", .{ git_dir, hex40[0..2], hex40[2..40] }) catch return error.InvalidOid;
    const comp = readFileAlloc(alloc, oz.ptr, 8 * 1024 * 1024) catch return error.MissingObject;
    defer alloc.free(comp);

    var in_r = std.Io.Reader.fixed(comp);
    const win_buf = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(win_buf);
    var decomp = std.compress.flate.Decompress.init(&in_r, .zlib, win_buf);
    const raw = try decomp.reader.allocRemaining(alloc, .limited(8 * 1024 * 1024));
    errdefer alloc.free(raw);

    const nul_pos = std.mem.indexOfScalar(u8, raw, 0) orelse return error.CorruptObject;
    const sp_pos = std.mem.indexOfScalar(u8, raw[0..nul_pos], ' ') orelse nul_pos;
    return .{
        .kind = raw[0..sp_pos],
        .body = raw[nul_pos + 1 ..],
        .raw_buf = raw,
    };
}

fn gitLog(alloc: std.mem.Allocator, git_dir: []const u8, common_dir: []const u8, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var max_n: usize = 10;
    var oneline = false;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--oneline")) {
            oneline = true;
        } else if (std.mem.eql(u8, a, "-n") and i + 1 < argv.len) {
            i += 1;
            max_n = std.fmt.parseInt(usize, argv[i], 10) catch 10;
        } else if (a.len >= 2 and a[0] == '-' and std.ascii.isDigit(a[1])) {
            max_n = std.fmt.parseInt(usize, a[1..], 10) catch 10;
        }
    }

    const h = readGitHead(alloc, git_dir, common_dir);
    defer alloc.free(h.branch);
    if (!h.has_oid) return 1;

    var cur_oid: [40]u8 = h.oid;
    var printed: usize = 0;
    for (0..max_n) |_| {
        const obj = readGitObjectAlloc(alloc, common_dir, &cur_oid) catch break;
        defer alloc.free(obj.raw_buf);
        if (!std.mem.eql(u8, obj.kind, "commit")) break;

        var parent_oid: ?[40]u8 = null;
        var author: []const u8 = "";
        var msg_start: usize = obj.body.len;
        if (std.mem.indexOf(u8, obj.body, "\n\n")) |sep| {
            msg_start = sep + 2;
        }
        var hdr_it = std.mem.splitScalar(u8, obj.body[0..@min(msg_start, obj.body.len)], '\n');
        while (hdr_it.next()) |hl| {
            if (std.mem.startsWith(u8, hl, "parent ") and hl.len >= 47) {
                var p: [40]u8 = undefined;
                @memcpy(&p, hl[7..47]);
                parent_oid = p;
            } else if (std.mem.startsWith(u8, hl, "author ")) {
                author = hl["author ".len..];
            }
        }
        const msg = std.mem.trim(u8, obj.body[msg_start..], "\r\n");
        const first_line = if (std.mem.indexOfScalar(u8, msg, '\n')) |nl| msg[0..nl] else msg;
        if (oneline) {
            appendFmt(alloc, out, stream, "{s} {s}\n", .{ cur_oid[0..7], first_line });
        } else {
            appendFmt(alloc, out, stream, "commit {s}\nAuthor: {s}\n\n    {s}\n\n", .{ cur_oid[0..], author, msg });
        }
        printed += 1;
        if (parent_oid) |po| {
            cur_oid = po;
        } else break;
    }

    if (printed == 0) {
        var rlog_buf: [1024]u8 = undefined;
        var clog_buf: [1024]u8 = undefined;
        const rlog_z = bundle.bufPrintZ(&rlog_buf, "{s}/logs/HEAD", .{git_dir}) catch null;
        const clog_z = bundle.bufPrintZ(&clog_buf, "{s}/logs/HEAD", .{common_dir}) catch null;
        const log_bytes = blk: {
            if (rlog_z) |rz| {
                if (readFileAlloc(alloc, rz.ptr, 8 * 1024 * 1024)) |b| break :blk b else |_| {}
            }
            if (clog_z) |cz| {
                if (readFileAlloc(alloc, cz.ptr, 8 * 1024 * 1024)) |b| break :blk b else |_| {}
            }
            break :blk @as(?[]u8, null);
        };
        if (log_bytes) |lb| {
            defer alloc.free(lb);
            var end: usize = lb.len;
            while (end > 0 and printed < max_n) {
                while (end > 0 and (lb[end - 1] == '\n' or lb[end - 1] == '\r')) : (end -= 1) {}
                if (end == 0) break;
                var start = end;
                while (start > 0 and lb[start - 1] != '\n') : (start -= 1) {}
                const line = std.mem.trim(u8, lb[start..end], "\r");
                end = start;
                if (line.len < 82 or line[40] != ' ') continue;
                const new40 = line[41..81];
                const tab_pos = std.mem.indexOfScalarPos(u8, line, 82, '\t') orelse continue;
                const ident = std.mem.trim(u8, line[82..tab_pos], " ");
                var subj = std.mem.trim(u8, line[tab_pos + 1 ..], " \r");
                inline for (.{ "commit (initial): ", "commit (amend): ", "commit: " }) |pfx| {
                    if (std.mem.startsWith(u8, subj, pfx)) {
                        subj = subj[pfx.len..];
                        break;
                    }
                }
                if (oneline) {
                    appendFmt(alloc, out, stream, "{s} {s}\n", .{ new40[0..7], subj });
                } else {
                    appendFmt(alloc, out, stream, "commit {s}\nAuthor: {s}\n\n    {s}\n\n", .{ new40, ident, subj });
                }
                printed += 1;
            }
        }
    }

    if (printed == 0) {
        if (oneline) {
            appendFmt(alloc, out, stream, "{s} HEAD\n", .{h.oid[0..7]});
        } else {
            appendFmt(alloc, out, stream, "commit {s}\n\n    HEAD\n\n", .{h.oid[0..]});
        }
    }
    return 0;
}

fn gitShow(alloc: std.mem.Allocator, git_dir: []const u8, common_dir: []const u8, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    const h = readGitHead(alloc, git_dir, common_dir);
    defer alloc.free(h.branch);
    var target: []const u8 = if (argv.len > 0 and !std.mem.startsWith(u8, argv[0], "-")) argv[0] else "HEAD";
    var oid: [40]u8 = h.oid;
    if (!std.mem.eql(u8, target, "HEAD") and target.len == 40) {
        @memcpy(&oid, target[0..40]);
    } else if (!h.has_oid) return 1;
    const obj = readGitObjectAlloc(alloc, common_dir, &oid) catch return 1;
    defer alloc.free(obj.raw_buf);
    appendFmt(alloc, out, stream, "{s} {s}\n{s}\n", .{ obj.kind, oid[0..], obj.body });
    return 0;
}

fn gitDiff(alloc: std.mem.Allocator, root: []const u8, git_dir: []const u8, common_dir: []const u8, argv: []const []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) i32 {
    var name_only = false;
    var stat_only = false;
    var filter_path: ?[]const u8 = null;
    for (argv) |a| {
        if (std.mem.eql(u8, a, "--name-only")) {
            name_only = true;
        } else if (std.mem.eql(u8, a, "--stat")) {
            stat_only = true;
        } else if (!std.mem.startsWith(u8, a, "-")) {
            filter_path = a;
        }
    }

    var idx_entries = parseGitIndex(alloc, git_dir) catch return 1;
    defer {
        for (idx_entries.items) |e| alloc.free(e.path);
        idx_entries.deinit(alloc);
    }

    for (idx_entries.items) |e| {
        if (filter_path) |fp| {
            if (!std.mem.eql(u8, e.path, fp) and !std.mem.startsWith(u8, e.path, fp)) continue;
        }
        var pbuf: [1024]u8 = undefined;
        const pz = bundle.bufPrintZ(&pbuf, "{s}/{s}", .{ root, e.path }) catch continue;
        const work_bytes = readFileAlloc(alloc, pz.ptr, 4 * 1024 * 1024) catch &.{};
        defer if (work_bytes.len > 0) alloc.free(work_bytes);

        const actual = computeGitBlobSha1(work_bytes);
        if (std.mem.eql(u8, &actual, &e.sha1)) continue;

        if (name_only) {
            appendFmt(alloc, out, stream, "{s}\n", .{e.path});
            continue;
        }

        const hex_oid = std.fmt.bytesToHex(e.sha1, .lower);
        const old_obj = readGitObjectAlloc(alloc, common_dir, &hex_oid) catch null;
        defer if (old_obj) |o| alloc.free(o.raw_buf);
        const old_bytes: []const u8 = if (old_obj) |o| o.body else "";

        if (stat_only) {
            appendFmt(alloc, out, stream, " {s} | {d}B -> {d}B\n", .{ e.path, old_bytes.len, work_bytes.len });
            continue;
        }
        emitSimpleUnifiedDiff(alloc, e.path, old_bytes, work_bytes, out, stream);
    }
    return 0;
}

fn emitSimpleUnifiedDiff(alloc: std.mem.Allocator, rel_path: []const u8, old_b: []const u8, new_b: []const u8, out: *std.ArrayListUnmanaged(u8), stream: platform.StreamWriter) void {
    var old_lines = splitLinesList(alloc, old_b) catch return;
    defer old_lines.deinit(alloc);
    var new_lines = splitLinesList(alloc, new_b) catch return;
    defer new_lines.deinit(alloc);

    appendFmt(alloc, out, stream, "diff --git a/{s} b/{s}\n--- a/{s}\n+++ b/{s}\n@@ -1,{d} +1,{d} @@\n", .{
        rel_path, rel_path, rel_path, rel_path, old_lines.items.len, new_lines.items.len,
    });
    var prefix: usize = 0;
    while (prefix < old_lines.items.len and prefix < new_lines.items.len and std.mem.eql(u8, old_lines.items[prefix], new_lines.items[prefix])) : (prefix += 1) {
        appendFmt(alloc, out, stream, " {s}\n", .{old_lines.items[prefix]});
    }
    var suffix: usize = 0;
    while (suffix + prefix < old_lines.items.len and suffix + prefix < new_lines.items.len and
        std.mem.eql(u8, old_lines.items[old_lines.items.len - 1 - suffix], new_lines.items[new_lines.items.len - 1 - suffix])) : (suffix += 1)
    {}
    for (old_lines.items[prefix .. old_lines.items.len - suffix]) |ol| {
        appendFmt(alloc, out, stream, "-{s}\n", .{ol});
    }
    for (new_lines.items[prefix .. new_lines.items.len - suffix]) |nl| {
        appendFmt(alloc, out, stream, "+{s}\n", .{nl});
    }
    for (old_lines.items[old_lines.items.len - suffix ..]) |sl| {
        appendFmt(alloc, out, stream, " {s}\n", .{sl});
    }
}

// ============================================================================
// sha256sum / shasum, base64, diff, and awk
// ============================================================================

fn parseDevFdPath(path: []const u8) ?c_int {
    const rest = if (std.mem.startsWith(u8, path, "/dev/fd/"))
        path["/dev/fd/".len..]
    else if (std.mem.startsWith(u8, path, "/proc/self/fd/"))
        path["/proc/self/fd/".len..]
    else
        return null;
    if (rest.len == 0) return null;
    return std.fmt.parseInt(c_int, rest, 10) catch null;
}

fn readOperandBytes(alloc: std.mem.Allocator, sh: *const ShellState, path: []const u8, stdin_bytes: []const u8) ![]u8 {
    if (std.mem.eql(u8, path, "-")) {
        return alloc.dupe(u8, stdin_bytes);
    }
    if (parseDevFdPath(path)) |fd| {
        return readFdLimitedAlloc(alloc, fd, 16 * 1024 * 1024);
    }
    var pbuf: [1024]u8 = undefined;
    const pz = resolvePathZ(sh.cwdSlice(), path, &pbuf) orelse return error.PathTooLong;
    return readFileAlloc(alloc, pz.ptr, 16 * 1024 * 1024);
}

fn hashBytesHex(alloc: std.mem.Allocator, algo_bits: u16, data: []const u8) ![]u8 {
    switch (algo_bits) {
        1 => {
            var d: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
            std.crypto.hash.Sha1.hash(data, &d, .{});
            const hex = std.fmt.bytesToHex(d, .lower);
            return alloc.dupe(u8, &hex);
        },
        512 => {
            var d: [std.crypto.hash.sha2.Sha512.digest_length]u8 = undefined;
            std.crypto.hash.sha2.Sha512.hash(data, &d, .{});
            const hex = std.fmt.bytesToHex(d, .lower);
            return alloc.dupe(u8, &hex);
        },
        else => {
            var d: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &d, .{});
            const hex = std.fmt.bytesToHex(d, .lower);
            return alloc.dupe(u8, &hex);
        },
    }
}

fn cmdShaSum(
    alloc: std.mem.Allocator,
    sh: *const ShellState,
    cmd_base: []const u8,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) i32 {
    var algo_bits: u16 = if (std.mem.eql(u8, cmd_base, "shasum")) 1 else 256;
    var check_mode = false;
    var files = std.ArrayListUnmanaged([]const u8).empty;
    defer files.deinit(alloc);

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "--check")) {
            check_mode = true;
        } else if (std.mem.eql(u8, a, "-a") and i + 1 < argv.len) {
            i += 1;
            const parsed = std.fmt.parseInt(u16, argv[i], 10) catch 256;
            if (parsed == 1 or parsed == 256 or parsed == 512) algo_bits = parsed;
        } else if (std.mem.startsWith(u8, a, "-a") and a.len > 2) {
            const parsed = std.fmt.parseInt(u16, a[2..], 10) catch 256;
            if (parsed == 1 or parsed == 256 or parsed == 512) algo_bits = parsed;
        } else if (std.mem.eql(u8, a, "-b") or std.mem.eql(u8, a, "-t") or
            std.mem.eql(u8, a, "--binary") or std.mem.eql(u8, a, "--text") or
            std.mem.eql(u8, a, "--quiet") or std.mem.eql(u8, a, "--status"))
        {
            // accepted compatibility flags
        } else if (std.mem.eql(u8, a, "--")) {
            i += 1;
            while (i < argv.len) : (i += 1) files.append(alloc, argv[i]) catch {};
            break;
        } else {
            files.append(alloc, a) catch {};
        }
    }

    if (files.items.len == 0) {
        files.append(alloc, "-") catch {};
    }

    var rc: i32 = 0;
    if (check_mode) {
        var failed: usize = 0;
        var checked: usize = 0;
        for (files.items) |manifest_path| {
            const manifest = readOperandBytes(alloc, sh, manifest_path, stdin_bytes) catch {
                appendFmt(alloc, err_out, .{}, "{s}: {s}: No such file or directory\n", .{ cmd_base, manifest_path });
                rc = 1;
                continue;
            };
            defer alloc.free(manifest);
            var lines = std.mem.splitScalar(u8, manifest, '\n');
            while (lines.next()) |raw_line| {
                const line = std.mem.trim(u8, raw_line, "\r");
                if (line.len == 0) continue;
                const sp = std.mem.indexOfAny(u8, line, " \t") orelse continue;
                const expect_hex = line[0..sp];
                var fname = std.mem.trimStart(u8, line[sp..], " \t");
                if (fname.len > 0 and (fname[0] == '*' or fname[0] == ' ')) fname = fname[1..];
                if (fname.len == 0) continue;

                const bits: u16 = switch (expect_hex.len) {
                    40 => 1,
                    128 => 512,
                    else => 256,
                };
                checked += 1;
                const fdata = readOperandBytes(alloc, sh, fname, stdin_bytes) catch {
                    appendFmt(alloc, out, stream, "{s}: FAILED open or read\n", .{fname});
                    failed += 1;
                    continue;
                };
                defer alloc.free(fdata);
                const got_hex = hashBytesHex(alloc, bits, fdata) catch {
                    failed += 1;
                    continue;
                };
                defer alloc.free(got_hex);
                if (std.ascii.eqlIgnoreCase(expect_hex, got_hex)) {
                    appendFmt(alloc, out, stream, "{s}: OK\n", .{fname});
                } else {
                    appendFmt(alloc, out, stream, "{s}: FAILED\n", .{fname});
                    failed += 1;
                }
            }
        }
        if (failed > 0 or checked == 0) rc = 1;
        return rc;
    }

    for (files.items) |fp| {
        const data = readOperandBytes(alloc, sh, fp, stdin_bytes) catch {
            appendFmt(alloc, err_out, .{}, "{s}: {s}: No such file or directory\n", .{ cmd_base, fp });
            rc = 1;
            continue;
        };
        defer alloc.free(data);
        const hex = hashBytesHex(alloc, algo_bits, data) catch return 1;
        defer alloc.free(hex);
        appendFmt(alloc, out, stream, "{s}  {s}\n", .{ hex, fp });
    }
    return rc;
}

fn cmdBase64(
    alloc: std.mem.Allocator,
    sh: *const ShellState,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) i32 {
    var decode_mode = false;
    var wrap_cols: usize = 76;
    var input_path: ?[]const u8 = null;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "-D") or std.mem.eql(u8, a, "--decode")) {
            decode_mode = true;
        } else if ((std.mem.eql(u8, a, "-w") or std.mem.eql(u8, a, "-b") or
            std.mem.eql(u8, a, "--wrap") or std.mem.eql(u8, a, "--break")) and i + 1 < argv.len)
        {
            i += 1;
            wrap_cols = std.fmt.parseInt(usize, argv[i], 10) catch 76;
        } else if (std.mem.startsWith(u8, a, "--wrap=")) {
            wrap_cols = std.fmt.parseInt(usize, a["--wrap=".len..], 10) catch 76;
        } else if (std.mem.startsWith(u8, a, "-w") and a.len > 2) {
            wrap_cols = std.fmt.parseInt(usize, a[2..], 10) catch 76;
        } else if (std.mem.startsWith(u8, a, "-b") and a.len > 2) {
            wrap_cols = std.fmt.parseInt(usize, a[2..], 10) catch 76;
        } else if (std.mem.eql(u8, a, "-i") and i + 1 < argv.len) {
            i += 1;
            input_path = argv[i];
        } else if (std.mem.eql(u8, a, "-")) {
            input_path = "-";
        } else if (!std.mem.startsWith(u8, a, "-")) {
            input_path = a;
        }
    }

    const src = readOperandBytes(alloc, sh, input_path orelse "-", stdin_bytes) catch {
        appendFmt(alloc, err_out, .{}, "base64: {s}: No such file or directory\n", .{input_path orelse "-"});
        return 1;
    };
    defer alloc.free(src);

    if (decode_mode) {
        var filtered = std.ArrayListUnmanaged(u8).empty;
        defer filtered.deinit(alloc);
        for (src) |c| {
            if (c != '\n' and c != '\r' and c != ' ' and c != '\t') {
                filtered.append(alloc, c) catch return 1;
            }
        }
        const dec_max = std.base64.standard.Decoder.calcSizeForSlice(filtered.items) catch {
            appendStr(alloc, err_out, .{}, "base64: invalid input\n");
            return 1;
        };
        const dec_buf = alloc.alloc(u8, dec_max) catch return 1;
        defer alloc.free(dec_buf);
        std.base64.standard.Decoder.decode(dec_buf, filtered.items) catch {
            appendStr(alloc, err_out, .{}, "base64: invalid input\n");
            return 1;
        };
        appendStr(alloc, out, stream, dec_buf[0..dec_max]);
        return 0;
    }

    const enc_len = std.base64.standard.Encoder.calcSize(src.len);
    const enc_buf = alloc.alloc(u8, enc_len) catch return 1;
    defer alloc.free(enc_buf);
    const encoded = std.base64.standard.Encoder.encode(enc_buf, src);
    if (encoded.len == 0) {
        appendStr(alloc, out, stream, "\n");
        return 0;
    }
    if (wrap_cols == 0 or encoded.len <= wrap_cols) {
        appendStr(alloc, out, stream, encoded);
        appendStr(alloc, out, stream, "\n");
    } else {
        var pos: usize = 0;
        while (pos < encoded.len) {
            const end = @min(pos + wrap_cols, encoded.len);
            appendStr(alloc, out, stream, encoded[pos..end]);
            appendStr(alloc, out, stream, "\n");
            pos = end;
        }
    }
    return 0;
}

const DiffLine = struct {
    raw: []const u8,
    key: []const u8,
};

const DiffOpKind = enum { eq, del, ins };
const DiffOp = struct {
    kind: DiffOpKind,
    a_idx: usize,
    b_idx: usize,
};

fn buildDiffLines(alloc: std.mem.Allocator, data: []const u8, ignore_ws: bool) ![]DiffLine {
    var list = std.ArrayListUnmanaged(DiffLine).empty;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line_raw| {
        if (it.peek() == null and line_raw.len == 0) break;
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        const key = if (ignore_ws) std.mem.trim(u8, line, " \t") else line;
        try list.append(alloc, .{ .raw = line, .key = key });
    }
    return list.toOwnedSlice(alloc);
}

fn computeDiffOps(alloc: std.mem.Allocator, a: []const DiffLine, b: []const DiffLine) ![]DiffOp {
    var prefix: usize = 0;
    while (prefix < a.len and prefix < b.len and std.mem.eql(u8, a[prefix].key, b[prefix].key)) : (prefix += 1) {}
    var suffix: usize = 0;
    while (prefix + suffix < a.len and prefix + suffix < b.len and
        std.mem.eql(u8, a[a.len - 1 - suffix].key, b[b.len - 1 - suffix].key)) : (suffix += 1)
    {}

    var ops = std.ArrayListUnmanaged(DiffOp).empty;
    errdefer ops.deinit(alloc);
    for (0..prefix) |idx| {
        try ops.append(alloc, .{ .kind = .eq, .a_idx = idx, .b_idx = idx });
    }

    const a_mid = a[prefix .. a.len - suffix];
    const b_mid = b[prefix .. b.len - suffix];
    if (a_mid.len > 0 or b_mid.len > 0) {
        if (a_mid.len * b_mid.len <= 2_500_000 and a_mid.len > 0 and b_mid.len > 0) {
            const cols = b_mid.len + 1;
            const dp = try alloc.alloc(u32, (a_mid.len + 1) * cols);
            defer alloc.free(dp);
            @memset(dp, 0);
            var i: usize = a_mid.len;
            while (i > 0) {
                i -= 1;
                var j: usize = b_mid.len;
                while (j > 0) {
                    j -= 1;
                    if (std.mem.eql(u8, a_mid[i].key, b_mid[j].key)) {
                        dp[i * cols + j] = dp[(i + 1) * cols + (j + 1)] + 1;
                    } else {
                        const down = dp[(i + 1) * cols + j];
                        const right = dp[i * cols + (j + 1)];
                        dp[i * cols + j] = @max(down, right);
                    }
                }
            }
            var i_cur: usize = 0;
            var j_cur: usize = 0;
            while (i_cur < a_mid.len and j_cur < b_mid.len) {
                if (std.mem.eql(u8, a_mid[i_cur].key, b_mid[j_cur].key)) {
                    try ops.append(alloc, .{ .kind = .eq, .a_idx = prefix + i_cur, .b_idx = prefix + j_cur });
                    i_cur += 1;
                    j_cur += 1;
                } else if (dp[(i_cur + 1) * cols + j_cur] >= dp[i_cur * cols + (j_cur + 1)]) {
                    try ops.append(alloc, .{ .kind = .del, .a_idx = prefix + i_cur, .b_idx = prefix + j_cur });
                    i_cur += 1;
                } else {
                    try ops.append(alloc, .{ .kind = .ins, .a_idx = prefix + i_cur, .b_idx = prefix + j_cur });
                    j_cur += 1;
                }
            }
            while (i_cur < a_mid.len) : (i_cur += 1) {
                try ops.append(alloc, .{ .kind = .del, .a_idx = prefix + i_cur, .b_idx = prefix + j_cur });
            }
            while (j_cur < b_mid.len) : (j_cur += 1) {
                try ops.append(alloc, .{ .kind = .ins, .a_idx = prefix + i_cur, .b_idx = prefix + j_cur });
            }
        } else {
            for (0..a_mid.len) |idx| {
                try ops.append(alloc, .{ .kind = .del, .a_idx = prefix + idx, .b_idx = prefix });
            }
            for (0..b_mid.len) |idx| {
                try ops.append(alloc, .{ .kind = .ins, .a_idx = a.len - suffix, .b_idx = prefix + idx });
            }
        }
    }

    for (0..suffix) |k| {
        try ops.append(alloc, .{
            .kind = .eq,
            .a_idx = a.len - suffix + k,
            .b_idx = b.len - suffix + k,
        });
    }
    return ops.toOwnedSlice(alloc);
}

fn emitDiffFiles(
    alloc: std.mem.Allocator,
    label_a: []const u8,
    label_b: []const u8,
    bytes_a: []const u8,
    bytes_b: []const u8,
    unified: bool,
    context_lines: usize,
    brief: bool,
    ignore_ws: bool,
    out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) i32 {
    const a_lines = buildDiffLines(alloc, bytes_a, ignore_ws) catch return 2;
    defer alloc.free(a_lines);
    const b_lines = buildDiffLines(alloc, bytes_b, ignore_ws) catch return 2;
    defer alloc.free(b_lines);

    const ops = computeDiffOps(alloc, a_lines, b_lines) catch return 2;
    defer alloc.free(ops);

    var any_diff = false;
    for (ops) |op| {
        if (op.kind != .eq) {
            any_diff = true;
            break;
        }
    }
    if (!any_diff) return 0;
    if (brief) {
        appendFmt(alloc, out, stream, "Files {s} and {s} differ\n", .{ label_a, label_b });
        return 1;
    }

    if (unified) {
        appendFmt(alloc, out, stream, "--- {s}\n+++ {s}\n", .{ label_a, label_b });
        var idx: usize = 0;
        while (idx < ops.len) {
            if (ops[idx].kind == .eq) {
                idx += 1;
                continue;
            }
            const h_start = if (idx > context_lines) idx - context_lines else 0;
            var h_end = idx;
            while (h_end < ops.len) {
                if (ops[h_end].kind != .eq) {
                    h_end += 1;
                    continue;
                }
                var look = h_end;
                while (look < ops.len and ops[look].kind == .eq and look - h_end <= context_lines * 2) : (look += 1) {}
                if (look < ops.len and ops[look].kind != .eq) {
                    h_end = look;
                } else {
                    break;
                }
            }
            const h_tail = @min(ops.len, h_end + context_lines);
            var a_start: usize = ops[h_start].a_idx + 1;
            var b_start: usize = ops[h_start].b_idx + 1;
            var a_cnt: usize = 0;
            var b_cnt: usize = 0;
            for (ops[h_start..h_tail]) |op| {
                switch (op.kind) {
                    .eq => {
                        a_cnt += 1;
                        b_cnt += 1;
                    },
                    .del => a_cnt += 1,
                    .ins => b_cnt += 1,
                }
            }
            if (a_cnt == 0) a_start = ops[h_start].a_idx;
            if (b_cnt == 0) b_start = ops[h_start].b_idx;
            appendFmt(alloc, out, stream, "@@ -{d},{d} +{d},{d} @@\n", .{ a_start, a_cnt, b_start, b_cnt });
            for (ops[h_start..h_tail]) |op| {
                switch (op.kind) {
                    .eq => appendFmt(alloc, out, stream, " {s}\n", .{a_lines[op.a_idx].raw}),
                    .del => appendFmt(alloc, out, stream, "-{s}\n", .{a_lines[op.a_idx].raw}),
                    .ins => appendFmt(alloc, out, stream, "+{s}\n", .{b_lines[op.b_idx].raw}),
                }
            }
            idx = h_tail;
        }
    } else {
        var idx: usize = 0;
        while (idx < ops.len) {
            if (ops[idx].kind == .eq) {
                idx += 1;
                continue;
            }
            const a0 = ops[idx].a_idx;
            const b0 = ops[idx].b_idx;
            var del_cnt: usize = 0;
            var ins_cnt: usize = 0;
            while (idx < ops.len and ops[idx].kind != .eq) : (idx += 1) {
                if (ops[idx].kind == .del) del_cnt += 1 else ins_cnt += 1;
            }
            if (del_cnt > 0 and ins_cnt > 0) {
                appendFmt(alloc, out, stream, "{d}", .{a0 + 1});
                if (del_cnt > 1) appendFmt(alloc, out, stream, ",{d}", .{a0 + del_cnt});
                appendFmt(alloc, out, stream, "c{d}", .{b0 + 1});
                if (ins_cnt > 1) appendFmt(alloc, out, stream, ",{d}", .{b0 + ins_cnt});
                appendStr(alloc, out, stream, "\n");
                for (a0..a0 + del_cnt) |ai| appendFmt(alloc, out, stream, "< {s}\n", .{a_lines[ai].raw});
                appendStr(alloc, out, stream, "---\n");
                for (b0..b0 + ins_cnt) |bi| appendFmt(alloc, out, stream, "> {s}\n", .{b_lines[bi].raw});
            } else if (del_cnt > 0) {
                appendFmt(alloc, out, stream, "{d}", .{a0 + 1});
                if (del_cnt > 1) appendFmt(alloc, out, stream, ",{d}", .{a0 + del_cnt});
                appendFmt(alloc, out, stream, "d{d}\n", .{b0});
                for (a0..a0 + del_cnt) |ai| appendFmt(alloc, out, stream, "< {s}\n", .{a_lines[ai].raw});
            } else {
                appendFmt(alloc, out, stream, "{d}a{d}", .{ a0, b0 + 1 });
                if (ins_cnt > 1) appendFmt(alloc, out, stream, ",{d}", .{b0 + ins_cnt});
                appendStr(alloc, out, stream, "\n");
                for (b0..b0 + ins_cnt) |bi| appendFmt(alloc, out, stream, "> {s}\n", .{b_lines[bi].raw});
            }
        }
    }
    return 1;
}

fn listSortedDirNames(alloc: std.mem.Allocator, abs_z: [*:0]const u8) !std.ArrayListUnmanaged([]u8) {
    var names = std.ArrayListUnmanaged([]u8).empty;
    errdefer {
        for (names.items) |nm| alloc.free(nm);
        names.deinit(alloc);
    }
    const dirp = fs_util.opendir(abs_z) orelse return names;
    defer _ = fs_util.closedir(dirp);
    while (fs_util.readdir(dirp)) |ent| {
        const nm = fs_util.direntName(ent);
        if (std.mem.eql(u8, nm, ".") or std.mem.eql(u8, nm, "..")) continue;
        try names.append(alloc, try alloc.dupe(u8, nm));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn less(_: void, lhs: []u8, rhs: []u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.less);
    return names;
}

fn diffDirRecursive(
    alloc: std.mem.Allocator,
    sh: *const ShellState,
    path_a: []const u8,
    path_b: []const u8,
    unified: bool,
    ctx_lines: usize,
    brief: bool,
    ignore_ws: bool,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
    depth: usize,
) i32 {
    if (depth > 20 or sh.isCanceled()) return 2;
    var pbuf_a: [1024]u8 = undefined;
    var pbuf_b: [1024]u8 = undefined;
    const pza = resolvePathZ(sh.cwdSlice(), path_a, &pbuf_a) orelse return 2;
    const pzb = resolvePathZ(sh.cwdSlice(), path_b, &pbuf_b) orelse return 2;

    var names_a = listSortedDirNames(alloc, pza.ptr) catch return 2;
    defer {
        for (names_a.items) |nm| alloc.free(nm);
        names_a.deinit(alloc);
    }
    var names_b = listSortedDirNames(alloc, pzb.ptr) catch return 2;
    defer {
        for (names_b.items) |nm| alloc.free(nm);
        names_b.deinit(alloc);
    }

    var ia: usize = 0;
    var ib: usize = 0;
    var rc: i32 = 0;
    while (ia < names_a.items.len or ib < names_b.items.len) {
        const ord: std.math.Order = if (ia >= names_a.items.len)
            .gt
        else if (ib >= names_b.items.len)
            .lt
        else
            std.mem.order(u8, names_a.items[ia], names_b.items[ib]);

        switch (ord) {
            .lt => {
                appendFmt(alloc, out, stream, "Only in {s}: {s}\n", .{ path_a, names_a.items[ia] });
                rc = @max(rc, 1);
                ia += 1;
            },
            .gt => {
                appendFmt(alloc, out, stream, "Only in {s}: {s}\n", .{ path_b, names_b.items[ib] });
                rc = @max(rc, 1);
                ib += 1;
            },
            .eq => {
                const sub_a = std.fmt.allocPrint(alloc, "{s}/{s}", .{ path_a, names_a.items[ia] }) catch return 2;
                defer alloc.free(sub_a);
                const sub_b = std.fmt.allocPrint(alloc, "{s}/{s}", .{ path_b, names_b.items[ib] }) catch return 2;
                defer alloc.free(sub_b);
                var rz_a: [1024]u8 = undefined;
                var rz_b: [1024]u8 = undefined;
                const az = resolvePathZ(sh.cwdSlice(), sub_a, &rz_a) orelse return 2;
                const bz = resolvePathZ(sh.cwdSlice(), sub_b, &rz_b) orelse return 2;
                const da = fs_util.isDirectoryOnDisk(az.ptr);
                const db = fs_util.isDirectoryOnDisk(bz.ptr);
                if (da and db) {
                    const sub_rc = diffDirRecursive(alloc, sh, sub_a, sub_b, unified, ctx_lines, brief, ignore_ws, out, err_out, stream, depth + 1);
                    if (sub_rc > rc) rc = sub_rc;
                } else if (da != db) {
                    appendFmt(alloc, out, stream, "File {s} is a {s} while file {s} is a {s}\n", .{
                        sub_a, if (da) "directory" else "regular file",
                        sub_b, if (db) "directory" else "regular file",
                    });
                    rc = @max(rc, 1);
                } else {
                    const ba = readFileAlloc(alloc, az.ptr, 16 * 1024 * 1024) catch {
                        appendFmt(alloc, err_out, .{}, "diff: {s}: read failed\n", .{sub_a});
                        return 2;
                    };
                    defer alloc.free(ba);
                    const bb = readFileAlloc(alloc, bz.ptr, 16 * 1024 * 1024) catch {
                        appendFmt(alloc, err_out, .{}, "diff: {s}: read failed\n", .{sub_b});
                        return 2;
                    };
                    defer alloc.free(bb);
                    const frc = emitDiffFiles(alloc, sub_a, sub_b, ba, bb, unified, ctx_lines, brief, ignore_ws, out, stream);
                    if (frc > rc) rc = frc;
                }
                ia += 1;
                ib += 1;
            },
        }
    }
    return rc;
}

fn cmdDiff(
    alloc: std.mem.Allocator,
    sh: *const ShellState,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) i32 {
    var unified = false;
    var ctx_lines: usize = 3;
    var brief = false;
    var recursive = false;
    var ignore_ws = false;
    var paths: [2][]const u8 = undefined;
    var path_count: usize = 0;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            while (i < argv.len and path_count < 2) : (i += 1) {
                paths[path_count] = argv[i];
                path_count += 1;
            }
            break;
        } else if (std.mem.eql(u8, a, "--unified")) {
            unified = true;
        } else if (std.mem.eql(u8, a, "--brief")) {
            brief = true;
        } else if (std.mem.eql(u8, a, "--recursive")) {
            recursive = true;
        } else if (std.mem.eql(u8, a, "-U") and i + 1 < argv.len) {
            unified = true;
            i += 1;
            ctx_lines = std.fmt.parseInt(usize, argv[i], 10) catch 3;
        } else if (std.mem.startsWith(u8, a, "-U") and a.len > 2) {
            unified = true;
            ctx_lines = std.fmt.parseInt(usize, a[2..], 10) catch 3;
        } else if (a.len > 1 and a[0] == '-' and !std.mem.startsWith(u8, a, "--")) {
            for (a[1..]) |c| switch (c) {
                'u', 'c' => unified = true,
                'q' => brief = true,
                'r' => recursive = true,
                'w', 'b' => ignore_ws = true,
                else => {},
            };
        } else {
            if (path_count < 2) {
                paths[path_count] = a;
                path_count += 1;
            }
        }
    }

    if (path_count < 2) {
        appendStr(alloc, err_out, .{}, "diff: missing operand\n");
        return 2;
    }

    var pbuf_a: [1024]u8 = undefined;
    var pbuf_b: [1024]u8 = undefined;
    const is_dir_a = if (!std.mem.eql(u8, paths[0], "-") and parseDevFdPath(paths[0]) == null) blk: {
        const pza = resolvePathZ(sh.cwdSlice(), paths[0], &pbuf_a) orelse break :blk false;
        break :blk fs_util.isDirectoryOnDisk(pza.ptr);
    } else false;
    const is_dir_b = if (!std.mem.eql(u8, paths[1], "-") and parseDevFdPath(paths[1]) == null) blk: {
        const pzb = resolvePathZ(sh.cwdSlice(), paths[1], &pbuf_b) orelse break :blk false;
        break :blk fs_util.isDirectoryOnDisk(pzb.ptr);
    } else false;

    if (recursive and is_dir_a and is_dir_b) {
        return diffDirRecursive(alloc, sh, paths[0], paths[1], unified, ctx_lines, brief, ignore_ws, out, err_out, stream, 0);
    }

    const bytes_a = readOperandBytes(alloc, sh, paths[0], stdin_bytes) catch {
        appendFmt(alloc, err_out, .{}, "diff: {s}: No such file or directory\n", .{paths[0]});
        return 2;
    };
    defer alloc.free(bytes_a);
    const bytes_b = readOperandBytes(alloc, sh, paths[1], stdin_bytes) catch {
        appendFmt(alloc, err_out, .{}, "diff: {s}: No such file or directory\n", .{paths[1]});
        return 2;
    };
    defer alloc.free(bytes_b);

    return emitDiffFiles(alloc, paths[0], paths[1], bytes_a, bytes_b, unified, ctx_lines, brief, ignore_ws, out, stream);
}

// ============================================================================
// Built-in awk Implementation
// ============================================================================

const AwkTokKind = enum {
    eof,
    ident,
    number,
    string,
    regex,
    dollar,
    lbrace,
    rbrace,
    lparen,
    rparen,
    lbrack,
    rbrack,
    semi,
    newline,
    comma,
    question,
    colon,
    assign,
    plus_assign,
    minus_assign,
    mul_assign,
    div_assign,
    mod_assign,
    inc,
    dec,
    or_or,
    and_and,
    eq_eq,
    ne_eq,
    lt,
    le,
    gt,
    ge,
    tilde,
    not_tilde,
    bang,
    plus,
    minus,
    star,
    slash,
    percent,
    kw_begin,
    kw_end,
    kw_if,
    kw_else,
    kw_while,
    kw_for,
    kw_in,
    kw_print,
    kw_printf,
    kw_next,
    kw_break,
    kw_continue,
    kw_exit,
    kw_delete,
};

const AwkTok = struct {
    kind: AwkTokKind,
    text: []const u8,
};

const AwkVal = struct {
    str: []const u8 = "",
    num: f64 = 0,
    is_num: bool = false,
};

const AwkFlow = enum { none, next_rec, break_loop, cont_loop, exit_prog };

const AwkRule = struct {
    kind: enum { begin, end, record },
    pat_start: usize,
    pat_end: usize,
    body_start: usize,
    body_end: usize,
    has_body: bool,
};

fn awkUnescapeString(arena: std.mem.Allocator, raw: []const u8) []const u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            switch (raw[i]) {
                'n' => buf.append(arena, '\n') catch {},
                't' => buf.append(arena, '\t') catch {},
                'r' => buf.append(arena, '\r') catch {},
                '\\' => buf.append(arena, '\\') catch {},
                '"' => buf.append(arena, '"') catch {},
                else => buf.append(arena, raw[i]) catch {},
            }
        } else {
            buf.append(arena, raw[i]) catch {};
        }
    }
    return buf.toOwnedSlice(arena) catch "";
}

fn awkLexProgram(arena: std.mem.Allocator, src: []const u8) ![]AwkTok {
    var toks = std.ArrayListUnmanaged(AwkTok).empty;
    var i: usize = 0;
    var prev_val = false;
    while (i < src.len) {
        const c = src[i];
        if (c == ' ' or c == '\t' or c == '\r') {
            i += 1;
            continue;
        }
        if (c == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
            i += 2;
            continue;
        }
        if (c == '#') {
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '\n') {
            try toks.append(arena, .{ .kind = .newline, .text = src[i .. i + 1] });
            i += 1;
            prev_val = false;
            continue;
        }
        if (c == '"') {
            i += 1;
            const start = i;
            while (i < src.len and src[i] != '"') {
                if (src[i] == '\\' and i + 1 < src.len) i += 1;
                i += 1;
            }
            const unesc = awkUnescapeString(arena, src[start..i]);
            if (i < src.len and src[i] == '"') i += 1;
            try toks.append(arena, .{ .kind = .string, .text = unesc });
            prev_val = true;
            continue;
        }
        if (c == '/' and !prev_val) {
            i += 1;
            const start = i;
            while (i < src.len and src[i] != '/') {
                if (src[i] == '\\' and i + 1 < src.len) i += 1;
                i += 1;
            }
            const pat = src[start..i];
            if (i < src.len and src[i] == '/') i += 1;
            try toks.append(arena, .{ .kind = .regex, .text = pat });
            prev_val = true;
            continue;
        }
        if (std.ascii.isDigit(c) or (c == '.' and i + 1 < src.len and std.ascii.isDigit(src[i + 1]))) {
            const start = i;
            while (i < src.len and (std.ascii.isDigit(src[i]) or src[i] == '.')) : (i += 1) {}
            if (i < src.len and (src[i] == 'e' or src[i] == 'E')) {
                i += 1;
                if (i < src.len and (src[i] == '+' or src[i] == '-')) i += 1;
                while (i < src.len and std.ascii.isDigit(src[i])) : (i += 1) {}
            }
            try toks.append(arena, .{ .kind = .number, .text = src[start..i] });
            prev_val = true;
            continue;
        }
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) : (i += 1) {}
            const word = src[start..i];
            const k: AwkTokKind = if (std.mem.eql(u8, word, "BEGIN"))
                .kw_begin
            else if (std.mem.eql(u8, word, "END"))
                .kw_end
            else if (std.mem.eql(u8, word, "if"))
                .kw_if
            else if (std.mem.eql(u8, word, "else"))
                .kw_else
            else if (std.mem.eql(u8, word, "while"))
                .kw_while
            else if (std.mem.eql(u8, word, "for"))
                .kw_for
            else if (std.mem.eql(u8, word, "in"))
                .kw_in
            else if (std.mem.eql(u8, word, "print"))
                .kw_print
            else if (std.mem.eql(u8, word, "printf"))
                .kw_printf
            else if (std.mem.eql(u8, word, "next"))
                .kw_next
            else if (std.mem.eql(u8, word, "break"))
                .kw_break
            else if (std.mem.eql(u8, word, "continue"))
                .kw_continue
            else if (std.mem.eql(u8, word, "exit"))
                .kw_exit
            else if (std.mem.eql(u8, word, "delete"))
                .kw_delete
            else
                .ident;
            try toks.append(arena, .{ .kind = k, .text = word });
            prev_val = (k == .ident);
            continue;
        }

        const two = if (i + 1 < src.len) src[i .. i + 2] else "";
        if (std.mem.eql(u8, two, "++")) {
            try toks.append(arena, .{ .kind = .inc, .text = two });
            i += 2;
            prev_val = true;
            continue;
        } else if (std.mem.eql(u8, two, "--")) {
            try toks.append(arena, .{ .kind = .dec, .text = two });
            i += 2;
            prev_val = true;
            continue;
        } else if (std.mem.eql(u8, two, "||")) {
            try toks.append(arena, .{ .kind = .or_or, .text = two });
            i += 2;
            prev_val = false;
            continue;
        } else if (std.mem.eql(u8, two, "&&")) {
            try toks.append(arena, .{ .kind = .and_and, .text = two });
            i += 2;
            prev_val = false;
            continue;
        } else if (std.mem.eql(u8, two, "==")) {
            try toks.append(arena, .{ .kind = .eq_eq, .text = two });
            i += 2;
            prev_val = false;
            continue;
        } else if (std.mem.eql(u8, two, "!=")) {
            try toks.append(arena, .{ .kind = .ne_eq, .text = two });
            i += 2;
            prev_val = false;
            continue;
        } else if (std.mem.eql(u8, two, "<=")) {
            try toks.append(arena, .{ .kind = .le, .text = two });
            i += 2;
            prev_val = false;
            continue;
        } else if (std.mem.eql(u8, two, ">=")) {
            try toks.append(arena, .{ .kind = .ge, .text = two });
            i += 2;
            prev_val = false;
            continue;
        } else if (std.mem.eql(u8, two, "!~")) {
            try toks.append(arena, .{ .kind = .not_tilde, .text = two });
            i += 2;
            prev_val = false;
            continue;
        } else if (std.mem.eql(u8, two, "+=")) {
            try toks.append(arena, .{ .kind = .plus_assign, .text = two });
            i += 2;
            prev_val = false;
            continue;
        } else if (std.mem.eql(u8, two, "-=")) {
            try toks.append(arena, .{ .kind = .minus_assign, .text = two });
            i += 2;
            prev_val = false;
            continue;
        } else if (std.mem.eql(u8, two, "*=")) {
            try toks.append(arena, .{ .kind = .mul_assign, .text = two });
            i += 2;
            prev_val = false;
            continue;
        } else if (std.mem.eql(u8, two, "/=")) {
            try toks.append(arena, .{ .kind = .div_assign, .text = two });
            i += 2;
            prev_val = false;
            continue;
        } else if (std.mem.eql(u8, two, "%=")) {
            try toks.append(arena, .{ .kind = .mod_assign, .text = two });
            i += 2;
            prev_val = false;
            continue;
        }

        const k: AwkTokKind = switch (c) {
            '$' => .dollar,
            '{' => .lbrace,
            '}' => .rbrace,
            '(' => .lparen,
            ')' => .rparen,
            '[' => .lbrack,
            ']' => .rbrack,
            ';' => .semi,
            ',' => .comma,
            '?' => .question,
            ':' => .colon,
            '=' => .assign,
            '<' => .lt,
            '>' => .gt,
            '~' => .tilde,
            '!' => .bang,
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => .slash,
            '%' => .percent,
            else => {
                i += 1;
                continue;
            },
        };
        try toks.append(arena, .{ .kind = k, .text = src[i .. i + 1] });
        i += 1;
        prev_val = (k == .rparen or k == .rbrack);
    }
    try toks.append(arena, .{ .kind = .eof, .text = "" });
    return toks.toOwnedSlice(arena);
}

const AwkVm = struct {
    arena: std.mem.Allocator,
    toks: []const AwkTok,
    pos: usize = 0,
    vars: std.StringHashMapUnmanaged(AwkVal) = .{},
    arrays: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(AwkVal)) = .{},
    record: []const u8 = "",
    fields: std.ArrayListUnmanaged([]const u8) = .empty,
    fs: []const u8 = " ",
    ofs: []const u8 = " ",
    ors: []const u8 = "\n",
    subsep: []const u8 = "\x1c",
    filename: []const u8 = "",
    nr: usize = 0,
    fnr: usize = 0,
    exit_code: i32 = 0,
    exiting: bool = false,
    out: *std.ArrayListUnmanaged(u8),
    alloc_out: std.mem.Allocator,
    stream: platform.StreamWriter,

    const AwkLval = union(enum) {
        none,
        var_name: []const u8,
        arr_elem: struct { arr: []const u8, key: []const u8 },
        field: usize,
    };

    fn peek(self: *const AwkVm) AwkTok {
        return if (self.pos < self.toks.len) self.toks[self.pos] else .{ .kind = .eof, .text = "" };
    }

    fn peekAt(self: *const AwkVm, off: usize) AwkTok {
        const idx = self.pos + off;
        return if (idx < self.toks.len) self.toks[idx] else .{ .kind = .eof, .text = "" };
    }

    fn advance(self: *AwkVm) AwkTok {
        const t = self.peek();
        if (self.pos < self.toks.len) self.pos += 1;
        return t;
    }

    fn skipNl(self: *AwkVm) void {
        while (self.peek().kind == .newline) _ = self.advance();
    }

    fn numVal(n: f64) AwkVal {
        return .{ .str = "", .num = n, .is_num = true };
    }

    fn strVal(s: []const u8) AwkVal {
        return .{ .str = s, .num = 0, .is_num = false };
    }

    fn formatNum(self: *AwkVm, n: f64) []const u8 {
        if (n == 0) return "0";
        if (!std.math.isFinite(n)) return std.fmt.allocPrint(self.arena, "{d}", .{n}) catch "0";
        if (@floor(n) == n and @abs(n) < 9e15) {
            const iv: i64 = @intFromFloat(n);
            return std.fmt.allocPrint(self.arena, "{d}", .{iv}) catch "0";
        }
        return std.fmt.allocPrint(self.arena, "{d:.6}", .{n}) catch "0";
    }

    fn asNum(v: AwkVal) f64 {
        if (v.is_num) return v.num;
        const trimmed = std.mem.trim(u8, v.str, " \t");
        if (trimmed.len == 0) return 0;
        var end: usize = 0;
        if (trimmed[0] == '+' or trimmed[0] == '-') end += 1;
        var saw_digit = false;
        while (end < trimmed.len and std.ascii.isDigit(trimmed[end])) : (end += 1) saw_digit = true;
        if (end < trimmed.len and trimmed[end] == '.') {
            end += 1;
            while (end < trimmed.len and std.ascii.isDigit(trimmed[end])) : (end += 1) saw_digit = true;
        }
        if (!saw_digit) return 0;
        return std.fmt.parseFloat(f64, trimmed[0..end]) catch 0;
    }

    fn isPureNumericStr(s: []const u8) bool {
        const t = std.mem.trim(u8, s, " \t");
        if (t.len == 0) return false;
        _ = std.fmt.parseFloat(f64, t) catch return false;
        return true;
    }

    fn asStr(self: *AwkVm, v: AwkVal) []const u8 {
        if (!v.is_num) return v.str;
        return self.formatNum(v.num);
    }

    fn isTruthy(v: AwkVal) bool {
        if (v.is_num) return v.num != 0;
        return v.str.len > 0;
    }

    fn compareVals(self: *AwkVm, a: AwkVal, b: AwkVal) std.math.Order {
        const a_num = a.is_num or isPureNumericStr(a.str);
        const b_num = b.is_num or isPureNumericStr(b.str);
        if (a_num and b_num) {
            const na = asNum(a);
            const nb = asNum(b);
            if (na < nb) return .lt;
            if (na > nb) return .gt;
            return .eq;
        }
        return std.mem.order(u8, self.asStr(a), self.asStr(b));
    }

    fn splitRecord(self: *AwkVm, rec: []const u8) void {
        self.record = rec;
        self.fields.clearRetainingCapacity();
        if (std.mem.eql(u8, self.fs, " ")) {
            var it = std.mem.tokenizeAny(u8, rec, " \t");
            while (it.next()) |tok| {
                self.fields.append(self.arena, tok) catch {};
            }
        } else if (self.fs.len == 1) {
            if (rec.len > 0) {
                var it = std.mem.splitScalar(u8, rec, self.fs[0]);
                while (it.next()) |tok| {
                    self.fields.append(self.arena, tok) catch {};
                }
            }
        } else if (self.fs.len > 1) {
            if (rec.len > 0) {
                var it = std.mem.splitSequence(u8, rec, self.fs);
                while (it.next()) |tok| {
                    self.fields.append(self.arena, tok) catch {};
                }
            }
        }
    }

    fn getVar(self: *AwkVm, name: []const u8) AwkVal {
        if (std.mem.eql(u8, name, "NF")) return numVal(@floatFromInt(self.fields.items.len));
        if (std.mem.eql(u8, name, "NR")) return numVal(@floatFromInt(self.nr));
        if (std.mem.eql(u8, name, "FNR")) return numVal(@floatFromInt(self.fnr));
        if (std.mem.eql(u8, name, "FS")) return strVal(self.fs);
        if (std.mem.eql(u8, name, "OFS")) return strVal(self.ofs);
        if (std.mem.eql(u8, name, "ORS")) return strVal(self.ors);
        if (std.mem.eql(u8, name, "SUBSEP")) return strVal(self.subsep);
        if (std.mem.eql(u8, name, "FILENAME")) return strVal(self.filename);
        return self.vars.get(name) orelse strVal("");
    }

    fn setVar(self: *AwkVm, name: []const u8, val: AwkVal) void {
        if (std.mem.eql(u8, name, "FS")) {
            self.fs = self.asStr(val);
            return;
        }
        if (std.mem.eql(u8, name, "OFS")) {
            self.ofs = self.asStr(val);
            return;
        }
        if (std.mem.eql(u8, name, "ORS")) {
            self.ors = self.asStr(val);
            return;
        }
        if (std.mem.eql(u8, name, "SUBSEP")) {
            self.subsep = self.asStr(val);
            return;
        }
        if (std.mem.eql(u8, name, "NR")) {
            self.nr = @intFromFloat(@max(0.0, asNum(val)));
            return;
        }
        if (std.mem.eql(u8, name, "FNR")) {
            self.fnr = @intFromFloat(@max(0.0, asNum(val)));
            return;
        }
        self.vars.put(self.arena, name, val) catch {};
    }

    fn getField(self: *AwkVm, idx: usize) AwkVal {
        if (idx == 0) return strVal(self.record);
        if (idx <= self.fields.items.len) return strVal(self.fields.items[idx - 1]);
        return strVal("");
    }

    fn setField(self: *AwkVm, idx: usize, val: AwkVal) void {
        const s = self.asStr(val);
        if (idx == 0) {
            self.splitRecord(s);
            return;
        }
        while (self.fields.items.len < idx) {
            self.fields.append(self.arena, "") catch return;
        }
        self.fields.items[idx - 1] = s;
        var joined = std.ArrayListUnmanaged(u8).empty;
        for (self.fields.items, 0..) |f, fi| {
            if (fi > 0) joined.appendSlice(self.arena, self.ofs) catch {};
            joined.appendSlice(self.arena, f) catch {};
        }
        self.record = joined.toOwnedSlice(self.arena) catch "";
    }

    fn getArr(self: *AwkVm, arr_name: []const u8, key: []const u8) AwkVal {
        if (self.arrays.getPtr(arr_name)) |m| {
            return m.get(key) orelse strVal("");
        }
        return strVal("");
    }

    fn setArr(self: *AwkVm, arr_name: []const u8, key: []const u8, val: AwkVal) void {
        const gop = self.arrays.getOrPut(self.arena, arr_name) catch return;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.put(self.arena, key, val) catch {};
    }

    fn readLval(self: *AwkVm, lv: AwkLval) AwkVal {
        return switch (lv) {
            .none => strVal(""),
            .var_name => |nm| self.getVar(nm),
            .arr_elem => |ae| self.getArr(ae.arr, ae.key),
            .field => |fi| self.getField(fi),
        };
    }

    fn writeLval(self: *AwkVm, lv: AwkLval, val: AwkVal) void {
        switch (lv) {
            .none => {},
            .var_name => |nm| self.setVar(nm, val),
            .arr_elem => |ae| self.setArr(ae.arr, ae.key, val),
            .field => |fi| self.setField(fi, val),
        }
    }

    fn canStartPrimary(k: AwkTokKind) bool {
        return switch (k) {
            .ident, .number, .string, .regex, .dollar, .lparen, .bang, .inc, .dec => true,
            else => false,
        };
    }

    fn awkFormatPrintf(self: *AwkVm, fmt_s: []const u8, args: []const AwkVal) []const u8 {
        var res = std.ArrayListUnmanaged(u8).empty;
        var ai: usize = 0;
        var i: usize = 0;
        while (i < fmt_s.len) {
            if (fmt_s[i] != '%') {
                res.append(self.arena, fmt_s[i]) catch {};
                i += 1;
                continue;
            }
            i += 1;
            if (i < fmt_s.len and fmt_s[i] == '%') {
                res.append(self.arena, '%') catch {};
                i += 1;
                continue;
            }
            var left_align = false;
            while (i < fmt_s.len and (fmt_s[i] == '-' or fmt_s[i] == '+' or fmt_s[i] == ' ' or fmt_s[i] == '0')) {
                if (fmt_s[i] == '-') left_align = true;
                i += 1;
            }
            var width: usize = 0;
            while (i < fmt_s.len and std.ascii.isDigit(fmt_s[i])) : (i += 1) {
                width = width * 10 + (fmt_s[i] - '0');
            }
            var prec: ?usize = null;
            if (i < fmt_s.len and fmt_s[i] == '.') {
                i += 1;
                var p: usize = 0;
                while (i < fmt_s.len and std.ascii.isDigit(fmt_s[i])) : (i += 1) {
                    p = p * 10 + (fmt_s[i] - '0');
                }
                prec = p;
            }
            const spec: u8 = if (i < fmt_s.len) blk: {
                const c = fmt_s[i];
                i += 1;
                break :blk c;
            } else 's';
            const arg = if (ai < args.len) blk: {
                const v = args[ai];
                ai += 1;
                break :blk v;
            } else strVal("");

            const formatted: []const u8 = switch (spec) {
                'd', 'i', 'u' => std.fmt.allocPrint(self.arena, "{d}", .{@as(i64, @intFromFloat(asNum(arg)))}) catch "0",
                'x' => std.fmt.allocPrint(self.arena, "{x}", .{@as(u64, @intFromFloat(@max(0.0, asNum(arg))))}) catch "0",
                'X' => std.fmt.allocPrint(self.arena, "{X}", .{@as(u64, @intFromFloat(@max(0.0, asNum(arg))))}) catch "0",
                'f' => blk: {
                    const p = prec orelse 6;
                    var fbuf: [128]u8 = undefined;
                    var p_str: []const u8 = "";
                    const nv = asNum(arg);
                    switch (p) {
                        0 => p_str = std.fmt.bufPrint(&fbuf, "{d:.0}", .{nv}) catch "0",
                        1 => p_str = std.fmt.bufPrint(&fbuf, "{d:.1}", .{nv}) catch "0",
                        2 => p_str = std.fmt.bufPrint(&fbuf, "{d:.2}", .{nv}) catch "0",
                        3 => p_str = std.fmt.bufPrint(&fbuf, "{d:.3}", .{nv}) catch "0",
                        4 => p_str = std.fmt.bufPrint(&fbuf, "{d:.4}", .{nv}) catch "0",
                        else => p_str = std.fmt.bufPrint(&fbuf, "{d:.6}", .{nv}) catch "0",
                    }
                    break :blk self.arena.dupe(u8, p_str) catch "0";
                },
                'g' => self.formatNum(asNum(arg)),
                'c' => blk: {
                    const ch: u8 = if (arg.is_num) @truncate(@as(u32, @intFromFloat(@max(0.0, arg.num)))) else if (arg.str.len > 0) arg.str[0] else 0;
                    const cbuf = self.arena.alloc(u8, 1) catch break :blk "";
                    cbuf[0] = ch;
                    break :blk cbuf;
                },
                else => blk: {
                    const s = self.asStr(arg);
                    break :blk if (prec) |p| s[0..@min(p, s.len)] else s;
                },
            };
            if (formatted.len < width) {
                const pad = width - formatted.len;
                if (!left_align) {
                    for (0..pad) |_| res.append(self.arena, ' ') catch {};
                    res.appendSlice(self.arena, formatted) catch {};
                } else {
                    res.appendSlice(self.arena, formatted) catch {};
                    for (0..pad) |_| res.append(self.arena, ' ') catch {};
                }
            } else {
                res.appendSlice(self.arena, formatted) catch {};
            }
        }
        return res.toOwnedSlice(self.arena) catch "";
    }

    fn awkRegexSub(self: *AwkVm, pat: []const u8, rep: []const u8, input: []const u8, global: bool) struct { out: []const u8, count: usize } {
        var res = std.ArrayListUnmanaged(u8).empty;
        var count: usize = 0;
        var pos: usize = 0;
        while (pos <= input.len) {
            if (pat.len > 0 and pat[0] == '^') {
                if (pos == 0 and regexMatchHere(input, 0, pat[1..], false, false)) {
                    const mlen = awkMatchLen(input, 0, pat[1..]);
                    awkAppendRep(self.arena, &res, rep, input[0..mlen]);
                    count += 1;
                    res.appendSlice(self.arena, input[mlen..]) catch {};
                    return .{ .out = res.toOwnedSlice(self.arena) catch input, .count = count };
                }
                res.appendSlice(self.arena, input) catch {};
                return .{ .out = res.toOwnedSlice(self.arena) catch input, .count = 0 };
            }
            if (pos < input.len and regexMatchHere(input, pos, pat, false, false)) {
                const mlen = @max(@as(usize, 1), awkMatchLen(input, pos, pat));
                awkAppendRep(self.arena, &res, rep, input[pos..@min(input.len, pos + mlen)]);
                count += 1;
                pos += mlen;
                if (!global) {
                    res.appendSlice(self.arena, input[pos..]) catch {};
                    return .{ .out = res.toOwnedSlice(self.arena) catch input, .count = count };
                }
            } else if (pos < input.len) {
                res.append(self.arena, input[pos]) catch {};
                pos += 1;
            } else break;
        }
        return .{ .out = res.toOwnedSlice(self.arena) catch input, .count = count };
    }

    fn awkMatchLen(line: []const u8, start: usize, pat: []const u8) usize {
        var end = line.len;
        while (end >= start) : (end -= 1) {
            if (regexMatchHere(line[0..end], start, pat, false, false)) {
                // Verify shortest/longest bounded sub-slice actually matches anchored prefix
                if (end == start and pat.len > 0) continue;
                return end - start;
            }
            if (end == 0) break;
        }
        return if (start < line.len) 1 else 0;
    }

    fn awkAppendRep(arena: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), rep: []const u8, matched: []const u8) void {
        var i: usize = 0;
        while (i < rep.len) : (i += 1) {
            if (rep[i] == '\\' and i + 1 < rep.len) {
                i += 1;
                out.append(arena, rep[i]) catch {};
            } else if (rep[i] == '&') {
                out.appendSlice(arena, matched) catch {};
            } else {
                out.append(arena, rep[i]) catch {};
            }
        }
    }

    fn evalExpr(self: *AwkVm) AwkVal {
        return self.evalAssign();
    }

    fn evalAssign(self: *AwkVm) AwkVal {
        const saved = self.pos;
        const lv = self.tryParseLval();
        if (lv != .none) {
            const nk = self.peek().kind;
            if (nk == .assign or nk == .plus_assign or nk == .minus_assign or
                nk == .mul_assign or nk == .div_assign or nk == .mod_assign)
            {
                _ = self.advance();
                const rhs = self.evalAssign();
                const res: AwkVal = switch (nk) {
                    .assign => rhs,
                    .plus_assign => numVal(asNum(self.readLval(lv)) + asNum(rhs)),
                    .minus_assign => numVal(asNum(self.readLval(lv)) - asNum(rhs)),
                    .mul_assign => numVal(asNum(self.readLval(lv)) * asNum(rhs)),
                    .div_assign => blk: {
                        const d = asNum(rhs);
                        break :blk numVal(if (d != 0) asNum(self.readLval(lv)) / d else 0);
                    },
                    .mod_assign => blk: {
                        const d: i64 = @intFromFloat(asNum(rhs));
                        const l: i64 = @intFromFloat(asNum(self.readLval(lv)));
                        break :blk numVal(if (d != 0) @floatFromInt(@rem(l, d)) else 0);
                    },
                    else => rhs,
                };
                self.writeLval(lv, res);
                return res;
            }
        }
        self.pos = saved;
        return self.evalTernary();
    }

    fn tryParseLval(self: *AwkVm) AwkLval {
        if (self.peek().kind == .ident) {
            if (self.peekAt(1).kind == .lparen) return .none;
            const name = self.advance().text;
            if (self.peek().kind == .lbrack) {
                _ = self.advance();
                const key = self.parseSubscriptList();
                return .{ .arr_elem = .{ .arr = name, .key = key } };
            }
            return .{ .var_name = name };
        }
        if (self.peek().kind == .dollar) {
            _ = self.advance();
            const fidx_v = self.evalUnary();
            const fi: usize = @intFromFloat(@max(0.0, asNum(fidx_v)));
            return .{ .field = fi };
        }
        return .none;
    }

    fn parseSubscriptList(self: *AwkVm) []const u8 {
        var key = std.ArrayListUnmanaged(u8).empty;
        var first = true;
        while (self.peek().kind != .rbrack and self.peek().kind != .eof) {
            if (!first) key.appendSlice(self.arena, self.subsep) catch {};
            first = false;
            const ev = self.evalExpr();
            key.appendSlice(self.arena, self.asStr(ev)) catch {};
            if (self.peek().kind == .comma) {
                _ = self.advance();
            } else break;
        }
        if (self.peek().kind == .rbrack) _ = self.advance();
        return key.toOwnedSlice(self.arena) catch "";
    }

    fn evalTernary(self: *AwkVm) AwkVal {
        const cond = self.evalOr();
        if (self.peek().kind == .question) {
            _ = self.advance();
            const t_val = self.evalExpr();
            if (self.peek().kind == .colon) _ = self.advance();
            const f_val = self.evalTernary();
            return if (isTruthy(cond)) t_val else f_val;
        }
        return cond;
    }

    fn evalOr(self: *AwkVm) AwkVal {
        var lhs = self.evalAnd();
        while (self.peek().kind == .or_or) {
            _ = self.advance();
            self.skipNl();
            const rhs = self.evalAnd();
            lhs = numVal(if (isTruthy(lhs) or isTruthy(rhs)) 1 else 0);
        }
        return lhs;
    }

    fn evalAnd(self: *AwkVm) AwkVal {
        var lhs = self.evalIn();
        while (self.peek().kind == .and_and) {
            _ = self.advance();
            self.skipNl();
            const rhs = self.evalIn();
            lhs = numVal(if (isTruthy(lhs) and isTruthy(rhs)) 1 else 0);
        }
        return lhs;
    }

    fn evalIn(self: *AwkVm) AwkVal {
        const lhs = self.evalMatch();
        if (self.peek().kind == .kw_in) {
            _ = self.advance();
            if (self.peek().kind == .ident) {
                const aname = self.advance().text;
                const key = self.asStr(lhs);
                if (self.arrays.getPtr(aname)) |m| {
                    return numVal(if (m.contains(key)) 1 else 0);
                }
                return numVal(0);
            }
        }
        return lhs;
    }

    fn evalMatch(self: *AwkVm) AwkVal {
        var lhs = self.evalRel();
        while (self.peek().kind == .tilde or self.peek().kind == .not_tilde) {
            const neg = (self.advance().kind == .not_tilde);
            const pat = if (self.peek().kind == .regex) self.advance().text else self.asStr(self.evalRel());
            const m = regexMatchAlt(self.asStr(lhs), pat, false, false);
            lhs = numVal(if (neg) (if (!m) 1 else 0) else (if (m) 1 else 0));
        }
        return lhs;
    }

    fn evalRel(self: *AwkVm) AwkVal {
        var lhs = self.evalConcat();
        while (true) {
            const k = self.peek().kind;
            if (k != .eq_eq and k != .ne_eq and k != .lt and k != .le and k != .gt and k != .ge) break;
            _ = self.advance();
            const rhs = self.evalConcat();
            const ord = self.compareVals(lhs, rhs);
            const ok = switch (k) {
                .eq_eq => ord == .eq,
                .ne_eq => ord != .eq,
                .lt => ord == .lt,
                .le => ord == .lt or ord == .eq,
                .gt => ord == .gt,
                .ge => ord == .gt or ord == .eq,
                else => false,
            };
            lhs = numVal(if (ok) 1 else 0);
        }
        return lhs;
    }

    fn evalConcat(self: *AwkVm) AwkVal {
        var lhs = self.evalAdd();
        while (canStartPrimary(self.peek().kind)) {
            const rhs = self.evalAdd();
            const joined = std.fmt.allocPrint(self.arena, "{s}{s}", .{ self.asStr(lhs), self.asStr(rhs) }) catch "";
            lhs = strVal(joined);
        }
        return lhs;
    }

    fn evalAdd(self: *AwkVm) AwkVal {
        var lhs = self.evalMul();
        while (self.peek().kind == .plus or self.peek().kind == .minus) {
            const op = self.advance().kind;
            const rhs = self.evalMul();
            lhs = numVal(if (op == .plus) asNum(lhs) + asNum(rhs) else asNum(lhs) - asNum(rhs));
        }
        return lhs;
    }

    fn evalMul(self: *AwkVm) AwkVal {
        var lhs = self.evalUnary();
        while (self.peek().kind == .star or self.peek().kind == .slash or self.peek().kind == .percent) {
            const op = self.advance().kind;
            const rhs = self.evalUnary();
            const a = asNum(lhs);
            const b = asNum(rhs);
            lhs = switch (op) {
                .star => numVal(a * b),
                .slash => numVal(if (b != 0) a / b else 0),
                .percent => numVal(if (@as(i64, @intFromFloat(b)) != 0)
                    @floatFromInt(@rem(@as(i64, @intFromFloat(a)), @as(i64, @intFromFloat(b))))
                else
                    0),
                else => numVal(0),
            };
        }
        return lhs;
    }

    fn evalUnary(self: *AwkVm) AwkVal {
        const k = self.peek().kind;
        if (k == .bang) {
            _ = self.advance();
            return numVal(if (isTruthy(self.evalUnary())) 0 else 1);
        }
        if (k == .minus) {
            _ = self.advance();
            return numVal(-asNum(self.evalUnary()));
        }
        if (k == .plus) {
            _ = self.advance();
            return numVal(asNum(self.evalUnary()));
        }
        if (k == .inc or k == .dec) {
            _ = self.advance();
            const lv = self.tryParseLval();
            const nv = asNum(self.readLval(lv)) + (if (k == .inc) @as(f64, 1) else -1);
            self.writeLval(lv, numVal(nv));
            return numVal(nv);
        }
        return self.evalPostfix();
    }

    fn evalPostfix(self: *AwkVm) AwkVal {
        const saved = self.pos;
        const lv = self.tryParseLval();
        if (lv != .none and (self.peek().kind == .inc or self.peek().kind == .dec)) {
            const op = self.advance().kind;
            const cur = asNum(self.readLval(lv));
            self.writeLval(lv, numVal(cur + (if (op == .inc) @as(f64, 1) else -1)));
            return numVal(cur);
        }
        self.pos = saved;
        return self.evalPrimary();
    }

    fn evalCall(self: *AwkVm, fn_name: []const u8) AwkVal {
        _ = self.advance(); // (
        if (std.mem.eql(u8, fn_name, "split")) {
            const str_v = self.evalExpr();
            var arr_name: []const u8 = "";
            if (self.peek().kind == .comma) {
                _ = self.advance();
                if (self.peek().kind == .ident) arr_name = self.advance().text;
            }
            var sep = self.fs;
            if (self.peek().kind == .comma) {
                _ = self.advance();
                sep = if (self.peek().kind == .regex) self.advance().text else self.asStr(self.evalExpr());
            }
            if (self.peek().kind == .rparen) _ = self.advance();
            if (self.arrays.getPtr(arr_name)) |m| m.clearRetainingCapacity();
            const s = self.asStr(str_v);
            var cnt: usize = 0;
            if (s.len > 0) {
                if (std.mem.eql(u8, sep, " ")) {
                    var it = std.mem.tokenizeAny(u8, s, " \t");
                    while (it.next()) |part| {
                        cnt += 1;
                        const kbuf = std.fmt.allocPrint(self.arena, "{d}", .{cnt}) catch continue;
                        self.setArr(arr_name, kbuf, strVal(part));
                    }
                } else {
                    var it = std.mem.splitSequence(u8, s, sep);
                    while (it.next()) |part| {
                        cnt += 1;
                        const kbuf = std.fmt.allocPrint(self.arena, "{d}", .{cnt}) catch continue;
                        self.setArr(arr_name, kbuf, strVal(part));
                    }
                }
            }
            return numVal(@floatFromInt(cnt));
        }
        if (std.mem.eql(u8, fn_name, "sub") or std.mem.eql(u8, fn_name, "gsub")) {
            const is_global = std.mem.eql(u8, fn_name, "gsub");
            const pat = if (self.peek().kind == .regex) self.advance().text else self.asStr(self.evalExpr());
            var rep: []const u8 = "";
            if (self.peek().kind == .comma) {
                _ = self.advance();
                rep = self.asStr(self.evalExpr());
            }
            var target_lv: AwkLval = .{ .field = 0 };
            if (self.peek().kind == .comma) {
                _ = self.advance();
                const parsed_lv = self.tryParseLval();
                if (parsed_lv != .none) target_lv = parsed_lv;
            }
            if (self.peek().kind == .rparen) _ = self.advance();
            const cur = self.asStr(self.readLval(target_lv));
            const sub_res = self.awkRegexSub(pat, rep, cur, is_global);
            self.writeLval(target_lv, strVal(sub_res.out));
            return numVal(@floatFromInt(sub_res.count));
        }

        var args = std.ArrayListUnmanaged(AwkVal).empty;
        while (self.peek().kind != .rparen and self.peek().kind != .eof) {
            args.append(self.arena, self.evalExpr()) catch {};
            if (self.peek().kind == .comma) _ = self.advance() else break;
        }
        if (self.peek().kind == .rparen) _ = self.advance();

        if (std.mem.eql(u8, fn_name, "length")) {
            const s = if (args.items.len > 0) self.asStr(args.items[0]) else self.record;
            return numVal(@floatFromInt(s.len));
        }
        if (std.mem.eql(u8, fn_name, "substr")) {
            if (args.items.len < 2) return strVal("");
            const s = self.asStr(args.items[0]);
            const start1: isize = @intFromFloat(asNum(args.items[1]));
            const start0: usize = if (start1 <= 1) 0 else @intCast(start1 - 1);
            if (start0 >= s.len) return strVal("");
            if (args.items.len >= 3) {
                const len_n: usize = @intFromFloat(@max(0.0, asNum(args.items[2])));
                return strVal(s[start0..@min(s.len, start0 + len_n)]);
            }
            return strVal(s[start0..]);
        }
        if (std.mem.eql(u8, fn_name, "index")) {
            if (args.items.len < 2) return numVal(0);
            const hay = self.asStr(args.items[0]);
            const ndl = self.asStr(args.items[1]);
            if (std.mem.indexOf(u8, hay, ndl)) |pos0| return numVal(@floatFromInt(pos0 + 1));
            return numVal(0);
        }
        if (std.mem.eql(u8, fn_name, "tolower")) {
            const s = if (args.items.len > 0) self.asStr(args.items[0]) else "";
            const out_s = self.arena.alloc(u8, s.len) catch return strVal("");
            for (s, 0..) |c, idx| out_s[idx] = std.ascii.toLower(c);
            return strVal(out_s);
        }
        if (std.mem.eql(u8, fn_name, "toupper")) {
            const s = if (args.items.len > 0) self.asStr(args.items[0]) else "";
            const out_s = self.arena.alloc(u8, s.len) catch return strVal("");
            for (s, 0..) |c, idx| out_s[idx] = std.ascii.toUpper(c);
            return strVal(out_s);
        }
        if (std.mem.eql(u8, fn_name, "int")) {
            const n = if (args.items.len > 0) asNum(args.items[0]) else 0;
            return numVal(@trunc(n));
        }
        if (std.mem.eql(u8, fn_name, "sprintf")) {
            if (args.items.len == 0) return strVal("");
            return strVal(self.awkFormatPrintf(self.asStr(args.items[0]), args.items[1..]));
        }
        return numVal(0);
    }

    fn evalPrimary(self: *AwkVm) AwkVal {
        const t = self.peek();
        switch (t.kind) {
            .number => {
                _ = self.advance();
                return numVal(std.fmt.parseFloat(f64, t.text) catch 0);
            },
            .string => {
                _ = self.advance();
                return strVal(t.text);
            },
            .regex => {
                _ = self.advance();
                return numVal(if (regexMatchAlt(self.record, t.text, false, false)) 1 else 0);
            },
            .lparen => {
                _ = self.advance();
                const first = self.evalExpr();
                if (self.peek().kind == .comma) {
                    var buf = std.ArrayListUnmanaged(u8).empty;
                    buf.appendSlice(self.arena, self.asStr(first)) catch {};
                    while (self.peek().kind == .comma) {
                        _ = self.advance();
                        buf.appendSlice(self.arena, self.subsep) catch {};
                        buf.appendSlice(self.arena, self.asStr(self.evalExpr())) catch {};
                    }
                    if (self.peek().kind == .rparen) _ = self.advance();
                    return strVal(buf.toOwnedSlice(self.arena) catch "");
                }
                if (self.peek().kind == .rparen) _ = self.advance();
                return first;
            },
            .dollar => {
                _ = self.advance();
                const idx: usize = @intFromFloat(@max(0.0, asNum(self.evalUnary())));
                return self.getField(idx);
            },
            .ident => {
                _ = self.advance();
                if (self.peek().kind == .lparen) return self.evalCall(t.text);
                if (self.peek().kind == .lbrack) {
                    _ = self.advance();
                    const key = self.parseSubscriptList();
                    return self.getArr(t.text, key);
                }
                return self.getVar(t.text);
            },
            else => return strVal(""),
        }
    }

    fn skipStmtSep(self: *AwkVm) void {
        while (self.peek().kind == .semi or self.peek().kind == .newline) _ = self.advance();
    }

    fn skipStmtBlock(self: *AwkVm) void {
        self.skipNl();
        if (self.peek().kind == .lbrace) {
            var depth: usize = 0;
            while (self.peek().kind != .eof) {
                const k = self.advance().kind;
                if (k == .lbrace) depth += 1 else if (k == .rbrace) {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            return;
        }
        var pdepth: usize = 0;
        while (self.peek().kind != .eof) {
            const k = self.peek().kind;
            if (pdepth == 0 and (k == .semi or k == .newline or k == .rbrace)) break;
            _ = self.advance();
            if (k == .lparen or k == .lbrack) pdepth += 1 else if ((k == .rparen or k == .rbrack) and pdepth > 0) pdepth -= 1;
        }
        if (self.peek().kind == .semi or self.peek().kind == .newline) _ = self.advance();
    }

    fn execBlock(self: *AwkVm, start: usize, end: usize) AwkFlow {
        const saved_pos = self.pos;
        const saved_toks = self.toks;
        self.toks = saved_toks[0..end];
        self.pos = start;
        defer {
            self.toks = saved_toks;
            self.pos = saved_pos;
        }
        if (self.peek().kind == .lbrace) _ = self.advance();
        while (self.pos < end and self.peek().kind != .rbrace and self.peek().kind != .eof) {
            self.skipStmtSep();
            if (self.pos >= end or self.peek().kind == .rbrace or self.peek().kind == .eof) break;
            const flow = self.execStmt();
            if (flow != .none) return flow;
        }
        return .none;
    }

    fn isPrintEnd(k: AwkTokKind) bool {
        return k == .semi or k == .newline or k == .rbrace or k == .eof or k == .kw_else;
    }

    fn execStmt(self: *AwkVm) AwkFlow {
        self.skipStmtSep();
        const t = self.peek();
        switch (t.kind) {
            .eof, .rbrace => return .none,
            .lbrace => {
                _ = self.advance();
                while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
                    self.skipStmtSep();
                    if (self.peek().kind == .rbrace or self.peek().kind == .eof) break;
                    const fl = self.execStmt();
                    if (fl != .none) return fl;
                }
                if (self.peek().kind == .rbrace) _ = self.advance();
                return .none;
            },
            .kw_print => {
                _ = self.advance();
                if (isPrintEnd(self.peek().kind)) {
                    appendStr(self.alloc_out, self.out, self.stream, self.record);
                    appendStr(self.alloc_out, self.out, self.stream, self.ors);
                } else {
                    var idx: usize = 0;
                    while (!isPrintEnd(self.peek().kind)) : (idx += 1) {
                        if (idx > 0) appendStr(self.alloc_out, self.out, self.stream, self.ofs);
                        const v = self.evalExpr();
                        appendStr(self.alloc_out, self.out, self.stream, self.asStr(v));
                        if (self.peek().kind == .comma) _ = self.advance() else break;
                    }
                    appendStr(self.alloc_out, self.out, self.stream, self.ors);
                }
                return .none;
            },
            .kw_printf => {
                _ = self.advance();
                if (!isPrintEnd(self.peek().kind)) {
                    const fmt_s = self.asStr(self.evalExpr());
                    var args = std.ArrayListUnmanaged(AwkVal).empty;
                    while (self.peek().kind == .comma) {
                        _ = self.advance();
                        args.append(self.arena, self.evalExpr()) catch {};
                    }
                    appendStr(self.alloc_out, self.out, self.stream, self.awkFormatPrintf(fmt_s, args.items));
                }
                return .none;
            },
            .kw_delete => {
                _ = self.advance();
                if (self.peek().kind == .ident) {
                    const aname = self.advance().text;
                    if (self.peek().kind == .lbrack) {
                        _ = self.advance();
                        const key = self.parseSubscriptList();
                        if (self.arrays.getPtr(aname)) |m| _ = m.remove(key);
                    } else {
                        if (self.arrays.getPtr(aname)) |m| m.clearRetainingCapacity();
                    }
                }
                return .none;
            },
            .kw_next => {
                _ = self.advance();
                return .next_rec;
            },
            .kw_break => {
                _ = self.advance();
                return .break_loop;
            },
            .kw_continue => {
                _ = self.advance();
                return .cont_loop;
            },
            .kw_exit => {
                _ = self.advance();
                if (!isPrintEnd(self.peek().kind)) {
                    self.exit_code = @intFromFloat(asNum(self.evalExpr()));
                }
                self.exiting = true;
                return .exit_prog;
            },
            .kw_if => {
                _ = self.advance();
                if (self.peek().kind == .lparen) _ = self.advance();
                const cond = self.evalExpr();
                if (self.peek().kind == .rparen) _ = self.advance();
                self.skipNl();
                if (isTruthy(cond)) {
                    const fl = self.execStmt();
                    if (fl != .none) return fl;
                    self.skipStmtSep();
                    if (self.peek().kind == .kw_else) {
                        _ = self.advance();
                        self.skipStmtBlock();
                    }
                } else {
                    self.skipStmtBlock();
                    self.skipStmtSep();
                    if (self.peek().kind == .kw_else) {
                        _ = self.advance();
                        self.skipNl();
                        return self.execStmt();
                    }
                }
                return .none;
            },
            .kw_while => {
                _ = self.advance();
                if (self.peek().kind == .lparen) _ = self.advance();
                const cond_pos = self.pos;
                var pdepth: usize = 1;
                while (self.peek().kind != .eof and pdepth > 0) {
                    const k = self.advance().kind;
                    if (k == .lparen) pdepth += 1 else if (k == .rparen) pdepth -= 1;
                }
                self.skipNl();
                const body_pos = self.pos;
                self.skipStmtBlock();
                const after_pos = self.pos;
                var iter: usize = 0;
                while (iter < 1_000_000) : (iter += 1) {
                    self.pos = cond_pos;
                    if (!isTruthy(self.evalExpr())) break;
                    self.pos = body_pos;
                    const fl = self.execStmt();
                    if (fl == .break_loop) break;
                    if (fl == .next_rec or fl == .exit_prog) return fl;
                }
                self.pos = after_pos;
                return .none;
            },
            .kw_for => {
                _ = self.advance();
                if (self.peek().kind == .lparen) _ = self.advance();
                if (self.peek().kind == .ident and self.peekAt(1).kind == .kw_in) {
                    const var_name = self.advance().text;
                    _ = self.advance(); // in
                    const arr_name = if (self.peek().kind == .ident) self.advance().text else "";
                    if (self.peek().kind == .rparen) _ = self.advance();
                    self.skipNl();
                    const body_pos = self.pos;
                    self.skipStmtBlock();
                    const after_pos = self.pos;
                    if (self.arrays.getPtr(arr_name)) |m| {
                        var keys = std.ArrayListUnmanaged([]const u8).empty;
                        var it = m.keyIterator();
                        while (it.next()) |kp| keys.append(self.arena, kp.*) catch {};
                        for (keys.items) |k| {
                            self.setVar(var_name, strVal(k));
                            self.pos = body_pos;
                            const fl = self.execStmt();
                            if (fl == .break_loop) break;
                            if (fl == .next_rec or fl == .exit_prog) return fl;
                        }
                    }
                    self.pos = after_pos;
                    return .none;
                }
                // C-style for (init; cond; step) body
                if (self.peek().kind != .semi) _ = self.evalExpr();
                if (self.peek().kind == .semi) _ = self.advance();
                const cond_pos = self.pos;
                while (self.peek().kind != .semi and self.peek().kind != .eof) _ = self.advance();
                if (self.peek().kind == .semi) _ = self.advance();
                const step_pos = self.pos;
                var pd: usize = 1;
                while (self.peek().kind != .eof and pd > 0) {
                    const k = self.advance().kind;
                    if (k == .lparen) pd += 1 else if (k == .rparen) pd -= 1;
                }
                self.skipNl();
                const body_pos = self.pos;
                self.skipStmtBlock();
                const after_pos = self.pos;
                var iter: usize = 0;
                while (iter < 1_000_000) : (iter += 1) {
                    self.pos = cond_pos;
                    if (self.peek().kind != .semi and !isTruthy(self.evalExpr())) break;
                    self.pos = body_pos;
                    const fl = self.execStmt();
                    if (fl == .break_loop) break;
                    if (fl == .next_rec or fl == .exit_prog) return fl;
                    self.pos = step_pos;
                    if (self.peek().kind != .rparen) _ = self.evalExpr();
                }
                self.pos = after_pos;
                return .none;
            },
            else => {
                _ = self.evalExpr();
                return .none;
            },
        }
    }
};

fn awkParseRules(arena: std.mem.Allocator, toks: []const AwkTok) ![]AwkRule {
    var rules = std.ArrayListUnmanaged(AwkRule).empty;
    var i: usize = 0;
    while (i < toks.len and toks[i].kind != .eof) {
        while (i < toks.len and (toks[i].kind == .semi or toks[i].kind == .newline)) : (i += 1) {}
        if (i >= toks.len or toks[i].kind == .eof) break;

        if (toks[i].kind == .kw_begin or toks[i].kind == .kw_end) {
            const is_begin = (toks[i].kind == .kw_begin);
            i += 1;
            while (i < toks.len and toks[i].kind == .newline) : (i += 1) {}
            const b_start = i;
            if (i < toks.len and toks[i].kind == .lbrace) {
                var depth: usize = 0;
                while (i < toks.len and toks[i].kind != .eof) {
                    if (toks[i].kind == .lbrace) depth += 1 else if (toks[i].kind == .rbrace) {
                        depth -= 1;
                        i += 1;
                        if (depth == 0) break;
                        continue;
                    }
                    i += 1;
                }
            }
            try rules.append(arena, .{
                .kind = if (is_begin) .begin else .end,
                .pat_start = 0,
                .pat_end = 0,
                .body_start = b_start,
                .body_end = i,
                .has_body = true,
            });
            continue;
        }

        const p_start = i;
        var pdepth: usize = 0;
        while (i < toks.len and toks[i].kind != .eof) {
            if (pdepth == 0 and (toks[i].kind == .lbrace or toks[i].kind == .newline or toks[i].kind == .semi)) break;
            if (toks[i].kind == .lparen or toks[i].kind == .lbrack) pdepth += 1 else if ((toks[i].kind == .rparen or toks[i].kind == .rbrack) and pdepth > 0) pdepth -= 1;
            i += 1;
        }
        const p_end = i;
        var has_body = false;
        var b_start: usize = i;
        if (i < toks.len and toks[i].kind == .lbrace) {
            has_body = true;
            b_start = i;
            var depth: usize = 0;
            while (i < toks.len and toks[i].kind != .eof) {
                if (toks[i].kind == .lbrace) depth += 1 else if (toks[i].kind == .rbrace) {
                    depth -= 1;
                    i += 1;
                    if (depth == 0) break;
                    continue;
                }
                i += 1;
            }
        }
        try rules.append(arena, .{
            .kind = .record,
            .pat_start = p_start,
            .pat_end = p_end,
            .body_start = b_start,
            .body_end = i,
            .has_body = has_body,
        });
    }
    return rules.toOwnedSlice(arena);
}

fn cmdAwk(
    alloc: std.mem.Allocator,
    sh: *const ShellState,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) i32 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fs_override: ?[]const u8 = null;
    var prog_text: ?[]const u8 = null;
    var prog_files = std.ArrayListUnmanaged([]const u8).empty;
    var var_assigns = std.ArrayListUnmanaged([]const u8).empty;
    var input_files = std.ArrayListUnmanaged([]const u8).empty;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            while (i < argv.len) : (i += 1) {
                if (prog_text == null and prog_files.items.len == 0) {
                    prog_text = argv[i];
                } else {
                    input_files.append(arena, argv[i]) catch {};
                }
            }
            break;
        } else if (std.mem.eql(u8, a, "-F") and i + 1 < argv.len) {
            i += 1;
            fs_override = argv[i];
        } else if (std.mem.startsWith(u8, a, "-F") and a.len > 2) {
            fs_override = a[2..];
        } else if (std.mem.eql(u8, a, "-v") and i + 1 < argv.len) {
            i += 1;
            var_assigns.append(arena, argv[i]) catch {};
        } else if (std.mem.startsWith(u8, a, "-v") and a.len > 2) {
            var_assigns.append(arena, a[2..]) catch {};
        } else if (std.mem.eql(u8, a, "-f") and i + 1 < argv.len) {
            i += 1;
            prog_files.append(arena, argv[i]) catch {};
        } else if (std.mem.startsWith(u8, a, "-f") and a.len > 2) {
            prog_files.append(arena, a[2..]) catch {};
        } else if (a.len > 1 and a[0] == '-' and prog_text == null and prog_files.items.len == 0) {
            continue;
        } else if (prog_text == null and prog_files.items.len == 0) {
            prog_text = a;
        } else {
            input_files.append(arena, a) catch {};
        }
    }

    var combined_prog = std.ArrayListUnmanaged(u8).empty;
    for (prog_files.items) |pf| {
        const pbytes = readOperandBytes(arena, sh, pf, stdin_bytes) catch {
            appendFmt(alloc, err_out, .{}, "awk: can't open file {s}\n", .{pf});
            return 2;
        };
        combined_prog.appendSlice(arena, pbytes) catch {};
        combined_prog.append(arena, '\n') catch {};
    }
    if (prog_text) |pt| {
        combined_prog.appendSlice(arena, pt) catch {};
    }
    if (combined_prog.items.len == 0) {
        appendStr(alloc, err_out, .{}, "awk: no program given\n");
        return 2;
    }

    const toks = awkLexProgram(arena, combined_prog.items) catch return 2;
    const rules = awkParseRules(arena, toks) catch return 2;

    var vm = AwkVm{
        .arena = arena,
        .toks = toks,
        .out = out,
        .alloc_out = alloc,
        .stream = stream,
    };
    if (fs_override) |fso| vm.fs = awkUnescapeString(arena, fso);
    for (var_assigns.items) |va| {
        if (std.mem.indexOfScalar(u8, va, '=')) |eq| {
            const k = va[0..eq];
            const v = awkUnescapeString(arena, va[eq + 1 ..]);
            if (AwkVm.isPureNumericStr(v)) {
                vm.setVar(k, .{ .str = v, .num = std.fmt.parseFloat(f64, std.mem.trim(u8, v, " \t")) catch 0, .is_num = true });
            } else {
                vm.setVar(k, AwkVm.strVal(v));
            }
        }
    }

    for (rules) |r| {
        if (r.kind == .begin) {
            if (vm.execBlock(r.body_start, r.body_end) == .exit_prog) break;
        }
    }

    if (!vm.exiting) {
        var has_record_rules = false;
        for (rules) |r| {
            if (r.kind == .record) {
                has_record_rules = true;
                break;
            }
        }
        if (has_record_rules) {
            if (input_files.items.len == 0) {
                input_files.append(arena, "-") catch {};
            }
            for (input_files.items) |fpath| {
                if (vm.exiting) break;
                if (std.mem.indexOfScalar(u8, fpath, '=') != null and !std.mem.eql(u8, fpath, "-")) {
                    if (std.mem.indexOfScalar(u8, fpath, '=')) |eq| {
                        const kv = awkUnescapeString(arena, fpath[eq + 1 ..]);
                        vm.setVar(fpath[0..eq], AwkVm.strVal(kv));
                        continue;
                    }
                }
                const data = readOperandBytes(arena, sh, fpath, stdin_bytes) catch {
                    appendFmt(alloc, err_out, .{}, "awk: can't open file {s}\n", .{fpath});
                    return 2;
                };
                vm.filename = if (std.mem.eql(u8, fpath, "-")) "" else fpath;
                vm.fnr = 0;
                var line_it = std.mem.splitScalar(u8, data, '\n');
                while (line_it.next()) |raw_line| {
                    if (vm.exiting or sh.isCanceled()) break;
                    if (line_it.peek() == null and raw_line.len == 0) break;
                    const line = std.mem.trimEnd(u8, raw_line, "\r");
                    vm.nr += 1;
                    vm.fnr += 1;
                    vm.splitRecord(line);
                    for (rules) |r| {
                        if (r.kind != .record) continue;
                        var matched = true;
                        if (r.pat_end > r.pat_start) {
                            vm.toks = toks[0..r.pat_end];
                            vm.pos = r.pat_start;
                            const pv = vm.evalExpr();
                            vm.toks = toks;
                            matched = AwkVm.isTruthy(pv);
                        }
                        if (!matched) continue;
                        if (!r.has_body) {
                            appendStr(alloc, out, stream, vm.record);
                            appendStr(alloc, out, stream, vm.ors);
                        } else {
                            const fl = vm.execBlock(r.body_start, r.body_end);
                            if (fl == .next_rec or fl == .exit_prog) break;
                        }
                    }
                }
            }
        }
    }

    for (rules) |r| {
        if (r.kind == .end) {
            const fl = vm.execBlock(r.body_start, r.body_end);
            if (fl == .exit_prog) break;
        }
    }
    return vm.exit_code;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "posix_sh: pipelines, variable expansion, redirections, sed, rg, find, and /bin/sh -c hook" {
    if (comptime (is_windows or is_wasm)) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rbuf: [512]u8 = undefined;
    const rlen = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &rbuf);
    const root = rbuf[0..rlen];

    var sh = ShellState{ .allow_nested_elf = false };
    defer sh.deinit(alloc);
    sh.setCwd(root);

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);

    // 1. Variable expansion, $?, redirections, pipelines, sort | uniq -c | sed
    const rc1 = runShellLine(
        alloc,
        &sh,
        "FOO=hello && printf '%s\\nworld\\nhello\\n' \"$FOO\" > items.txt && rg -n -i '^HE' items.txt && cat items.txt | sort | uniq -c | sed 's/hello/HELLO/g'",
        "",
        &out,
        null,
        null,
    );
    try std.testing.expectEqual(@as(i32, 0), rc1);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "1:hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "3:hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "HELLO") != null);

    // 2. Logical || fallback + `$(...)` command substitution + find
    out.clearRetainingCapacity();
    const rc2 = runShellLine(
        alloc,
        &sh,
        "false || echo \"found=$(find . -name '*.txt' | wc -l)\"",
        "",
        &out,
        null,
        null,
    );
    try std.testing.expectEqual(@as(i32, 0), rc2);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "found=1") != null);

    // 3. runPosixExecHook via /bin/sh -c over POSIX pipe
    var pfds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&pfds));
    defer {
        fs_util.closeRaw(pfds[0]);
        fs_util.closeRaw(pfds[1]);
    }
    const cancel = std.atomic.Value(u8).init(0);
    const hook_rc = runPosixExecHook(
        root,
        "/bin/sh",
        &.{ "/bin/sh", "-c", "uname -m && rg -c hello items.txt" },
        &.{"CUSTOM_ENV=42"},
        0,
        pfds[1],
        pfds[1],
        &cancel,
    );
    try std.testing.expectEqual(@as(i32, 0), hook_rc);
    fs_util.closeRaw(pfds[1]);
    pfds[1] = -1;
    var pbuf: [128]u8 = undefined;
    const rn = std.c.read(pfds[0], &pbuf, pbuf.len);
    try std.testing.expect(rn > 0);
    const got = pbuf[0..@intCast(rn)];
    try std.testing.expect(std.mem.indexOf(u8, got, "aarch64") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "2") != null);
}

test "posix_sh: pure-Zig read-only git (rev-parse, branch, status, log, diff)" {
    if (comptime (is_windows or is_wasm)) return;
    const alloc = std.testing.allocator;

    // Run read-only git against our own worktree repo!
    var sh = ShellState{ .allow_nested_elf = false };
    defer sh.deinit(alloc);
    sh.setCwd(".");

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);

    const rc = runShellLine(
        alloc,
        &sh,
        "git rev-parse --is-inside-work-tree && git branch --show-current && git log -n 1 --oneline",
        "",
        &out,
        null,
        null,
    );
    try std.testing.expectEqual(@as(i32, 0), rc);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "true\n") != null);
    try std.testing.expect(out.items.len > 10);

    // Verify walking multiple parent directories works without @memcpy aliasing (both inside nested subdirs and outside git)
    var tmp_sub = std.testing.tmpDir(.{});
    defer tmp_sub.cleanup();
    try tmp_sub.dir.createDirPath(std.testing.io, "nested/sub");
    var sub_buf: [512]u8 = undefined;
    const sub_len = try std.Io.Dir.realPathFile(tmp_sub.dir, std.testing.io, "nested/sub", &sub_buf);
    sh.setCwd(sub_buf[0..sub_len]);
    out.clearRetainingCapacity();
    const rc_up = runShellLine(alloc, &sh, "git rev-parse --is-inside-work-tree", "", &out, null, null);
    try std.testing.expectEqual(@as(i32, 0), rc_up);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "true\n") != null);

    sh.setCwd("/usr/bin");
    out.clearRetainingCapacity();
    const rc_ng = runShellLine(alloc, &sh, "git rev-parse --is-inside-work-tree", "", &out, null, null);
    try std.testing.expectEqual(@as(i32, 128), rc_ng);
}

test "posix_sh: awk, diff, sha256sum/shasum, and base64 utilities" {
    if (comptime (is_windows or is_wasm)) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.txt", .data = "one\nTWO\nthree\nfour\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "data.csv", .data = "alice,10\nbob,25\ncharlie,5\n" });

    var cwd_buf: [512]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &cwd_buf);

    var sh = ShellState{ .allow_nested_elf = false };
    defer sh.deinit(alloc);
    sh.setCwd(cwd_buf[0..cwd_len]);

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);
    var err_out = std.ArrayListUnmanaged(u8).empty;
    defer err_out.deinit(alloc);

    // 1. awk (-F, -v, arithmetic, BEGIN/END, pattern, sprintf/length)
    try std.testing.expectEqual(
        @as(i32, 0),
        runShellLine(alloc, &sh, "awk -F, -v tag=ok 'BEGIN{s=0} $2>=10{s+=$2; print $1 \":\" $2 \":\" tag} END{print \"sum=\" s}' data.csv", "", &out, &err_out, null),
    );
    try std.testing.expectEqualStrings("alice:10:ok\nbob:25:ok\nsum=35\n", out.items);

    // 2. diff (-u unified, -q brief, identical exit 0)
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 1), runShellLine(alloc, &sh, "diff -u a.txt b.txt", "", &out, &err_out, null));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "--- a.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "+++ b.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "-two\n+TWO\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "+four\n") != null);
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runShellLine(alloc, &sh, "diff -u a.txt a.txt", "", &out, &err_out, null));
    try std.testing.expectEqualStrings("", out.items);

    // 3. sha256sum and -c check + shasum -a 256
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runShellLine(alloc, &sh, "sha256sum a.txt > sums.txt && sha256sum -c sums.txt", "", &out, &err_out, null));
    try std.testing.expectEqualStrings("a.txt: OK\n", out.items);

    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runShellLine(alloc, &sh, "shasum -a 256 a.txt", "", &out, &err_out, null));
    try std.testing.expect(std.mem.endsWith(u8, out.items, "  a.txt\n"));

    // 4. base64 encode / decode round-trip
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runShellLine(alloc, &sh, "printf 'hello lightning\\n' | base64 -w 0 | base64 -d", "", &out, &err_out, null));
    try std.testing.expectEqualStrings("hello lightning\n", out.items);
}

test "posix_sh: cmdRg --version, --vimgrep, -M max-columns, combined short flags, -t value skip, and -- end-of-flags" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sample.zig",
        .data = "alpha Needle beta\n-dash-item here and MORE text that exceeds twenty columns easily\n",
    });

    var cwd_buf: [512]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &cwd_buf);

    var sh = ShellState{ .allow_nested_elf = false };
    defer sh.deinit(alloc);
    sh.setCwd(cwd_buf[0..cwd_len]);

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);
    var err_out = std.ArrayListUnmanaged(u8).empty;
    defer err_out.deinit(alloc);

    // 1. rg --version / -V exits 0 with ripgrep version banner
    try std.testing.expectEqual(@as(i32, 0), runShellLine(alloc, &sh, "rg --version", "", &out, &err_out, null));
    try std.testing.expect(std.mem.startsWith(u8, out.items, "ripgrep "));

    // 2. rg --vimgrep emits filename:line:col:text with case-insensitive combined flag -ni
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runShellLine(alloc, &sh, "rg -ni --vimgrep needle sample.zig", "", &out, &err_out, null));
    try std.testing.expectEqualStrings("sample.zig:1:7:alpha Needle beta\n", out.items);

    // 3. rg -t <type> skips value arg without treating 'zig' as pattern, -- terminates flags before '-dash', -M 20 omits long line
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runShellLine(alloc, &sh, "rg -t zig -M 20 -- -dash-item sample.zig", "", &out, &err_out, null));
    try std.testing.expectEqualStrings("2:[Omitted long line with matches]\n", out.items);
}

test "posix_sh: -o pipefail -c flag handling and interactive stdin-fd REPL with exit code" {
    if (comptime (is_windows or is_wasm)) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [512]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];

    const c_io = struct {
        extern "c" fn pipe(fds: *[2]c_int) c_int;
        extern "c" fn close(fd: c_int) c_int;
    };

    var p_out: [2]c_int = .{ -1, -1 };
    var p_err: [2]c_int = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), c_io.pipe(&p_out));
    defer {
        if (p_out[0] >= 0) _ = c_io.close(p_out[0]);
        if (p_out[1] >= 0) _ = c_io.close(p_out[1]);
    }
    try std.testing.expectEqual(@as(c_int, 0), c_io.pipe(&p_err));
    defer {
        if (p_err[0] >= 0) _ = c_io.close(p_err[0]);
        if (p_err[1] >= 0) _ = c_io.close(p_err[1]);
    }

    const cancel_flag = std.atomic.Value(u8).init(0);
    const rc1 = runPosixExecHook(
        cwd,
        "/bin/bash",
        &.{ "/bin/bash", "-o", "pipefail", "-c", "echo ok" },
        &.{},
        -1,
        p_out[1],
        p_err[1],
        &cancel_flag,
    );
    _ = c_io.close(p_out[1]);
    p_out[1] = -1;
    _ = c_io.close(p_err[1]);
    p_err[1] = -1;
    try std.testing.expectEqual(@as(i32, 0), rc1);
    const got1 = readFdLimitedAlloc(alloc, p_out[0], 1024);
    defer alloc.free(got1);
    try std.testing.expectEqualStrings("ok\n", got1);

    var p_in2: [2]c_int = .{ -1, -1 };
    var p_out2: [2]c_int = .{ -1, -1 };
    var p_err2: [2]c_int = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), c_io.pipe(&p_in2));
    defer {
        if (p_in2[0] >= 0) _ = c_io.close(p_in2[0]);
        if (p_in2[1] >= 0) _ = c_io.close(p_in2[1]);
    }
    try std.testing.expectEqual(@as(c_int, 0), c_io.pipe(&p_out2));
    defer {
        if (p_out2[0] >= 0) _ = c_io.close(p_out2[0]);
        if (p_out2[1] >= 0) _ = c_io.close(p_out2[1]);
    }
    try std.testing.expectEqual(@as(c_int, 0), c_io.pipe(&p_err2));
    defer {
        if (p_err2[0] >= 0) _ = c_io.close(p_err2[0]);
        if (p_err2[1] >= 0) _ = c_io.close(p_err2[1]);
    }
    try std.testing.expect(fs_util.writeAllRaw(p_in2[1], "echo interactive_one\nexit 0\necho unreachable\n"));
    _ = c_io.close(p_in2[1]);
    p_in2[1] = -1;

    const rc2 = runPosixExecHook(
        cwd,
        "/bin/sh",
        &.{"/bin/sh"},
        &.{},
        p_in2[0],
        p_out2[1],
        p_err2[1],
        &cancel_flag,
    );
    _ = c_io.close(p_out2[1]);
    p_out2[1] = -1;
    _ = c_io.close(p_err2[1]);
    p_err2[1] = -1;
    try std.testing.expectEqual(@as(i32, 0), rc2);
    const got2 = readFdLimitedAlloc(alloc, p_out2[0], 1024);
    defer alloc.free(got2);
    try std.testing.expectEqualStrings("interactive_one\n", got2);
}

test "posix_sh: find -maxdepth with -not/-path works via Toybox and pure-Zig fallback" {
    if (comptime (is_windows or is_wasm)) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sub/deep");
    try tmp.dir.createDirPath(std.testing.io, ".hidden_dir");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "README", .data = "hi\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note.txt", .data = "txt\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/plain", .data = "p\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/code.zig", .data = "z\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".hidden_file", .data = "h\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/deep/too_deep", .data = "d\n" });

    var cwd_buf: [512]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];

    var sh = ShellState{ .allow_nested_elf = false };
    defer sh.deinit(alloc);
    sh.setCwd(cwd);

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);
    var err_out = std.ArrayListUnmanaged(u8).empty;
    defer err_out.deinit(alloc);

    // 1. Shell invocation (routes through native_toybox find when enabled).
    try std.testing.expectEqual(@as(i32, 0), runShellLine(alloc, &sh, "find . -maxdepth 2 -not -path '*.*'", "", &out, &err_out, null));
    try std.testing.expectEqual(@as(usize, 0), err_out.items.len);

    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), runShellLine(alloc, &sh, "find . -maxdepth 2 -not -path '*/.*'", "", &out, &err_out, null));
    try std.testing.expectEqual(@as(usize, 0), err_out.items.len);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "./README") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "./note.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "./sub/plain") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".hidden") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "too_deep") == null);

    // 2. Direct pure-Zig cmdFind fallback with `-not` and `!`.
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), cmdFind(alloc, &sh, &.{ ".", "-maxdepth", "2", "-not", "-path", "*.*" }, &out, &err_out, .{}));
    try std.testing.expectEqual(@as(usize, 0), err_out.items.len);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), cmdFind(alloc, &sh, &.{ "sub", "-maxdepth", "2", "-not", "-path", "*.*" }, &out, &err_out, .{}));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "sub/plain") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "sub/code.zig") == null);

    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i32, 0), cmdFind(alloc, &sh, &.{ ".", "-maxdepth", "2", "!", "-path", "*/.*" }, &out, &err_out, .{}));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "./README") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "./note.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "./sub/plain") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".hidden") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "too_deep") == null);
}
