//! Guest test: `AF_UNIX` stream socket bind/listen/connect/sendto/recvfrom over `/tmp/...`
//! when `Documents` on the host is >96 bytes (exceeding Darwin's 104-byte `sun_path` limit)
//! while guest `TMPDIR` remains `/tmp` (< 108-byte Linux `SUN_LEN`).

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

fn fillUnixAddr(path: []const u8) linux.sockaddr.un {
    var addr = linux.sockaddr.un{
        .family = linux.AF.UNIX,
        .path = @splat(0),
    };
    const n = @min(path.len, addr.path.len - 1);
    @memcpy(addr.path[0..n], path[0..n]);
    return addr;
}

const sock_path: []const u8 = "/tmp/deep_ios_sock_dir_alpha_beta_gamma_delta/daemon.sock";

fn clientThreadFn() void {
    const cfd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM, 0);
    if (@as(isize, @bitCast(cfd_rc)) < 0) return;
    const cfd: linux.fd_t = @intCast(cfd_rc);
    defer _ = linux.close(cfd);

    var addr = fillUnixAddr(sock_path);
    const addr_len: linux.socklen_t = @intCast(2 + sock_path.len + 1);
    const conn_rc = linux.connect(cfd, @ptrCast(&addr), addr_len);
    if (@as(isize, @bitCast(conn_rc)) < 0) return;

    var so_err: i32 = -1;
    var opt_len: linux.socklen_t = @sizeOf(i32);
    const gs_rc = linux.getsockopt(cfd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&so_err), &opt_len);
    if (@as(isize, @bitCast(gs_rc)) < 0 or so_err != 0) return;

    const req = "ping-long-unix";
    _ = linux.sendto(cfd, req.ptr, req.len, 0, null, 0);

    var resp: [32]u8 = undefined;
    const r = linux.recvfrom(cfd, &resp, resp.len, 0, null, null);
    const rs: isize = @bitCast(r);
    if (rs <= 0) return;
}

pub fn main() u8 {
    if (std.c.getenv("TMPDIR")) |t| {
        const ts = std.mem.span(t);
        if (ts.len >= 108) return 10;
    }

    _ = linux.mkdirat(linux.AT.FDCWD, "/tmp/deep_ios_sock_dir_alpha_beta_gamma_delta", 0o755);
    _ = linux.unlinkat(linux.AT.FDCWD, "/tmp/deep_ios_sock_dir_alpha_beta_gamma_delta/daemon.sock", 0);

    const sfd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM, 0);
    if (@as(isize, @bitCast(sfd_rc)) < 0) return 11;
    const sfd: linux.fd_t = @intCast(sfd_rc);
    defer _ = linux.close(sfd);

    var addr = fillUnixAddr(sock_path);
    const addr_len: linux.socklen_t = @intCast(2 + sock_path.len + 1);
    if (@as(isize, @bitCast(linux.bind(sfd, @ptrCast(&addr), addr_len))) < 0) return 12;
    defer _ = linux.unlinkat(linux.AT.FDCWD, "/tmp/deep_ios_sock_dir_alpha_beta_gamma_delta/daemon.sock", 0);

    if (@as(isize, @bitCast(linux.listen(sfd, 4))) < 0) return 13;

    const th = std.Thread.spawn(.{}, clientThreadFn, .{}) catch return 14;

    const afd_rc = linux.accept4(sfd, null, null, linux.SOCK.CLOEXEC);
    if (@as(isize, @bitCast(afd_rc)) < 0) {
        th.join();
        return 15;
    }
    const afd: linux.fd_t = @intCast(afd_rc);

    var req_buf: [64]u8 = undefined;
    const rn = linux.recvfrom(afd, &req_buf, req_buf.len, 0, null, null);
    const rs: isize = @bitCast(rn);
    if (rs <= 0 or !std.mem.eql(u8, req_buf[0..@intCast(rs)], "ping-long-unix")) {
        _ = linux.close(afd);
        th.join();
        return 16;
    }

    const reply = "pong-long-unix";
    if (@as(isize, @bitCast(linux.sendto(afd, reply.ptr, reply.len, 0, null, 0))) != @as(isize, reply.len)) {
        _ = linux.close(afd);
        th.join();
        return 17;
    }

    _ = linux.close(afd);
    th.join();
    writeStr("PASS unix_socket_longpath\n");
    return 0;
}
