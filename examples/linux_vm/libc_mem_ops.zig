//! Targeted Guest Benchmark 5: Musl Libc Bulk `memcpy`/`memmove`/`memset`/`memcmp`/`strlen`
//!
//! Invokes statically linked musl `memcpy`, `memmove` (both overlapping forward and backward),
//! `memset`, `memcmp`, and `strlen` across buffers from 64 B to 16 KB (~64 MB total traffic).

const std = @import("std");

extern "c" fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) [*]u8;
extern "c" fn memmove(dst: [*]u8, src: [*]const u8, n: usize) [*]u8;
extern "c" fn memset(dst: [*]u8, c: c_int, n: usize) [*]u8;
extern "c" fn memcmp(s1: [*]const u8, s2: [*]const u8, n: usize) c_int;
extern "c" fn strlen(s: [*:0]const u8) usize;

const MemcpyFn = *const fn ([*]u8, [*]const u8, usize) callconv(.c) [*]u8;
const MemmoveFn = *const fn ([*]u8, [*]const u8, usize) callconv(.c) [*]u8;
const MemsetFn = *const fn ([*]u8, c_int, usize) callconv(.c) [*]u8;
const MemcmpFn = *const fn ([*]const u8, [*]const u8, usize) callconv(.c) c_int;
const StrlenFn = *const fn ([*:0]const u8) callconv(.c) usize;

pub fn main() u8 {
    var f_memcpy: MemcpyFn = &memcpy;
    var f_memmove: MemmoveFn = &memmove;
    var f_memset: MemsetFn = &memset;
    var f_memcmp: MemcmpFn = &memcmp;
    var f_strlen: StrlenFn = &strlen;

    const p_memcpy = @as(*const volatile MemcpyFn, &f_memcpy).*;
    const p_memmove = @as(*const volatile MemmoveFn, &f_memmove).*;
    const p_memset = @as(*const volatile MemsetFn, &f_memset).*;
    const p_memcmp = @as(*const volatile MemcmpFn, &f_memcmp).*;
    const p_strlen = @as(*const volatile StrlenFn, &f_strlen).*;

    var buf_a: [16384 + 64]u8 align(16) = undefined;
    var buf_b: [16384 + 64]u8 align(16) = undefined;

    _ = p_memset(&buf_a, 'K', buf_a.len);
    buf_a[16383] = 0;

    var total: usize = 0;
    var round: usize = 0;
    while (round < 800) : (round += 1) {
        const fill_ch: u8 = @intCast('A' + (round % 26));
        const sz: usize = 4096 + ((round * 256) & 0x2FFF); // 4 KB .. 16 KB
        _ = p_memset(buf_a[0..].ptr, fill_ch, sz);
        buf_a[sz - 1] = 0;
        const slen = p_strlen(@ptrCast(&buf_a));
        if (slen != sz - 1) return 10;

        _ = p_memcpy(buf_b[0..].ptr, buf_a[0..].ptr, sz);
        if (p_memcmp(buf_a[0..].ptr, buf_b[0..].ptr, sz) != 0) return 11;

        // Overlapping forward copy (dst > src)
        buf_b[0] = 'Z';
        _ = p_memmove(buf_b[17..].ptr, buf_b[1..].ptr, 1024);
        if (buf_b[17] != fill_ch) return 12;

        // Overlapping backward copy (dst < src)
        _ = p_memmove(buf_b[1..].ptr, buf_b[17..].ptr, 1024);
        buf_b[0] = fill_ch;
        if (p_memcmp(buf_a[0..].ptr, buf_b[0..].ptr, 1024) != 0) return 13;

        // Asymmetric mismatch sign verification
        buf_b[512] = fill_ch +% 1;
        if (p_memcmp(buf_a[0..].ptr, buf_b[0..].ptr, 1024) >= 0) return 14;
        if (p_memcmp(buf_b[0..].ptr, buf_a[0..].ptr, 1024) <= 0) return 15;

        total += slen;
    }

    std.mem.doNotOptimizeAway(&total);
    if (total == 0) return 16;
    return 0;
}
