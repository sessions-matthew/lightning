//! Targeted Guest Benchmark 2: Large Multi-Page Code Working Set + Heap `mprotect` Commits
//!
//! Instantiates 512 distinct `noinline` comptime state handlers (>48 KB hot `.text`, thousands
//! of basic blocks) overflowing a 2048-slot direct-mapped cache while periodically committing
//! 64 KB chunks from a `PROT_NONE` arena via `mprotect(READ|WRITE)` (Go `runtime.sysUsed` pattern).

const std = @import("std");
const linux = std.os.linux;

fn makeHandlers(comptime N: usize) [N]*const fn (u64, u64) callconv(.c) u64 {
    comptime var fns: [N]*const fn (u64, u64) callconv(.c) u64 = undefined;
    inline for (0..N) |idx| {
        const S = struct {
            pub fn step(x: u64, y: u64) callconv(.c) u64 {
                @setRuntimeSafety(false);
                const c1: u64 = 0x9E37_79B9_7F4A_7C15 +% (@as(u64, idx) *% 0xBF58_476D_1CE4_E5B9);
                const c2: u64 = 0x94D0_49BB_1331_11EB ^ (@as(u64, idx) *% 0x1000_0001_B3);
                var v = x ^ c1;
                v = std.math.rotl(u64, v +% y, @as(u6, @intCast((idx % 61) + 1)));
                v *%= c2;
                v ^= v >> @intCast((idx % 29) + 1);
                if ((v & 7) == (idx & 7)) {
                    v +%= (y ^ c1) >> 3;
                } else {
                    v -%= (x & 0xFF) *% (idx + 3);
                }
                v = std.math.rotl(u64, v, @as(u6, @intCast(((idx * 5) % 59) + 1)));
                return v ^ (y +% @as(u64, idx));
            }
        };
        fns[idx] = &S.step;
    }
    return fns;
}

const handler_table = makeHandlers(512);

pub fn main() u8 {
    // Reserve a 32 MB PROT_NONE arena and incrementally commit 64 KB pages via mprotect.
    const arena_size: usize = 32 * 1024 * 1024;
    const anon_priv = linux.MAP{ .TYPE = .PRIVATE, .ANONYMOUS = true };
    const arena = linux.mmap(null, arena_size, .{}, anon_priv, -1, 0);
    if (@as(isize, @bitCast(arena)) < 0) return 10;
    defer _ = linux.munmap(@ptrFromInt(arena), arena_size);

    var state: u64 = 0x1234_5678_9ABC_DEF0;
    var y: u64 = 0x0FED_CBA9_8765_4321;
    var committed_chunks: usize = 0;

    var step_idx: usize = 0;
    while (step_idx < 240_000) : (step_idx += 1) {
        if ((step_idx & 0x7FF) == 0 and committed_chunks < 64) {
            const chunk_addr = arena + committed_chunks * 65536;
            const mp = linux.mprotect(@ptrFromInt(chunk_addr), 65536, .{ .READ = true, .WRITE = true });
            if (@as(isize, @bitCast(mp)) < 0) return 11;
            const slot: *volatile u64 = @ptrFromInt(chunk_addr + ((committed_chunks * 128) & 0xFFF0));
            slot.* = state;
            committed_chunks += 1;
        }
        const h_idx = (step_idx *% 37 +% @as(usize, @truncate(state & 63))) & 511;
        const next_val = handler_table[h_idx](state, y);
        y = std.math.rotl(u64, y ^ next_val, 13);
        state = next_val;
    }

    if (state == 0 or committed_chunks != 64) return 12;
    return 0;
}
