//! Targeted Guest Benchmark 6: Non-Blocking Pipe + `epoll_pwait` + `eventfd` + `std.Thread` RPC
//!
//! Models Tokio (`codex`) SSE / Go (`agy`) `netpoll` I/O ping-pong across 2 pipes + `eventfd2`
//! monitored via `epoll_create1` / `epoll_ctl` / `epoll_pwait`.

const std = @import("std");
const linux = std.os.linux;

const RpcArgs = struct {
    req_r: linux.fd_t,
    resp_w: linux.fd_t,
    ep_done: linux.fd_t,
    rounds: usize,
    failed: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
};

fn readExactNonblock(ep: linux.fd_t, fd: linux.fd_t, dst: []u8) bool {
    var ready: [2]linux.epoll_event = undefined;
    var off: usize = 0;
    while (off < dst.len) {
        const rc = linux.read(fd, dst[off..].ptr, dst.len - off);
        const s: isize = @bitCast(rc);
        if (s > 0) {
            off += @intCast(s);
            continue;
        }
        if (s == 0) return false;
        const n = linux.epoll_pwait(ep, &ready, ready.len, 1000, null);
        if (@as(isize, @bitCast(n)) <= 0) return false;
    }
    return true;
}

fn writeAllFd(fd: linux.fd_t, src: []const u8) bool {
    var off: usize = 0;
    while (off < src.len) {
        const rc = linux.write(fd, src[off..].ptr, src.len - off);
        const s: isize = @bitCast(rc);
        if (s > 0) {
            off += @intCast(s);
            continue;
        }
        if (s == -11 or s == -4) continue;
        return false;
    }
    return true;
}

fn workerMain(args: *RpcArgs) void {
    const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    if (@as(isize, @bitCast(ep_rc)) < 0) {
        args.failed.store(1, .release);
        return;
    }
    const ep: linux.fd_t = @intCast(ep_rc);
    defer _ = linux.close(ep);

    var ev = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .u64 = 1 } };
    if (@as(isize, @bitCast(linux.epoll_ctl(ep, linux.EPOLL.CTL_ADD, args.req_r, &ev))) < 0) {
        args.failed.store(2, .release);
        return;
    }

    var buf: [256]u8 = undefined;
    var r: usize = 0;
    while (r < args.rounds) : (r += 1) {
        if (!readExactNonblock(ep, args.req_r, &buf)) {
            args.failed.store(3, .release);
            return;
        }
        buf[0] ^= 0x5A;
        if (!writeAllFd(args.resp_w, &buf)) {
            args.failed.store(4, .release);
            return;
        }
    }
    const done_v: u64 = 1;
    _ = writeAllFd(args.ep_done, std.mem.asBytes(&done_v));
}

pub fn main() u8 {
    var req_p: [2]linux.fd_t = undefined;
    var resp_p: [2]linux.fd_t = undefined;
    if (@as(isize, @bitCast(linux.pipe2(&req_p, .{ .CLOEXEC = true, .NONBLOCK = true }))) < 0) return 10;
    defer {
        _ = linux.close(req_p[0]);
        _ = linux.close(req_p[1]);
    }
    if (@as(isize, @bitCast(linux.pipe2(&resp_p, .{ .CLOEXEC = true, .NONBLOCK = true }))) < 0) return 11;
    defer {
        _ = linux.close(resp_p[0]);
        _ = linux.close(resp_p[1]);
    }

    const efd_rc = linux.eventfd(0, @bitCast(linux.O{ .CLOEXEC = true, .NONBLOCK = true }));
    if (@as(isize, @bitCast(efd_rc)) < 0) return 12;
    const efd: linux.fd_t = @intCast(efd_rc);
    defer _ = linux.close(efd);

    const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    if (@as(isize, @bitCast(ep_rc)) < 0) return 13;
    const ep: linux.fd_t = @intCast(ep_rc);
    defer _ = linux.close(ep);

    var ev_resp = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .u64 = 10 } };
    if (@as(isize, @bitCast(linux.epoll_ctl(ep, linux.EPOLL.CTL_ADD, resp_p[0], &ev_resp))) < 0) return 14;
    var ev_done = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .u64 = 20 } };
    if (@as(isize, @bitCast(linux.epoll_ctl(ep, linux.EPOLL.CTL_ADD, efd, &ev_done))) < 0) return 15;

    const rounds: usize = 6000;
    var args = RpcArgs{
        .req_r = req_p[0],
        .resp_w = resp_p[1],
        .ep_done = efd,
        .rounds = rounds,
    };

    const th = std.Thread.spawn(.{}, workerMain, .{&args}) catch return 16;

    var send_buf: [256]u8 = @splat(0x33);
    var recv_buf: [256]u8 = undefined;
    var r: usize = 0;
    while (r < rounds) : (r += 1) {
        send_buf[0] = @truncate(r);
        if (!writeAllFd(req_p[1], &send_buf)) return 17;
        if (!readExactNonblock(ep, resp_p[0], &recv_buf)) return 18;
        if (recv_buf[0] != (@as(u8, @truncate(r)) ^ 0x5A)) return 19;
    }

    th.join();
    if (args.failed.load(.acquire) != 0) return 20 + args.failed.load(.acquire);
    return 0;
}
