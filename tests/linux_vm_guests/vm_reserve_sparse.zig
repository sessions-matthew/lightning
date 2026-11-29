//! Guest test: Sparse PROT_NONE virtual reservations + selective commit (`MAP_FIXED` / `mprotect`),
//! `madvise(MADV_DONTNEED)`, `mremap(MAYMOVE)`, and `munmap`.
//! Targets Go runtime `(*pageAlloc).sysInit` / `sysReserve` on iOS without exhausting host `vm_map`.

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

fn checkNoErr(rc: usize, code: u8) void {
    if (@as(isize, @bitCast(rc)) < 0) linux.exit_group(code);
}

pub fn main() u8 {
    const reserve_size: usize = 16 * 1024 * 1024 * 1024; // 16 GiB each (32 GiB total)
    const anon_priv = linux.MAP{ .TYPE = .PRIVATE, .ANONYMOUS = true };
    const anon_fixed = linux.MAP{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true };

    const a1 = linux.mmap(@ptrFromInt(0x00C0_0000_0000), reserve_size, .{}, anon_priv, -1, 0);
    checkNoErr(a1, 10);

    const a2 = linux.mmap(null, reserve_size, .{}, anon_priv, -1, 0);
    checkNoErr(a2, 11);

    // 1. Commit a 64 KiB slice inside `a1` via MAP_FIXED (Go sysMap pattern)
    const slice1_addr = a1 + 512 * 1024 * 1024;
    const s1 = linux.mmap(@ptrFromInt(slice1_addr), 64 * 1024, .{ .READ = true, .WRITE = true }, anon_fixed, -1, 0);
    checkNoErr(s1, 12);
    if (s1 != slice1_addr) return 13;

    const p1: [*]volatile u8 = @ptrFromInt(s1);
    p1[0] = 0x5A;
    p1[65535] = 0xA5;
    if (p1[0] != 0x5A or p1[65535] != 0xA5) return 14;

    // 2. Commit a 32 KiB slice inside `a2` via mprotect (Go sysUsed pattern)
    const slice2_addr = a2 + 1024 * 1024 * 1024;
    const mp_rc = linux.mprotect(@ptrFromInt(slice2_addr), 32 * 1024, .{ .READ = true, .WRITE = true });
    checkNoErr(mp_rc, 15);

    const p2: [*]volatile u8 = @ptrFromInt(slice2_addr);
    p2[123] = 0x3C;
    p2[32767] = 0xC3;
    if (p2[123] != 0x3C or p2[32767] != 0xC3) return 16;

    // 3. MADV_DONTNEED must zero committed anonymous pages cleanly
    checkNoErr(linux.madvise(@ptrFromInt(slice2_addr), 32 * 1024, linux.MADV.DONTNEED), 17);
    if (p2[123] != 0 or p2[32767] != 0) return 18;

    // 4. Small RW mmap -> mremap(MREMAP_MAYMOVE) preserving contents
    const mr_src = linux.mmap(null, 16 * 1024, .{ .READ = true, .WRITE = true }, anon_priv, -1, 0);
    checkNoErr(mr_src, 19);
    const pm: [*]volatile u8 = @ptrFromInt(mr_src);
    pm[4095] = 0x77;
    const mr_dst = linux.mremap(@ptrFromInt(mr_src), 16 * 1024, 48 * 1024, .{ .MAYMOVE = true }, null);
    checkNoErr(mr_dst, 20);
    const pm2: [*]volatile u8 = @ptrFromInt(mr_dst);
    if (pm2[4095] != 0x77) return 21;

    // 5. Partial & full unmaps on sparse reservations must succeed cleanly
    checkNoErr(linux.munmap(@ptrFromInt(mr_dst), 48 * 1024), 22);
    checkNoErr(linux.munmap(@ptrFromInt(a1), reserve_size), 23);
    checkNoErr(linux.munmap(@ptrFromInt(a2), reserve_size), 24);

    writeStr("PASS vm_reserve_sparse\n");
    return 0;
}
