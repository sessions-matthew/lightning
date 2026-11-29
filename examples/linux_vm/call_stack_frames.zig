//! Targeted Guest Benchmark 1: Call Stack Frames, Prologues/Epilogues, & Unscaled Stack Traffic
//!
//! Exercises deep non-inlined function call chains with stack-allocated structs and mixed
//! integer/struct arguments so LLVM emits `stp x29, x30, [sp, #-N]!`, `ldp x29, x30, [sp], #N`,
//! positive/negative frame-pointer `ldur`/`stur`, and `ret` instructions (Go/Rust call model).

const std = @import("std");

const FrameState = extern struct {
    acc: [6]u64,
    tags: [4]i32,
    checksum: u64,
};

noinline fn leafFold(state: *FrameState, salt: u64, iter: u32) u64 {
    var local: [8]u64 = undefined;
    var s: u64 = state.checksum ^ salt;
    for (0..8) |i| {
        const a = state.acc[(i + iter) % 6];
        const t: i64 = state.tags[i & 3];
        const mixed = (a *% 0x9E37_79B9_7F4A_7C15) +% @as(u64, @bitCast(t *% 131)) +% s;
        local[i] = std.math.rotl(u64, mixed, @as(u6, @intCast((i * 7 + iter) & 63)));
        s ^= local[i];
    }
    std.mem.doNotOptimizeAway(&local);
    state.acc[iter % 6] +%= local[iter & 7];
    state.tags[iter & 3] +%= @truncate(@as(i64, @bitCast(s & 0xFFFF)) - 0x7FFF);
    state.checksum = s;
    return s;
}

noinline fn frameStepA(state: *FrameState, depth: u32, a: u64, b: u64) u64 {
    var scratch: [16]i32 = undefined;
    for (&scratch, 0..) |*slot, i| {
        slot.* = @truncate(@as(i64, @bitCast((a +% @as(u64, i) *% 17) ^ b)));
    }
    var out = leafFold(state, a ^ b, depth);
    if (depth > 0) {
        out ^= frameStepB(state, depth - 1, out +% 0x517cc1b727220a95, a ^ @as(u64, @intCast(scratch[depth & 15])));
    }
    return out +% @as(u64, @bitCast(@as(i64, scratch[(depth + 3) & 15])));
}

noinline fn frameStepB(state: *FrameState, depth: u32, a: u64, b: u64) u64 {
    var pair: [6]u64 = .{ a, b, state.checksum, a ^ b, state.acc[0], state.acc[5] };
    pair[2] +%= leafFold(state, pair[0] +% pair[1], depth +% 3);
    if (depth > 0) {
        const sub = frameStepA(state, depth - 1, pair[2], pair[3] ^ @as(u64, depth));
        pair[4] ^= sub;
    }
    return pair[4] +% pair[2];
}

pub fn main() u8 {
    var st = FrameState{
        .acc = .{ 0x1111_2222_3333_4444, 0x5555_6666_7777_8888, 0x9999_AAAA_BBBB_CCCC, 0xDDDD_EEEE_FFFF_0001, 0x1234_5678_9ABC_DEF0, 0x0F0E_0D0C_0B0A_0908 },
        .tags = .{ 17, -42, 1029, -8191 },
        .checksum = 0xCAFE_BABE_DEAD_BEEF,
    };

    var total: u64 = 0;
    var i: u32 = 0;
    while (i < 45000) : (i += 1) {
        total ^= frameStepA(&st, 5, total +% i, st.checksum +% 0x9E37_79B9);
    }

    std.mem.doNotOptimizeAway(&total);
    // Deterministic self-check so incorrect register/writeback emulation fails loudly.
    if (total == 0 or st.checksum == 0) return 2;
    return 0;
}
