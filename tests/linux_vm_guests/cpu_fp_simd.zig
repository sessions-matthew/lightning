//! Guest test: Compiler-generated + inline-asm ARMv8.0 FP/ASIMD instructions
//! exercising saturating arithmetic, widening/narrowing, indexed element ops,
//! float rounding (`FCVT{A,M,P,Z}{S,U}`), fixed-point conversions, and `FMAXNMV`.

const std = @import("std");
const linux = std.os.linux;

extern "c" fn getauxval(kind: c_ulong) c_ulong;

fn sha256BlockNistCheck(msg_block: *const [64]u8) bool {
    const k: [64]u32 = .{
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    };
    const init_abcd: @Vector(4, u32) = .{ 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a };
    const init_efgh: @Vector(4, u32) = .{ 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
    var abcd = init_abcd;
    var efgh = init_efgh;

    var w: [4]@Vector(4, u32) = undefined;
    for (0..4) |wi| {
        w[wi] = .{
            std.mem.readInt(u32, msg_block[wi * 16 + 0 ..][0..4], .big),
            std.mem.readInt(u32, msg_block[wi * 16 + 4 ..][0..4], .big),
            std.mem.readInt(u32, msg_block[wi * 16 + 8 ..][0..4], .big),
            std.mem.readInt(u32, msg_block[wi * 16 + 12 ..][0..4], .big),
        };
    }

    inline for (0..16) |r| {
        const kv: @Vector(4, u32) = .{ k[r * 4 + 0], k[r * 4 + 1], k[r * 4 + 2], k[r * 4 + 3] };
        const t0 = w[r & 3] +% kv;
        const abcd_prev = abcd;
        abcd = asm (
            \\.arch_extension sha2
            \\sha256h q0, q1, v2.4s
            : [res] "={q0}" (-> @Vector(4, u32)),
            : [in0] "{q0}" (abcd),
              [in1] "{q1}" (efgh),
              [in2] "{q2}" (t0),
        );
        efgh = asm (
            \\.arch_extension sha2
            \\sha256h2 q0, q1, v2.4s
            : [res] "={q0}" (-> @Vector(4, u32)),
            : [in0] "{q0}" (efgh),
              [in1] "{q1}" (abcd_prev),
              [in2] "{q2}" (t0),
        );
        if (r < 12) {
            const w0 = w[r & 3];
            const w1 = w[(r + 1) & 3];
            const w2 = w[(r + 2) & 3];
            const w3 = w[(r + 3) & 3];
            const su0 = asm (
                \\.arch_extension sha2
                \\sha256su0 v0.4s, v1.4s
                : [res] "={q0}" (-> @Vector(4, u32)),
                : [in0] "{q0}" (w0),
                  [in1] "{q1}" (w1),
            );
            w[r & 3] = asm (
                \\.arch_extension sha2
                \\sha256su1 v0.4s, v1.4s, v2.4s
                : [res] "={q0}" (-> @Vector(4, u32)),
                : [in0] "{q0}" (su0),
                  [in1] "{q1}" (w2),
                  [in2] "{q2}" (w3),
            );
        }
    }

    abcd +%= init_abcd;
    return abcd[0] == 0xba7816bf and abcd[1] == 0x8f01cfea and abcd[2] == 0x414140de and abcd[3] == 0x5dae2223;
}

fn writeStr(s: []const u8) void {
    var off: usize = 0;
    while (off < s.len) {
        const rc = linux.write(1, s.ptr + off, s.len - off);
        if (@as(isize, @bitCast(rc)) <= 0) break;
        off += rc;
    }
}

pub noinline fn simdSatOps(a: @Vector(4, u32), b: @Vector(4, u32)) @Vector(4, u32) {
    return (a -| b) +| @as(@Vector(4, u32), @splat(3));
}

pub fn main() u8 {
    // 1. Compiler-emitted AdvSIMD UQSUB/UQADD
    const va: @Vector(4, u32) = .{ 10, 2, 100, std.math.maxInt(u32) - 1 };
    const vb: @Vector(4, u32) = .{ 15, 2, 25, 10 };
    const vr = simdSatOps(va, vb);
    if (vr[0] != 3 or vr[1] != 3 or vr[2] != 78 or vr[3] != std.math.maxInt(u32) - 8) return 10;

    // 2. Float rounding (fcvtzs / fcvtas / fcvtms / fcvtps) via std.math
    const fx: f64 = -3.75;
    if (@as(i64, @intFromFloat(@round(fx))) != -4) return 11;
    if (@as(i64, @intFromFloat(@floor(fx))) != -4) return 12;
    if (@as(i64, @intFromFloat(@ceil(fx))) != -3) return 13;
    if (@as(i64, @intFromFloat(fx)) != -3) return 14;

    // 3. Explicit A64 inline-asm checks for fixed-point SCVTF/FCVTZS, SQDMULH, FMAXNMV
    const q14_in: i32 = 40960; // 2.5 in Q14
    const f_out = asm ("scvtf d0, w0, #14"
        : [out] "={d0}" (-> f64),
        : [in] "{w0}" (q14_in),
    );
    if (@abs(f_out - 2.5) > 0.0001) return 15;

    const roundtrip_q14 = asm ("fcvtzs w0, d0, #14"
        : [out] "={w0}" (-> i32),
        : [in] "{d0}" (f_out),
    );
    if (roundtrip_q14 != q14_in) return 16;

    const fvec: @Vector(4, f32) = .{ -2.5, 9.25, 4.0, std.math.nan(f32) };
    const fmax_res = asm ("fmaxnmv s0, v1.4s"
        : [out] "={s0}" (-> f32),
        : [v] "{q1}" (fvec),
    );
    if (@abs(fmax_res - 9.25) > 0.0001) return 17;

    const s_a: @Vector(4, i32) = .{ 0x4000_0000, -0x4000_0000, 12345, -12345 };
    const s_b: @Vector(4, i32) = .{ 0x4000_0000, 0x4000_0000, 0x1000_0000, 0x1000_0000 };
    const dm_res: @Vector(4, i32) = asm ("sqdmulh v0.4s, v1.4s, v2.4s"
        : [out] "={q0}" (-> @Vector(4, i32)),
        : [a] "{q1}" (s_a),
          [b] "{q2}" (s_b),
    );
    if (dm_res[0] != 0x2000_0000 or dm_res[1] != -0x2000_0000) return 18;

    // 4. AdvSIMD SLI/SRI/SHRN/ST3/MLS/URSRA (ML-KEM / Kyber & byte-pack instructions)
    const sli_dst: @Vector(16, u8) = .{ 0xA5, 0x0F, 0x13, 0xFF, 0x22, 0x44, 0x66, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11 };
    const sli_src: @Vector(16, u8) = .{ 0x0C, 0x09, 0x07, 0x04, 0x01, 0x02, 0x03, 0x05, 0, 0, 0, 0, 0, 0, 0, 0 };
    const sli_res: @Vector(16, u8) = asm ("sli v0.8b, v1.8b, #4"
        : [out] "={q0}" (-> @Vector(16, u8)),
        : [dst] "{q0}" (sli_dst),
          [src] "{q1}" (sli_src),
    );
    if (sli_res[0] != 0xC5 or sli_res[1] != 0x9F or sli_res[2] != 0x73 or sli_res[3] != 0x4F) return 19;
    if (sli_res[8] != 0) return 20; // 8B zeroes upper 64 bits

    const sri_res: @Vector(16, u8) = asm ("sri v0.8b, v1.8b, #4"
        : [out] "={q0}" (-> @Vector(16, u8)),
        : [dst] "{q0}" (@as(@Vector(16, u8), .{ 0xAB, 0xCD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })),
          [src] "{q1}" (@as(@Vector(16, u8), .{ 0xEF, 0x12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })),
    );
    if (sri_res[0] != 0xAE or sri_res[1] != 0xC1) return 21;

    const ursra_res = asm ("ursra d0, d1, #2"
        : [out] "={d0}" (-> u64),
        : [acc] "{d0}" (@as(u64, 100)),
          [src] "{d1}" (@as(u64, 11)), // (11 + 2) >> 2 = 3; 100 + 3 = 103
    );
    if (ursra_res != 103) return 22;

    const mls_acc: @Vector(8, i16) = .{ 1000, 2000, -500, 42, 0, 0, 0, 0 };
    const mls_a: @Vector(8, i16) = .{ 10, -20, 30, 5, 0, 0, 0, 0 };
    const mls_idx: @Vector(8, i16) = .{ 7, 3, 0, 0, 0, 0, 0, 0 };
    const mls_res: @Vector(8, i16) = asm ("mls v0.8h, v1.8h, v2.h[1]"
        : [out] "={q0}" (-> @Vector(8, i16)),
        : [acc] "{q0}" (mls_acc),
          [a] "{q1}" (mls_a),
          [idx] "{q2}" (mls_idx),
    );
    if (mls_res[0] != 970 or mls_res[1] != 2060 or mls_res[2] != -590 or mls_res[3] != 27) return 23;

    var st3_buf: [24]u8 = @splat(0);
    const st3_v0: @Vector(16, u8) = .{ 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0, 0, 0, 0, 0, 0 };
    const st3_v1: @Vector(16, u8) = .{ 11, 12, 13, 14, 15, 16, 17, 18, 0, 0, 0, 0, 0, 0, 0, 0 };
    const st3_v2: @Vector(16, u8) = .{ 21, 22, 23, 24, 25, 26, 27, 28, 0, 0, 0, 0, 0, 0, 0, 0 };
    const st3_end = asm volatile ("st3 { v0.8b, v1.8b, v2.8b }, [x0], #24"
        : [end] "={x0}" (-> usize),
        : [ptr] "{x0}" (@intFromPtr(&st3_buf)),
          [a] "{q0}" (st3_v0),
          [b] "{q1}" (st3_v1),
          [c] "{q2}" (st3_v2),
        : .{ .memory = true }
    );
    if (st3_end != @intFromPtr(&st3_buf) + 24) return 24;
    if (st3_buf[0] != 1 or st3_buf[1] != 11 or st3_buf[2] != 21 or st3_buf[21] != 8 or st3_buf[23] != 28) return 25;

    // 5. AT_HWCAP & hardware-forwarded CRC32C / AES / PMULL / SHA256
    const hwcap = getauxval(16); // AT_HWCAP
    if ((hwcap & (1 << 8)) != 0) { // HWCAP_CRC32
        const crc_res = asm (
            \\.arch_extension crc
            \\crc32cx w0, w1, x2
            : [res] "={w0}" (-> u32),
            : [in] "{w1}" (@as(u32, 0xFFFF_FFFF)),
              [v] "{x2}" (@as(u64, 0x0123_4567_89AB_CDEF)),
        );
        if (crc_res == 0) return 26;
    }

    const crypto_mask: c_ulong = (1 << 3) | (1 << 4) | (1 << 6); // AES | PMULL | SHA2
    if ((hwcap & crypto_mask) == crypto_mask) {
        const plain: @Vector(16, u8) = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
        const zero_k: @Vector(16, u8) = @splat(0);
        const s1 = asm (
            \\.arch_extension aes
            \\aese v0.16b, v1.16b
            : [res] "={q0}" (-> @Vector(16, u8)),
            : [d] "{q0}" (plain),
              [k] "{q1}" (zero_k),
        );
        const s2 = asm (
            \\.arch_extension aes
            \\aesmc v0.16b, v1.16b
            : [res] "={q0}" (-> @Vector(16, u8)),
            : [s] "{q1}" (s1),
        );
        const s3 = asm (
            \\.arch_extension aes
            \\aesimc v0.16b, v1.16b
            : [res] "={q0}" (-> @Vector(16, u8)),
            : [s] "{q1}" (s2),
        );
        const back = asm (
            \\.arch_extension aes
            \\aesd v0.16b, v1.16b
            : [res] "={q0}" (-> @Vector(16, u8)),
            : [d] "{q0}" (s3),
              [k] "{q1}" (zero_k),
        );
        const back_arr: [16]u8 = back;
        const plain_arr: [16]u8 = plain;
        for (0..16) |idx| {
            if (back_arr[idx] != plain_arr[idx]) return 27;
        }

        const pm = asm (
            \\.arch_extension aes
            \\pmull v0.1q, v0.1d, v1.1d
            : [res] "={q0}" (-> @Vector(2, u64)),
            : [a] "{d0}" (@as(u64, 0x8000_0000_0000_0005)),
              [b] "{d1}" (@as(u64, 3)),
        );
        if (pm[0] != 0x8000_0000_0000_000F or pm[1] != 1) return 28;

        var msg: [64]u8 = @splat(0);
        msg[0] = 'a';
        msg[1] = 'b';
        msg[2] = 'c';
        msg[3] = 0x80;
        msg[63] = 24;
        if (!sha256BlockNistCheck(&msg)) return 29;
    }

    writeStr("PASS cpu_fp_simd\n");
    return 0;
}
