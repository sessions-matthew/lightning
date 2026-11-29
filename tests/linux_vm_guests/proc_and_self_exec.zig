//! Guest test: `/proc/self/exe`, `/proc/self`, `/proc/<pid>/stat` (fields + starttime + ENOENT on reap),
//! `clone(CLONE_VM|CLONE_VFORK|SIGCHLD)` + `execve("/proc/self/exe")` + `wait4`, and shell hook `/usr/bin/uname`.
//! Targets Codex `app-server-daemon` (`pid_start.rs` / `pid_identity.rs`) and Go `os/exec` subprocess spawning.

const std = @import("std");
const linux = std.os.linux;

fn writeStr(s: []const u8) void {
    var off: usize = 0;
    while (off < s.len) {
        const rc = linux.write(1, s.ptr + off, s.len - off);
        if (@as(isize, @bitCast(rc)) <= 0) break;
        off += rc;
    }
}

fn readAllFd(fd: linux.fd_t, buf: []u8) usize {
    var pos: usize = 0;
    while (pos < buf.len) {
        const rc = linux.read(fd, buf.ptr + pos, buf.len - pos);
        const signed: isize = @bitCast(rc);
        if (signed < 0) {
            const err = linux.errno(rc);
            if (err == .INTR) continue;
            break;
        }
        if (signed == 0) break;
        pos += @intCast(signed);
    }
    return pos;
}

fn validateProcStat(stat_text: []const u8, expected_pid: i32, expected_ppid: ?i32) bool {
    const close_paren = std.mem.lastIndexOfScalar(u8, stat_text, ')') orelse return false;
    const open_paren = std.mem.indexOfScalar(u8, stat_text[0..close_paren], '(') orelse return false;
    const pid_str = std.mem.trim(u8, stat_text[0..open_paren], " \t");
    const parsed_pid = std.fmt.parseInt(i32, pid_str, 10) catch return false;
    if (parsed_pid != expected_pid) return false;
    const comm = stat_text[open_paren + 1 .. close_paren];
    if (comm.len == 0) return false;

    const rest = std.mem.trim(u8, stat_text[close_paren + 1 ..], " \t\r\n");
    var it = std.mem.tokenizeScalar(u8, rest, ' ');
    var fields: [24][]const u8 = undefined;
    var count: usize = 0;
    while (it.next()) |tok| {
        if (count < fields.len) fields[count] = tok;
        count += 1;
    }
    // Field 3 is state (idx 0), field 4 is ppid (idx 1), field 22 is starttime (idx 19).
    if (count < 22) return false;
    if (!std.mem.eql(u8, fields[0], "S") and !std.mem.eql(u8, fields[0], "R")) return false;
    const parsed_ppid = std.fmt.parseInt(i32, fields[1], 10) catch return false;
    if (expected_ppid) |ep| {
        if (parsed_ppid != ep) return false;
    }
    const start_ticks = std.fmt.parseInt(u64, fields[19], 10) catch return false;
    return start_ticks > 0;
}

noinline fn vforkExecPipeChild(
    path_z: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    stdin_fd: linux.fd_t,
    stdout_fd: linux.fd_t,
    close_a: linux.fd_t,
    close_b: linux.fd_t,
) isize {
    const flags: usize = linux.CLONE.VM | linux.CLONE.VFORK | @intFromEnum(linux.SIG.CHLD);
    const rc = linux.syscall2(.clone, flags, 0);
    const signed: isize = @bitCast(rc);
    if (signed == 0) {
        if (stdin_fd >= 0 and stdin_fd != 0) _ = linux.dup3(stdin_fd, 0, 0);
        if (stdout_fd >= 0 and stdout_fd != 1) _ = linux.dup3(stdout_fd, 1, 0);
        if (close_a > 2) _ = linux.close(close_a);
        if (close_b > 2) _ = linux.close(close_b);
        if (stdin_fd > 2) _ = linux.close(stdin_fd);
        if (stdout_fd > 2) _ = linux.close(stdout_fd);
        _ = linux.execve(path_z, argv, envp);
        linux.exit_group(127);
    }
    return signed;
}

noinline fn vforkResetSigAndExecShell(
    out_fd: linux.fd_t,
    close_fd: linux.fd_t,
    envp: [*:null]const ?[*:0]const u8,
) isize {
    const sh_path: [*:0]const u8 = "/bin/sh";
    var sh_argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "ls -la", null };
    var dfl_ksa: [32]u8 = @splat(0);
    const flags: usize = linux.CLONE.VM | linux.CLONE.VFORK | @intFromEnum(linux.SIG.CHLD);
    const rc = linux.syscall2(.clone, flags, 0);
    const signed: isize = @bitCast(rc);
    if (signed == 0) {
        _ = linux.syscall4(.rt_sigaction, @intFromEnum(linux.SIG.USR1), @intFromPtr(&dfl_ksa), 0, 8);
        if (out_fd >= 0 and out_fd != 1) _ = linux.dup3(out_fd, 1, 0);
        if (close_fd > 2) _ = linux.close(close_fd);
        if (out_fd > 2) _ = linux.close(out_fd);
        _ = linux.execve(sh_path, &sh_argv, envp);
        linux.exit_group(127);
    }
    return signed;
}

noinline fn vforkSetPgidAndExecZsh(
    out_fd: linux.fd_t,
    close_fd: linux.fd_t,
    envp: [*:null]const ?[*:0]const u8,
) isize {
    const zsh_path: [*:0]const u8 = "/bin/zsh";
    var zsh_argv = [_:null]?[*:0]const u8{ "/bin/zsh", "-c", "ls -la", null };
    const flags: usize = linux.CLONE.VM | linux.CLONE.VFORK | @intFromEnum(linux.SIG.CHLD);
    const rc = linux.syscall2(.clone, flags, 0);
    const signed: isize = @bitCast(rc);
    if (signed == 0) {
        _ = linux.syscall2(.setpgid, 0, 0);
        if (out_fd >= 0 and out_fd != 1) _ = linux.dup3(out_fd, 1, 0);
        if (close_fd > 2) _ = linux.close(close_fd);
        if (out_fd > 2) _ = linux.close(out_fd);
        _ = linux.execve(zsh_path, &zsh_argv, envp);
        linux.exit_group(127);
    }
    return signed;
}

noinline fn vforkPtySetsidCttyAndExecSh(
    pty_slave: linux.fd_t,
    close_master: linux.fd_t,
    cmd_z: [*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) isize {
    const sh_path: [*:0]const u8 = "/bin/sh";
    var sh_argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd_z, null };
    const flags: usize = linux.CLONE.VM | linux.CLONE.VFORK | @intFromEnum(linux.SIG.CHLD);
    const rc = linux.syscall2(.clone, flags, 0);
    const signed: isize = @bitCast(rc);
    if (signed == 0) {
        _ = linux.syscall0(.setsid);
        if (close_master > 2) _ = linux.close(close_master);
        if (pty_slave >= 0) {
            if (pty_slave != 0) _ = linux.dup3(pty_slave, 0, 0);
            if (pty_slave != 1) _ = linux.dup3(pty_slave, 1, 0);
            if (pty_slave != 2) _ = linux.dup3(pty_slave, 2, 0);
            if (pty_slave > 2) _ = linux.close(pty_slave);
        }
        const sctty_rc = linux.syscall3(.ioctl, 0, 0x540E, 0); // TIOCSCTTY
        if (@as(isize, @bitCast(sctty_rc)) < 0) linux.exit_group(91);
        _ = linux.execve(sh_path, &sh_argv, envp);
        linux.exit_group(127);
    }
    return signed;
}

noinline fn vforkExitGroupWithoutExec() isize {
    const flags: usize = linux.CLONE.VM | linux.CLONE.VFORK | @intFromEnum(linux.SIG.CHLD);
    const rc = linux.syscall2(.clone, flags, 0);
    const signed: isize = @bitCast(rc);
    if (signed == 0) {
        linux.exit_group(0);
    }
    return signed;
}

pub fn main() u8 {
    if (std.c.getenv("LIGHTNING_VM_CHILD_MODE") != null) {
        var b: [1]u8 = undefined;
        while (true) {
            const r = linux.read(0, &b, 1);
            const sr: isize = @bitCast(r);
            if (sr < 0 and linux.errno(r) == .INTR) continue;
            break;
        }
        var out_buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&out_buf, "CHILD_OK pid={d} ppid={d}\n", .{ linux.getpid(), linux.getppid() }) catch return 99;
        writeStr(msg);
        return 42;
    }

    const my_pid = linux.getpid();

    // 1. readlinkat /proc/self/exe and /proc/self
    var exe_link: [512]u8 = undefined;
    const exe_rc = linux.readlinkat(linux.AT.FDCWD, "/proc/self/exe", &exe_link, exe_link.len);
    const exe_signed: isize = @bitCast(exe_rc);
    if (exe_signed <= 0) return 10;

    var self_link: [64]u8 = undefined;
    const self_rc = linux.readlinkat(linux.AT.FDCWD, "/proc/self", &self_link, self_link.len);
    const self_signed: isize = @bitCast(self_rc);
    if (self_signed <= 0) return 11;
    const self_pid = std.fmt.parseInt(i32, self_link[0..@intCast(self_signed)], 10) catch return 12;
    if (self_pid != my_pid) return 13;

    // 2. Read & validate /proc/self/stat
    const stat_fd_rc = linux.openat(linux.AT.FDCWD, "/proc/self/stat", .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(stat_fd_rc)) < 0) return 14;
    const stat_fd: linux.fd_t = @intCast(stat_fd_rc);
    var stat_buf: [1024]u8 = undefined;
    const stat_len = readAllFd(stat_fd, &stat_buf);
    _ = linux.close(stat_fd);
    if (!validateProcStat(stat_buf[0..stat_len], my_pid, null)) return 15;

    // 3. vfork + execve("/proc/self/exe") with sync pipe so parent reads live /proc/<child_pid>/stat
    var sync_pipe: [2]linux.fd_t = undefined;
    var out_pipe: [2]linux.fd_t = undefined;
    if (@as(isize, @bitCast(linux.pipe2(&sync_pipe, .{}))) < 0) return 16;
    if (@as(isize, @bitCast(linux.pipe2(&out_pipe, .{}))) < 0) return 17;

    var argv_c = [_:null]?[*:0]const u8{ "proc_and_self_exec", null };
    const env_list = [_:null]?[*:0]const u8{
        "LIGHTNING_VM_CHILD_MODE=1",
        "PATH=/usr/local/bin:/usr/bin:/bin",
        null,
    };

    const cpid_signed = vforkExecPipeChild(
        "/proc/self/exe",
        &argv_c,
        &env_list,
        sync_pipe[0],
        out_pipe[1],
        sync_pipe[1],
        out_pipe[0],
    );
    _ = linux.close(sync_pipe[0]);
    _ = linux.close(out_pipe[1]);
    if (cpid_signed <= 0) return 18;
    const cpid: i32 = @intCast(cpid_signed);

    var cstat_path_buf: [64:0]u8 = @splat(0);
    const cstat_path = std.fmt.bufPrint(cstat_path_buf[0 .. cstat_path_buf.len - 1], "/proc/{d}/stat", .{cpid}) catch return 19;
    cstat_path_buf[cstat_path.len] = 0;
    const cstat_z: [*:0]const u8 = @ptrCast(cstat_path.ptr);

    const cstat_fd_rc = linux.openat(linux.AT.FDCWD, cstat_z, .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(cstat_fd_rc)) < 0) return 20;
    const cstat_fd: linux.fd_t = @intCast(cstat_fd_rc);
    const cstat_len = readAllFd(cstat_fd, &stat_buf);
    _ = linux.close(cstat_fd);
    if (!validateProcStat(stat_buf[0..cstat_len], cpid, my_pid)) return 21;

    // Release child, read output, wait4, and confirm /proc/<child_pid>/stat now fails with ENOENT
    _ = linux.write(sync_pipe[1], "!", 1);
    _ = linux.close(sync_pipe[1]);

    var child_out: [128]u8 = undefined;
    const child_out_len = readAllFd(out_pipe[0], &child_out);
    _ = linux.close(out_pipe[0]);

    var wstatus: i32 = 0;
    const wrc = linux.wait4(cpid, &wstatus, 0, null);
    if (@as(isize, @bitCast(wrc)) != cpid) return 22;
    if (((wstatus >> 8) & 0xFF) != 42) return 23;

    var expect_child_buf: [64]u8 = undefined;
    const expect_child = std.fmt.bufPrint(&expect_child_buf, "CHILD_OK pid={d} ppid={d}\n", .{ cpid, my_pid }) catch return 24;
    if (!std.mem.eql(u8, child_out[0..child_out_len], expect_child)) return 25;

    const dead_rc = linux.openat(linux.AT.FDCWD, cstat_z, .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(dead_rc)) >= 0) {
        _ = linux.close(@intCast(dead_rc));
        return 26;
    }

    // 4. vfork + execve("/usr/bin/uname", ["-s"]) via host posix_sh hook + pipe
    var u_pipe: [2]linux.fd_t = undefined;
    if (@as(isize, @bitCast(linux.pipe2(&u_pipe, .{}))) < 0) return 27;
    var u_argv = [_:null]?[*:0]const u8{ "uname", "-s", null };
    const u_pid = vforkExecPipeChild("/usr/bin/uname", &u_argv, &env_list, -1, u_pipe[1], u_pipe[0], -1);
    _ = linux.close(u_pipe[1]);
    if (u_pid <= 0) return 28;
    var u_out: [64]u8 = undefined;
    const u_len = readAllFd(u_pipe[0], &u_out);
    _ = linux.close(u_pipe[0]);
    var u_stat: i32 = 0;
    _ = linux.wait4(@intCast(u_pid), &u_stat, 0, null);
    if (std.mem.indexOf(u8, u_out[0..u_len], "Linux") == null) return 29;

    // 5. Go os/exec pattern: parent SIGUSR1 handler preserved across vfork rt_sigaction reset,
    //    /bin/sh -c "ls -la", waitid(P_PID, ..., WEXITED|WNOWAIT) followed by wait4
    const dummy_handler: linux.Sigaction.handler_fn = @ptrFromInt(0x123450);
    const usr1_sa = linux.Sigaction{
        .handler = .{ .handler = dummy_handler },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    if (@as(isize, @bitCast(linux.sigaction(.USR1, &usr1_sa, null))) != 0) return 30;

    var ls_pipe: [2]linux.fd_t = undefined;
    if (@as(isize, @bitCast(linux.pipe2(&ls_pipe, .{}))) < 0) return 31;
    const ls_pid_signed = vforkResetSigAndExecShell(ls_pipe[1], ls_pipe[0], &env_list);
    _ = linux.close(ls_pipe[1]);
    if (ls_pid_signed <= 0) return 32;
    const ls_pid: i32 = @intCast(ls_pid_signed);

    var old_sa: linux.Sigaction = undefined;
    if (@as(isize, @bitCast(linux.sigaction(.USR1, null, &old_sa))) != 0) return 33;
    if (old_sa.handler.handler != dummy_handler) return 34;

    var ls_out: [4096]u8 = undefined;
    const ls_len = readAllFd(ls_pipe[0], &ls_out);
    _ = linux.close(ls_pipe[0]);
    if (ls_len == 0) return 35;

    var si: linux.siginfo_t = std.mem.zeroes(linux.siginfo_t);
    var ru: linux.rusage = std.mem.zeroes(linux.rusage);
    const wid_rc = linux.waitid(.PID, ls_pid, &si, linux.W.EXITED | linux.W.NOWAIT, &ru);
    if (@as(isize, @bitCast(wid_rc)) != 0) return 36;
    const si_bytes = std.mem.asBytes(&si);
    const si_pid = std.mem.readInt(i32, si_bytes[16..20], .little);
    if (si_pid != ls_pid) return 37;

    var ls_stat: i32 = 0;
    const ls_w4 = linux.wait4(ls_pid, &ls_stat, 0, &ru);
    if (@as(isize, @bitCast(ls_w4)) != ls_pid) return 38;
    if (((ls_stat >> 8) & 0xFF) != 0) return 39;

    // 6. vfork + exit_group(0) without execve returns valid cpid > 0 (not 0) and is reapable
    const vf_exit_pid_signed = vforkExitGroupWithoutExec();
    if (vf_exit_pid_signed <= 0) return 40;
    const vf_exit_pid: i32 = @intCast(vf_exit_pid_signed);
    var vf_stat: i32 = 0;
    if (@as(isize, @bitCast(linux.wait4(vf_exit_pid, &vf_stat, 0, null))) != vf_exit_pid) return 41;
    if (((vf_stat >> 8) & 0xFF) != 0) return 42;

    // 7. Namespace operations fail cleanly with -EPERM
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER)) != .PERM) return 43;
    if (linux.errno(linux.syscall2(.clone, linux.CLONE.NEWUSER | @intFromEnum(linux.SIG.CHLD), 0)) != .PERM) return 44;

    // 8a. exebox / urpc.Local simulation: userns sysctl, socketpair/getsockopt/getsockname,
    //     epoll auto-purge on close, SCM_RIGHTS + MSG_CMSG_CLOEXEC + /bin/zsh -c "ls -la"
    const uns_rc = linux.openat(linux.AT.FDCWD, "/proc/sys/user/max_user_namespaces", .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(uns_rc)) < 0) return 45;
    var uns_buf: [16]u8 = undefined;
    const uns_len = readAllFd(@intCast(uns_rc), &uns_buf);
    _ = linux.close(@intCast(uns_rc));
    if (uns_len != 2 or !std.mem.eql(u8, uns_buf[0..2], "0\n")) return 46;

    var sv: [2]linux.fd_t = undefined;
    if (@as(isize, @bitCast(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &sv))) != 0) return 47;
    var opt_val: i32 = 0;
    var opt_len: linux.socklen_t = @sizeOf(i32);
    if (@as(isize, @bitCast(linux.getsockopt(sv[0], linux.SOL.SOCKET, linux.SO.TYPE, @ptrCast(&opt_val), &opt_len))) != 0) return 48;
    if (opt_val != linux.SOCK.STREAM) return 49;

    var sa_buf: [128]u8 = @splat(0);
    var sa_len: linux.socklen_t = sa_buf.len;
    if (@as(isize, @bitCast(linux.getsockname(sv[0], @ptrCast(@alignCast(&sa_buf)), &sa_len))) != 0) return 50;
    if (sa_len != 2) return 51;

    var urpc_pipe: [2]linux.fd_t = undefined;
    if (@as(isize, @bitCast(linux.pipe2(&urpc_pipe, .{}))) != 0) return 52;
    const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    if (@as(isize, @bitCast(ep_rc)) < 0) return 53;
    const ep: linux.fd_t = @intCast(ep_rc);
    var epev = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .u64 = 1 } };
    if (@as(isize, @bitCast(linux.epoll_ctl(ep, linux.EPOLL.CTL_ADD, urpc_pipe[0], &epev))) != 0) return 54;
    // Close read end without EPOLL_CTL_DEL, then recreate pipe and re-add to prove auto-purge
    _ = linux.close(urpc_pipe[0]);
    _ = linux.close(urpc_pipe[1]);
    if (@as(isize, @bitCast(linux.pipe2(&urpc_pipe, .{}))) != 0) return 55;
    if (@as(isize, @bitCast(linux.epoll_ctl(ep, linux.EPOLL.CTL_ADD, urpc_pipe[0], &epev))) != 0) return 56;
    _ = linux.close(ep);

    var s_iov = [_]std.posix.iovec_const{
        .{ .base = "URPC", .len = 4 },
        .{ .base = "_OK", .len = 3 },
    };
    var s_ctrl: [32]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
    const sc_hdr: *linux.cmsghdr = @ptrCast(@alignCast(&s_ctrl));
    sc_hdr.* = .{ .len = @sizeOf(linux.cmsghdr) + 4, .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
    std.mem.writeInt(i32, s_ctrl[@sizeOf(linux.cmsghdr)..][0..4], urpc_pipe[1], .little);
    const smsg = linux.msghdr_const{
        .name = null,
        .namelen = 0,
        .iov = &s_iov,
        .iovlen = s_iov.len,
        .control = &s_ctrl,
        .controllen = (@sizeOf(linux.cmsghdr) + 4 + 7) & ~@as(usize, 7),
        .flags = 0,
    };
    if (@as(isize, @bitCast(linux.sendmsg(sv[0], &smsg, 0))) != 7) return 57;
    _ = linux.close(urpc_pipe[1]);

    var r_b1: [4]u8 = undefined;
    var r_b2: [8]u8 = undefined;
    var r_iov = [_]std.posix.iovec{
        .{ .base = &r_b1, .len = 4 },
        .{ .base = &r_b2, .len = 8 },
    };
    var r_ctrl: [64]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
    var rmsg = linux.msghdr{
        .name = null,
        .namelen = 0,
        .iov = &r_iov,
        .iovlen = r_iov.len,
        .control = &r_ctrl,
        .controllen = r_ctrl.len,
        .flags = 0,
    };
    if (@as(isize, @bitCast(linux.recvmsg(sv[1], &rmsg, linux.MSG.CMSG_CLOEXEC))) != 7) return 58;
    if (!std.mem.eql(u8, &r_b1, "URPC") or !std.mem.eql(u8, r_b2[0..3], "_OK")) return 59;
    if (rmsg.controllen < @sizeOf(linux.cmsghdr) + 4) return 60;
    const passed_wfd = std.mem.readInt(i32, r_ctrl[@sizeOf(linux.cmsghdr)..][0..4], .little);
    if (passed_wfd < 3) return 61;
    const fd_flags = linux.fcntl(passed_wfd, linux.F.GETFD, 0);
    if ((fd_flags & 1) == 0) return 62; // FD_CLOEXEC missing

    // Follow-up control-free recvmsg resets controllen to 0
    var n_siov = [_]std.posix.iovec_const{.{ .base = "NEXT", .len = 4 }};
    const n_smsg = linux.msghdr_const{ .name = null, .namelen = 0, .iov = &n_siov, .iovlen = 1, .control = null, .controllen = 0, .flags = 0 };
    if (@as(isize, @bitCast(linux.sendmsg(sv[0], &n_smsg, 0))) != 4) return 63;
    var n_buf: [8]u8 = undefined;
    var n_riov = [_]std.posix.iovec{.{ .base = &n_buf, .len = 8 }};
    var n_ctrl: [64]u8 align(8) = @splat(0xAA);
    var n_rmsg = linux.msghdr{ .name = null, .namelen = 0, .iov = &n_riov, .iovlen = 1, .control = &n_ctrl, .controllen = n_ctrl.len, .flags = 0 };
    if (@as(isize, @bitCast(linux.recvmsg(sv[1], &n_rmsg, 0))) != 4) return 64;
    if (!std.mem.eql(u8, n_buf[0..4], "NEXT") or n_rmsg.controllen != 0) return 65;

    const zsh_pid_s = vforkSetPgidAndExecZsh(passed_wfd, urpc_pipe[0], &env_list);
    _ = linux.close(passed_wfd);
    if (zsh_pid_s <= 0) return 66;
    var zsh_out: [4096]u8 = undefined;
    const zsh_len = readAllFd(urpc_pipe[0], &zsh_out);
    _ = linux.close(urpc_pipe[0]);
    var zsh_stat: i32 = 0;
    if (@as(isize, @bitCast(linux.wait4(@intCast(zsh_pid_s), &zsh_stat, 0, null))) != zsh_pid_s) return 67;
    if (((zsh_stat >> 8) & 0xFF) != 0) return 68;
    if (zsh_len == 0 or std.mem.indexOf(u8, zsh_out[0..zsh_len], "..") == null) return 69;

    // 8b. TUI stdin epoll(fd 0) + PTY /dev/ptmx -> /dev/pts/<N> -> SCM_RIGHTS ->
    //     vfork #1 (/bin/sh -c "ls -la") -> stdin epoll STILL wakes ->
    //     vfork #2 (/bin/sh -c "find . -maxdepth 2 -not -path '*.*' && find . -maxdepth 2 -not -path '*/.*'") ->
    //     stdin epoll STILL wakes.
    var stdin_sim: [2]linux.fd_t = undefined;
    if (@as(isize, @bitCast(linux.pipe2(&stdin_sim, .{}))) != 0) return 80;
    if (@as(isize, @bitCast(linux.dup3(stdin_sim[0], 0, 0))) != 0) return 81;
    _ = linux.close(stdin_sim[0]);
    defer _ = linux.close(stdin_sim[1]);

    const tui_ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    if (@as(isize, @bitCast(tui_ep_rc)) < 0) return 82;
    const tui_ep: linux.fd_t = @intCast(tui_ep_rc);
    defer _ = linux.close(tui_ep);

    var tui_ev = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .u64 = 0x51D0 } };
    if (@as(isize, @bitCast(linux.epoll_ctl(tui_ep, linux.EPOLL.CTL_ADD, 0, &tui_ev))) != 0) return 83;

    const ptmx_rc = linux.openat(linux.AT.FDCWD, "/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
    if (@as(isize, @bitCast(ptmx_rc)) < 0) return 70;
    const ptmx_fd: linux.fd_t = @intCast(ptmx_rc);
    defer _ = linux.close(ptmx_fd);

    var ptn: u32 = 0;
    if (@as(isize, @bitCast(linux.syscall3(.ioctl, @intCast(ptmx_fd), 0x8004_5430, @intFromPtr(&ptn)))) != 0) return 71;
    var pts_path_buf: [32]u8 = undefined;
    const pts_z = std.fmt.bufPrintSentinel(&pts_path_buf, "/dev/pts/{d}", .{ptn}, 0) catch return 72;
    const pts_rc = linux.openat(linux.AT.FDCWD, pts_z, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
    if (@as(isize, @bitCast(pts_rc)) < 0) return 73;
    const pts_fd: linux.fd_t = @intCast(pts_rc);

    var pty_iov = [_]std.posix.iovec_const{.{ .base = "P", .len = 1 }};
    std.mem.writeInt(i32, s_ctrl[@sizeOf(linux.cmsghdr)..][0..4], pts_fd, .little);
    const pty_smsg = linux.msghdr_const{
        .name = null,
        .namelen = 0,
        .iov = &pty_iov,
        .iovlen = 1,
        .control = &s_ctrl,
        .controllen = (@sizeOf(linux.cmsghdr) + 4 + 7) & ~@as(usize, 7),
        .flags = 0,
    };
    if (@as(isize, @bitCast(linux.sendmsg(sv[0], &pty_smsg, 0))) != 1) return 74;
    _ = linux.close(pts_fd);

    var pr_b: [4]u8 = undefined;
    var pty_riov = [_]std.posix.iovec{.{ .base = &pr_b, .len = pr_b.len }};
    var pty_rmsg = linux.msghdr{ .name = null, .namelen = 0, .iov = &pty_riov, .iovlen = 1, .control = &r_ctrl, .controllen = r_ctrl.len, .flags = 0 };
    if (@as(isize, @bitCast(linux.recvmsg(sv[1], &pty_rmsg, linux.MSG.CMSG_CLOEXEC))) != 1) return 75;
    const recv_pty_fd = std.mem.readInt(i32, r_ctrl[@sizeOf(linux.cmsghdr)..][0..4], .little);
    _ = linux.close(sv[0]);
    _ = linux.close(sv[1]);

    const pty_pid_s = vforkPtySetsidCttyAndExecSh(recv_pty_fd, ptmx_fd, "ls -la", &env_list);
    _ = linux.close(recv_pty_fd);
    if (pty_pid_s <= 0) return 76;
    var pty_out: [4096]u8 = undefined;
    const pty_len = readAllFd(ptmx_fd, &pty_out);
    var pty_stat: i32 = 0;
    if (@as(isize, @bitCast(linux.wait4(@intCast(pty_pid_s), &pty_stat, 0, null))) != pty_pid_s) return 77;
    if (((pty_stat >> 8) & 0xFF) != 0) return 78;
    if (pty_len == 0 or std.mem.indexOf(u8, pty_out[0..pty_len], "..") == null) return 79;

    // Verify fd 0 (stdin) epoll watch survived vfork + dup3(pts, 0/1/2) + execve.
    if (@as(isize, @bitCast(linux.write(stdin_sim[1], "y", 1))) != 1) return 84;
    var ready_ev: [1]linux.epoll_event = undefined;
    const epw1 = linux.epoll_pwait(tui_ep, &ready_ev, 1, 0, null);
    if (@as(isize, @bitCast(epw1)) != 1 or ready_ev[0].data.u64 != 0x51D0) return 85;
    var kb: [1]u8 = undefined;
    if (@as(isize, @bitCast(linux.read(0, &kb, 1))) != 1 or kb[0] != 'y') return 86;

    // Create a visible file and run second PTY child executing `find . -maxdepth 2 -not -path '*.*' && find . -maxdepth 2 -not -path '*/.*'`.
    const vis_rc = linux.openat(linux.AT.FDCWD, "visible_item", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (@as(isize, @bitCast(vis_rc)) < 0) return 87;
    _ = linux.close(@intCast(vis_rc));

    const ptmx2_rc = linux.openat(linux.AT.FDCWD, "/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
    if (@as(isize, @bitCast(ptmx2_rc)) < 0) return 88;
    const ptmx2_fd: linux.fd_t = @intCast(ptmx2_rc);
    defer _ = linux.close(ptmx2_fd);

    var ptn2: u32 = 0;
    if (@as(isize, @bitCast(linux.syscall3(.ioctl, @intCast(ptmx2_fd), 0x8004_5430, @intFromPtr(&ptn2)))) != 0) return 89;
    var pts2_buf: [32]u8 = undefined;
    const pts2_z = std.fmt.bufPrintSentinel(&pts2_buf, "/dev/pts/{d}", .{ptn2}, 0) catch return 90;
    const pts2_rc = linux.openat(linux.AT.FDCWD, pts2_z, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
    if (@as(isize, @bitCast(pts2_rc)) < 0) return 91;
    const pts2_fd: linux.fd_t = @intCast(pts2_rc);

    const pty2_pid_s = vforkPtySetsidCttyAndExecSh(
        pts2_fd,
        ptmx2_fd,
        "find . -maxdepth 2 -not -path '*.*' && find . -maxdepth 2 -not -path '*/.*'",
        &env_list,
    );
    _ = linux.close(pts2_fd);
    if (pty2_pid_s <= 0) return 92;
    var find_out: [4096]u8 = undefined;
    const find_len = readAllFd(ptmx2_fd, &find_out);
    var find_stat: i32 = 0;
    if (@as(isize, @bitCast(linux.wait4(@intCast(pty2_pid_s), &find_stat, 0, null))) != pty2_pid_s) return 93;
    if (((find_stat >> 8) & 0xFF) != 0) return 94;
    if (find_len == 0 or std.mem.indexOf(u8, find_out[0..find_len], "visible_item") == null) return 95;

    if (@as(isize, @bitCast(linux.write(stdin_sim[1], "n", 1))) != 1) return 96;
    const epw2 = linux.epoll_pwait(tui_ep, &ready_ev, 1, 0, null);
    if (@as(isize, @bitCast(epw2)) != 1 or ready_ev[0].data.u64 != 0x51D0) return 97;

    writeStr("PASS proc_and_self_exec\n");
    return 0;
}
