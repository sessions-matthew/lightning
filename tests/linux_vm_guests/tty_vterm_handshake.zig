//! Guest test: Interactive TTY/VTerm handshake over `/dev/tty` and `VTerm`/`WasmShell` bridge.
//! Exercises `TCGETS`, `TCGETS2`/`TCSETS2` raw mode, `TIOCGWINSZ`, alt-screen `\x1b[?1049h`,
//! DSR `\x1b[6n`, Kitty `\x1b[?u`, DA1 `\x1b[c`, and XTVERSION `\x1b[>q`.

const std = @import("std");
const linux = std.os.linux;

fn writeAllFd(fd: linux.fd_t, s: []const u8) void {
    var off: usize = 0;
    while (off < s.len) {
        const rc = linux.write(fd, s.ptr + off, s.len - off);
        const signed: isize = @bitCast(rc);
        if (signed <= 0) break;
        off += @intCast(signed);
    }
}

pub fn main() u8 {
    var orig_t2: [44]u8 = @splat(0);
    if (@as(isize, @bitCast(linux.ioctl(1, 0x802C_542A, @intFromPtr(&orig_t2)))) < 0) return 10; // TCGETS2

    const Winsize = extern struct { ws_row: u16, ws_col: u16, ws_xpixel: u16, ws_ypixel: u16 };
    var ws: Winsize = .{ .ws_row = 0, .ws_col = 0, .ws_xpixel = 0, .ws_ypixel = 0 };
    if (@as(isize, @bitCast(linux.ioctl(1, 0x5413, @intFromPtr(&ws)))) < 0) return 11; // TIOCGWINSZ
    if (ws.ws_row == 0 or ws.ws_col == 0) return 12;

    // Enter raw output mode (clear c_oflag OPOST & c_lflag ICANON/ECHO)
    var raw_t2 = orig_t2;
    std.mem.writeInt(u32, raw_t2[4..8], 0, .little); // c_oflag = 0
    std.mem.writeInt(u32, raw_t2[12..16], 0, .little); // c_lflag = 0
    if (@as(isize, @bitCast(linux.ioctl(1, 0x402C_542B, @intFromPtr(&raw_t2)))) < 0) return 13; // TCSETS2
    defer _ = linux.ioctl(1, 0x402C_542B, @intFromPtr(&orig_t2));

    const tty_rc = linux.openat(linux.AT.FDCWD, "/dev/tty", .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
    if (@as(isize, @bitCast(tty_rc)) < 0) return 14;
    const tty_fd: linux.fd_t = @intCast(tty_rc);
    defer _ = linux.close(tty_fd);

    // Move to row 5 col 12 on alt screen and issue DSR, Kitty, DA1, XTVERSION queries.
    writeAllFd(tty_fd, "\x1b[?1049h\x1b[5;12H\x1b[6n\x1b[?u\x1b[c\x1b[>q");

    var rx_buf: [512]u8 = undefined;
    var rx_len: usize = 0;
    var pfd = [1]linux.pollfd{.{ .fd = tty_fd, .events = linux.POLL.IN, .revents = 0 }};

    var iters: usize = 0;
    while (iters < 40 and rx_len < rx_buf.len) : (iters += 1) {
        const s = rx_buf[0..rx_len];
        if (std.mem.indexOf(u8, s, "\x1b[5;12R") != null and
            std.mem.indexOf(u8, s, "\x1b[?0u") != null and
            std.mem.indexOf(u8, s, "\x1b[?62;22c") != null and
            std.mem.indexOf(u8, s, "xterm(276)") != null)
        {
            writeAllFd(tty_fd, "\x1b[?1049l");
            writeAllFd(1, "PASS tty_vterm_handshake\n");
            return 0;
        }

        const prc = linux.poll(&pfd, 1, 50);
        if (@as(isize, @bitCast(prc)) > 0) {
            const rn = linux.read(tty_fd, rx_buf[rx_len..].ptr, rx_buf.len - rx_len);
            const rns: isize = @bitCast(rn);
            if (rns > 0) rx_len += @intCast(rns);
        }
    }

    writeAllFd(tty_fd, "\x1b[?1049l");
    return 15;
}
