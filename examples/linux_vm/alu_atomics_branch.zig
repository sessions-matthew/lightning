//! Targeted Guest Benchmark 3: Rust/Go ALU, Bitfields, Shifted Regs, TBZ/TBNZ, CSEL, & LDAR/STLR
//!
//! Exercises shifted-register arithmetic, `ubfx`/`sbfx`/`bfi`, `csel`/`csinc`, `madd`/`umulh`,
//! `tbz`/`tbnz` bit-test branches, scaled register-indexed slice accesses, and `.acquire`/`.release` atomics.

const std = @import("std");

var shared_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(1);
var shared_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

noinline fn aluAtomicsKernel(table: []u64, iters: usize) u64 {
    var acc: u64 = 0x9E37_79B9_7F4A_7C15;
    var mask_bits: u64 = 0xA5A5_5A5A_F0F0_0F0F;
    const len_mask = table.len - 1;

    var i: usize = 0;
    while (i < iters) : (i += 1) {
        const cur = shared_counter.load(.acquire);
        const slot_idx = ((cur ^ (acc >> 7)) +% (i << 1)) & len_mask;
        const entry = table[slot_idx];

        // Shifted arithmetic & bitfield extracts / inserts
        const lo12 = entry & 0xFFF;
        const mid16 = (entry >> 12) & 0xFFFF;
        const hi_signed: i64 = @as(i16, @bitCast(@as(u16, @truncate(entry >> 40))));

        const shifted = (acc +% (lo12 << 5)) -% (mid16 >> 3);
        const wide_prod: u128 = @as(u128, shifted | 1) * @as(u128, (cur | 3) *% 0x1000_0001_0001_0003);
        const hi_mul: u64 = @truncate(wide_prod >> 64);

        // Conditional select + bit-test branch (`tbz`/`tbnz` + `csel`)
        const sel: u64 = if ((hi_mul & (1 << 11)) != 0)
            (entry ^ @as(u64, @bitCast(hi_signed)))
        else
            (shifted +% mid16);

        if ((sel & (1 << 4)) != 0) {
            mask_bits ^= std.math.rotl(u64, sel, 19);
        } else {
            mask_bits +%= sel >> 2;
        }

        const updated = (entry & 0xFFFF_0000_0000_FFFF) | ((mask_bits & 0xFFFF_FFFF) << 16);
        table[slot_idx] = updated;
        acc = (updated *% 0xBF58_476D_1CE4_E5B9) ^ hi_mul ^ @as(u64, i);

        if ((i & 7) == 0) {
            shared_counter.store(acc | 1, .release);
            shared_seq.store(@truncate(i), .release);
        }
    }
    return acc ^ mask_bits ^ @as(u64, shared_seq.load(.acquire));
}

pub fn main() u8 {
    var table: [1024]u64 = undefined;
    for (&table, 0..) |*slot, idx| {
        slot.* = (@as(u64, idx + 1) *% 0x9E37_79B9_7F4A_7C15) ^ 0x5555_AAAA_3333_CCCC;
    }

    const res = aluAtomicsKernel(&table, 600_000);
    std.mem.doNotOptimizeAway(&res);
    if (res == 0) return 2;
    return 0;
}
