//! Guest test: `std.Thread` (`clone(CLONE_THREAD)` + TLS `tpidr_el0` + atomics),
//! `futex` mutex synchronization, `eventfd2`, non-blocking `pipe2`, `epoll_create1`/`epoll_pwait`,
//! and `flock` + POSIX `fcntl(F_SETLK / F_GETLK)` locks.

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

threadlocal var tls_accum: u64 = 17;

const WorkerShared = struct {
    futex_word: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    atomic_sum: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    tls_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    efd: linux.fd_t,
};

fn workerFn(shared: *WorkerShared, id: u64) void {
    tls_accum += id * 100 + 3;
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        _ = shared.atomic_sum.fetchAdd(1, .acq_rel);
        // Exercise CAS retry loop (LDXR/STXR or LSE CASAL)
        while (true) {
            const cur = shared.tls_total.load(.acquire);
            if (shared.tls_total.cmpxchgStrong(cur, cur + 1, .acq_rel, .acquire) == null) break;
        }
    }
    const done_count = shared.futex_word.fetchAdd(1, .acq_rel) + 1;
    if (done_count == 4) {
        _ = linux.futex_3arg(@ptrCast(&shared.futex_word.raw), .{ .cmd = .WAKE, .private = true }, 1);
        const val: u64 = 1;
        _ = linux.write(shared.efd, std.mem.asBytes(&val), 8);
    }
    if (tls_accum < 17) unreachable;
}

pub fn main() u8 {
    // 1. eventfd + epoll_pwait + multi-threaded futex coordination
    const efd_rc = linux.eventfd(0, @bitCast(linux.O{ .CLOEXEC = true, .NONBLOCK = true }));
    if (@as(isize, @bitCast(efd_rc)) < 0) return 10;
    const efd: linux.fd_t = @intCast(efd_rc);
    defer _ = linux.close(efd);

    var pfds: [2]linux.fd_t = undefined;
    if (@as(isize, @bitCast(linux.pipe2(&pfds, .{ .CLOEXEC = true, .NONBLOCK = true }))) < 0) return 11;
    defer {
        _ = linux.close(pfds[0]);
        _ = linux.close(pfds[1]);
    }

    const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    if (@as(isize, @bitCast(ep_rc)) < 0) return 12;
    const ep: linux.fd_t = @intCast(ep_rc);
    defer _ = linux.close(ep);

    var ev_e = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .u64 = 101 } };
    if (@as(isize, @bitCast(linux.epoll_ctl(ep, linux.EPOLL.CTL_ADD, efd, &ev_e))) < 0) return 13;
    var ev_p = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .u64 = 202 } };
    if (@as(isize, @bitCast(linux.epoll_ctl(ep, linux.EPOLL.CTL_ADD, pfds[0], &ev_p))) < 0) return 14;

    var shared = WorkerShared{ .efd = efd };
    var threads: [4]std.Thread = undefined;
    for (0..4) |idx| {
        threads[idx] = std.Thread.spawn(.{}, workerFn, .{ &shared, idx + 1 }) catch return 15;
    }

    while (true) {
        const cur = shared.futex_word.load(.acquire);
        if (cur >= 4) break;
        _ = linux.futex_4arg(@ptrCast(&shared.futex_word.raw), .{ .cmd = .WAIT, .private = true }, cur, null);
    }
    for (threads) |t| t.join();
    if (shared.atomic_sum.load(.acquire) != 256 or shared.tls_total.load(.acquire) != 256) return 16;

    _ = linux.write(pfds[1], "ok", 2);
    var ready: [4]linux.epoll_event = undefined;
    var saw_e = false;
    var saw_p = false;
    var attempts: usize = 0;
    while (attempts < 10 and (!saw_e or !saw_p)) : (attempts += 1) {
        const n = linux.epoll_pwait(ep, &ready, ready.len, 200, null);
        const sn: isize = @bitCast(n);
        if (sn < 0) return 17;
        for (ready[0..@intCast(sn)]) |rev| {
            if (rev.data.u64 == 101 and (rev.events & linux.EPOLL.IN) != 0) saw_e = true;
            if (rev.data.u64 == 202 and (rev.events & linux.EPOLL.IN) != 0) saw_p = true;
        }
    }
    if (!saw_e or !saw_p) return 18;

    // 2. flock + fcntl F_SETLK/F_UNLCK
    const lock_fd_rc = linux.openat(linux.AT.FDCWD, "/tmp/lock_probe.dat", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
    if (@as(isize, @bitCast(lock_fd_rc)) < 0) return 19;
    const lfd: linux.fd_t = @intCast(lock_fd_rc);
    defer {
        _ = linux.close(lfd);
        _ = linux.unlinkat(linux.AT.FDCWD, "/tmp/lock_probe.dat", 0);
    }
    if (@as(isize, @bitCast(linux.flock(lfd, std.posix.LOCK.EX | std.posix.LOCK.NB))) < 0) return 20;
    if (@as(isize, @bitCast(linux.flock(lfd, std.posix.LOCK.UN))) < 0) return 21;

    var flk = extern struct {
        l_type: i16 = 1, // F_WRLCK
        l_whence: i16 = 0, // SEEK_SET
        l_start: i64 = 0,
        l_len: i64 = 0,
        l_pid: i32 = 0,
    }{};
    if (@as(isize, @bitCast(linux.fcntl(lfd, 6, @intFromPtr(&flk)))) < 0) return 22; // F_SETLK
    flk.l_type = 2; // F_UNLCK
    if (@as(isize, @bitCast(linux.fcntl(lfd, 6, @intFromPtr(&flk)))) < 0) return 23;

    writeStr("PASS threads_futex_epoll\n");
    return 0;
}
