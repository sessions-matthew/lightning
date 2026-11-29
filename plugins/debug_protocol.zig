//! Pure Zig Debugger Protocol, Output Parsers, Launch Configuration & Target Discovery (`plugins/debug_protocol.zig`).
//!
//! Zero Skia, zero UI, zero C-ABI plugin linkage — pure `@import("std")`.
//! All persistent structs are 100% `dlclose`-safe value types using fixed-capacity
//! arrays and primitives (no dangling `.rodata` slices or external buffer borrows).

const std = @import("std");
const builtin = @import("builtin");

/// Fixed-capacity UTF-8/byte string value safe across `.dylib` hot-reloads (`dlclose`).
/// Mirrors `platform.InlineString(capacity)` with `.init`, `.set`, `.clear`, `.append`,
/// `.appendSlice`, `.appendByte`, `.slice`, `.eql`, `.isEmpty`, and `.trim`.
pub fn FixedString(comptime cap: usize) type {
    return struct {
        const Self = @This();
        pub const Capacity = cap;

        buf: [cap]u8 = @splat(0),
        len: usize = 0,

        pub fn init(s: []const u8) Self {
            var out = Self{};
            out.set(s);
            return out;
        }

        pub fn set(self: *Self, s: []const u8) void {
            const n = @min(s.len, cap);
            if (n > 0) {
                std.mem.copyForwards(u8, self.buf[0..n], s[0..n]);
            }
            self.len = n;
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
        }

        pub fn appendSlice(self: *Self, s: []const u8) void {
            const cur = @min(self.len, cap);
            const avail = cap - cur;
            const n = @min(s.len, avail);
            if (n > 0) {
                std.mem.copyForwards(u8, self.buf[cur .. cur + n], s[0..n]);
                self.len = cur + n;
            }
        }

        pub fn append(self: *Self, s: []const u8) void {
            self.appendSlice(s);
        }

        pub fn appendByte(self: *Self, b: u8) void {
            const cur = @min(self.len, cap);
            if (cur < cap) {
                self.buf[cur] = b;
                self.len = cur + 1;
            }
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..@min(self.len, cap)];
        }

        pub fn trim(self: *const Self, chars: []const u8) []const u8 {
            return std.mem.trim(u8, self.slice(), chars);
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.len == 0;
        }

        pub fn eql(self: *const Self, other: []const u8) bool {
            return std.mem.eql(u8, self.slice(), other);
        }
    };
}

pub const DefaultLineRingCap: usize = 2048;

/// Non-blocking pipe chunk line assembler that preserves partial lines across `read()`
/// boundaries (preventing split-line drops when pipes chunk mid-line).
pub fn LineRingReader(comptime cap: usize) type {
    comptime {
        std.debug.assert(cap > 0);
    }
    return struct {
        const Self = @This();
        pub const Capacity = cap;

        buf: [cap]u8 = @splat(0),
        head: usize = 0,
        count: usize = 0,
        overflowed: bool = false,

        pub fn clear(self: *Self) void {
            self.head = 0;
            self.count = 0;
            self.overflowed = false;
        }

        pub fn bufferedLen(self: *const Self) usize {
            return self.count;
        }

        pub fn pushBytes(self: *Self, chunk: []const u8) void {
            if (chunk.len == 0) return;

            if (chunk.len >= cap) {
                const start = chunk.len - cap;
                @memcpy(self.buf[0..cap], chunk[start..]);
                self.head = 0;
                self.count = cap;
                self.overflowed = true;
                return;
            }

            if (chunk.len > cap - self.count) {
                const drop = chunk.len - (cap - self.count);
                self.head = (self.head + drop) % cap;
                self.count -= drop;
                self.overflowed = true;
            }

            const tail = (self.head + self.count) % cap;
            const first_part = @min(chunk.len, cap - tail);
            @memcpy(self.buf[tail .. tail + first_part], chunk[0..first_part]);
            if (first_part < chunk.len) {
                const rem = chunk.len - first_part;
                @memcpy(self.buf[0..rem], chunk[first_part..]);
            }
            self.count += chunk.len;
        }

        /// Extracts the next newline-terminated line into `out_buf` (stripping trailing `\r`),
        /// or returns `null` if no complete line is buffered yet.
        pub fn nextLine(self: *Self, out_buf: []u8) ?[]const u8 {
            var nl_offset: ?usize = null;
            var i: usize = 0;
            while (i < self.count) : (i += 1) {
                const idx = (self.head + i) % cap;
                if (self.buf[idx] == '\n') {
                    nl_offset = i;
                    break;
                }
            }
            const end_pos = nl_offset orelse return null;

            var line_len = end_pos;
            if (line_len > 0) {
                const last_idx = (self.head + line_len - 1) % cap;
                if (self.buf[last_idx] == '\r') {
                    line_len -= 1;
                }
            }

            const copy_len = @min(line_len, out_buf.len);
            self.copyOut(0, copy_len, out_buf[0..copy_len]);

            self.head = (self.head + end_pos + 1) % cap;
            self.count -= (end_pos + 1);
            return out_buf[0..copy_len];
        }

        /// Flushes a complete line if available, or flushes any remaining unterminated bytes
        /// (such as interactive debugger prompts `(lldb) ` or `(gdb) `).
        pub fn flushPartial(self: *Self, out_buf: []u8) ?[]const u8 {
            if (self.count == 0) return null;
            if (self.nextLine(out_buf)) |line| {
                return line;
            }
            const copy_len = @min(self.count, out_buf.len);
            self.copyOut(0, copy_len, out_buf[0..copy_len]);
            self.head = 0;
            self.count = 0;
            return out_buf[0..copy_len];
        }

        fn copyOut(self: *const Self, start_offset: usize, len: usize, dst: []u8) void {
            if (len == 0) return;
            const start = (self.head + start_offset) % cap;
            const first = @min(len, cap - start);
            @memcpy(dst[0..first], self.buf[start .. start + first]);
            if (first < len) {
                const rem = len - first;
                @memcpy(dst[first..len], self.buf[0..rem]);
            }
        }
    };
}

pub const DefaultLineRingReader = LineRingReader(DefaultLineRingCap);

// ============================================================================
// Target Architectures & Status Flag Decoders
// ============================================================================

pub const ArchKind = enum(u8) {
    aarch64,
    x86_64,
    arm_cortex_m,
    riscv32,
    riscv64,
    unknown,
};

pub fn isRiscv(arch: ArchKind) bool {
    return arch == .riscv32 or arch == .riscv64;
}

pub fn is32BitArch(arch: ArchKind) bool {
    return arch == .arm_cortex_m or arch == .riscv32;
}

fn normalizeRegName(name: []const u8, buf: *[32]u8) []const u8 {
    var s = std.mem.trim(u8, name, " \t\r\n");
    if (s.len > 0 and (s[0] == '$' or s[0] == '%')) {
        s = s[1..];
    }
    const n = @min(s.len, buf.len);
    for (s[0..n], 0..) |ch, i| {
        buf[i] = std.ascii.toLower(ch);
    }
    return buf[0..n];
}

fn isNumberedPrefixedReg(reg: []const u8, prefix: u8, min_num: u8, max_num: u8) bool {
    if (reg.len < 2 or reg[0] != prefix) return false;
    const digits = reg[1..];
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    const n = std.fmt.parseInt(u8, digits, 10) catch return false;
    return n >= min_num and n <= max_num;
}

pub fn detectArchFromRegName(name: []const u8) ?ArchKind {
    var low_buf: [32]u8 = undefined;
    const reg = normalizeRegName(name, &low_buf);
    if (reg.len == 0) return null;

    // Unambiguous ARM Cortex-M registers
    if (std.mem.eql(u8, reg, "xpsr") or
        std.mem.eql(u8, reg, "apsr") or
        std.mem.eql(u8, reg, "ipsr") or
        std.mem.eql(u8, reg, "epsr") or
        std.mem.eql(u8, reg, "msp") or
        std.mem.eql(u8, reg, "psp") or
        std.mem.eql(u8, reg, "primask") or
        std.mem.eql(u8, reg, "basepri") or
        std.mem.eql(u8, reg, "faultmask") or
        std.mem.eql(u8, reg, "control") or
        isNumberedPrefixedReg(reg, 'r', 0, 7))
    {
        return .arm_cortex_m;
    }

    // Unambiguous x86_64 registers
    const x86_names = [_][]const u8{
        "rax",    "rbx",    "rcx",      "rdx",     "rsi",     "rdi", "rbp", "rsp", "rip",
        "eax",    "ebx",    "ecx",      "edx",     "esi",     "edi", "ebp", "esp", "eip",
        "rflags", "eflags", "orig_rax", "fs_base", "gs_base", "cr0", "cr2", "cr3", "cr4",
        "cr8",    "cs",     "ds",       "es",      "fs",      "gs",  "ss",
    };
    for (x86_names) |x86| {
        if (std.mem.eql(u8, reg, x86)) return .x86_64;
    }
    if (reg.len >= 3 and reg[0] == 'r' and (reg[reg.len - 1] == 'd' or reg[reg.len - 1] == 'w' or reg[reg.len - 1] == 'b')) {
        if (isNumberedPrefixedReg(reg[0 .. reg.len - 1], 'r', 8, 15)) return .x86_64;
    }

    // Unambiguous AArch64 registers
    if (isNumberedPrefixedReg(reg, 'x', 0, 30) or
        isNumberedPrefixedReg(reg, 'w', 0, 30) or
        std.mem.eql(u8, reg, "xzr") or
        std.mem.eql(u8, reg, "wzr") or
        std.mem.eql(u8, reg, "cpsr") or
        std.mem.eql(u8, reg, "nzcv") or
        std.mem.eql(u8, reg, "elr_el1") or
        std.mem.eql(u8, reg, "spsr_el1") or
        std.mem.eql(u8, reg, "ttbr0_el1") or
        std.mem.eql(u8, reg, "sctlr_el1") or
        std.mem.eql(u8, reg, "vbar_el1") or
        std.mem.eql(u8, reg, "tpidr_el0"))
    {
        return .aarch64;
    }

    // RV32 high CSRs
    if (std.mem.eql(u8, reg, "mstatush") or
        std.mem.eql(u8, reg, "mcycleh") or
        std.mem.eql(u8, reg, "minstreth"))
    {
        return .riscv32;
    }

    // RISC-V registers (ABI names & CSRs; note x31 is unique to RISC-V vs AArch64 x0..x30)
    const riscv_names = [_][]const u8{
        "zero",    "ra",     "gp",       "tp",
        "mstatus", "misa",   "medeleg",  "mideleg",
        "mie",     "mtvec",  "mscratch", "mepc",
        "mcause",  "mtval",  "mip",      "sstatus",
        "sepc",    "scause", "stval",    "satp",
        "mhartid", "mcycle", "minstret", "x31",
        "priv",
    };
    for (riscv_names) |rv| {
        if (std.mem.eql(u8, reg, rv)) return .riscv64;
    }
    if (isNumberedPrefixedReg(reg, 'a', 0, 7) or
        isNumberedPrefixedReg(reg, 't', 0, 6) or
        isNumberedPrefixedReg(reg, 's', 0, 11))
    {
        return .riscv64;
    }

    return null;
}

pub fn isSystemRegister(arch: ArchKind, name: []const u8) bool {
    var low_buf: [32]u8 = undefined;
    const reg = normalizeRegName(name, &low_buf);
    if (reg.len == 0) return false;

    const aarch64_sys = [_][]const u8{
        "cpsr",      "spsr",      "nzcv",      "daif",       "currentel",  "spsel",
        "fpcr",      "fpsr",      "elr_el1",   "spsr_el1",   "sctlr_el1",  "tcr_el1",
        "ttbr0_el1", "ttbr1_el1", "vbar_el1",  "esr_el1",    "far_el1",    "mpidr_el1",
        "midr_el1",  "tpidr_el0", "tpidr_el1", "cntfrq_el0", "cntvct_el0",
    };
    const cortex_m_sys = [_][]const u8{
        "xpsr",    "cpsr",  "apsr",    "ipsr",    "epsr",
        "msp",     "psp",   "primask", "basepri", "faultmask",
        "control", "fpscr", "vtor",    "icsr",    "aircr",
        "scr",     "ccr",   "cfsr",    "hfsr",
    };
    const x86_sys = [_][]const u8{
        "eflags", "rflags", "cs",  "ds",  "es",  "fs",    "gs",      "ss",
        "cr0",    "cr2",    "cr3", "cr4", "cr8", "mxcsr", "fs_base", "gs_base",
    };
    const riscv_sys = [_][]const u8{
        "mstatus",  "mstatush",   "misa",      "medeleg", "mideleg",    "mie",
        "mtvec",    "mcounteren", "mscratch",  "mepc",    "mcause",     "mtval",
        "mip",      "sstatus",    "sie",       "stvec",   "scounteren", "sscratch",
        "sepc",     "scause",     "stval",     "sip",     "satp",       "mcycle",
        "minstret", "mhartid",    "mvendorid", "marchid", "mimpid",     "priv",
        "fflags",   "frm",        "fcsr",
    };

    switch (arch) {
        .aarch64 => {
            for (aarch64_sys) |s| if (std.mem.eql(u8, reg, s)) return true;
            return std.mem.endsWith(u8, reg, "_el0") or
                std.mem.endsWith(u8, reg, "_el1") or
                std.mem.endsWith(u8, reg, "_el2") or
                std.mem.endsWith(u8, reg, "_el3");
        },
        .arm_cortex_m => {
            for (cortex_m_sys) |s| if (std.mem.eql(u8, reg, s)) return true;
            return false;
        },
        .x86_64 => {
            for (x86_sys) |s| if (std.mem.eql(u8, reg, s)) return true;
            return std.mem.startsWith(u8, reg, "dr") and isNumberedPrefixedReg(reg[1..], 'r', 0, 7);
        },
        .riscv32, .riscv64 => {
            for (riscv_sys) |s| if (std.mem.eql(u8, reg, s)) return true;
            return false;
        },
        .unknown => {
            for (aarch64_sys) |s| if (std.mem.eql(u8, reg, s)) return true;
            for (cortex_m_sys) |s| if (std.mem.eql(u8, reg, s)) return true;
            for (x86_sys) |s| if (std.mem.eql(u8, reg, s)) return true;
            for (riscv_sys) |s| if (std.mem.eql(u8, reg, s)) return true;
            return false;
        },
    }
}

fn appendFlagToken(buf: []u8, pos: *usize, tok: []const u8) void {
    if (pos.* > 0 and pos.* < buf.len) {
        buf[pos.*] = ' ';
        pos.* += 1;
    }
    const avail = buf.len - pos.*;
    const n = @min(tok.len, avail);
    if (n > 0) {
        @memcpy(buf[pos.* .. pos.* + n], tok[0..n]);
        pos.* += n;
    }
}

pub fn formatStatusFlags(arch: ArchKind, val: u64, out_buf: []u8) []const u8 {
    if (out_buf.len == 0) return out_buf[0..0];
    var pos: usize = 0;

    switch (arch) {
        .aarch64 => {
            const flags = [_]struct { bit: u6, name: []const u8 }{
                .{ .bit = 31, .name = "N" },
                .{ .bit = 30, .name = "Z" },
                .{ .bit = 29, .name = "C" },
                .{ .bit = 28, .name = "V" },
            };
            for (flags) |f| {
                if (((val >> f.bit) & 1) != 0) {
                    appendFlagToken(out_buf, &pos, f.name);
                }
            }
            if (pos == 0) appendFlagToken(out_buf, &pos, "none");
            return out_buf[0..pos];
        },
        .x86_64 => {
            const flags = [_]struct { bit: u6, name: []const u8 }{
                .{ .bit = 0, .name = "CF" },
                .{ .bit = 2, .name = "PF" },
                .{ .bit = 4, .name = "AF" },
                .{ .bit = 6, .name = "ZF" },
                .{ .bit = 7, .name = "SF" },
                .{ .bit = 8, .name = "TF" },
                .{ .bit = 9, .name = "IF" },
                .{ .bit = 10, .name = "DF" },
                .{ .bit = 11, .name = "OF" },
            };
            for (flags) |f| {
                if (((val >> f.bit) & 1) != 0) {
                    appendFlagToken(out_buf, &pos, f.name);
                }
            }
            if (pos == 0) appendFlagToken(out_buf, &pos, "none");
            return out_buf[0..pos];
        },
        .arm_cortex_m => {
            const flags = [_]struct { bit: u6, name: []const u8 }{
                .{ .bit = 31, .name = "N" },
                .{ .bit = 30, .name = "Z" },
                .{ .bit = 29, .name = "C" },
                .{ .bit = 28, .name = "V" },
                .{ .bit = 27, .name = "Q" },
            };
            for (flags) |f| {
                if (((val >> f.bit) & 1) != 0) {
                    appendFlagToken(out_buf, &pos, f.name);
                }
            }
            if (pos == 0) appendFlagToken(out_buf, &pos, "none");

            const ipsr: u32 = @truncate(val & 0x1FF);
            var irq_buf: [24]u8 = undefined;
            const exc_name: []const u8 = switch (ipsr) {
                0 => "Thread",
                2 => "NMI",
                3 => "HardFault",
                4 => "MemManage",
                5 => "BusFault",
                6 => "UsageFault",
                11 => "SVCall",
                12 => "DebugMon",
                14 => "PendSV",
                15 => "SysTick",
                else => if (ipsr >= 16)
                    (std.fmt.bufPrint(&irq_buf, "IRQ#{d}", .{ipsr - 16}) catch "IRQ")
                else
                    "Reserved",
            };
            appendFlagToken(out_buf, &pos, "|");
            appendFlagToken(out_buf, &pos, exc_name);
            return out_buf[0..pos];
        },
        .riscv32, .riscv64 => {
            if (((val >> 3) & 1) != 0) appendFlagToken(out_buf, &pos, "MIE");
            if (((val >> 7) & 1) != 0) appendFlagToken(out_buf, &pos, "MPIE");
            const mpp: u2 = @truncate((val >> 11) & 0x3);
            const mpp_str = switch (mpp) {
                0 => "MPP=U",
                1 => "MPP=S",
                2 => "MPP=R",
                3 => "MPP=M",
            };
            appendFlagToken(out_buf, &pos, mpp_str);
            return out_buf[0..pos];
        },
        .unknown => return out_buf[0..0],
    }
}

// ============================================================================
// Bounded Debugger State Models
// ============================================================================

pub const MaxThreads: usize = 16;
pub const MaxFrames: usize = 24;
pub const MaxVars: usize = 32;
pub const MaxRegs: usize = 36;
pub const MaxDisasm: usize = 24;

pub const ThreadItem = struct {
    id: u32 = 0,
    name: FixedString(40) = .{},
    state_desc: FixedString(28) = .{},
    location: FixedString(64) = .{},
    selected: bool = false,
};

pub const FrameItem = struct {
    index: u16 = 0,
    pc: u64 = 0,
    is_32bit: bool = false,
    func: FixedString(80) = .{},
    file: FixedString(144) = .{},
    line: u32 = 0,
};

pub const VarItem = struct {
    name: FixedString(40) = .{},
    value: FixedString(80) = .{},
    type_name: FixedString(36) = .{},
    is_arg: bool = false,
    is_global: bool = false,
    changed: bool = false,
};

pub const RegItem = struct {
    name: FixedString(16) = .{},
    value_str: FixedString(22) = .{},
    numeric: u64 = 0,
    prev_numeric: u64 = 0,
    changed: bool = false,
    is_system: bool = false,
};

pub const DisasmItem = struct {
    addr: u64 = 0,
    is_32bit: bool = false,
    bytes_hex: FixedString(20) = .{},
    inst: FixedString(72) = .{},
    is_pc: bool = false,
};

pub const MemoryDump = struct {
    base_addr: u64 = 0,
    is_32bit: bool = false,
    expr: FixedString(48) = .{},
    bytes: [256]u8 = @splat(0),
    prev_bytes: [256]u8 = @splat(0),
    valid_len: u16 = 0,
    has_prev: bool = false,

    pub fn clear(self: *MemoryDump) void {
        self.base_addr = 0;
        self.is_32bit = false;
        self.valid_len = 0;
        self.has_prev = false;
    }

    pub fn snapshotPrev(self: *MemoryDump) void {
        if (self.valid_len > 0) {
            self.prev_bytes = self.bytes;
            self.has_prev = true;
        }
        self.valid_len = 0;
    }
};

// ============================================================================
// Real LLDB & GDB Output Parsers
// ============================================================================

pub const StopReasonKind = enum(u8) {
    breakpoint,
    step,
    signal,
    exception,
    paused,
    exited,
    running,
    unknown,
};

pub const StopEvent = struct {
    kind: StopReasonKind = .unknown,
    reason: FixedString(48) = .{},
    file: FixedString(144) = .{},
    line: u32 = 0,
    pc: ?u64 = null,
    is_running: bool = false,
};

pub const SingleWordRead = struct {
    addr: ?u64 = null,
    value: u32 = 0,
};

fn parseHexToken(s: []const u8) ?struct { val: u64, digits: usize, end: usize } {
    if (!std.mem.startsWith(u8, s, "0x") and !std.mem.startsWith(u8, s, "0X")) return null;
    var end: usize = 2;
    while (end < s.len and std.ascii.isHex(s[end])) : (end += 1) {}
    if (end == 2) return null;
    const val = std.fmt.parseInt(u64, s[2..end], 16) catch return null;
    return .{ .val = val, .digits = end - 2, .end = end };
}

fn findFirstHexAddress(s: []const u8) ?struct { val: u64, digits: usize, start: usize, end: usize } {
    var i: usize = 0;
    while (i + 2 < s.len) : (i += 1) {
        if (s[i] == '0' and (s[i + 1] == 'x' or s[i + 1] == 'X')) {
            if (i > 0 and (std.ascii.isAlphanumeric(s[i - 1]) or s[i - 1] == '_')) continue;
            if (parseHexToken(s[i..])) |res| {
                return .{ .val = res.val, .digits = res.digits, .start = i, .end = i + res.end };
            }
        }
    }
    return null;
}

/// Extracts `file` and `line` from `<path>:<line>[:<col>]` safely (ignoring Windows `C:\` colons).
fn parseFileAndLine(raw: []const u8) ?struct { file: []const u8, line: u32 } {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;

    // Trim trailing clause markers if present on the same line (e.g. `, queue = ...`)
    if (std.mem.indexOfAny(u8, s, ",)")) |stop_pos| {
        s = std.mem.trimEnd(u8, s[0..stop_pos], " \t");
    }

    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == ':' and i + 1 < s.len and std.ascii.isDigit(s[i + 1])) {
            const file_part = std.mem.trim(u8, s[0..i], " \t");
            if (file_part.len == 0) return null;
            var d_end = i + 1;
            while (d_end < s.len and std.ascii.isDigit(s[d_end])) : (d_end += 1) {}
            const ln = std.fmt.parseInt(u32, s[i + 1 .. d_end], 10) catch return null;
            return .{ .file = file_part, .line = ln };
        }
    }
    return null;
}

fn containsFaultKeyword(s: []const u8) ?[]const u8 {
    const faults = [_][]const u8{
        "HardFault",
        "MemManage",
        "BusFault",
        "UsageFault",
        "NMI_Handler",
    };
    for (faults) |f| {
        if (std.mem.indexOf(u8, s, f) != null) return f;
    }
    return null;
}

fn classifyStopReasonText(text: []const u8) StopReasonKind {
    if (containsFaultKeyword(text) != null) return .exception;
    if (std.mem.indexOf(u8, text, "breakpoint") != null or
        std.mem.indexOf(u8, text, "Breakpoint") != null or
        std.mem.indexOf(u8, text, "watchpoint") != null)
    {
        return .breakpoint;
    }
    if (std.mem.indexOf(u8, text, "step") != null) return .step;
    if (std.mem.indexOf(u8, text, "signal") != null or
        std.mem.indexOf(u8, text, "SIG") != null or
        std.mem.indexOf(u8, text, "EXC_") != null)
    {
        return .signal;
    }
    return .paused;
}

pub fn parseStopLine(raw_line: []const u8) ?StopEvent {
    const line = std.mem.trim(u8, raw_line, " \t\r\n");
    if (line.len == 0) return null;

    var ev = StopEvent{};

    if (std.mem.eql(u8, line, "Continuing.") or
        (std.mem.startsWith(u8, line, "Process ") and std.mem.indexOf(u8, line, " resuming") != null))
    {
        ev.kind = .running;
        ev.reason.set("running");
        ev.is_running = true;
        return ev;
    }

    if (std.mem.indexOf(u8, line, "exited normally") != null or
        std.mem.indexOf(u8, line, "exited with status") != null or
        std.mem.indexOf(u8, line, "exited with code") != null)
    {
        ev.kind = .exited;
        ev.reason.set(line);
        return ev;
    }

    if (findFirstHexAddress(line)) |hx| {
        ev.pc = hx.val;
    }
    if (std.mem.indexOf(u8, line, " at ")) |at_pos| {
        if (parseFileAndLine(line[at_pos + 4 ..])) |fl| {
            ev.file.set(fl.file);
            ev.line = fl.line;
        }
    }

    // LLDB: `* thread #1, ..., stop reason = breakpoint 1.1`
    if (std.mem.indexOf(u8, line, "stop reason = ")) |sr_pos| {
        const reason_s = std.mem.trim(u8, line[sr_pos + "stop reason = ".len ..], " \t");
        ev.kind = classifyStopReasonText(reason_s);
        ev.reason.set(reason_s);
        return ev;
    }

    // GDB: `Program received signal SIGSEGV, Segmentation fault.`
    if (std.mem.indexOf(u8, line, "received signal ")) |sig_pos| {
        const sig_s = std.mem.trim(u8, line[sig_pos + "received signal ".len ..], " \t");
        ev.kind = if (containsFaultKeyword(sig_s) != null) .exception else .signal;
        ev.reason.set(sig_s);
        return ev;
    }

    // GDB hit breakpoint: `Breakpoint 1, main () at src/main.c:42` or `Thread 1 "app" hit Breakpoint ...`
    if (std.mem.indexOf(u8, line, "Breakpoint ") != null or
        std.mem.indexOf(u8, line, "Temporary breakpoint ") != null or
        std.mem.indexOf(u8, line, "Hardware assisted breakpoint ") != null)
    {
        // Exclude breakpoint-creation lines like `Breakpoint 1 at 0x80002b4: file main.c, line 10.`
        const is_hit = (std.mem.indexOf(u8, line, ", ") != null and std.mem.indexOf(u8, line, ", line ") == null) or
            (std.mem.indexOf(u8, line, "hit ") != null);
        if (is_hit) {
            ev.kind = .breakpoint;
            ev.reason.set("breakpoint");
            return ev;
        }
    }

    // Embedded fault handler stop (e.g. `HardFault_Handler () at startup.c:99`)
    if (containsFaultKeyword(line)) |fault_name| {
        if (!std.mem.startsWith(u8, line, "#")) {
            ev.kind = .exception;
            ev.reason.set(fault_name);
            return ev;
        }
    }

    // Never confuse GDB `info threads` lines (`* 1 Thread ...`, `  2 LWP ...`) with a step stop event
    if (parseThreadLine(raw_line) != null) return null;

    // GDB step location stop line: `0x080002b4 in main () at src/main.c:42` or `0x080002b4 in Reset_Handler ()`
    if (!std.mem.startsWith(u8, line, "#") and
        std.mem.indexOf(u8, line, " in ") != null and
        ev.pc != null and
        (ev.line > 0 or std.mem.startsWith(u8, line, "0x") or std.mem.startsWith(u8, line, "0X")))
    {
        ev.kind = .step;
        ev.reason.set("step");
        return ev;
    }

    // GDB source-level stop line without hex PC: `compute_sum (n=5) at math.c:8`
    if (!std.mem.startsWith(u8, line, "#") and
        ev.line > 0 and
        !ev.file.isEmpty() and
        std.mem.indexOf(u8, line, "(") != null and
        std.mem.indexOf(u8, line, ") at ") != null)
    {
        ev.kind = .step;
        ev.reason.set("step");
        return ev;
    }

    if (std.mem.startsWith(u8, line, "Process ") and std.mem.endsWith(u8, line, " stopped")) {
        ev.kind = .paused;
        ev.reason.set("stopped");
        return ev;
    }

    return null;
}

pub fn parseThreadLine(raw_line: []const u8) ?ThreadItem {
    const trimmed_left = std.mem.trimStart(u8, raw_line, " \t");
    if (trimmed_left.len == 0) return null;

    var item = ThreadItem{};
    item.selected = (trimmed_left[0] == '*');

    // 1. LLDB format: `* thread #1: tid = 0x1a2b, 0x0000000100003f40 app`main, ...`
    if (std.mem.indexOf(u8, trimmed_left, "thread #")) |th_pos| {
        const after_hash = trimmed_left[th_pos + "thread #".len ..];
        var d_end: usize = 0;
        while (d_end < after_hash.len and std.ascii.isDigit(after_hash[d_end])) : (d_end += 1) {}
        if (d_end == 0) return null;
        item.id = std.fmt.parseInt(u32, after_hash[0..d_end], 10) catch return null;

        if (std.mem.indexOf(u8, trimmed_left, "name = '")) |n_pos| {
            const s = trimmed_left[n_pos + "name = '".len ..];
            const q_end = std.mem.indexOfScalar(u8, s, '\'') orelse s.len;
            item.name.set(s[0..q_end]);
        } else if (std.mem.indexOf(u8, trimmed_left, "queue = '")) |q_pos| {
            const s = trimmed_left[q_pos + "queue = '".len ..];
            const q_end = std.mem.indexOfScalar(u8, s, '\'') orelse s.len;
            item.name.set(s[0..q_end]);
        } else {
            var name_buf: [40]u8 = undefined;
            const label = std.fmt.bufPrint(&name_buf, "thread #{d}", .{item.id}) catch "thread";
            item.name.set(label);
        }

        if (std.mem.indexOf(u8, trimmed_left, "stop reason = ")) |sr_pos| {
            const sr = std.mem.trim(u8, trimmed_left[sr_pos + "stop reason = ".len ..], " \t\r\n");
            item.state_desc.set(sr);
        } else if (std.mem.indexOf(u8, trimmed_left, "tid = ")) |tid_pos| {
            const rest = trimmed_left[tid_pos + "tid = ".len ..];
            const comma = std.mem.indexOfAny(u8, rest, ", ") orelse rest.len;
            var st_buf: [28]u8 = undefined;
            const tid_str = std.fmt.bufPrint(&st_buf, "tid {s}", .{rest[0..comma]}) catch "active";
            item.state_desc.set(tid_str);
        } else {
            item.state_desc.set(if (item.selected) "selected" else "suspended");
        }

        if (findFirstHexAddress(after_hash[d_end..])) |hx| {
            const abs_start = th_pos + "thread #".len + d_end + hx.start;
            var loc_slice = trimmed_left[abs_start..];
            if (std.mem.indexOf(u8, loc_slice, ", queue =")) |p| loc_slice = loc_slice[0..p];
            if (std.mem.indexOf(u8, loc_slice, ", name =")) |p| loc_slice = loc_slice[0..p];
            if (std.mem.indexOf(u8, loc_slice, ", stop reason =")) |p| loc_slice = loc_slice[0..p];
            item.location.set(std.mem.trim(u8, loc_slice, " \t\r\n"));
        }
        return item;
    }

    // 2. GDB format: `* 1    Thread ... "main"   main () at main.c:42`
    //    or `* 1    Remote target   0x080002b4 in main ()`
    var p: usize = if (item.selected) 1 else 0;
    while (p < trimmed_left.len and (trimmed_left[p] == ' ' or trimmed_left[p] == '\t')) : (p += 1) {}
    const id_start = p;
    while (p < trimmed_left.len and std.ascii.isDigit(trimmed_left[p])) : (p += 1) {}
    if (p == id_start) return null;
    if (p >= trimmed_left.len or (trimmed_left[p] != ' ' and trimmed_left[p] != '\t')) return null;

    item.id = std.fmt.parseInt(u32, trimmed_left[id_start..p], 10) catch return null;
    const rest = std.mem.trim(u8, trimmed_left[p..], " \t\r\n");

    const is_gdb_thread = std.mem.startsWith(u8, rest, "Thread ") or
        std.mem.startsWith(u8, rest, "Remote target") or
        std.mem.startsWith(u8, rest, "process ") or
        std.mem.startsWith(u8, rest, "LWP ") or
        std.mem.startsWith(u8, rest, "Core ") or
        std.mem.startsWith(u8, rest, "CPU") or
        std.mem.startsWith(u8, rest, "Hart") or
        std.mem.startsWith(u8, rest, "Target ") or
        (std.mem.indexOf(u8, rest, "0x") != null or
            std.mem.indexOf(u8, rest, " in ") != null or
            std.mem.indexOf(u8, rest, " at ") != null or
            std.mem.indexOf(u8, rest, "(running)") != null);
    if (!is_gdb_thread) return null;

    var loc_start: usize = 0;
    if (std.mem.indexOfScalar(u8, rest, '"')) |q1| {
        if (std.mem.indexOfScalarPos(u8, rest, q1 + 1, '"')) |q2| {
            item.name.set(rest[q1 + 1 .. q2]);
            loc_start = q2 + 1;
        }
    }
    if (item.name.isEmpty()) {
        if (std.mem.indexOf(u8, rest, "Name: ")) |np| {
            const after_n = rest[np + "Name: ".len ..];
            const n_end = std.mem.indexOfAny(u8, after_n, ",)") orelse after_n.len;
            item.name.set(std.mem.trim(u8, after_n[0..n_end], " "));
            if (std.mem.indexOfScalarPos(u8, rest, np, ')')) |rp| loc_start = rp + 1;
        } else if (std.mem.startsWith(u8, rest, "Remote target")) {
            item.name.set("Remote target");
            loc_start = "Remote target".len;
        } else {
            var name_buf: [40]u8 = undefined;
            const label = std.fmt.bufPrint(&name_buf, "Thread {d}", .{item.id}) catch "Thread";
            item.name.set(label);
            if (std.mem.indexOf(u8, rest, "  ")) |gap| {
                loc_start = gap;
            }
        }
    }

    const loc_raw = std.mem.trim(u8, rest[loc_start..], " \t\r\n");
    item.location.set(loc_raw);

    if (std.mem.indexOf(u8, rest, "State: ")) |sp| {
        const after_s = rest[sp + "State: ".len ..];
        const s_end = std.mem.indexOfAny(u8, after_s, ",)") orelse after_s.len;
        item.state_desc.set(std.mem.trim(u8, after_s[0..s_end], " "));
    } else if (std.mem.indexOf(u8, loc_raw, "(running)") != null) {
        item.state_desc.set("running");
    } else {
        item.state_desc.set(if (item.selected) "active" else "stopped");
    }

    return item;
}

fn cleanFuncName(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t");
    // Strip LLDB module prefix like `app\`main` -> `main`
    if (std.mem.indexOfScalar(u8, s, '`')) |tick| {
        s = s[tick + 1 ..];
    }
    // Strip trailing ` + 16` offset
    if (std.mem.lastIndexOf(u8, s, " + ")) |plus_pos| {
        const after = std.mem.trim(u8, s[plus_pos + 3 ..], " ");
        var all_digits = after.len > 0;
        for (after) |c| {
            if (!std.ascii.isDigit(c)) {
                all_digits = false;
                break;
            }
        }
        if (all_digits) {
            s = std.mem.trimEnd(u8, s[0..plus_pos], " ");
        }
    }
    // Strip parameter list `(argc=1, ...)` unless it is `<signal handler called>`
    if (!std.mem.startsWith(u8, s, "<")) {
        if (std.mem.indexOfScalar(u8, s, '(')) |paren| {
            s = std.mem.trimEnd(u8, s[0..paren], " ");
        }
    }
    return s;
}

pub fn parseBacktraceLine(raw_line: []const u8) ?FrameItem {
    var line = std.mem.trim(u8, raw_line, " \t\r\n");
    if (line.len == 0) return null;

    var fr = FrameItem{};

    // 1. LLDB format: `* frame #0: 0x0000000100003f40 app`main at main.zig:42:5`
    if (std.mem.indexOf(u8, line, "frame #")) |f_pos| {
        const after_hash = line[f_pos + "frame #".len ..];
        var d_end: usize = 0;
        while (d_end < after_hash.len and std.ascii.isDigit(after_hash[d_end])) : (d_end += 1) {}
        if (d_end == 0) return null;
        fr.index = std.fmt.parseInt(u16, after_hash[0..d_end], 10) catch return null;

        var cursor: usize = d_end;
        if (cursor < after_hash.len and after_hash[cursor] == ':') cursor += 1;
        while (cursor < after_hash.len and after_hash[cursor] == ' ') : (cursor += 1) {}

        if (parseHexToken(after_hash[cursor..])) |hx| {
            fr.pc = hx.val;
            fr.is_32bit = (hx.digits <= 8);
            cursor += hx.end;
        }

        const rest = after_hash[cursor..];
        const at_rel = std.mem.indexOf(u8, rest, " at ");
        const fn_slice = if (at_rel) |ap| rest[0..ap] else rest;
        const cleaned_fn = cleanFuncName(fn_slice);
        if (cleaned_fn.len > 0) {
            fr.func.set(cleaned_fn);
        }
        if (at_rel) |ap| {
            if (parseFileAndLine(rest[ap + 4 ..])) |fl| {
                fr.file.set(fl.file);
                fr.line = fl.line;
            }
        }
        return fr;
    }

    // 2. GDB format: `#0  0x080002b4 in main () at src/main.c:42` or `#1  main (argc=1) at foo.c:12`
    if (line[0] == '#' and line.len >= 2 and std.ascii.isDigit(line[1])) {
        var d_end: usize = 1;
        while (d_end < line.len and std.ascii.isDigit(line[d_end])) : (d_end += 1) {}
        fr.index = std.fmt.parseInt(u16, line[1..d_end], 10) catch return null;
        if (d_end < line.len and line[d_end] != ' ' and line[d_end] != '\t') return null;

        var rest = std.mem.trimStart(u8, line[d_end..], " \t");
        if (parseHexToken(rest)) |hx| {
            fr.pc = hx.val;
            fr.is_32bit = (hx.digits <= 8);
            rest = std.mem.trimStart(u8, rest[hx.end..], " \t");
            if (std.mem.startsWith(u8, rest, "in ")) {
                rest = std.mem.trimStart(u8, rest[3..], " \t");
            }
        }

        const at_rel = std.mem.indexOf(u8, rest, " at ");
        const fn_slice = if (at_rel) |ap| rest[0..ap] else rest;
        const cleaned_fn = cleanFuncName(fn_slice);
        if (cleaned_fn.len > 0) {
            fr.func.set(cleaned_fn);
        }
        if (at_rel) |ap| {
            if (parseFileAndLine(rest[ap + 4 ..])) |fl| {
                fr.file.set(fl.file);
                fr.line = fl.line;
            }
        }
        return fr;
    }

    return null;
}

pub fn parseVarLine(raw_line: []const u8) ?VarItem {
    const line = std.mem.trim(u8, raw_line, " \t\r\n");
    if (line.len == 0) return null;
    if (line[0] == '*' or line[0] == '#' or line[0] == '$' or
        std.mem.startsWith(u8, line, "(lldb)") or
        std.mem.startsWith(u8, line, "(gdb)") or
        std.mem.startsWith(u8, line, "->") or
        std.mem.startsWith(u8, line, "=>") or
        std.mem.startsWith(u8, line, "0x"))
    {
        return null;
    }

    var item = VarItem{};
    var rest = line;

    // LLDB typed variable: `(i32) count = 42` or `(const struct Foo *) cfg = { ... }`
    if (rest[0] == '(') {
        var depth: usize = 0;
        var close_pos: ?usize = null;
        for (rest, 0..) |ch, idx| {
            if (ch == '(') {
                depth += 1;
            } else if (ch == ')') {
                depth -= 1;
                if (depth == 0) {
                    close_pos = idx;
                    break;
                }
            }
        }
        const cp = close_pos orelse return null;
        const ty = std.mem.trim(u8, rest[1..cp], " \t");
        if (ty.len == 0) return null;
        item.type_name.set(ty);
        rest = std.mem.trimStart(u8, rest[cp + 1 ..], " \t");
    }

    const eq_pos = std.mem.indexOfScalar(u8, rest, '=') orelse return null;
    const name_part = std.mem.trim(u8, rest[0..eq_pos], " \t");
    if (name_part.len == 0) return null;

    // Reject lines like `stop reason = breakpoint 1.1` where LHS has spaces
    for (name_part) |c| {
        if (c == ' ' or c == '\t') return null;
    }

    const val_part = std.mem.trimEnd(u8, std.mem.trim(u8, rest[eq_pos + 1 ..], " \t"), " \t,");
    if (val_part.len == 0) return null;

    item.name.set(name_part);
    item.value.set(val_part);
    return item;
}

pub fn parseRegisterLine(raw_line: []const u8) ?RegItem {
    return parseRegisterLineWithArch(.unknown, raw_line);
}

pub fn parseRegisterLineWithArch(arch: ArchKind, raw_line: []const u8) ?RegItem {
    const line = std.mem.trim(u8, raw_line, " \t\r\n");
    if (line.len == 0) return null;
    if (line[0] == '*' or line[0] == '#' or line[0] == '(' or line[0] == '$' or
        std.mem.startsWith(u8, line, "->") or std.mem.startsWith(u8, line, "=>"))
    {
        return null;
    }

    var item = RegItem{};
    var reg_name: []const u8 = "";
    var val_tok: []const u8 = "";

    if (std.mem.indexOfScalar(u8, line, '=')) |eq_pos| {
        // LLDB format: `x0 = 0x000000016fdff480` or `pc = 0x0000000100003f40  app`main`
        reg_name = std.mem.trim(u8, line[0..eq_pos], " \t");
        const after_eq = std.mem.trimStart(u8, line[eq_pos + 1 ..], " \t");
        const tok_end = std.mem.indexOfAny(u8, after_eq, " \t") orelse after_eq.len;
        val_tok = after_eq[0..tok_end];
    } else {
        // GDB format: `r0             0x20001000          536875008`
        const sp1 = std.mem.indexOfAny(u8, line, " \t") orelse return null;
        reg_name = line[0..sp1];
        const after_name = std.mem.trimStart(u8, line[sp1 + 1 ..], " \t");
        const sp2 = std.mem.indexOfAny(u8, after_name, " \t") orelse after_name.len;
        val_tok = after_name[0..sp2];
        // GDB `info registers` scalar register values always begin with `0x`
        if (!std.mem.startsWith(u8, val_tok, "0x") and !std.mem.startsWith(u8, val_tok, "0X")) {
            return null;
        }
    }

    if (reg_name.len == 0 or reg_name.len > 16 or val_tok.len == 0) return null;
    for (reg_name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    }

    const numeric: u64 = if (parseHexToken(val_tok)) |hx| blk: {
        if (hx.end != val_tok.len) return null;
        break :blk hx.val;
    } else blk: {
        break :blk std.fmt.parseInt(u64, val_tok, 10) catch return null;
    };

    item.name.set(reg_name);
    item.value_str.set(val_tok);
    item.numeric = numeric;
    item.prev_numeric = numeric;
    const eff_arch = if (arch == .unknown) (detectArchFromRegName(reg_name) orelse .unknown) else arch;
    item.is_system = isSystemRegister(eff_arch, reg_name);
    return item;
}

fn isPureHexSlice(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

fn segmentLooksLikeAsciiSidebar(rest: []const u8) bool {
    // Only inspect up to the next double-space so an 8-byte mid-line gap before
    // the actual ASCII sidebar doesn't cause premature termination.
    const seg_end = std.mem.indexOf(u8, rest, "  ") orelse rest.len;
    const seg = rest[0..seg_end];
    var i: usize = 0;
    var tok_count: usize = 0;
    while (i < seg.len) {
        while (i < seg.len and (seg[i] == ' ' or seg[i] == '\t')) : (i += 1) {}
        if (i >= seg.len) break;
        const start = i;
        while (i < seg.len and seg[i] != ' ' and seg[i] != '\t') : (i += 1) {}
        const tok = seg[start..i];
        const hex_part = if (std.mem.startsWith(u8, tok, "0x") or std.mem.startsWith(u8, tok, "0X"))
            tok[2..]
        else
            tok;
        if (!(hex_part.len == 2 or hex_part.len == 4 or hex_part.len == 8) or !isPureHexSlice(hex_part)) {
            return true;
        }
        tok_count += 1;
    }
    return tok_count == 0;
}

pub fn parseMemoryReadLine(raw_line: []const u8, dump: *MemoryDump) usize {
    const line = std.mem.trim(u8, raw_line, " \t\r\n");
    if (line.len == 0) return 0;

    const colon_pos = std.mem.indexOfScalar(u8, line, ':') orelse return 0;
    const addr_prefix = std.mem.trim(u8, line[0..colon_pos], " \t");
    // Strip optional `<sym>` before colon in GDB, e.g. `0x20000000 <buf>:`
    const addr_tok_end = std.mem.indexOfAny(u8, addr_prefix, " \t<") orelse addr_prefix.len;
    const hx_addr = parseHexToken(addr_prefix[0..addr_tok_end]) orelse return 0;
    if (hx_addr.end != addr_tok_end) return 0;

    if (dump.valid_len == 0) {
        dump.base_addr = hx_addr.val;
        dump.is_32bit = (hx_addr.digits <= 8);
    }
    if (hx_addr.val < dump.base_addr) return 0;
    const base_off_u64 = hx_addr.val - dump.base_addr;
    if (base_off_u64 >= dump.bytes.len) return 0;
    var write_off: usize = @intCast(base_off_u64);

    const data = line[colon_pos + 1 ..];
    var i: usize = 0;
    var parsed_bytes: usize = 0;
    while (i < data.len and write_off < dump.bytes.len) {
        var space_run: usize = 0;
        while (i < data.len and (data[i] == ' ' or data[i] == '\t')) : (i += 1) {
            if (data[i] == ' ') space_run += 1;
        }
        if (i >= data.len) break;

        // LLDB prints 2 spaces before the trailing ASCII sidebar (`... ........`).
        if (space_run >= 2 and parsed_bytes >= 4) {
            if (parsed_bytes >= 16 or segmentLooksLikeAsciiSidebar(data[i..])) break;
        }

        const t_start = i;
        while (i < data.len and data[i] != ' ' and data[i] != '\t') : (i += 1) {}
        const tok = data[t_start..i];

        const hex_digits = if (std.mem.startsWith(u8, tok, "0x") or std.mem.startsWith(u8, tok, "0X"))
            tok[2..]
        else
            tok;

        if (!isPureHexSlice(hex_digits)) break;
        if (hex_digits.len == 2) {
            const b = std.fmt.parseInt(u8, hex_digits, 16) catch break;
            dump.bytes[write_off] = b;
            write_off += 1;
            parsed_bytes += 1;
        } else if (hex_digits.len == 4) {
            const w = std.fmt.parseInt(u16, hex_digits, 16) catch break;
            if (write_off < dump.bytes.len) {
                dump.bytes[write_off] = @truncate(w & 0xFF);
                write_off += 1;
                parsed_bytes += 1;
            }
            if (write_off < dump.bytes.len) {
                dump.bytes[write_off] = @truncate((w >> 8) & 0xFF);
                write_off += 1;
                parsed_bytes += 1;
            }
        } else if (hex_digits.len == 8) {
            const w = std.fmt.parseInt(u32, hex_digits, 16) catch break;
            var shift: u5 = 0;
            var byte_i: usize = 0;
            while (byte_i < 4 and write_off < dump.bytes.len) : (byte_i += 1) {
                dump.bytes[write_off] = @truncate((w >> shift) & 0xFF);
                write_off += 1;
                parsed_bytes += 1;
                if (shift < 24) shift += 8;
            }
        } else {
            break;
        }
    }

    if (write_off > dump.valid_len) {
        dump.valid_len = @intCast(write_off);
    }
    return parsed_bytes;
}

pub fn parseSingleWordRead(raw_line: []const u8) ?SingleWordRead {
    const line = std.mem.trim(u8, raw_line, " \t\r\n");
    if (line.len == 0) return null;

    // 1. GDB `$1 = 0x000000c0` or LLDB `(uint32_t) $0 = 0x000000c0`
    if (std.mem.indexOfScalar(u8, line, '$')) |dollar_pos| {
        const after_dollar = line[dollar_pos + 1 ..];
        var d_end: usize = 0;
        while (d_end < after_dollar.len and std.ascii.isDigit(after_dollar[d_end])) : (d_end += 1) {}
        if (d_end > 0) {
            const rest = std.mem.trimStart(u8, after_dollar[d_end..], " \t");
            if (std.mem.startsWith(u8, rest, "=")) {
                const rhs = std.mem.trimStart(u8, rest[1..], " \t");
                const tok_end = std.mem.indexOfAny(u8, rhs, " \t") orelse rhs.len;
                const val_tok = rhs[0..tok_end];
                const val: u32 = if (parseHexToken(val_tok)) |hx| blk: {
                    if (hx.end != val_tok.len or hx.val > std.math.maxInt(u32)) return null;
                    break :blk @intCast(hx.val);
                } else blk: {
                    break :blk std.fmt.parseInt(u32, val_tok, 10) catch return null;
                };
                return .{ .addr = null, .value = val };
            }
        }
    }

    // 2. Address:word form `0x40011000: 0x000000c0` (must have a single value token)
    const colon_pos = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const addr_prefix = std.mem.trim(u8, line[0..colon_pos], " \t");
    const addr_tok_end = std.mem.indexOfAny(u8, addr_prefix, " \t<") orelse addr_prefix.len;
    const hx_addr = parseHexToken(addr_prefix[0..addr_tok_end]) orelse return null;
    if (hx_addr.end != addr_tok_end) return null;

    const rhs = std.mem.trimStart(u8, line[colon_pos + 1 ..], " \t");
    if (rhs.len == 0) return null;
    const tok_end = std.mem.indexOfAny(u8, rhs, " \t") orelse rhs.len;
    const val_tok = rhs[0..tok_end];

    // Ensure there isn't a second hex/byte token (which would indicate a multi-byte MemoryDump line)
    const trailing = std.mem.trimStart(u8, rhs[tok_end..], " \t");
    if (trailing.len > 0) {
        const next_end = std.mem.indexOfAny(u8, trailing, " \t") orelse trailing.len;
        const next_tok = trailing[0..next_end];
        const next_hex = if (std.mem.startsWith(u8, next_tok, "0x") or std.mem.startsWith(u8, next_tok, "0X"))
            next_tok[2..]
        else
            next_tok;
        if (isPureHexSlice(next_hex) and (next_hex.len == 2 or next_hex.len == 4 or next_hex.len == 8)) {
            return null;
        }
    }

    const val: u32 = if (parseHexToken(val_tok)) |hx| blk: {
        if (hx.end != val_tok.len or hx.val > std.math.maxInt(u32)) return null;
        break :blk @intCast(hx.val);
    } else blk: {
        if (val_tok.len != 8 or !isPureHexSlice(val_tok)) return null;
        break :blk std.fmt.parseInt(u32, val_tok, 16) catch return null;
    };

    return .{ .addr = hx_addr.val, .value = val };
}

fn splitDisasmBytesAndInst(after_colon: []const u8) struct { bytes: []const u8, inst: []const u8 } {
    const s = std.mem.trimStart(u8, after_colon, " \t");
    // Check for raw hex bytes prefix separated by `\t` (GDB `/r`) or `  ` (LLDB `-b`)
    var sep_pos: ?usize = null;
    var sep_len: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\t') {
            sep_pos = i;
            sep_len = 1;
            break;
        }
        if (i + 1 < s.len and s[i] == ' ' and s[i + 1] == ' ') {
            sep_pos = i;
            sep_len = 2;
            break;
        }
    }

    if (sep_pos) |sp| {
        const prefix = std.mem.trimEnd(u8, s[0..sp], " ");
        var tok_count: usize = 0;
        var valid_bytes = prefix.len > 0;
        var it = std.mem.tokenizeScalar(u8, prefix, ' ');
        while (it.next()) |tok| {
            if (!(tok.len == 2 or tok.len == 4 or tok.len == 8) or !isPureHexSlice(tok)) {
                valid_bytes = false;
                break;
            }
            tok_count += 1;
        }
        // Require >= 2 byte tokens (e.g. `48 89 e5`) or a single 4/8-digit opcode word
        // so two-letter mnemonics cannot be misidentified as raw bytes.
        if (valid_bytes and (tok_count >= 2 or (tok_count == 1 and prefix.len >= 4))) {
            const inst = std.mem.trim(u8, s[sp + sep_len ..], " \t\r\n");
            if (inst.len > 0) {
                return .{ .bytes = prefix, .inst = inst };
            }
        }
    }

    return .{ .bytes = "", .inst = std.mem.trim(u8, s, " \t\r\n") };
}

pub fn parseDisasmLine(raw_line: []const u8) ?DisasmItem {
    var line = std.mem.trim(u8, raw_line, " \t\r\n");
    if (line.len == 0) return null;

    var item = DisasmItem{};
    if (std.mem.startsWith(u8, line, "->") or std.mem.startsWith(u8, line, "=>")) {
        item.is_pc = true;
        line = std.mem.trimStart(u8, line[2..], " \t");
    }

    const hx = parseHexToken(line) orelse return null;
    item.addr = hx.val;
    item.is_32bit = (hx.digits <= 8);

    var after_addr = std.mem.trimStart(u8, line[hx.end..], " \t");
    if (after_addr.len > 0 and after_addr[0] == '<') {
        const gt = std.mem.indexOfScalar(u8, after_addr, '>') orelse return null;
        after_addr = std.mem.trimStart(u8, after_addr[gt + 1 ..], " \t");
    }
    if (after_addr.len == 0 or after_addr[0] != ':') return null;

    const split = splitDisasmBytesAndInst(after_addr[1..]);
    if (split.inst.len == 0) return null;
    item.bytes_hex.set(split.bytes);
    item.inst.set(split.inst);
    return item;
}

// ============================================================================
// Launch Configurations, JSONC Parser, Auto-Discovery & Templates
// ============================================================================

pub const MaxLaunchConfigs: usize = 24;

pub const TargetProfile = enum(u8) {
    local_lldb,
    local_gdb,
    attach_pid,
    remote_gdb,
    embedded_openocd,
    embedded_jlink,
    embedded_probe_rs,
    embedded_pyocd,
    embedded_stlink,
    embedded_qemu,
};

pub const RequestKind = enum(u8) {
    launch,
    attach,
};

pub const LaunchConfig = struct {
    name: FixedString(80) = .{},
    adapter_type: FixedString(20) = .{},
    profile: TargetProfile = .local_lldb,
    request: RequestKind = .launch,
    program: FixedString(256) = .{},
    args: FixedString(96) = .{},
    cwd: FixedString(192) = .{},
    env_list: FixedString(64) = .{},
    pid_or_name: FixedString(48) = .{},
    gdb_target: FixedString(96) = .{},
    gdb_path: FixedString(192) = .{},
    debugger_args: FixedString(128) = .{},
    server_type: FixedString(20) = .{},
    server_path: FixedString(64) = .{},
    server_args: FixedString(80) = .{},
    config_files: FixedString(128) = .{},
    target_config: FixedString(256) = .{},
    device: FixedString(32) = .{},
    svd_file: FixedString(128) = .{},
    interface: FixedString(12) = .{},
    entry_point: FixedString(32) = .{},
    load_firmware: bool = false,
    serial_port: FixedString(48) = .{},
    baud_rate: u32 = 0,
    auto_discovered: bool = false,
    pre_launch_task: FixedString(48) = .{},
    launch_cmds: FixedString(256) = .{},
    attach_cmds: FixedString(256) = .{},
    stop_on_entry: bool = false,
};

pub const LaunchCatalog = struct {
    configs: [MaxLaunchConfigs]LaunchConfig = @splat(.{}),
    count: u8 = 0,
    selected: u8 = 0,

    pub fn clear(self: *LaunchCatalog) void {
        self.count = 0;
        self.selected = 0;
    }

    pub fn add(self: *LaunchCatalog, cfg: LaunchConfig) bool {
        if (self.count >= MaxLaunchConfigs) return false;
        self.configs[self.count] = cfg;
        self.count += 1;
        return true;
    }

    pub fn active(self: *const LaunchCatalog) ?*const LaunchConfig {
        if (self.count == 0) return null;
        const idx = @min(@as(usize, self.selected), @as(usize, self.count - 1));
        return &self.configs[idx];
    }

    pub fn slice(self: *const LaunchCatalog) []const LaunchConfig {
        return self.configs[0..@min(@as(usize, self.count), MaxLaunchConfigs)];
    }

    pub fn select(self: *LaunchCatalog, idx: usize) void {
        if (self.count == 0) {
            self.selected = 0;
            return;
        }
        self.selected = @intCast(@min(idx, @as(usize, self.count - 1)));
    }
};

/// Substitutes `${workspaceFolder}` occurrences inside `input` with `workspace_root`
/// (or strips `${workspaceFolder}/` when `workspace_root` is empty).
pub fn substituteWorkspaceFolder(input: []const u8, workspace_root: []const u8, out_buf: []u8) []const u8 {
    if (out_buf.len == 0) return out_buf[0..0];
    const token = "${workspaceFolder}";
    const clean_root = std.mem.trimEnd(u8, workspace_root, "/\\");

    var i: usize = 0;
    var w: usize = 0;
    while (i < input.len and w < out_buf.len) {
        if (std.mem.startsWith(u8, input[i..], token)) {
            if (clean_root.len == 0) {
                i += token.len;
                if (i < input.len and (input[i] == '/' or input[i] == '\\')) {
                    i += 1;
                } else if (w == 0 and i == input.len) {
                    out_buf[w] = '.';
                    w += 1;
                }
            } else {
                const copy_len = @min(clean_root.len, out_buf.len - w);
                @memcpy(out_buf[w .. w + copy_len], clean_root[0..copy_len]);
                w += copy_len;
                i += token.len;
            }
        } else {
            out_buf[w] = input[i];
            w += 1;
            i += 1;
        }
    }
    return out_buf[0..w];
}

// --- Zero-allocation JSONC scanner helpers ---

const JsoncScanner = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWsAndComments(self: *JsoncScanner) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                self.pos += 2;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') : (self.pos += 1) {}
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '*') {
                self.pos += 2;
                while (self.pos + 1 < self.src.len and
                    !(self.src[self.pos] == '*' and self.src[self.pos + 1] == '/')) : (self.pos += 1)
                {}
                if (self.pos + 1 < self.src.len) {
                    self.pos += 2;
                } else {
                    self.pos = self.src.len;
                }
            } else {
                break;
            }
        }
    }

    fn peek(self: *JsoncScanner) ?u8 {
        self.skipWsAndComments();
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn readString(self: *JsoncScanner, out_buf: []u8) ?[]const u8 {
        self.skipWsAndComments();
        if (self.pos >= self.src.len or self.src[self.pos] != '"') return null;
        self.pos += 1;
        var w: usize = 0;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '"') {
                self.pos += 1;
                return out_buf[0..w];
            }
            if (c == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 1;
                const esc = self.src[self.pos];
                const ch: u8 = switch (esc) {
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    '"' => '"',
                    '\\' => '\\',
                    '/' => '/',
                    else => esc,
                };
                if (w < out_buf.len) {
                    out_buf[w] = ch;
                    w += 1;
                }
                self.pos += 1;
            } else {
                if (w < out_buf.len) {
                    out_buf[w] = c;
                    w += 1;
                }
                self.pos += 1;
            }
        }
        return null;
    }

    fn readBool(self: *JsoncScanner) ?bool {
        self.skipWsAndComments();
        if (std.mem.startsWith(u8, self.src[self.pos..], "true")) {
            self.pos += 4;
            return true;
        }
        if (std.mem.startsWith(u8, self.src[self.pos..], "false")) {
            self.pos += 5;
            return false;
        }
        return null;
    }

    fn readNumberToken(self: *JsoncScanner) ?[]const u8 {
        self.skipWsAndComments();
        const start = self.pos;
        if (self.pos < self.src.len and self.src[self.pos] == '-') self.pos += 1;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (std.ascii.isDigit(c) or c == '.' or c == 'e' or c == 'E' or c == '+' or c == '-') {
                self.pos += 1;
            } else {
                break;
            }
        }
        if (self.pos == start) return null;
        return self.src[start..self.pos];
    }

    fn skipValue(self: *JsoncScanner) void {
        const c = self.peek() orelse return;
        switch (c) {
            '"' => {
                var scratch: [1]u8 = undefined;
                _ = self.readString(&scratch);
            },
            '{' => self.skipBalanced('{', '}'),
            '[' => self.skipBalanced('[', ']'),
            else => {
                while (self.pos < self.src.len) {
                    const ch = self.src[self.pos];
                    if (ch == ',' or ch == '}' or ch == ']' or
                        ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n')
                    {
                        break;
                    }
                    self.pos += 1;
                }
            },
        }
    }

    fn skipBalanced(self: *JsoncScanner, open_ch: u8, close_ch: u8) void {
        self.skipWsAndComments();
        if (self.pos >= self.src.len or self.src[self.pos] != open_ch) return;
        var depth: usize = 0;
        var in_str = false;
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (in_str) {
                if (ch == '\\' and self.pos + 1 < self.src.len) {
                    self.pos += 2;
                    continue;
                }
                if (ch == '"') in_str = false;
                self.pos += 1;
            } else {
                if (ch == '"') {
                    in_str = true;
                    self.pos += 1;
                } else if (ch == '/' and self.pos + 1 < self.src.len and
                    (self.src[self.pos + 1] == '/' or self.src[self.pos + 1] == '*'))
                {
                    self.skipWsAndComments();
                } else if (ch == open_ch) {
                    depth += 1;
                    self.pos += 1;
                } else if (ch == close_ch) {
                    depth -= 1;
                    self.pos += 1;
                    if (depth == 0) return;
                } else {
                    self.pos += 1;
                }
            }
        }
    }
};

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn appendJoinedToken(dst: anytype, tok: []const u8, sep: []const u8) void {
    if (tok.len == 0) return;
    if (!dst.isEmpty()) dst.appendSlice(sep);
    dst.appendSlice(tok);
}

fn parseStringOrJoinedArray(sc: *JsoncScanner, out_str: anytype, sep: []const u8) void {
    const ch = sc.peek() orelse return;
    var elem_buf: [256]u8 = undefined;
    if (ch == '"') {
        if (sc.readString(&elem_buf)) |s| {
            out_str.set(s);
        }
        return;
    }
    if (ch != '[') {
        sc.skipValue();
        return;
    }
    sc.pos += 1;
    out_str.clear();
    while (true) {
        const next_ch = sc.peek() orelse break;
        if (next_ch == ']') {
            sc.pos += 1;
            break;
        }
        if (next_ch == ',') {
            sc.pos += 1;
            continue;
        }
        if (next_ch == '"') {
            if (sc.readString(&elem_buf)) |s| {
                appendJoinedToken(out_str, s, sep);
            }
        } else {
            sc.skipValue();
        }
    }
}

fn parseConfigFilesValue(sc: *JsoncScanner, out_str: *FixedString(128)) void {
    const ch = sc.peek() orelse return;
    var elem_buf: [256]u8 = undefined;
    if (ch == '"') {
        if (sc.readString(&elem_buf)) |s| {
            out_str.clear();
            if (!std.mem.startsWith(u8, s, "-f")) {
                out_str.appendSlice("-f ");
            }
            out_str.appendSlice(s);
        }
        return;
    }
    if (ch != '[') {
        sc.skipValue();
        return;
    }
    sc.pos += 1;
    out_str.clear();
    while (true) {
        const next_ch = sc.peek() orelse break;
        if (next_ch == ']') {
            sc.pos += 1;
            break;
        }
        if (next_ch == ',') {
            sc.pos += 1;
            continue;
        }
        if (next_ch == '"') {
            if (sc.readString(&elem_buf)) |s| {
                if (s.len > 0) {
                    if (!out_str.isEmpty()) out_str.appendByte(' ');
                    if (!std.mem.startsWith(u8, s, "-f")) {
                        out_str.appendSlice("-f ");
                    }
                    out_str.appendSlice(s);
                }
            }
        } else {
            sc.skipValue();
        }
    }
}

fn parseGdbExCommands(sc: *JsoncScanner, out_str: *FixedString(256)) void {
    const ch = sc.peek() orelse return;
    if (ch != '[') {
        sc.skipValue();
        return;
    }
    sc.pos += 1;
    out_str.clear();
    var elem_buf: [256]u8 = undefined;
    var k_buf: [64]u8 = undefined;
    while (true) {
        const next_ch = sc.peek() orelse break;
        if (next_ch == ']') {
            sc.pos += 1;
            break;
        }
        if (next_ch == ',') {
            sc.pos += 1;
            continue;
        }
        if (next_ch == '"') {
            if (sc.readString(&elem_buf)) |s| {
                if (s.len > 0) {
                    if (!out_str.isEmpty()) out_str.appendByte(' ');
                    out_str.appendSlice("-ex \"");
                    out_str.appendSlice(s);
                    out_str.appendByte('"');
                }
            }
        } else if (next_ch == '{') {
            // Support VS Code `cppdbg` `"setupCommands": [{"text": "..."}]`
            sc.pos += 1;
            while (true) {
                const oc = sc.peek() orelse break;
                if (oc == '}') {
                    sc.pos += 1;
                    break;
                }
                if (oc == ',') {
                    sc.pos += 1;
                    continue;
                }
                const key = sc.readString(&k_buf) orelse {
                    sc.skipValue();
                    continue;
                };
                if (sc.peek() == @as(?u8, ':')) sc.pos += 1;
                if (std.mem.eql(u8, key, "text") and sc.peek() == @as(?u8, '"')) {
                    if (sc.readString(&elem_buf)) |s| {
                        if (s.len > 0) {
                            if (!out_str.isEmpty()) out_str.appendByte(' ');
                            out_str.appendSlice("-ex \"");
                            out_str.appendSlice(s);
                            out_str.appendByte('"');
                        }
                    }
                } else {
                    sc.skipValue();
                }
            }
        } else {
            sc.skipValue();
        }
    }
}

fn parseEnvValue(sc: *JsoncScanner, out_str: *FixedString(64)) void {
    const ch = sc.peek() orelse return;
    var k_buf: [64]u8 = undefined;
    var v_buf: [128]u8 = undefined;

    if (ch == '{') {
        sc.pos += 1;
        out_str.clear();
        while (true) {
            const nc = sc.peek() orelse break;
            if (nc == '}') {
                sc.pos += 1;
                break;
            }
            if (nc == ',') {
                sc.pos += 1;
                continue;
            }
            const k = sc.readString(&k_buf) orelse {
                sc.skipValue();
                continue;
            };
            if (sc.peek() == @as(?u8, ':')) sc.pos += 1;
            if (sc.peek() == @as(?u8, '"')) {
                if (sc.readString(&v_buf)) |v| {
                    if (!out_str.isEmpty()) out_str.appendSlice(", ");
                    out_str.appendSlice(k);
                    out_str.appendByte('=');
                    out_str.appendSlice(v);
                }
            } else {
                sc.skipValue();
            }
        }
        return;
    }

    if (ch == '[') {
        sc.pos += 1;
        out_str.clear();
        while (true) {
            const nc = sc.peek() orelse break;
            if (nc == ']') {
                sc.pos += 1;
                break;
            }
            if (nc == ',') {
                sc.pos += 1;
                continue;
            }
            if (nc == '{') {
                sc.pos += 1;
                var name_buf: [64]u8 = undefined;
                var name_len: usize = 0;
                var val_buf: [128]u8 = undefined;
                var val_len: usize = 0;
                while (true) {
                    const oc = sc.peek() orelse break;
                    if (oc == '}') {
                        sc.pos += 1;
                        break;
                    }
                    if (oc == ',') {
                        sc.pos += 1;
                        continue;
                    }
                    const ok = sc.readString(&k_buf) orelse {
                        sc.skipValue();
                        continue;
                    };
                    if (sc.peek() == @as(?u8, ':')) sc.pos += 1;
                    if (std.mem.eql(u8, ok, "name") and sc.peek() == @as(?u8, '"')) {
                        if (sc.readString(&v_buf)) |s| {
                            name_len = @min(s.len, name_buf.len);
                            @memcpy(name_buf[0..name_len], s[0..name_len]);
                        }
                    } else if (std.mem.eql(u8, ok, "value") and sc.peek() == @as(?u8, '"')) {
                        if (sc.readString(&v_buf)) |s| {
                            val_len = @min(s.len, val_buf.len);
                            @memcpy(val_buf[0..val_len], s[0..val_len]);
                        }
                    } else {
                        sc.skipValue();
                    }
                }
                if (name_len > 0) {
                    if (!out_str.isEmpty()) out_str.appendSlice(", ");
                    out_str.appendSlice(name_buf[0..name_len]);
                    out_str.appendByte('=');
                    out_str.appendSlice(val_buf[0..val_len]);
                }
            } else {
                sc.skipValue();
            }
        }
        return;
    }

    sc.skipValue();
}

fn parseProbeRsCoreConfigs(sc: *JsoncScanner, cfg: *LaunchConfig) void {
    if (sc.peek() != @as(?u8, '[')) {
        sc.skipValue();
        return;
    }
    sc.pos += 1;
    var k_buf: [64]u8 = undefined;
    var v_buf: [256]u8 = undefined;
    while (true) {
        const ch = sc.peek() orelse break;
        if (ch == ']') {
            sc.pos += 1;
            break;
        }
        if (ch == ',') {
            sc.pos += 1;
            continue;
        }
        if (ch == '{') {
            sc.pos += 1;
            while (true) {
                const oc = sc.peek() orelse break;
                if (oc == '}') {
                    sc.pos += 1;
                    break;
                }
                if (oc == ',') {
                    sc.pos += 1;
                    continue;
                }
                const key = sc.readString(&k_buf) orelse {
                    sc.skipValue();
                    continue;
                };
                if (sc.peek() == @as(?u8, ':')) sc.pos += 1;
                if (std.mem.eql(u8, key, "programBinary") and sc.peek() == @as(?u8, '"')) {
                    if (sc.readString(&v_buf)) |s| {
                        if (cfg.program.isEmpty()) cfg.program.set(s);
                    }
                } else if (std.mem.eql(u8, key, "svdFile") and sc.peek() == @as(?u8, '"')) {
                    if (sc.readString(&v_buf)) |s| {
                        if (cfg.svd_file.isEmpty()) cfg.svd_file.set(s);
                    }
                } else {
                    sc.skipValue();
                }
            }
        } else {
            sc.skipValue();
        }
    }
}

fn normalizeServerType(raw: []const u8) []const u8 {
    if (eqlIgnoreCase(raw, "openocd")) return "openocd";
    if (eqlIgnoreCase(raw, "jlink")) return "jlink";
    if (eqlIgnoreCase(raw, "probe-rs") or eqlIgnoreCase(raw, "probers") or eqlIgnoreCase(raw, "probe_rs")) return "probe-rs";
    if (eqlIgnoreCase(raw, "pyocd")) return "pyocd";
    if (eqlIgnoreCase(raw, "stlink") or eqlIgnoreCase(raw, "st-util") or eqlIgnoreCase(raw, "stutil")) return "stlink";
    if (eqlIgnoreCase(raw, "qemu")) return "qemu";
    return raw;
}

fn inferTargetProfile(cfg: *const LaunchConfig, mi_mode: []const u8) TargetProfile {
    const srv = cfg.server_type.slice();
    const adapter = cfg.adapter_type.slice();

    if (eqlIgnoreCase(srv, "openocd")) return .embedded_openocd;
    if (eqlIgnoreCase(srv, "jlink")) return .embedded_jlink;
    if (eqlIgnoreCase(srv, "probe-rs")) return .embedded_probe_rs;
    if (eqlIgnoreCase(srv, "pyocd")) return .embedded_pyocd;
    if (eqlIgnoreCase(srv, "stlink")) return .embedded_stlink;
    if (eqlIgnoreCase(srv, "qemu")) return .embedded_qemu;

    if (std.mem.startsWith(u8, adapter, "probe-rs")) return .embedded_probe_rs;
    if (eqlIgnoreCase(adapter, "ccs-debug")) {
        return .remote_gdb;
    }
    if (eqlIgnoreCase(adapter, "cortex-debug")) {
        return if (!cfg.gdb_target.isEmpty()) .remote_gdb else .embedded_openocd;
    }

    if (cfg.request == .attach and (!cfg.pid_or_name.isEmpty() or cfg.gdb_target.isEmpty())) {
        return .attach_pid;
    }

    if (!cfg.gdb_target.isEmpty() or eqlIgnoreCase(adapter, "gdbtarget")) {
        return .remote_gdb;
    }

    if (eqlIgnoreCase(adapter, "gdb") or
        (eqlIgnoreCase(adapter, "cppdbg") and eqlIgnoreCase(mi_mode, "gdb")))
    {
        return .local_gdb;
    }

    return .local_lldb;
}

fn parseLaunchConfigObject(sc: *JsoncScanner) ?LaunchConfig {
    if (sc.peek() != @as(?u8, '{')) return null;
    sc.pos += 1;

    var cfg = LaunchConfig{};
    var has_name = false;
    var has_explicit_load = false;
    var mi_mode_buf: [16]u8 = undefined;
    var mi_mode_len: usize = 0;

    var k_buf: [64]u8 = undefined;
    var v_buf: [256]u8 = undefined;

    while (true) {
        const ch = sc.peek() orelse break;
        if (ch == '}') {
            sc.pos += 1;
            break;
        }
        if (ch == ',') {
            sc.pos += 1;
            continue;
        }

        const key = sc.readString(&k_buf) orelse {
            sc.skipValue();
            continue;
        };
        if (sc.peek() == @as(?u8, ':')) sc.pos += 1;

        if (std.mem.eql(u8, key, "name")) {
            if (sc.readString(&v_buf)) |s| {
                cfg.name.set(s);
                has_name = (s.len > 0);
            } else sc.skipValue();
        } else if (std.mem.eql(u8, key, "type")) {
            if (sc.readString(&v_buf)) |s| cfg.adapter_type.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "request")) {
            if (sc.readString(&v_buf)) |s| {
                cfg.request = if (eqlIgnoreCase(s, "attach")) .attach else .launch;
            } else sc.skipValue();
        } else if (std.mem.eql(u8, key, "program") or
            std.mem.eql(u8, key, "executable") or
            std.mem.eql(u8, key, "elf") or
            std.mem.eql(u8, key, "coreFile"))
        {
            if (sc.readString(&v_buf)) |s| cfg.program.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "args")) {
            parseStringOrJoinedArray(sc, &cfg.args, " ");
        } else if (std.mem.eql(u8, key, "cwd")) {
            if (sc.readString(&v_buf)) |s| cfg.cwd.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "env")) {
            parseEnvValue(sc, &cfg.env_list);
        } else if (std.mem.eql(u8, key, "processId") or
            std.mem.eql(u8, key, "pid") or
            std.mem.eql(u8, key, "processName"))
        {
            if (sc.peek() == @as(?u8, '"')) {
                if (sc.readString(&v_buf)) |s| cfg.pid_or_name.set(s);
            } else if (sc.readNumberToken()) |num| {
                cfg.pid_or_name.set(num);
            } else sc.skipValue();
        } else if (std.mem.eql(u8, key, "gdbTarget") or
            std.mem.eql(u8, key, "miDebuggerServerAddress") or
            std.mem.eql(u8, key, "target"))
        {
            if (sc.peek() == @as(?u8, '"')) {
                if (sc.readString(&v_buf)) |s| cfg.gdb_target.set(s);
            } else if (sc.peek() == @as(?u8, '{')) {
                parseGdbTargetObject(sc, &cfg);
            } else {
                sc.skipValue();
            }
        } else if (std.mem.eql(u8, key, "gdbPath") or
            std.mem.eql(u8, key, "miDebuggerPath") or
            std.mem.eql(u8, key, "debuggerPath") or
            std.mem.eql(u8, key, "gdb"))
        {
            if (sc.readString(&v_buf)) |s| cfg.gdb_path.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "debuggerArgs") or std.mem.eql(u8, key, "gdbArguments")) {
            parseDebuggerArgsArray(sc, &cfg.debugger_args);
        } else if (std.mem.eql(u8, key, "targetConfig")) {
            if (sc.readString(&v_buf)) |s| cfg.target_config.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "MIMode")) {
            if (sc.readString(&v_buf)) |s| {
                mi_mode_len = @min(s.len, mi_mode_buf.len);
                @memcpy(mi_mode_buf[0..mi_mode_len], s[0..mi_mode_len]);
            } else sc.skipValue();
        } else if (std.mem.eql(u8, key, "servertype") or std.mem.eql(u8, key, "serverType")) {
            if (sc.readString(&v_buf)) |s| {
                cfg.server_type.set(normalizeServerType(s));
            } else sc.skipValue();
        } else if (std.mem.eql(u8, key, "serverpath") or std.mem.eql(u8, key, "serverPath")) {
            if (sc.readString(&v_buf)) |s| cfg.server_path.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "serverArgs")) {
            parseStringOrJoinedArray(sc, &cfg.server_args, " ");
        } else if (std.mem.eql(u8, key, "configFiles")) {
            parseConfigFilesValue(sc, &cfg.config_files);
        } else if (std.mem.eql(u8, key, "device") or
            std.mem.eql(u8, key, "chip") or
            std.mem.eql(u8, key, "targetDevice"))
        {
            if (sc.readString(&v_buf)) |s| cfg.device.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "svdFile") or
            std.mem.eql(u8, key, "svdPath") or
            std.mem.eql(u8, key, "svd"))
        {
            if (sc.readString(&v_buf)) |s| cfg.svd_file.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "interface")) {
            if (sc.readString(&v_buf)) |s| cfg.interface.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "runToEntryPoint") or std.mem.eql(u8, key, "entryPoint")) {
            if (sc.readString(&v_buf)) |s| cfg.entry_point.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "runToMain")) {
            if (sc.readBool()) |b| {
                if (b and cfg.entry_point.isEmpty()) cfg.entry_point.set("main");
            } else sc.skipValue();
        } else if (std.mem.eql(u8, key, "load") or std.mem.eql(u8, key, "loadFirmware")) {
            if (sc.readBool()) |b| {
                cfg.load_firmware = b;
                has_explicit_load = true;
            } else sc.skipValue();
        } else if (std.mem.eql(u8, key, "serialPort") or std.mem.eql(u8, key, "uart")) {
            if (sc.readString(&v_buf)) |s| cfg.serial_port.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "baudRate") or std.mem.eql(u8, key, "baud")) {
            if (sc.readNumberToken()) |num| {
                cfg.baud_rate = std.fmt.parseInt(u32, num, 10) catch cfg.baud_rate;
            } else sc.skipValue();
        } else if (std.mem.eql(u8, key, "preLaunchTask")) {
            if (sc.readString(&v_buf)) |s| cfg.pre_launch_task.set(s) else sc.skipValue();
        } else if (std.mem.eql(u8, key, "overrideLaunchCommands") or std.mem.eql(u8, key, "initCommands")) {
            parseGdbExCommands(sc, &cfg.launch_cmds);
        } else if (std.mem.eql(u8, key, "overrideAttachCommands")) {
            parseGdbExCommands(sc, &cfg.attach_cmds);
        } else if (std.mem.eql(u8, key, "setupCommands")) {
            if (cfg.launch_cmds.isEmpty()) {
                parseGdbExCommands(sc, &cfg.launch_cmds);
            } else {
                sc.skipValue();
            }
        } else if (std.mem.eql(u8, key, "stopOnEntry") or std.mem.eql(u8, key, "stopAtEntry")) {
            if (sc.readBool()) |b| cfg.stop_on_entry = b else sc.skipValue();
        } else if (std.mem.eql(u8, key, "coreConfigs")) {
            parseProbeRsCoreConfigs(sc, &cfg);
        } else {
            sc.skipValue();
        }
    }

    if (!has_name) return null;
    if (cfg.adapter_type.isEmpty()) cfg.adapter_type.set("lldb");
    if (std.mem.startsWith(u8, cfg.adapter_type.slice(), "probe-rs") and cfg.server_type.isEmpty()) {
        cfg.server_type.set("probe-rs");
    }

    cfg.profile = inferTargetProfile(&cfg, mi_mode_buf[0..mi_mode_len]);
    if (!has_explicit_load) {
        cfg.load_firmware = switch (cfg.profile) {
            .embedded_openocd,
            .embedded_jlink,
            .embedded_probe_rs,
            .embedded_pyocd,
            .embedded_stlink,
            .embedded_qemu,
            => cfg.request == .launch,
            else => false,
        };
    }

    if (cfg.entry_point.isEmpty() and cfg.profile != .local_lldb and cfg.profile != .local_gdb and cfg.profile != .attach_pid) {
        cfg.entry_point.set("main");
    }

    return cfg;
}

fn substituteLaunchConfigFields(cfg: *LaunchConfig, workspace_root: []const u8) void {
    var tmp: [512]u8 = undefined;
    if (!cfg.program.isEmpty()) cfg.program.set(substituteWorkspaceFolder(cfg.program.slice(), workspace_root, &tmp));
    if (!cfg.cwd.isEmpty()) cfg.cwd.set(substituteWorkspaceFolder(cfg.cwd.slice(), workspace_root, &tmp));
    if (!cfg.svd_file.isEmpty()) cfg.svd_file.set(substituteWorkspaceFolder(cfg.svd_file.slice(), workspace_root, &tmp));
    if (!cfg.config_files.isEmpty()) cfg.config_files.set(substituteWorkspaceFolder(cfg.config_files.slice(), workspace_root, &tmp));
    if (!cfg.server_path.isEmpty()) cfg.server_path.set(substituteWorkspaceFolder(cfg.server_path.slice(), workspace_root, &tmp));
    if (!cfg.gdb_path.isEmpty()) cfg.gdb_path.set(substituteWorkspaceFolder(cfg.gdb_path.slice(), workspace_root, &tmp));
    if (!cfg.launch_cmds.isEmpty()) cfg.launch_cmds.set(substituteWorkspaceFolder(cfg.launch_cmds.slice(), workspace_root, &tmp));
    if (!cfg.attach_cmds.isEmpty()) cfg.attach_cmds.set(substituteWorkspaceFolder(cfg.attach_cmds.slice(), workspace_root, &tmp));
    if (!cfg.target_config.isEmpty()) cfg.target_config.set(substituteWorkspaceFolder(cfg.target_config.slice(), workspace_root, &tmp));
}

fn parseDebuggerArgsArray(sc: *JsoncScanner, out_str: *FixedString(128)) void {
    const ch = sc.peek() orelse return;
    if (ch != '[') {
        sc.skipValue();
        return;
    }
    sc.pos += 1;
    out_str.clear();
    var elem_buf: [128]u8 = undefined;
    while (true) {
        const next_ch = sc.peek() orelse break;
        if (next_ch == ']') {
            sc.pos += 1;
            break;
        }
        if (next_ch == ',') {
            sc.pos += 1;
            continue;
        }
        if (next_ch == '"') {
            if (sc.readString(&elem_buf)) |s| {
                if (s.len > 0) {
                    if (!out_str.isEmpty()) out_str.appendByte(' ');
                    if (std.mem.indexOfScalar(u8, s, ' ') != null) {
                        out_str.appendByte('"');
                        out_str.appendSlice(s);
                        out_str.appendByte('"');
                    } else {
                        out_str.appendSlice(s);
                    }
                }
            }
        } else {
            sc.skipValue();
        }
    }
}

fn parseGdbTargetObject(sc: *JsoncScanner, cfg: *LaunchConfig) void {
    if (sc.peek() != @as(?u8, '{')) {
        sc.skipValue();
        return;
    }
    sc.pos += 1;
    var k_buf: [64]u8 = undefined;
    var v_buf: [128]u8 = undefined;
    while (true) {
        const ch = sc.peek() orelse break;
        if (ch == '}') {
            sc.pos += 1;
            break;
        }
        if (ch == ',') {
            sc.pos += 1;
            continue;
        }
        const key = sc.readString(&k_buf) orelse {
            sc.skipValue();
            continue;
        };
        if (sc.peek() == @as(?u8, ':')) sc.pos += 1;
        if (std.mem.eql(u8, key, "parameters") and sc.peek() == @as(?u8, '[')) {
            sc.pos += 1;
            var got_first = false;
            while (true) {
                const nch = sc.peek() orelse break;
                if (nch == ']') {
                    sc.pos += 1;
                    break;
                }
                if (nch == ',') {
                    sc.pos += 1;
                    continue;
                }
                if (nch == '"' and !got_first) {
                    if (sc.readString(&v_buf)) |s| {
                        if (s.len > 0 and cfg.gdb_target.isEmpty()) {
                            cfg.gdb_target.set(s);
                            got_first = true;
                        }
                    }
                } else {
                    sc.skipValue();
                }
            }
        } else if (std.mem.eql(u8, key, "connectCommands") and sc.peek() == @as(?u8, '[')) {
            sc.pos += 1;
            while (true) {
                const nch = sc.peek() orelse break;
                if (nch == ']') {
                    sc.pos += 1;
                    break;
                }
                if (nch == ',') {
                    sc.pos += 1;
                    continue;
                }
                if (nch == '"') {
                    if (sc.readString(&v_buf)) |s| {
                        if (std.mem.startsWith(u8, s, "target remote ") and cfg.gdb_target.isEmpty()) {
                            cfg.gdb_target.set(std.mem.trim(u8, s["target remote ".len..], " \t"));
                        } else if (std.mem.startsWith(u8, s, "set ")) {
                            if (!cfg.debugger_args.isEmpty()) cfg.debugger_args.appendByte(' ');
                            cfg.debugger_args.appendSlice("-iex \"");
                            cfg.debugger_args.appendSlice(s);
                            cfg.debugger_args.appendByte('"');
                        }
                    }
                } else {
                    sc.skipValue();
                }
            }
        } else {
            sc.skipValue();
        }
    }
}

const LaunchInputVar = struct {
    id: FixedString(48) = .{},
    default_val: FixedString(128) = .{},
};

fn substituteInputVars(input: []const u8, inputs: []const LaunchInputVar, out_buf: []u8) []const u8 {
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < input.len and out_len < out_buf.len) {
        if (i + 8 <= input.len and std.mem.startsWith(u8, input[i..], "${input:")) {
            if (std.mem.indexOfScalarPos(u8, input, i + 8, '}')) |close_idx| {
                const id_slice = input[i + 8 .. close_idx];
                var replaced = false;
                for (inputs) |*inp| {
                    if (inp.id.eql(id_slice) and !inp.default_val.isEmpty()) {
                        const val = inp.default_val.slice();
                        const cp = @min(val.len, out_buf.len - out_len);
                        @memcpy(out_buf[out_len .. out_len + cp], val[0..cp]);
                        out_len += cp;
                        replaced = true;
                        break;
                    }
                }
                if (replaced) {
                    i = close_idx + 1;
                    continue;
                }
            }
        }
        out_buf[out_len] = input[i];
        out_len += 1;
        i += 1;
    }
    return out_buf[0..out_len];
}

pub fn parseLaunchJson(json_bytes: []const u8, out: *LaunchCatalog) void {
    out.clear();
    var sc = JsoncScanner{ .src = json_bytes };
    if (sc.peek() != @as(?u8, '{')) return;
    sc.pos += 1;

    var inputs: [8]LaunchInputVar = @splat(.{});
    var input_count: usize = 0;
    var k_buf: [64]u8 = undefined;
    var v_buf: [128]u8 = undefined;
    while (true) {
        const ch = sc.peek() orelse break;
        if (ch == '}') break;
        if (ch == ',') {
            sc.pos += 1;
            continue;
        }
        const key = sc.readString(&k_buf) orelse {
            sc.skipValue();
            continue;
        };
        if (sc.peek() == @as(?u8, ':')) sc.pos += 1;

        if (std.mem.eql(u8, key, "configurations") and sc.peek() == @as(?u8, '[')) {
            sc.pos += 1;
            while (out.count < MaxLaunchConfigs) {
                const elem_ch = sc.peek() orelse break;
                if (elem_ch == ']') {
                    sc.pos += 1;
                    break;
                }
                if (elem_ch == ',') {
                    sc.pos += 1;
                    continue;
                }
                if (elem_ch == '{') {
                    if (parseLaunchConfigObject(&sc)) |cfg| {
                        _ = out.add(cfg);
                    }
                } else {
                    sc.skipValue();
                }
            }
        } else if (std.mem.eql(u8, key, "inputs") and sc.peek() == @as(?u8, '[')) {
            sc.pos += 1;
            while (true) {
                const elem_ch = sc.peek() orelse break;
                if (elem_ch == ']') {
                    sc.pos += 1;
                    break;
                }
                if (elem_ch == ',') {
                    sc.pos += 1;
                    continue;
                }
                if (elem_ch == '{' and input_count < inputs.len) {
                    sc.pos += 1;
                    var item = LaunchInputVar{};
                    while (true) {
                        const ich = sc.peek() orelse break;
                        if (ich == '}') {
                            sc.pos += 1;
                            break;
                        }
                        if (ich == ',') {
                            sc.pos += 1;
                            continue;
                        }
                        const ikey = sc.readString(&k_buf) orelse {
                            sc.skipValue();
                            continue;
                        };
                        if (sc.peek() == @as(?u8, ':')) sc.pos += 1;
                        if (std.mem.eql(u8, ikey, "id")) {
                            if (sc.readString(&v_buf)) |s| item.id.set(s) else sc.skipValue();
                        } else if (std.mem.eql(u8, ikey, "default")) {
                            if (sc.readString(&v_buf)) |s| item.default_val.set(s) else sc.skipValue();
                        } else {
                            sc.skipValue();
                        }
                    }
                    if (!item.id.isEmpty()) {
                        inputs[input_count] = item;
                        input_count += 1;
                    }
                } else {
                    sc.skipValue();
                }
            }
        } else {
            sc.skipValue();
        }
    }

    if (input_count > 0) {
        var tmp: [256]u8 = undefined;
        for (out.configs[0..out.count]) |*cfg| {
            if (!cfg.gdb_target.isEmpty()) cfg.gdb_target.set(substituteInputVars(cfg.gdb_target.slice(), inputs[0..input_count], &tmp));
            if (!cfg.program.isEmpty()) cfg.program.set(substituteInputVars(cfg.program.slice(), inputs[0..input_count], &tmp));
            if (!cfg.args.isEmpty()) cfg.args.set(substituteInputVars(cfg.args.slice(), inputs[0..input_count], &tmp));
            if (!cfg.serial_port.isEmpty()) cfg.serial_port.set(substituteInputVars(cfg.serial_port.slice(), inputs[0..input_count], &tmp));
            if (!cfg.launch_cmds.isEmpty()) cfg.launch_cmds.set(substituteInputVars(cfg.launch_cmds.slice(), inputs[0..input_count], &tmp));
            if (!cfg.attach_cmds.isEmpty()) cfg.attach_cmds.set(substituteInputVars(cfg.attach_cmds.slice(), inputs[0..input_count], &tmp));
        }
    }
}

pub fn parseLaunchJsonWithWorkspace(json_bytes: []const u8, workspace_root: []const u8, out: *LaunchCatalog) void {
    parseLaunchJson(json_bytes, out);
    for (out.configs[0..out.count]) |*cfg| {
        substituteLaunchConfigFields(cfg, workspace_root);
    }
}

// ============================================================================
// Workspace Binary Auto-Discovery
// ============================================================================

fn shouldSkipDiscoveredFilename(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return true;
    const skip_exts = [_][]const u8{
        ".dSYM", ".o",    ".obj",  ".dylib", ".so",    ".dll",
        ".a",    ".lib",  ".pdb",  ".d",     ".rlib",  ".rmeta",
        ".map",  ".lst",  ".hex",  ".srec",  ".bin",   ".txt",
        ".md",   ".json", ".toml", ".lock",  ".cmake", ".ninja",
        ".zig",  ".c",    ".cpp",  ".h",     ".hpp",   ".rs",
        ".py",   ".sh",
    };
    for (skip_exts) |ext| {
        if (name.len >= ext.len and std.ascii.eqlIgnoreCase(name[name.len - ext.len ..], ext)) {
            return true;
        }
    }
    return false;
}

const BinaryProbe = struct {
    is_binary: bool = false,
    is_elf: bool = false,
    elf_machine: u16 = 0,
};

fn probeExecutableHeader(dir: std.Io.Dir, io: std.Io, name: []const u8) BinaryProbe {
    var f = dir.openFile(io, name, .{ .mode = .read_only }) catch return .{};
    defer f.close(io);

    var hdr: [24]u8 = @splat(0);
    const n = f.readPositionalAll(io, &hdr, 0) catch 0;
    if (n < 4) return .{};

    // ELF magic: 0x7F 'E' 'L' 'F'
    if (hdr[0] == 0x7F and hdr[1] == 'E' and hdr[2] == 'L' and hdr[3] == 'F') {
        var machine: u16 = 0;
        if (n >= 20) {
            // ELF e_ident[EI_DATA] == 2 indicates big-endian, 1 indicates little-endian
            if (hdr[5] == 2) {
                machine = std.mem.readInt(u16, hdr[18..20], .big);
            } else {
                machine = std.mem.readInt(u16, hdr[18..20], .little);
            }
        }
        return .{ .is_binary = true, .is_elf = true, .elf_machine = machine };
    }

    // Mach-O 32/64/Fat magic numbers
    const m_le = std.mem.readInt(u32, hdr[0..4], .little);
    if (m_le == 0xFEEDFACF or m_le == 0xCFFAEDFE or
        m_le == 0xFEEDFACE or m_le == 0xCEFAEDFE or
        m_le == 0xCAFEBABE or m_le == 0xBEBAFECA)
    {
        return .{ .is_binary = true };
    }

    // PE/MZ executable
    if (hdr[0] == 'M' and hdr[1] == 'Z') {
        return .{ .is_binary = true };
    }

    return .{};
}

fn catalogHasProgram(cat: *const LaunchCatalog, prog: []const u8, rel_prog: []const u8) bool {
    for (cat.slice()) |*c| {
        if (c.program.eql(prog) or c.program.eql(rel_prog)) return true;
    }
    return false;
}

pub fn discoverWorkspaceTargets(workspace_root: []const u8, out: *LaunchCatalog) void {
    if (comptime @import("builtin").cpu.arch.isWasm()) return;
    if (out.count >= MaxLaunchConfigs) return;

    const io = std.Options.debug_io;
    const clean_root = std.mem.trimEnd(u8, workspace_root, "/\\");
    const use_cwd = (clean_root.len == 0 or std.mem.eql(u8, clean_root, "."));

    var root_dir: std.Io.Dir = if (use_cwd)
        std.Io.Dir.cwd()
    else if (std.Io.Dir.path.isAbsolute(clean_root))
        (std.Io.Dir.openDirAbsolute(io, clean_root, .{ .access_sub_paths = true }) catch return)
    else
        (std.Io.Dir.cwd().openDir(io, clean_root, .{ .access_sub_paths = true }) catch return);
    defer if (!use_cwd) root_dir.close(io);

    const candidate_dirs = [_][]const u8{
        "zig-out/bin",
        "target/debug",
        "build",
        "bin",
    };

    for (candidate_dirs) |sub| {
        if (out.count >= MaxLaunchConfigs) break;
        var sub_dir = root_dir.openDir(io, sub, .{ .iterate = true }) catch continue;
        defer sub_dir.close(io);

        var entries_checked: usize = 0;
        var it = sub_dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entries_checked >= 96) break;
            entries_checked += 1;
            if (out.count >= MaxLaunchConfigs) break;
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (shouldSkipDiscoveredFilename(entry.name)) continue;

            const st = sub_dir.statFile(io, entry.name, .{}) catch continue;
            if (st.kind != .file) continue;

            const has_exec_bit = if (comptime std.Io.File.Permissions.has_executable_bit)
                (st.permissions.toMode() & 0o111) != 0
            else
                false;

            const probe = probeExecutableHeader(sub_dir, io, entry.name);
            const has_elf_ext = std.ascii.endsWithIgnoreCase(entry.name, ".elf") or
                std.ascii.endsWithIgnoreCase(entry.name, ".axf");
            if (!probe.is_binary and !has_exec_bit and !has_elf_ext) continue;

            var rel_buf: [256]u8 = undefined;
            const rel_path = std.fmt.bufPrint(&rel_buf, "{s}/{s}", .{ sub, entry.name }) catch continue;

            var prog_buf: [512]u8 = undefined;
            const full_path = if (use_cwd)
                rel_path
            else
                (std.fmt.bufPrint(&prog_buf, "{s}/{s}", .{ clean_root, rel_path }) catch continue);

            const stored_prog = if (full_path.len <= @TypeOf(@as(LaunchConfig, undefined).program).Capacity)
                full_path
            else
                rel_path;

            if (catalogHasProgram(out, full_path, rel_path)) continue;

            var cfg = LaunchConfig{};
            cfg.name.set(entry.name);
            cfg.program.set(stored_prog);
            if (!use_cwd) cfg.cwd.set(clean_root);
            cfg.request = .launch;
            cfg.auto_discovered = true;

            if (probe.is_elf) {
                if (probe.elf_machine == 0x28) {
                    // EM_ARM (ARM / Cortex-M)
                    cfg.profile = .embedded_openocd;
                    cfg.adapter_type.set("cortex-debug");
                    cfg.server_type.set("openocd");
                    cfg.gdb_path.set("arm-none-eabi-gdb");
                    cfg.gdb_target.set("localhost:3333");
                    cfg.interface.set("swd");
                    cfg.entry_point.set("main");
                    cfg.load_firmware = true;
                } else if (probe.elf_machine == 0xF3) {
                    // EM_RISCV
                    cfg.profile = .embedded_qemu;
                    cfg.adapter_type.set("gdbtarget");
                    cfg.server_type.set("qemu");
                    cfg.gdb_path.set("riscv64-unknown-elf-gdb");
                    cfg.gdb_target.set("localhost:1234");
                    cfg.entry_point.set("main");
                    cfg.load_firmware = true;
                } else if (builtin.os.tag == .linux) {
                    cfg.profile = .local_gdb;
                    cfg.adapter_type.set("gdb");
                    cfg.gdb_path.set("gdb");
                } else {
                    cfg.profile = .local_lldb;
                    cfg.adapter_type.set("lldb");
                }
            } else if (has_elf_ext) {
                cfg.profile = .embedded_openocd;
                cfg.adapter_type.set("cortex-debug");
                cfg.server_type.set("openocd");
                cfg.gdb_path.set("arm-none-eabi-gdb");
                cfg.gdb_target.set("localhost:3333");
                cfg.entry_point.set("main");
                cfg.load_firmware = true;
            } else {
                cfg.profile = if (builtin.os.tag == .linux) .local_gdb else .local_lldb;
                cfg.adapter_type.set(if (builtin.os.tag == .linux) "gdb" else "lldb");
            }

            _ = out.add(cfg);
        }
    }
}

pub fn generateLaunchTemplateJson(template_kind: TargetProfile, out_buf: []u8) []const u8 {
    const template: []const u8 = switch (template_kind) {
        .local_lldb =>
        \\{
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "Debug Local Executable (LLDB)",
        \\      "type": "lldb",
        \\      "request": "launch",
        \\      "program": "${workspaceFolder}/zig-out/bin/app",
        \\      "args": [],
        \\      "cwd": "${workspaceFolder}",
        \\      "stopOnEntry": false
        \\    }
        \\  ]
        \\}
        \\
        ,
        .local_gdb =>
        \\{
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "Debug Local Executable (GDB)",
        \\      "type": "cppdbg",
        \\      "request": "launch",
        \\      "program": "${workspaceFolder}/build/app",
        \\      "args": [],
        \\      "cwd": "${workspaceFolder}",
        \\      "MIMode": "gdb",
        \\      "miDebuggerPath": "gdb",
        \\      "stopAtEntry": false
        \\    }
        \\  ]
        \\}
        \\
        ,
        .attach_pid =>
        \\{
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "Attach to Process (PID)",
        \\      "type": "lldb",
        \\      "request": "attach",
        \\      "processId": "${command:pickProcess}"
        \\    }
        \\  ]
        \\}
        \\
        ,
        .remote_gdb =>
        \\{
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "Attach Remote GDB Server",
        \\      "type": "gdbtarget",
        \\      "request": "attach",
        \\      "program": "${workspaceFolder}/build/firmware.elf",
        \\      "gdbTarget": "localhost:3333",
        \\      "gdbPath": "gdb-multiarch"
        \\    }
        \\  ]
        \\}
        \\
        ,
        .embedded_openocd =>
        \\{
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "STM32F4 OpenOCD (SWD)",
        \\      "type": "cortex-debug",
        \\      "request": "launch",
        \\      "servertype": "openocd",
        \\      "program": "${workspaceFolder}/build/firmware.elf",
        \\      "device": "STM32F407VG",
        \\      "interface": "swd",
        \\      "configFiles": [
        \\        "interface/stlink.cfg",
        \\        "target/stm32f4x.cfg"
        \\      ],
        \\      "gdbPath": "arm-none-eabi-gdb",
        \\      "gdbTarget": "localhost:3333",
        \\      "runToEntryPoint": "main"
        \\    }
        \\  ]
        \\}
        \\
        ,
        .embedded_jlink =>
        \\{
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "J-Link Cortex-M (SWD)",
        \\      "type": "cortex-debug",
        \\      "request": "launch",
        \\      "servertype": "jlink",
        \\      "program": "${workspaceFolder}/build/firmware.elf",
        \\      "device": "STM32F407VG",
        \\      "interface": "swd",
        \\      "gdbPath": "arm-none-eabi-gdb",
        \\      "gdbTarget": "localhost:2331",
        \\      "runToEntryPoint": "main"
        \\    }
        \\  ]
        \\}
        \\
        ,
        .embedded_probe_rs =>
        \\{
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "probe-rs Embedded Debug",
        \\      "type": "probe-rs-debug",
        \\      "request": "launch",
        \\      "servertype": "probe-rs",
        \\      "chip": "RP2040",
        \\      "program": "${workspaceFolder}/target/thumbv6m-none-eabi/debug/firmware",
        \\      "gdbTarget": "localhost:1337"
        \\    }
        \\  ]
        \\}
        \\
        ,
        .embedded_pyocd =>
        \\{
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "pyOCD Cortex-M Debug",
        \\      "type": "cortex-debug",
        \\      "request": "launch",
        \\      "servertype": "pyocd",
        \\      "program": "${workspaceFolder}/build/firmware.elf",
        \\      "device": "stm32f407vg",
        \\      "gdbPath": "arm-none-eabi-gdb",
        \\      "gdbTarget": "localhost:3333",
        \\      "runToEntryPoint": "main"
        \\    }
        \\  ]
        \\}
        \\
        ,
        .embedded_stlink =>
        \\{
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "ST-LINK (st-util) Debug",
        \\      "type": "cortex-debug",
        \\      "request": "launch",
        \\      "servertype": "stlink",
        \\      "program": "${workspaceFolder}/build/firmware.elf",
        \\      "device": "STM32F407VG",
        \\      "gdbPath": "arm-none-eabi-gdb",
        \\      "gdbTarget": "localhost:4242",
        \\      "runToEntryPoint": "main"
        \\    }
        \\  ]
        \\}
        \\
        ,
        .embedded_qemu =>
        \\{
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "QEMU System Bare-Metal",
        \\      "type": "gdbtarget",
        \\      "request": "launch",
        \\      "servertype": "qemu",
        \\      "program": "${workspaceFolder}/build/kernel.elf",
        \\      "gdbPath": "riscv64-unknown-elf-gdb",
        \\      "gdbTarget": "localhost:1234",
        \\      "runToEntryPoint": "main"
        \\    }
        \\  ]
        \\}
        \\
        ,
    };

    const n = @min(template.len, out_buf.len);
    @memcpy(out_buf[0..n], template[0..n]);
    return out_buf[0..n];
}

// ============================================================================
// Unit Tests
// ============================================================================

test "FixedString basic operations and overlap safety" {
    var fs = FixedString(8).init("hello");
    try std.testing.expectEqualStrings("hello", fs.slice());
    try std.testing.expect(fs.eql("hello"));
    try std.testing.expect(!fs.isEmpty());

    fs.appendByte('!');
    try std.testing.expectEqualStrings("hello!", fs.slice());

    fs.appendSlice("12345");
    try std.testing.expectEqualStrings("hello!12", fs.slice());

    fs.clear();
    try std.testing.expect(fs.isEmpty());
    try std.testing.expectEqualStrings("", fs.slice());

    fs.set("  ab  ");
    fs.set(fs.trim(" "));
    try std.testing.expectEqualStrings("ab", fs.slice());

    var fs16 = FixedString(16).init("foo");
    fs16.append("bar");
    try std.testing.expectEqualStrings("foobar", fs16.slice());
}

test "LineRingReader preserves partial lines across chunked pipe reads and flushes prompts" {
    var ring = LineRingReader(64){};
    var out: [128]u8 = undefined;

    // Split a line across 3 chunks + CRLF + a second partial prompt without newline
    ring.pushBytes("* frame #0: 0x080002b4");
    try std.testing.expect(ring.nextLine(&out) == null);

    ring.pushBytes(" in main () at ");
    try std.testing.expect(ring.nextLine(&out) == null);

    ring.pushBytes("src/main.c:42\r\n(gdb) ");
    const line1 = ring.nextLine(&out) orelse return error.TestExpectedLine;
    try std.testing.expectEqualStrings("* frame #0: 0x080002b4 in main () at src/main.c:42", line1);
    try std.testing.expect(ring.nextLine(&out) == null);

    const prompt = ring.flushPartial(&out) orelse return error.TestExpectedPrompt;
    try std.testing.expectEqualStrings("(gdb) ", prompt);
    try std.testing.expect(ring.flushPartial(&out) == null);

    // Verify wrap-around inside small ring capacity
    ring.pushBytes("123456789012345678901234567890\n");
    const wrapped = ring.nextLine(&out) orelse return error.TestExpectedWrappedLine;
    try std.testing.expectEqualStrings("123456789012345678901234567890", wrapped);

    ring.pushBytes("second\n(lldb) ");
    try std.testing.expectEqualStrings("second", ring.nextLine(&out).?);
    try std.testing.expectEqualStrings("(lldb) ", ring.flushPartial(&out).?);
}

test "ArchKind detection, system register checks, and status flag decoding" {
    try std.testing.expectEqual(@as(?ArchKind, .aarch64), detectArchFromRegName("x0"));
    try std.testing.expectEqual(@as(?ArchKind, .aarch64), detectArchFromRegName("cpsr"));
    try std.testing.expectEqual(@as(?ArchKind, .x86_64), detectArchFromRegName("rax"));
    try std.testing.expectEqual(@as(?ArchKind, .x86_64), detectArchFromRegName("rflags"));
    try std.testing.expectEqual(@as(?ArchKind, .arm_cortex_m), detectArchFromRegName("xpsr"));
    try std.testing.expectEqual(@as(?ArchKind, .arm_cortex_m), detectArchFromRegName("msp"));
    try std.testing.expectEqual(@as(?ArchKind, .arm_cortex_m), detectArchFromRegName("r0"));
    try std.testing.expectEqual(@as(?ArchKind, .riscv64), detectArchFromRegName("mstatus"));
    try std.testing.expectEqual(@as(?ArchKind, .riscv64), detectArchFromRegName("a0"));
    try std.testing.expectEqual(@as(?ArchKind, .riscv32), detectArchFromRegName("mstatush"));

    try std.testing.expect(isSystemRegister(.aarch64, "cpsr"));
    try std.testing.expect(!isSystemRegister(.aarch64, "x0"));
    try std.testing.expect(isSystemRegister(.arm_cortex_m, "xpsr"));
    try std.testing.expect(isSystemRegister(.arm_cortex_m, "PRIMASK"));
    try std.testing.expect(isSystemRegister(.x86_64, "eflags"));
    try std.testing.expect(isSystemRegister(.x86_64, "dr0"));
    try std.testing.expect(!isSystemRegister(.x86_64, "d0"));
    try std.testing.expect(isSystemRegister(.riscv32, "mcause"));
    try std.testing.expect(!isSystemRegister(.riscv32, "a0"));

    var buf: [96]u8 = undefined;
    // AArch64 NZCV: Z(30) + C(29) = 0x60000000
    try std.testing.expectEqualStrings("Z C", formatStatusFlags(.aarch64, 0x6000_0000, &buf));
    try std.testing.expectEqualStrings("N V", formatStatusFlags(.aarch64, 0x9000_0000, &buf));

    // x86_64 RFLAGS: CF(0) + PF(2) + ZF(6) + IF(9) + OF(11) = 0x0A45
    try std.testing.expectEqualStrings("CF PF ZF IF OF", formatStatusFlags(.x86_64, 0x0A45, &buf));
    // All 9 x86_64 flags: bits 0,2,4,6,7,8,9,10,11 = 0x0FD5
    try std.testing.expectEqualStrings(
        "CF PF AF ZF SF TF IF DF OF",
        formatStatusFlags(.x86_64, 0x0FD5, &buf),
    );

    // ARM Cortex-M xPSR: N(31)+Z(30)+Q(27) + IPSR=0 (Thread), IPSR=3 (HardFault), IPSR=11 (SVCall), IPSR=15 (SysTick), IPSR=21 (IRQ#5)
    try std.testing.expectEqualStrings("N Z Q | Thread", formatStatusFlags(.arm_cortex_m, 0xC800_0000, &buf));
    try std.testing.expectEqualStrings("Z C | HardFault", formatStatusFlags(.arm_cortex_m, 0x6000_0003, &buf));
    try std.testing.expectEqualStrings("none | SVCall", formatStatusFlags(.arm_cortex_m, 11, &buf));
    try std.testing.expectEqualStrings("none | SysTick", formatStatusFlags(.arm_cortex_m, 15, &buf));
    try std.testing.expectEqualStrings("C | IRQ#5", formatStatusFlags(.arm_cortex_m, 0x2000_0000 | 21, &buf));

    // RISC-V mstatus: MIE(3)=1, MPIE(7)=1, MPP(12:11)=3 (M) -> 0x1888
    try std.testing.expectEqualStrings("MIE MPIE MPP=M", formatStatusFlags(.riscv32, 0x1888, &buf));
    try std.testing.expectEqualStrings("MPP=U", formatStatusFlags(.riscv64, 0x0000, &buf));
}

test "LLDB and GDB stop, thread, backtrace, var, register, memory, and disasm parsers" {
    // Stop lines
    const s1 = parseStopLine("* thread #1, queue = 'com.apple.main-thread', stop reason = breakpoint 1.1").?;
    try std.testing.expectEqual(StopReasonKind.breakpoint, s1.kind);
    try std.testing.expectEqualStrings("breakpoint 1.1", s1.reason.slice());

    const s2 = parseStopLine("Breakpoint 1, main () at src/main.c:42").?;
    try std.testing.expectEqual(StopReasonKind.breakpoint, s2.kind);
    try std.testing.expectEqualStrings("src/main.c", s2.file.slice());
    try std.testing.expectEqual(@as(u32, 42), s2.line);

    const s3 = parseStopLine("Program received signal SIGSEGV, Segmentation fault.").?;
    try std.testing.expectEqual(StopReasonKind.signal, s3.kind);

    const s4 = parseStopLine("HardFault_Handler () at startup/vector.c:88").?;
    try std.testing.expectEqual(StopReasonKind.exception, s4.kind);
    try std.testing.expectEqual(@as(u32, 88), s4.line);

    const s5 = parseStopLine("* thread #1, stop reason = step over").?;
    try std.testing.expectEqual(StopReasonKind.step, s5.kind);

    const s6 = parseStopLine("0x080002b4 in Reset_Handler ()").?;
    try std.testing.expectEqual(StopReasonKind.step, s6.kind);
    try std.testing.expectEqual(@as(?u64, 0x080002b4), s6.pc);

    const s7 = parseStopLine("Continuing.").?;
    try std.testing.expectEqual(StopReasonKind.running, s7.kind);
    try std.testing.expect(s7.is_running);

    // Ensure breakpoint creation notice is NOT treated as a hit stop event
    try std.testing.expect(parseStopLine("Breakpoint 1 at 0x80002b4: file src/main.c, line 10.") == null);

    // Thread lines
    const t_lldb = parseThreadLine("* thread #1: tid = 0x1a2b, 0x0000000100003f40 app`main").?;
    try std.testing.expectEqual(@as(u32, 1), t_lldb.id);
    try std.testing.expect(t_lldb.selected);
    try std.testing.expect(std.mem.indexOf(u8, t_lldb.location.slice(), "main") != null);

    const t_gdb = parseThreadLine("* 1    Thread 0x7ffff7fc6740 (LWP 12345) \"main\"   main () at main.c:42").?;
    try std.testing.expectEqual(@as(u32, 1), t_gdb.id);
    try std.testing.expect(t_gdb.selected);
    try std.testing.expectEqualStrings("main", t_gdb.name.slice());

    const t_rem = parseThreadLine("  2    Remote target   0x080002b4 in blink () at main.c:19").?;
    try std.testing.expectEqual(@as(u32, 2), t_rem.id);
    try std.testing.expect(!t_rem.selected);
    try std.testing.expectEqualStrings("Remote target", t_rem.name.slice());
    try std.testing.expect(parseThreadLine("  Id   Target Id         Frame") == null);

    // Backtrace lines
    const f_lldb = parseBacktraceLine("* frame #0: 0x0000000100003f40 app`main at main.zig:42:5").?;
    try std.testing.expectEqual(@as(u16, 0), f_lldb.index);
    try std.testing.expectEqual(@as(u64, 0x100003f40), f_lldb.pc);
    try std.testing.expect(!f_lldb.is_32bit);
    try std.testing.expectEqualStrings("main", f_lldb.func.slice());
    try std.testing.expectEqualStrings("main.zig", f_lldb.file.slice());
    try std.testing.expectEqual(@as(u32, 42), f_lldb.line);

    const f_gdb1 = parseBacktraceLine("#0  0x080002b4 in main () at src/main.c:42").?;
    try std.testing.expectEqual(@as(u16, 0), f_gdb1.index);
    try std.testing.expectEqual(@as(u64, 0x080002b4), f_gdb1.pc);
    try std.testing.expect(f_gdb1.is_32bit);
    try std.testing.expectEqualStrings("main", f_gdb1.func.slice());
    try std.testing.expectEqualStrings("src/main.c", f_gdb1.file.slice());
    try std.testing.expectEqual(@as(u32, 42), f_gdb1.line);

    const f_gdb2 = parseBacktraceLine("#1  main (argc=1) at foo.c:12").?;
    try std.testing.expectEqual(@as(u16, 1), f_gdb2.index);
    try std.testing.expectEqualStrings("main", f_gdb2.func.slice());
    try std.testing.expectEqualStrings("foo.c", f_gdb2.file.slice());
    try std.testing.expectEqual(@as(u32, 12), f_gdb2.line);

    // Variable lines
    const v_lldb = parseVarLine("(i32) count = 42").?;
    try std.testing.expectEqualStrings("i32", v_lldb.type_name.slice());
    try std.testing.expectEqualStrings("count", v_lldb.name.slice());
    try std.testing.expectEqualStrings("42", v_lldb.value.slice());

    const v_struct = parseVarLine("  (const struct Config &) cfg = { .baud = 115200 }").?;
    try std.testing.expectEqualStrings("const struct Config &", v_struct.type_name.slice());
    try std.testing.expectEqualStrings("cfg", v_struct.name.slice());
    try std.testing.expectEqualStrings("{ .baud = 115200 }", v_struct.value.slice());

    const v_gdb = parseVarLine("argc = 1").?;
    try std.testing.expectEqualStrings("argc", v_gdb.name.slice());
    try std.testing.expectEqualStrings("1", v_gdb.value.slice());

    // Register lines
    const r_lldb = parseRegisterLine("      x0 = 0x000000016fdff480").?;
    try std.testing.expectEqualStrings("x0", r_lldb.name.slice());
    try std.testing.expectEqual(@as(u64, 0x000000016fdff480), r_lldb.numeric);
    try std.testing.expect(!r_lldb.is_system);

    const r_gdb = parseRegisterLine("r0             0x20001000          536875008").?;
    try std.testing.expectEqualStrings("r0", r_gdb.name.slice());
    try std.testing.expectEqual(@as(u64, 0x20001000), r_gdb.numeric);

    const r_xpsr = parseRegisterLine("xpsr           0x61000000          1627389952").?;
    try std.testing.expectEqualStrings("xpsr", r_xpsr.name.slice());
    try std.testing.expectEqual(@as(u64, 0x61000000), r_xpsr.numeric);
    try std.testing.expect(r_xpsr.is_system);

    // Memory read lines (LLDB with mid-line 8-byte double-space gap + ASCII sidebar, and GDB tab-delimited)
    var dump = MemoryDump{};
    const n1 = parseMemoryReadLine(
        "0x20000000: 00 04 00 20 81 02 00 08  41 42 20 43 44 00 00 00  ... ....AB CD...",
        &dump,
    );
    try std.testing.expectEqual(@as(usize, 16), n1);
    try std.testing.expectEqual(@as(u64, 0x20000000), dump.base_addr);
    try std.testing.expect(dump.is_32bit);
    try std.testing.expectEqual(@as(u8, 0x00), dump.bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x20), dump.bytes[3]);
    try std.testing.expectEqual(@as(u8, 0x41), dump.bytes[8]);
    try std.testing.expectEqual(@as(u8, 0x44), dump.bytes[12]);

    const n1b = parseMemoryReadLine(
        "0x20000010: aa bb cc dd ee ff 01 02",
        &dump,
    );
    try std.testing.expectEqual(@as(usize, 8), n1b);
    try std.testing.expectEqual(@as(u16, 24), dump.valid_len);
    try std.testing.expectEqual(@as(u8, 0xaa), dump.bytes[16]);
    try std.testing.expectEqual(@as(u8, 0x02), dump.bytes[23]);

    dump.snapshotPrev();
    try std.testing.expect(dump.has_prev);
    try std.testing.expectEqual(@as(u16, 0), dump.valid_len);
    try std.testing.expectEqual(@as(u8, 0x41), dump.prev_bytes[8]);

    var dump_gdb = MemoryDump{};
    const n2 = parseMemoryReadLine("0x20000000:\t0x00\t0x04\t0x00\t0x20", &dump_gdb);
    try std.testing.expectEqual(@as(usize, 4), n2);
    try std.testing.expectEqual(@as(u8, 0x04), dump_gdb.bytes[1]);
    try std.testing.expectEqual(@as(u8, 0x20), dump_gdb.bytes[3]);

    // Single word reads for SVD peripheral polling
    const w1 = parseSingleWordRead("0x40011000: 0x000000c0").?;
    try std.testing.expectEqual(@as(?u64, 0x40011000), w1.addr);
    try std.testing.expectEqual(@as(u32, 0x000000c0), w1.value);

    const w2 = parseSingleWordRead("$1 = 0x000000c0").?;
    try std.testing.expect(w2.addr == null);
    try std.testing.expectEqual(@as(u32, 0x000000c0), w2.value);
    // Multi-byte line must NOT match single-word parser
    try std.testing.expect(parseSingleWordRead("0x20000000:\t0x00\t0x04\t0x00\t0x20") == null);

    // Disassembly lines
    const d_lldb = parseDisasmLine("->  0x100003f40 <+16>: mov    x0, #0x0").?;
    try std.testing.expect(d_lldb.is_pc);
    try std.testing.expectEqual(@as(u64, 0x100003f40), d_lldb.addr);
    try std.testing.expect(!d_lldb.is_32bit);
    try std.testing.expectEqualStrings("mov    x0, #0x0", d_lldb.inst.slice());

    const d_gdb = parseDisasmLine("=> 0x080002b4 <+12>:\tbl\t0x8000310 <uart_poll>").?;
    try std.testing.expect(d_gdb.is_pc);
    try std.testing.expectEqual(@as(u64, 0x080002b4), d_gdb.addr);
    try std.testing.expect(d_gdb.is_32bit);
    try std.testing.expectEqualStrings("bl\t0x8000310 <uart_poll>", d_gdb.inst.slice());

    const d_raw = parseDisasmLine("   0x0040113b <+11>:\t48 89 e5             \tmov    %rsp,%rbp").?;
    try std.testing.expect(!d_raw.is_pc);
    try std.testing.expectEqualStrings("48 89 e5", d_raw.bytes_hex.slice());
    try std.testing.expectEqualStrings("mov    %rsp,%rbp", d_raw.inst.slice());
}

test "JSONC launch.json parsing, workspace substitution, and template roundtrip" {
    const sample_launch_json =
        \\{
        \\  // VS Code debug configurations with comments & trailing commas
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "Native LLDB",
        \\      "type": "lldb",
        \\      "request": "launch",
        \\      "program": "${workspaceFolder}/zig-out/bin/app",
        \\      "args": ["--port", "8080",],
        \\      "cwd": "${workspaceFolder}",
        \\      "env": { "RUST_LOG": "debug" },
        \\    },
        \\    {
        \\      "name": "Attach Running PID",
        \\      "type": "lldb",
        \\      "request": "attach",
        \\      "processId": 4321,
        \\    },
        \\    {
        \\      "name": "STM32 OpenOCD",
        \\      "type": "cortex-debug",
        \\      "request": "launch",
        \\      "servertype": "openocd",
        \\      "program": "${workspaceFolder}/build/fw.elf",
        \\      "device": "STM32F407VG",
        \\      "svdFile": "${workspaceFolder}/svd/STM32F407.svd",
        \\      "interface": "swd",
        \\      "configFiles": [
        \\        "interface/stlink.cfg",
        \\        "target/stm32f4x.cfg",
        \\      ],
        \\      "gdbTarget": "localhost:3333",
        \\      "gdbPath": "arm-none-eabi-gdb",
        \\      "serialPort": "/dev/tty.usbmodem1",
        \\      "baudRate": 115200,
        \\    },
        \\    {
        \\      "name": "probe-rs RP2040",
        \\      "type": "probe-rs-debug",
        \\      "request": "launch",
        \\      "chip": "RP2040",
        \\      "coreConfigs": [
        \\        {
        \\          "coreIndex": 0,
        \\          "programBinary": "target/thumbv6m-none-eabi/debug/blinky",
        \\          "svdFile": "RP2040.svd"
        \\        }
        \\      ]
        \\    },
        \\    {
        \\      "name": "J-Link nRF52",
        \\      "type": "cortex-debug",
        \\      "request": "launch",
        \\      "servertype": "jlink",
        \\      "device": "nRF52840_xxAA",
        \\      "program": "build/nrf.elf",
        \\    },
        \\  ],
        \\}
    ;

    var cat = LaunchCatalog{};
    parseLaunchJsonWithWorkspace(sample_launch_json, "/Users/dev/proj", &cat);
    try std.testing.expectEqual(@as(u8, 5), cat.count);

    // 1. Native LLDB
    try std.testing.expectEqual(TargetProfile.local_lldb, cat.configs[0].profile);
    try std.testing.expectEqualStrings("/Users/dev/proj/zig-out/bin/app", cat.configs[0].program.slice());
    try std.testing.expectEqualStrings("--port 8080", cat.configs[0].args.slice());
    try std.testing.expectEqualStrings("RUST_LOG=debug", cat.configs[0].env_list.slice());

    // 2. Attach PID
    try std.testing.expectEqual(TargetProfile.attach_pid, cat.configs[1].profile);
    try std.testing.expectEqual(RequestKind.attach, cat.configs[1].request);
    try std.testing.expectEqualStrings("4321", cat.configs[1].pid_or_name.slice());

    // 3. Cortex-Debug OpenOCD
    try std.testing.expectEqual(TargetProfile.embedded_openocd, cat.configs[2].profile);
    try std.testing.expectEqualStrings("-f interface/stlink.cfg -f target/stm32f4x.cfg", cat.configs[2].config_files.slice());
    try std.testing.expectEqualStrings("STM32F407VG", cat.configs[2].device.slice());
    try std.testing.expectEqualStrings("/Users/dev/proj/svd/STM32F407.svd", cat.configs[2].svd_file.slice());
    try std.testing.expectEqualStrings("/dev/tty.usbmodem1", cat.configs[2].serial_port.slice());
    try std.testing.expectEqual(@as(u32, 115200), cat.configs[2].baud_rate);
    try std.testing.expect(cat.configs[2].load_firmware);

    // 4. probe-rs
    try std.testing.expectEqual(TargetProfile.embedded_probe_rs, cat.configs[3].profile);
    try std.testing.expectEqualStrings("RP2040", cat.configs[3].device.slice());
    try std.testing.expectEqualStrings("target/thumbv6m-none-eabi/debug/blinky", cat.configs[3].program.slice());
    try std.testing.expectEqualStrings("RP2040.svd", cat.configs[3].svd_file.slice());

    // 5. J-Link
    try std.testing.expectEqual(TargetProfile.embedded_jlink, cat.configs[4].profile);

    // Template round-trip for every TargetProfile
    const profiles = [_]TargetProfile{
        .local_lldb,
        .local_gdb,
        .attach_pid,
        .remote_gdb,
        .embedded_openocd,
        .embedded_jlink,
        .embedded_probe_rs,
        .embedded_pyocd,
        .embedded_stlink,
        .embedded_qemu,
    };
    var tmpl_buf: [2048]u8 = undefined;
    for (profiles) |prof| {
        const json = generateLaunchTemplateJson(prof, &tmpl_buf);
        try std.testing.expect(json.len > 20);
        var round = LaunchCatalog{};
        parseLaunchJson(json, &round);
        try std.testing.expectEqual(@as(u8, 1), round.count);
        try std.testing.expectEqual(prof, round.configs[0].profile);
    }
}

test "discoverWorkspaceTargets scans build dirs, skips artifacts, and detects ELF targets" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.testing.io;

    var tmp_abs_buf: [512]u8 = undefined;
    const tmp_abs_len = try std.Io.Dir.realPathFile(tmp_dir.dir, io, ".", &tmp_abs_buf);
    const tmp_abs = tmp_abs_buf[0..tmp_abs_len];

    // Create zig-out/bin and build (intentionally omit target/debug and bin to test missing dirs)
    try tmp_dir.dir.createDirPath(io, "zig-out/bin");
    try tmp_dir.dir.createDirPath(io, "build");

    // 1. Native executable with Mach-O magic in zig-out/bin
    const macho_hdr = [_]u8{ 0xCF, 0xFA, 0xED, 0xFE, 0, 0, 0, 0 };
    try tmp_dir.dir.writeFile(io, .{
        .sub_path = "zig-out/bin/my_editor",
        .data = &macho_hdr,
        .flags = .{ .permissions = .executable_file },
    });

    // 2. Non-executable skipped artifacts in zig-out/bin
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "zig-out/bin/libfoo.dylib", .data = &macho_hdr });
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "zig-out/bin/main.o", .data = &macho_hdr });
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "zig-out/bin/libbar.a", .data = "!<arch>\n" });
    try tmp_dir.dir.createDirPath(io, "zig-out/bin/my_editor.dSYM");

    // 3. Embedded ARM ELF binary (without +x permission bit) in build/
    var arm_elf: [24]u8 = @splat(0);
    arm_elf[0] = 0x7F;
    arm_elf[1] = 'E';
    arm_elf[2] = 'L';
    arm_elf[3] = 'F';
    arm_elf[5] = 1; // little-endian
    arm_elf[18] = 0x28; // EM_ARM
    arm_elf[19] = 0x00;
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "build/blinky.elf", .data = &arm_elf });

    var cat = LaunchCatalog{};
    discoverWorkspaceTargets(tmp_abs, &cat);
    try std.testing.expectEqual(@as(u8, 2), cat.count);

    var saw_native = false;
    var saw_arm = false;
    for (cat.slice()) |*cfg| {
        try std.testing.expect(cfg.auto_discovered);
        if (cfg.name.eql("my_editor")) saw_native = true;
        if (cfg.name.eql("blinky.elf")) {
            saw_arm = true;
            try std.testing.expectEqual(TargetProfile.embedded_openocd, cfg.profile);
            try std.testing.expectEqualStrings("arm-none-eabi-gdb", cfg.gdb_path.slice());
        }
    }
    try std.testing.expect(saw_native);
    try std.testing.expect(saw_arm);

    // Missing workspace root should be handled gracefully without crashing
    var empty_cat = LaunchCatalog{};
    discoverWorkspaceTargets("/tmp/__nonexistent_workspace_dir_debug_protocol__", &empty_cat);
    try std.testing.expectEqual(@as(u8, 0), empty_cat.count);

    // Also verify target/debug and bin discovery + RISCV ELF + size budgets
    try tmp_dir.dir.createDirPath(io, "target/debug");
    try tmp_dir.dir.createDirPath(io, "bin");
    var riscv_elf: [24]u8 = @splat(0);
    riscv_elf[0] = 0x7F;
    riscv_elf[1] = 'E';
    riscv_elf[2] = 'L';
    riscv_elf[3] = 'F';
    riscv_elf[5] = 1;
    riscv_elf[18] = 0xF3; // EM_RISCV
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "target/debug/rust_cli", .data = &macho_hdr, .flags = .{ .permissions = .executable_file } });
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "bin/rv_kernel.elf", .data = &riscv_elf });

    // Re-run discovery onto existing catalog to verify deduplication of already-present entries
    discoverWorkspaceTargets(tmp_abs, &cat);
    try std.testing.expectEqual(@as(u8, 4), cat.count);

    // Keep Wave 2 debugger core footprint lean (~40-90 KB total when combined with SvdCatalog)
    const protocol_footprint =
        MaxThreads * @sizeOf(ThreadItem) +
        MaxFrames * @sizeOf(FrameItem) +
        MaxVars * @sizeOf(VarItem) +
        MaxRegs * @sizeOf(RegItem) +
        MaxDisasm * @sizeOf(DisasmItem) +
        @sizeOf(MemoryDump) +
        @sizeOf(LaunchCatalog) +
        @sizeOf(DefaultLineRingReader);
    try std.testing.expect(protocol_footprint <= 96 * 1024);
}

test "parseLaunchJsonWithWorkspace resolves CH32 cortex-debug, gdbtarget object, long gdbPath, and inputs" {
    const sample =
        \\{
        \\  "version": "0.2.0",
        \\  "configurations": [
        \\    {
        \\      "name": "CH32: Attach to BeagleBoneZigRTOS (Preserve Memory, Cortex-Debug)",
        \\      "type": "cortex-debug",
        \\      "request": "attach",
        \\      "servertype": "external",
        \\      "gdbTarget": "${input:ch32ProbePort}",
        \\      "gdbPath": "/Users/matthewsessions/tools/arm-gnu-toolchain-15.3.rel1-darwin-arm64-arm-none-eabi/bin/arm-none-eabi-gdb",
        \\      "debuggerArgs": ["--nx", "-iex", "set remotetimeout 30", "-iex", "set serial baud 115200"],
        \\      "executable": "${workspaceFolder}/BeagleBoneZigRTOS2/Debug/BeagleBoneZigRTOS.out",
        \\      "overrideAttachCommands": ["monitor halt"]
        \\    },
        \\    {
        \\      "name": "CH32: Load HAL & Stop at main (CDT gdbtarget)",
        \\      "type": "gdbtarget",
        \\      "request": "attach",
        \\      "program": "${workspaceFolder}/BeagleBoneA8ProjectHAL/Debug/BeagleBoneA8ProjectHAL.out",
        \\      "gdb": "/Users/matthewsessions/tools/arm-gnu-toolchain-15.3.rel1-darwin-arm64-arm-none-eabi/bin/arm-none-eabi-gdb",
        \\      "target": {
        \\        "type": "remote",
        \\        "parameters": ["${input:ch32ProbePort}"],
        \\        "connectCommands": ["set remotetimeout 30", "set serial baud 115200", "target remote ${input:ch32ProbePort}"]
        \\      },
        \\      "initCommands": ["source ${workspaceFolder}/BeagleBoneA8ProjectHAL/.theia/ch32-load.gdb"]
        \\    }
        \\  ],
        \\  "inputs": [
        \\    { "id": "ch32ProbePort", "type": "promptString", "default": "/dev/cu.usbmodem21202" }
        \\  ]
        \\}
    ;
    var cat = LaunchCatalog{};
    parseLaunchJsonWithWorkspace(sample, "/Users/matthewsessions/workspace_ccstheia", &cat);
    try std.testing.expectEqual(@as(u8, 2), cat.count);

    try std.testing.expectEqualStrings("/dev/cu.usbmodem21202", cat.configs[0].gdb_target.slice());
    try std.testing.expectEqualStrings(
        "/Users/matthewsessions/tools/arm-gnu-toolchain-15.3.rel1-darwin-arm64-arm-none-eabi/bin/arm-none-eabi-gdb",
        cat.configs[0].gdb_path.slice(),
    );
    try std.testing.expectEqualStrings("-ex \"monitor halt\"", cat.configs[0].attach_cmds.slice());
    try std.testing.expectEqual(RequestKind.attach, cat.configs[0].request);

    try std.testing.expectEqualStrings("/dev/cu.usbmodem21202", cat.configs[1].gdb_target.slice());
    try std.testing.expectEqualStrings(
        "-ex \"source /Users/matthewsessions/workspace_ccstheia/BeagleBoneA8ProjectHAL/.theia/ch32-load.gdb\"",
        cat.configs[1].launch_cmds.slice(),
    );
}

test "parseStopLine handles GDB source stops while rejecting info threads lines" {
    const src_stop = parseStopLine("compute (x=3) at src/calc.c:14").?;
    try std.testing.expectEqual(StopReasonKind.step, src_stop.kind);
    try std.testing.expectEqualStrings("src/calc.c", src_stop.file.slice());
    try std.testing.expectEqual(@as(u32, 14), src_stop.line);

    const tmp_bp = parseStopLine("Temporary breakpoint 1, main () at src/main.c:5").?;
    try std.testing.expectEqual(StopReasonKind.breakpoint, tmp_bp.kind);
    try std.testing.expectEqual(@as(u32, 5), tmp_bp.line);

    try std.testing.expect(parseStopLine("* 1    Thread 0x100 in main () at src/main.c:5") == null);
    try std.testing.expect(parseStopLine("  2    LWP 4096      0x08001234 in idle () at src/main.c:99") == null);

    const gv = parseVarLine("baud = 115200,").?;
    try std.testing.expectEqualStrings("baud", gv.name.slice());
    try std.testing.expectEqualStrings("115200", gv.value.slice());
}
