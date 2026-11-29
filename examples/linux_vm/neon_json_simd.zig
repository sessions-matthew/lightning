//! Targeted Guest Benchmark 4: 16-Byte NEON SIMD JSON Structural Scanner + Crypto
//!
//! Exercises 128-bit NEON vector loads/stores (`ldr q`/`str q`/`ldp q`/`stp q`), bytewise
//! vector comparisons (`cmeq.16b`), bitwise vector logic (`and`/`orr`/`eor`), horizontal
//! reductions (`umaxv.16b`), plus AES/PMULL rounds (Rust `memchr`/`serde_json` + TLS model).

const std = @import("std");
extern "c" fn getauxval(kind: c_ulong) c_ulong;

const Vec16 = @Vector(16, u8);

noinline fn scanJsonChunked(buf: []const u8) u64 {
    const q_quote: Vec16 = @splat('"');
    const q_brace_l: Vec16 = @splat('{');
    const q_brace_r: Vec16 = @splat('}');
    const q_colon: Vec16 = @splat(':');
    const q_comma: Vec16 = @splat(',');
    const q_nl: Vec16 = @splat('\n');
    const ones: Vec16 = @splat(1);

    var counts_vec: Vec16 = @splat(0);
    var hits: u64 = 0;

    var i: usize = 0;
    while (i + 32 <= buf.len) : (i += 32) {
        const v0: Vec16 = buf[i..][0..16].*;
        const v1: Vec16 = buf[i + 16 ..][0..16].*;

        const m0_a = @select(u8, v0 == q_quote, ones, @as(Vec16, @splat(0))) |
            @select(u8, v0 == q_brace_l, ones, @as(Vec16, @splat(0))) |
            @select(u8, v0 == q_brace_r, ones, @as(Vec16, @splat(0)));
        const m0_b = @select(u8, v0 == q_colon, ones, @as(Vec16, @splat(0))) |
            @select(u8, v0 == q_comma, ones, @as(Vec16, @splat(0))) |
            @select(u8, v0 == q_nl, ones, @as(Vec16, @splat(0)));

        const m1_a = @select(u8, v1 == q_quote, ones, @as(Vec16, @splat(0))) |
            @select(u8, v1 == q_brace_l, ones, @as(Vec16, @splat(0))) |
            @select(u8, v1 == q_brace_r, ones, @as(Vec16, @splat(0)));
        const m1_b = @select(u8, v1 == q_colon, ones, @as(Vec16, @splat(0))) |
            @select(u8, v1 == q_comma, ones, @as(Vec16, @splat(0))) |
            @select(u8, v1 == q_nl, ones, @as(Vec16, @splat(0)));

        const any0 = (m0_a | m0_b);
        const any1 = (m1_a | m1_b);
        if (@reduce(.Max, any0 | any1) != 0) {
            counts_vec +%= any0 +% any1;
            hits +%= @reduce(.Add, any0) + @reduce(.Add, any1);
        }
    }
    const c_arr: [16]u8 = counts_vec;
    return hits ^ c_arr[0] ^ c_arr[7] ^ c_arr[15];
}

noinline fn aesGcmMix(rounds: usize) u64 {
    const hwcap = getauxval(16);
    const crypto_mask: c_ulong = (1 << 3) | (1 << 4);
    if ((hwcap & crypto_mask) != crypto_mask) return 1;

    var state: @Vector(16, u8) = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    var key: @Vector(16, u8) = .{ 0x10, 0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x87, 0x98, 0xA9, 0xBA, 0xCB, 0xDC, 0xED, 0xFE, 0x0F };
    var tag: @Vector(2, u64) = .{ 1, 2 };

    var r: usize = 0;
    while (r < rounds) : (r += 1) {
        state = asm (
            \\.arch_extension aes
            \\aese v0.16b, v1.16b
            \\aesmc v0.16b, v0.16b
            : [res] "={q0}" (-> @Vector(16, u8)),
            : [d] "{q0}" (state),
              [k] "{q1}" (key),
        );
        const s64: @Vector(2, u64) = @bitCast(state);
        const k64: @Vector(2, u64) = @bitCast(key);
        tag ^= asm (
            \\.arch_extension aes
            \\pmull v0.1q, v0.1d, v1.1d
            : [res] "={q0}" (-> @Vector(2, u64)),
            : [a] "{d0}" (s64[0]),
              [b] "{d1}" (k64[0]),
        );
        key = state;
    }
    return tag[0] ^ tag[1];
}

pub fn main() u8 {
    var json_buf: [65536]u8 align(16) = undefined;
    const sample = "{\"id\":12345,\"role\":\"assistant\",\"content\":\"hello world\\n\",\"ok\":true}\n";
    var off: usize = 0;
    while (off + sample.len <= json_buf.len) : (off += sample.len) {
        @memcpy(json_buf[off..][0..sample.len], sample);
    }
    while (off < json_buf.len) : (off += 1) json_buf[off] = ' ';

    std.mem.doNotOptimizeAway(json_buf[0..].ptr);
    var accum: u64 = 0;
    var pass: usize = 0;
    while (pass < 400) : (pass += 1) {
        // Mutate a byte per pass so LLVM cannot hoist scanJsonChunked out of the loop.
        const m_idx = (pass * 97) & (json_buf.len - 1);
        json_buf[m_idx] = if ((pass & 1) == 0) '"' else 'x';
        accum +%= scanJsonChunked(&json_buf);
    }
    accum ^= aesGcmMix(50_000);
    std.mem.doNotOptimizeAway(&accum);
    if (accum == 0) return 2;
    return 0;
}
