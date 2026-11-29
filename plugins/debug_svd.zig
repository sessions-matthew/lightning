//! Pure Zig Zero-Allocation CMSIS-SVD Parser & Hardware Peripheral Presets (`plugins/debug_svd.zig`).
//!
//! Zero Skia, zero UI, zero C-ABI plugin linkage — pure `@import("std")` (plus
//! `FixedString` imported from `debug_protocol.zig`).
//! All structs are 100% `dlclose`-safe value types using fixed arrays and primitives.

const std = @import("std");
const protocol = @import("debug_protocol.zig");

pub const FixedString = protocol.FixedString;

pub const MaxPeripherals: usize = 12;
pub const MaxRegisters: usize = 96;
pub const MaxFields: usize = 192;

pub const SvdPeripheral = struct {
    name: FixedString(24) = .{},
    group: FixedString(24) = .{},
    desc: FixedString(64) = .{},
    base_addr: u32 = 0,
    reg_start: u16 = 0,
    reg_count: u16 = 0,
    expanded: bool = false,
};

pub const SvdRegister = struct {
    name: FixedString(24) = .{},
    desc: FixedString(64) = .{},
    offset: u32 = 0,
    size_bits: u8 = 32,
    reset_val: u32 = 0,
    current_val: u32 = 0,
    prev_val: u32 = 0,
    has_live_val: bool = false,
    dirty: bool = false,
    field_start: u16 = 0,
    field_count: u16 = 0,
    expanded: bool = false,
    peripheral_idx: u16 = 0,
};

pub const SvdField = struct {
    name: FixedString(24) = .{},
    desc: FixedString(64) = .{},
    lsb: u8 = 0,
    width: u8 = 1,
};

pub const SvdCatalog = struct {
    peripherals: [MaxPeripherals]SvdPeripheral = @splat(.{}),
    peripheral_count: u16 = 0,
    registers: [MaxRegisters]SvdRegister = @splat(.{}),
    register_count: u16 = 0,
    fields: [MaxFields]SvdField = @splat(.{}),
    field_count: u16 = 0,

    pub fn clear(self: *SvdCatalog) void {
        self.peripheral_count = 0;
        self.register_count = 0;
        self.field_count = 0;
    }

    pub fn peripheralSlice(self: *const SvdCatalog) []const SvdPeripheral {
        return self.peripherals[0..@min(@as(usize, self.peripheral_count), MaxPeripherals)];
    }

    pub fn peripheralRegisters(self: *const SvdCatalog, p_idx: usize) []const SvdRegister {
        if (p_idx >= self.peripheral_count) return &.{};
        const p = &self.peripherals[p_idx];
        const start = @min(@as(usize, p.reg_start), @as(usize, self.register_count));
        const end = @min(start + @as(usize, p.reg_count), @as(usize, self.register_count));
        return self.registers[start..end];
    }

    pub fn registerFields(self: *const SvdCatalog, r_idx: usize) []const SvdField {
        if (r_idx >= self.register_count) return &.{};
        const r = &self.registers[r_idx];
        const start = @min(@as(usize, r.field_start), @as(usize, self.field_count));
        const end = @min(start + @as(usize, r.field_count), @as(usize, self.field_count));
        return self.fields[start..end];
    }

    pub fn registerAbsAddr(self: *const SvdCatalog, r_idx: usize) u32 {
        if (r_idx >= self.register_count) return 0;
        const r = &self.registers[r_idx];
        if (r.peripheral_idx >= self.peripheral_count) return r.offset;
        return self.peripherals[r.peripheral_idx].base_addr +% r.offset;
    }

    pub fn findPeripheral(self: *const SvdCatalog, name: []const u8) ?usize {
        for (self.peripheralSlice(), 0..) |*p, idx| {
            if (p.name.eql(name)) return idx;
        }
        return null;
    }

    pub fn findRegister(self: *const SvdCatalog, p_idx: usize, reg_name: []const u8) ?usize {
        if (p_idx >= self.peripheral_count) return null;
        const p = &self.peripherals[p_idx];
        const start = @min(@as(usize, p.reg_start), @as(usize, self.register_count));
        const end = @min(start + @as(usize, p.reg_count), @as(usize, self.register_count));
        var i = start;
        while (i < end) : (i += 1) {
            if (self.registers[i].name.eql(reg_name)) return i;
        }
        return null;
    }

    pub fn clearDirty(self: *SvdCatalog) void {
        for (self.registers[0..@min(@as(usize, self.register_count), MaxRegisters)]) |*r| {
            r.dirty = false;
        }
    }

    fn beginPeripheral(self: *SvdCatalog, name: []const u8, group: []const u8, desc: []const u8, base_addr: u32) ?u16 {
        if (self.peripheral_count >= MaxPeripherals) return null;
        const idx = self.peripheral_count;
        var p = SvdPeripheral{};
        p.name.set(name);
        p.group.set(group);
        p.desc.set(desc);
        p.base_addr = base_addr;
        p.reg_start = self.register_count;
        p.reg_count = 0;
        self.peripherals[idx] = p;
        self.peripheral_count += 1;
        return idx;
    }

    fn addRegister(
        self: *SvdCatalog,
        p_idx: u16,
        name: []const u8,
        desc: []const u8,
        offset: u32,
        size_bits: u8,
        reset_val: u32,
    ) ?u16 {
        if (p_idx >= self.peripheral_count or self.register_count >= MaxRegisters) return null;
        const idx = self.register_count;
        var r = SvdRegister{};
        r.name.set(name);
        r.desc.set(desc);
        r.offset = offset;
        r.size_bits = size_bits;
        r.reset_val = reset_val;
        r.current_val = reset_val;
        r.prev_val = reset_val;
        r.field_start = self.field_count;
        r.field_count = 0;
        r.peripheral_idx = p_idx;
        self.registers[idx] = r;
        self.register_count += 1;
        self.peripherals[p_idx].reg_count += 1;
        return idx;
    }

    fn addField(self: *SvdCatalog, r_idx: u16, name: []const u8, desc: []const u8, lsb: u8, width: u8) void {
        if (r_idx >= self.register_count or self.field_count >= MaxFields) return;
        if (lsb >= 32 or width == 0) return;
        const eff_w: u8 = @intCast(@min(@as(u16, width), 32 - @as(u16, lsb)));
        var f = SvdField{};
        f.name.set(name);
        f.desc.set(desc);
        f.lsb = lsb;
        f.width = eff_w;
        self.fields[self.field_count] = f;
        self.field_count += 1;
        self.registers[r_idx].field_count += 1;
    }
};

// ============================================================================
// Bitfield Extraction, Formatting & Live Update Helpers
// ============================================================================

pub fn extractField(val: u32, lsb: u8, width: u8) u32 {
    if (lsb >= 32 or width == 0) return 0;
    const shifted = val >> @as(u5, @intCast(lsb));
    const eff_w: u8 = @intCast(@min(@as(u16, width), 32 - @as(u16, lsb)));
    if (eff_w >= 32) return shifted;
    const mask: u32 = (@as(u32, 1) << @as(u5, @intCast(eff_w))) - 1;
    return shifted & mask;
}

pub fn formatFieldValue(f: SvdField, reg_val: u32, out: []u8) []const u8 {
    if (out.len == 0) return out[0..0];
    const v = extractField(reg_val, f.lsb, f.width);
    if (f.width <= 1) {
        return std.fmt.bufPrint(out, "{d}", .{v}) catch out[0..0];
    }
    return std.fmt.bufPrint(out, "0x{X} ({d})", .{ v, v }) catch out[0..0];
}

pub fn updateRegisterValue(cat: *SvdCatalog, abs_addr: u32, new_val: u32) bool {
    var matched = false;
    const count = @min(@as(usize, cat.register_count), MaxRegisters);
    for (cat.registers[0..count]) |*r| {
        if (r.peripheral_idx >= cat.peripheral_count) continue;
        const r_addr = cat.peripherals[r.peripheral_idx].base_addr +% r.offset;
        if (r_addr == abs_addr) {
            if (r.has_live_val) {
                r.prev_val = r.current_val;
                r.current_val = new_val;
                r.dirty = (new_val != r.prev_val);
            } else {
                r.prev_val = new_val;
                r.current_val = new_val;
                r.has_live_val = true;
                r.dirty = false;
            }
            matched = true;
        }
    }
    return matched;
}

// ============================================================================
// Zero-Allocation CMSIS-SVD XML Parser
// ============================================================================

const XmlToken = union(enum) {
    open_tag: struct {
        name: []const u8,
        attrs: []const u8,
        self_closing: bool,
    },
    close_tag: []const u8,
    text: []const u8,
};

const XmlCursor = struct {
    src: []const u8,
    pos: usize = 0,

    fn next(self: *XmlCursor) ?XmlToken {
        while (self.pos < self.src.len) {
            if (self.src[self.pos] == '<') {
                // XML comment `<!-- ... -->`
                if (std.mem.startsWith(u8, self.src[self.pos..], "<!--")) {
                    if (std.mem.indexOfPos(u8, self.src, self.pos + 4, "-->")) |end_c| {
                        self.pos = end_c + 3;
                    } else {
                        self.pos = self.src.len;
                    }
                    continue;
                }
                // CDATA `<![CDATA[ ... ]]>`
                if (std.mem.startsWith(u8, self.src[self.pos..], "<![CDATA[")) {
                    const cdata_start = self.pos + 9;
                    if (std.mem.indexOfPos(u8, self.src, cdata_start, "]]>")) |end_cd| {
                        self.pos = end_cd + 3;
                        return .{ .text = self.src[cdata_start..end_cd] };
                    }
                    self.pos = self.src.len;
                    return .{ .text = self.src[cdata_start..] };
                }
                // Processing instruction `<?...?>` or declaration `<!...>`
                if (self.pos + 1 < self.src.len and (self.src[self.pos + 1] == '?' or self.src[self.pos + 1] == '!')) {
                    if (std.mem.indexOfScalarPos(u8, self.src, self.pos + 2, '>')) |gt| {
                        self.pos = gt + 1;
                    } else {
                        self.pos = self.src.len;
                    }
                    continue;
                }

                // Regular open or close tag — scan for unquoted `>`
                const tag_start = self.pos + 1;
                var scan = tag_start;
                var quote: u8 = 0;
                var close_gt: ?usize = null;
                while (scan < self.src.len) : (scan += 1) {
                    const c = self.src[scan];
                    if (quote != 0) {
                        if (c == quote) quote = 0;
                    } else {
                        if (c == '"' or c == '\'') {
                            quote = c;
                        } else if (c == '>') {
                            close_gt = scan;
                            break;
                        }
                    }
                }
                const gt = close_gt orelse {
                    self.pos = self.src.len;
                    return null;
                };
                self.pos = gt + 1;

                const raw_tag = std.mem.trim(u8, self.src[tag_start..gt], " \t\r\n");
                if (raw_tag.len == 0) continue;

                if (raw_tag[0] == '/') {
                    const name = std.mem.trim(u8, raw_tag[1..], " \t\r\n");
                    return .{ .close_tag = name };
                }

                const self_closing = (raw_tag[raw_tag.len - 1] == '/');
                const inner = if (self_closing)
                    std.mem.trimEnd(u8, raw_tag[0 .. raw_tag.len - 1], " \t\r\n")
                else
                    raw_tag;
                const name_end = std.mem.indexOfAny(u8, inner, " \t\r\n") orelse inner.len;
                return .{ .open_tag = .{
                    .name = inner[0..name_end],
                    .attrs = std.mem.trimStart(u8, inner[name_end..], " \t\r\n"),
                    .self_closing = self_closing,
                } };
            } else {
                const t_start = self.pos;
                const next_lt = std.mem.indexOfScalarPos(u8, self.src, self.pos, '<') orelse self.src.len;
                self.pos = next_lt;
                return .{ .text = self.src[t_start..next_lt] };
            }
        }
        return null;
    }

    /// Reads concatenated text inside the current open tag until its matching `</tag_name>`,
    /// normalizing whitespace and unescaping basic XML entities into `out_buf`.
    fn readElementText(self: *XmlCursor, tag_name: []const u8, out_buf: []u8) []const u8 {
        var raw_buf: [512]u8 = undefined;
        var raw_len: usize = 0;
        var depth: usize = 1;

        while (self.next()) |tok| {
            switch (tok) {
                .open_tag => |ot| {
                    if (!ot.self_closing) depth += 1;
                },
                .close_tag => |ct| {
                    if (depth > 0) depth -= 1;
                    if (depth == 0 and std.mem.eql(u8, ct, tag_name)) break;
                    if (depth == 0) break;
                },
                .text => |t| {
                    if (depth == 1) {
                        const avail = raw_buf.len - raw_len;
                        const copy_n = @min(t.len, avail);
                        if (copy_n > 0) {
                            @memcpy(raw_buf[raw_len .. raw_len + copy_n], t[0..copy_n]);
                            raw_len += copy_n;
                        }
                    }
                },
            }
        }
        return cleanXmlText(raw_buf[0..raw_len], out_buf);
    }

    fn skipElement(self: *XmlCursor) void {
        var depth: usize = 1;
        while (depth > 0) {
            const tok = self.next() orelse break;
            switch (tok) {
                .open_tag => |ot| {
                    if (!ot.self_closing) depth += 1;
                },
                .close_tag => depth -= 1,
                .text => {},
            }
        }
    }
};

fn cleanXmlText(raw: []const u8, out_buf: []u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var i: usize = 0;
    var w: usize = 0;
    var last_was_space = false;

    while (i < trimmed.len and w < out_buf.len) {
        const c = trimmed[i];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (!last_was_space and w > 0) {
                out_buf[w] = ' ';
                w += 1;
                last_was_space = true;
            }
            i += 1;
            continue;
        }
        last_was_space = false;

        if (c == '&') {
            const rem = trimmed[i..];
            const ent: ?struct { ch: u8, skip: usize } = if (std.mem.startsWith(u8, rem, "&amp;"))
                .{ .ch = '&', .skip = 5 }
            else if (std.mem.startsWith(u8, rem, "&lt;"))
                .{ .ch = '<', .skip = 4 }
            else if (std.mem.startsWith(u8, rem, "&gt;"))
                .{ .ch = '>', .skip = 4 }
            else if (std.mem.startsWith(u8, rem, "&quot;"))
                .{ .ch = '"', .skip = 6 }
            else if (std.mem.startsWith(u8, rem, "&apos;"))
                .{ .ch = '\'', .skip = 6 }
            else
                null;
            if (ent) |e| {
                out_buf[w] = e.ch;
                w += 1;
                i += e.skip;
                continue;
            }
        }

        out_buf[w] = c;
        w += 1;
        i += 1;
    }

    return std.mem.trimEnd(u8, out_buf[0..w], " ");
}

fn extractAttr(attrs: []const u8, attr_name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and (attrs[i] == ' ' or attrs[i] == '\t' or attrs[i] == '\r' or attrs[i] == '\n')) : (i += 1) {}
        if (i >= attrs.len) break;
        const name_start = i;
        while (i < attrs.len and attrs[i] != '=' and attrs[i] != ' ' and attrs[i] != '\t') : (i += 1) {}
        const key = attrs[name_start..i];
        while (i < attrs.len and (attrs[i] == ' ' or attrs[i] == '\t')) : (i += 1) {}
        if (i < attrs.len and attrs[i] == '=') {
            i += 1;
            while (i < attrs.len and (attrs[i] == ' ' or attrs[i] == '\t')) : (i += 1) {}
            if (i < attrs.len and (attrs[i] == '"' or attrs[i] == '\'')) {
                const q = attrs[i];
                i += 1;
                const val_start = i;
                while (i < attrs.len and attrs[i] != q) : (i += 1) {}
                const val = attrs[val_start..i];
                if (i < attrs.len and attrs[i] == q) i += 1;
                if (std.mem.eql(u8, key, attr_name)) return val;
            }
        } else {
            i += 1;
        }
    }
    return null;
}

pub fn parseSvdNumber(raw: []const u8) ?u32 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;

    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) {
        const v64 = std.fmt.parseInt(u64, s[2..], 16) catch return null;
        return @truncate(v64);
    }
    if (std.mem.startsWith(u8, s, "0b") or std.mem.startsWith(u8, s, "0B")) {
        const v64 = std.fmt.parseInt(u64, s[2..], 2) catch return null;
        return @truncate(v64);
    }
    if (s[0] == '#') {
        // CMSIS-SVD binary literal e.g. `#0101` or `#1x` (`x` treated as 0)
        var acc: u64 = 0;
        if (s.len == 1) return null;
        for (s[1..]) |ch| {
            acc <<= 1;
            if (ch == '1') {
                acc |= 1;
            } else if (ch != '0' and ch != 'x' and ch != 'X') {
                return null;
            }
        }
        return @truncate(acc);
    }
    const v64 = std.fmt.parseInt(u64, s, 10) catch return null;
    return @truncate(v64);
}

const BitRange = struct {
    lsb: u8,
    width: u8,
};

fn parseBitRange(raw: []const u8) ?BitRange {
    const s = std.mem.trim(u8, raw, " \t\r\n[]");
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return null;
    const a = parseSvdNumber(s[0..colon]) orelse return null;
    const b = parseSvdNumber(s[colon + 1 ..]) orelse return null;
    const lo = @min(a, b);
    const hi = @max(a, b);
    if (lo >= 32) return null;
    const lsb: u8 = @intCast(lo);
    const width: u8 = @intCast(@min(32 - lo, hi - lo + 1));
    return .{ .lsb = lsb, .width = width };
}

fn parseSvdFieldElement(cur: *XmlCursor, out: *SvdCatalog, reg_idx: u16) void {
    var name: FixedString(24) = .{};
    var desc: FixedString(64) = .{};
    var bit_offset: ?u8 = null;
    var bit_width: ?u8 = null;
    var lsb_val: ?u8 = null;
    var msb_val: ?u8 = null;
    var range_parsed: ?BitRange = null;

    var text_buf: [512]u8 = undefined;

    while (cur.next()) |tok| {
        switch (tok) {
            .close_tag => |ct| {
                if (std.mem.eql(u8, ct, "field")) break;
            },
            .open_tag => |ot| {
                if (ot.self_closing) continue;
                if (std.mem.eql(u8, ot.name, "name")) {
                    name.set(cur.readElementText("name", &text_buf));
                } else if (std.mem.eql(u8, ot.name, "description")) {
                    desc.set(cur.readElementText("description", &text_buf));
                } else if (std.mem.eql(u8, ot.name, "bitOffset")) {
                    if (parseSvdNumber(cur.readElementText("bitOffset", &text_buf))) |n| {
                        bit_offset = @intCast(@min(n, 31));
                    }
                } else if (std.mem.eql(u8, ot.name, "bitWidth")) {
                    if (parseSvdNumber(cur.readElementText("bitWidth", &text_buf))) |n| {
                        bit_width = @intCast(@max(@as(u32, 1), @min(n, 32)));
                    }
                } else if (std.mem.eql(u8, ot.name, "lsb")) {
                    if (parseSvdNumber(cur.readElementText("lsb", &text_buf))) |n| {
                        lsb_val = @intCast(@min(n, 31));
                    }
                } else if (std.mem.eql(u8, ot.name, "msb")) {
                    if (parseSvdNumber(cur.readElementText("msb", &text_buf))) |n| {
                        msb_val = @intCast(@min(n, 31));
                    }
                } else if (std.mem.eql(u8, ot.name, "bitRange")) {
                    range_parsed = parseBitRange(cur.readElementText("bitRange", &text_buf));
                } else {
                    cur.skipElement();
                }
            },
            .text => {},
        }
    }

    if (name.isEmpty()) return;

    var final_lsb: u8 = 0;
    var final_width: u8 = 1;
    if (range_parsed) |rp| {
        final_lsb = rp.lsb;
        final_width = rp.width;
    } else if (bit_offset) |bo| {
        final_lsb = bo;
        final_width = bit_width orelse 1;
    } else if (lsb_val) |lv| {
        final_lsb = lv;
        if (msb_val) |mv| {
            const lo = @min(lv, mv);
            const hi = @max(lv, mv);
            final_lsb = lo;
            final_width = hi - lo + 1;
        } else {
            final_width = bit_width orelse 1;
        }
    }

    out.addField(reg_idx, name.slice(), desc.slice(), final_lsb, final_width);
}

fn parseSvdRegisterElement(
    cur: *XmlCursor,
    out: *SvdCatalog,
    p_idx: u16,
    derived_from_attr: ?[]const u8,
) void {
    var name: FixedString(24) = .{};
    var desc: FixedString(64) = .{};
    var offset: u32 = 0;
    var size_bits: u8 = 32;
    var reset_val: u32 = 0;

    // Reserve register slot immediately so fields parsed inside `<fields>` point to it.
    const r_idx_opt = out.addRegister(p_idx, "", "", 0, 32, 0);
    var has_name = false;
    var has_desc = false;
    var has_size = false;
    var has_reset = false;
    var text_buf: [512]u8 = undefined;

    while (cur.next()) |tok| {
        switch (tok) {
            .close_tag => |ct| {
                if (std.mem.eql(u8, ct, "register")) break;
            },
            .open_tag => |ot| {
                if (ot.self_closing) continue;
                if (std.mem.eql(u8, ot.name, "name")) {
                    name.set(cur.readElementText("name", &text_buf));
                    has_name = !name.isEmpty();
                } else if (std.mem.eql(u8, ot.name, "description")) {
                    desc.set(cur.readElementText("description", &text_buf));
                    has_desc = !desc.isEmpty();
                } else if (std.mem.eql(u8, ot.name, "addressOffset")) {
                    if (parseSvdNumber(cur.readElementText("addressOffset", &text_buf))) |v| {
                        offset = v;
                    }
                } else if (std.mem.eql(u8, ot.name, "size")) {
                    if (parseSvdNumber(cur.readElementText("size", &text_buf))) |v| {
                        size_bits = @intCast(@max(@as(u32, 1), @min(v, 64)));
                        has_size = true;
                    }
                } else if (std.mem.eql(u8, ot.name, "resetValue")) {
                    if (parseSvdNumber(cur.readElementText("resetValue", &text_buf))) |v| {
                        reset_val = v;
                        has_reset = true;
                    }
                } else if (std.mem.eql(u8, ot.name, "fields")) {
                    while (cur.next()) |ftok| {
                        switch (ftok) {
                            .close_tag => |fct| {
                                if (std.mem.eql(u8, fct, "fields")) break;
                            },
                            .open_tag => |fot| {
                                if (fot.self_closing) continue;
                                if (std.mem.eql(u8, fot.name, "field")) {
                                    if (r_idx_opt) |r_idx| {
                                        parseSvdFieldElement(cur, out, r_idx);
                                    } else {
                                        cur.skipElement();
                                    }
                                } else {
                                    cur.skipElement();
                                }
                            },
                            .text => {},
                        }
                    }
                } else {
                    cur.skipElement();
                }
            },
            .text => {},
        }
    }

    if (r_idx_opt) |r_idx| {
        if (!has_name) {
            // Rollback empty register
            if (r_idx + 1 == out.register_count) {
                out.field_count = out.registers[r_idx].field_start;
                out.register_count -= 1;
                out.peripherals[p_idx].reg_count -= 1;
            }
            return;
        }
        var reg = &out.registers[r_idx];
        reg.name = name;
        reg.desc = desc;
        reg.offset = offset;
        reg.size_bits = size_bits;
        reg.reset_val = reset_val;
        reg.current_val = reset_val;
        reg.prev_val = reset_val;

        if (derived_from_attr) |base_reg_name| {
            if (out.findRegister(p_idx, base_reg_name)) |base_idx| {
                if (base_idx != r_idx) {
                    const base_r = out.registers[base_idx];
                    if (!has_desc) reg.desc = base_r.desc;
                    if (!has_size) reg.size_bits = base_r.size_bits;
                    if (!has_reset) {
                        reg.reset_val = base_r.reset_val;
                        reg.current_val = base_r.reset_val;
                        reg.prev_val = base_r.reset_val;
                    }
                    if (reg.field_count == 0 and base_r.field_count > 0) {
                        copyFieldsForRegister(out, r_idx, base_r);
                    }
                }
            }
        }
    }
}

fn copyFieldsForRegister(out: *SvdCatalog, dst_reg_idx: u16, base_r: SvdRegister) void {
    if (base_r.field_count == 0) return;
    if (out.field_count + base_r.field_count <= MaxFields) {
        const new_start = out.field_count;
        var fi: u16 = 0;
        while (fi < base_r.field_count) : (fi += 1) {
            out.fields[out.field_count] = out.fields[base_r.field_start + fi];
            out.field_count += 1;
        }
        out.registers[dst_reg_idx].field_start = new_start;
        out.registers[dst_reg_idx].field_count = base_r.field_count;
    } else {
        // Fallback: share read-only field slice with base register if MaxFields is tight
        out.registers[dst_reg_idx].field_start = base_r.field_start;
        out.registers[dst_reg_idx].field_count = base_r.field_count;
    }
}

fn parseSvdRegistersBlock(cur: *XmlCursor, out: *SvdCatalog, p_idx: u16, container_tag: []const u8) void {
    while (cur.next()) |tok| {
        switch (tok) {
            .close_tag => |ct| {
                if (std.mem.eql(u8, ct, container_tag)) break;
            },
            .open_tag => |ot| {
                if (ot.self_closing) continue;
                if (std.mem.eql(u8, ot.name, "register")) {
                    const df = extractAttr(ot.attrs, "derivedFrom");
                    parseSvdRegisterElement(cur, out, p_idx, df);
                } else if (std.mem.eql(u8, ot.name, "cluster")) {
                    parseSvdRegistersBlock(cur, out, p_idx, "cluster");
                } else {
                    cur.skipElement();
                }
            },
            .text => {},
        }
    }
}

fn parseSvdPeripheralElement(cur: *XmlCursor, out: *SvdCatalog, derived_from_attr: ?[]const u8) void {
    const p_idx_opt = out.beginPeripheral("", "", "", 0);
    var name: FixedString(24) = .{};
    var group: FixedString(24) = .{};
    var desc: FixedString(64) = .{};
    var base_addr: u32 = 0;
    var text_buf: [512]u8 = undefined;

    while (cur.next()) |tok| {
        switch (tok) {
            .close_tag => |ct| {
                if (std.mem.eql(u8, ct, "peripheral")) break;
            },
            .open_tag => |ot| {
                if (ot.self_closing) continue;
                if (std.mem.eql(u8, ot.name, "name")) {
                    name.set(cur.readElementText("name", &text_buf));
                } else if (std.mem.eql(u8, ot.name, "groupName")) {
                    group.set(cur.readElementText("groupName", &text_buf));
                } else if (std.mem.eql(u8, ot.name, "description")) {
                    desc.set(cur.readElementText("description", &text_buf));
                } else if (std.mem.eql(u8, ot.name, "baseAddress")) {
                    if (parseSvdNumber(cur.readElementText("baseAddress", &text_buf))) |addr| {
                        base_addr = addr;
                    }
                } else if (std.mem.eql(u8, ot.name, "registers")) {
                    if (p_idx_opt) |p_idx| {
                        parseSvdRegistersBlock(cur, out, p_idx, "registers");
                    } else {
                        cur.skipElement();
                    }
                } else {
                    cur.skipElement();
                }
            },
            .text => {},
        }
    }

    const p_idx = p_idx_opt orelse return;
    if (name.isEmpty()) {
        if (p_idx + 1 == out.peripheral_count) {
            out.register_count = out.peripherals[p_idx].reg_start;
            out.peripheral_count -= 1;
        }
        return;
    }

    out.peripherals[p_idx].name = name;
    out.peripherals[p_idx].group = group;
    out.peripherals[p_idx].desc = desc;
    out.peripherals[p_idx].base_addr = base_addr;

    if (derived_from_attr) |base_name| {
        if (out.findPeripheral(base_name)) |base_idx| {
            if (base_idx != p_idx) {
                const base_p = out.peripherals[base_idx];
                if (out.peripherals[p_idx].group.isEmpty()) {
                    out.peripherals[p_idx].group = base_p.group;
                }
                if (out.peripherals[p_idx].desc.isEmpty()) {
                    out.peripherals[p_idx].desc = base_p.desc;
                }
                if (out.peripherals[p_idx].reg_count == 0 and base_p.reg_count > 0) {
                    var ri: u16 = 0;
                    while (ri < base_p.reg_count and out.register_count < MaxRegisters) : (ri += 1) {
                        const base_r = out.registers[base_p.reg_start + ri];
                        const new_r_idx = out.addRegister(
                            p_idx,
                            base_r.name.slice(),
                            base_r.desc.slice(),
                            base_r.offset,
                            base_r.size_bits,
                            base_r.reset_val,
                        ) orelse break;
                        copyFieldsForRegister(out, new_r_idx, base_r);
                    }
                }
            }
        }
    }
}

pub fn parseSvdXml(xml: []const u8, out: *SvdCatalog) void {
    out.clear();
    var cur = XmlCursor{ .src = xml };
    while (cur.next()) |tok| {
        switch (tok) {
            .open_tag => |ot| {
                if (ot.self_closing) continue;
                if (std.mem.eql(u8, ot.name, "peripheral")) {
                    const df = extractAttr(ot.attrs, "derivedFrom");
                    parseSvdPeripheralElement(&cur, out, df);
                }
            },
            .close_tag, .text => {},
        }
    }
}

// ============================================================================
// Built-in Hardware Presets
// ============================================================================

pub const SvdPreset = enum(u8) {
    stm32f4_cortex_m,
    rp2040_cortex_m0p,
    riscv_machine,
};

const PresetFieldSpec = struct {
    name: []const u8,
    desc: []const u8,
    lsb: u8,
    width: u8,
};

const PresetRegSpec = struct {
    name: []const u8,
    desc: []const u8,
    offset: u32,
    size_bits: u8 = 32,
    reset_val: u32 = 0,
    fields: []const PresetFieldSpec,
};

const PresetPeriphSpec = struct {
    name: []const u8,
    group: []const u8,
    desc: []const u8,
    base_addr: u32,
    regs: []const PresetRegSpec,
};

fn populatePresetCatalog(out: *SvdCatalog, specs: []const PresetPeriphSpec) void {
    out.clear();
    for (specs) |ps| {
        const p_idx = out.beginPeripheral(ps.name, ps.group, ps.desc, ps.base_addr) orelse break;
        for (ps.regs) |rs| {
            const r_idx = out.addRegister(p_idx, rs.name, rs.desc, rs.offset, rs.size_bits, rs.reset_val) orelse break;
            for (rs.fields) |fs| {
                out.addField(r_idx, fs.name, fs.desc, fs.lsb, fs.width);
            }
        }
    }
}

const STM32F4_PRESET = [_]PresetPeriphSpec{
    .{
        .name = "SCB",
        .group = "Cortex-M4",
        .desc = "System Control Block",
        .base_addr = 0xE000_ED00,
        .regs = &.{
            .{
                .name = "CPUID",
                .desc = "CPU ID Base Register",
                .offset = 0x00,
                .reset_val = 0x410F_C241,
                .fields = &.{
                    .{ .name = "REVISION", .desc = "Revision number", .lsb = 0, .width = 4 },
                    .{ .name = "PARTNO", .desc = "Part number (0xC24 = M4)", .lsb = 4, .width = 12 },
                    .{ .name = "VARIANT", .desc = "Variant number", .lsb = 20, .width = 4 },
                    .{ .name = "IMPLEMENTER", .desc = "Implementer (0x41 = ARM)", .lsb = 24, .width = 8 },
                },
            },
            .{
                .name = "ICSR",
                .desc = "Interrupt Control and State Register",
                .offset = 0x04,
                .fields = &.{
                    .{ .name = "VECTACTIVE", .desc = "Active exception number", .lsb = 0, .width = 9 },
                    .{ .name = "RETTOBASE", .desc = "Return to base level", .lsb = 11, .width = 1 },
                    .{ .name = "VECTPENDING", .desc = "Pending exception number", .lsb = 12, .width = 9 },
                    .{ .name = "ISRPENDING", .desc = "Interrupt pending flag", .lsb = 22, .width = 1 },
                    .{ .name = "PENDSVSET", .desc = "PendSV set-pending bit", .lsb = 28, .width = 1 },
                    .{ .name = "NMIPENDSET", .desc = "NMI set-pending bit", .lsb = 31, .width = 1 },
                },
            },
            .{
                .name = "VTOR",
                .desc = "Vector Table Offset Register",
                .offset = 0x08,
                .fields = &.{
                    .{ .name = "TBLOFF", .desc = "Vector table base offset", .lsb = 9, .width = 21 },
                },
            },
            .{
                .name = "AIRCR",
                .desc = "Application Interrupt and Reset Control",
                .offset = 0x0C,
                .reset_val = 0xFA05_0000,
                .fields = &.{
                    .{ .name = "SYSRESETREQ", .desc = "System reset request", .lsb = 2, .width = 1 },
                    .{ .name = "PRIGROUP", .desc = "Interrupt priority grouping", .lsb = 8, .width = 3 },
                    .{ .name = "ENDIANESS", .desc = "Data endianness (0=LE)", .lsb = 15, .width = 1 },
                    .{ .name = "VECTKEY", .desc = "Register key (0x05FA)", .lsb = 16, .width = 16 },
                },
            },
            .{
                .name = "SHCSR",
                .desc = "System Handler Control and State",
                .offset = 0x24,
                .fields = &.{
                    .{ .name = "MEMFAULTENA", .desc = "MemManage fault enable", .lsb = 16, .width = 1 },
                    .{ .name = "BUSFAULTENA", .desc = "BusFault enable", .lsb = 17, .width = 1 },
                    .{ .name = "USGFAULTENA", .desc = "UsageFault enable", .lsb = 18, .width = 1 },
                },
            },
            .{
                .name = "CFSR",
                .desc = "Configurable Fault Status Register",
                .offset = 0x28,
                .fields = &.{
                    .{ .name = "MMFSR", .desc = "MemManage fault status", .lsb = 0, .width = 8 },
                    .{ .name = "BFSR", .desc = "BusFault status", .lsb = 8, .width = 8 },
                    .{ .name = "UFSR", .desc = "UsageFault status", .lsb = 16, .width = 16 },
                },
            },
            .{
                .name = "HFSR",
                .desc = "HardFault Status Register",
                .offset = 0x2C,
                .fields = &.{
                    .{ .name = "VECTTBL", .desc = "Vector table read HardFault", .lsb = 1, .width = 1 },
                    .{ .name = "FORCED", .desc = "Forced HardFault", .lsb = 30, .width = 1 },
                    .{ .name = "DEBUGEVT", .desc = "Debug event HardFault", .lsb = 31, .width = 1 },
                },
            },
        },
    },
    .{
        .name = "SysTick",
        .group = "Cortex-M4",
        .desc = "24-bit System Timer",
        .base_addr = 0xE000_E010,
        .regs = &.{
            .{
                .name = "CTRL",
                .desc = "SysTick Control and Status",
                .offset = 0x00,
                .fields = &.{
                    .{ .name = "ENABLE", .desc = "Counter enable", .lsb = 0, .width = 1 },
                    .{ .name = "TICKINT", .desc = "SysTick exception request enable", .lsb = 1, .width = 1 },
                    .{ .name = "CLKSOURCE", .desc = "Clock source (1=processor)", .lsb = 2, .width = 1 },
                    .{ .name = "COUNTFLAG", .desc = "Counted to zero since last read", .lsb = 16, .width = 1 },
                },
            },
            .{
                .name = "LOAD",
                .desc = "SysTick Reload Value",
                .offset = 0x04,
                .fields = &.{
                    .{ .name = "RELOAD", .desc = "24-bit reload value", .lsb = 0, .width = 24 },
                },
            },
            .{
                .name = "VAL",
                .desc = "SysTick Current Value",
                .offset = 0x08,
                .fields = &.{
                    .{ .name = "CURRENT", .desc = "24-bit current counter value", .lsb = 0, .width = 24 },
                },
            },
            .{
                .name = "CALIB",
                .desc = "SysTick Calibration Value",
                .offset = 0x0C,
                .fields = &.{
                    .{ .name = "TENMS", .desc = "10ms reload calibration", .lsb = 0, .width = 24 },
                    .{ .name = "SKEW", .desc = "TENMS value exact flag", .lsb = 30, .width = 1 },
                    .{ .name = "NOREF", .desc = "No reference clock flag", .lsb = 31, .width = 1 },
                },
            },
        },
    },
    .{
        .name = "GPIOD",
        .group = "GPIO",
        .desc = "General-purpose I/Os Port D",
        .base_addr = 0x4002_0C00,
        .regs = &.{
            .{
                .name = "MODER",
                .desc = "GPIO port mode register",
                .offset = 0x00,
                .fields = &.{
                    .{ .name = "MODER12", .desc = "Port D pin 12 mode (Green LED)", .lsb = 24, .width = 2 },
                    .{ .name = "MODER13", .desc = "Port D pin 13 mode (Orange LED)", .lsb = 26, .width = 2 },
                    .{ .name = "MODER14", .desc = "Port D pin 14 mode (Red LED)", .lsb = 28, .width = 2 },
                    .{ .name = "MODER15", .desc = "Port D pin 15 mode (Blue LED)", .lsb = 30, .width = 2 },
                },
            },
            .{
                .name = "IDR",
                .desc = "GPIO port input data register",
                .offset = 0x10,
                .fields = &.{
                    .{ .name = "IDR0", .desc = "Pin 0 input data", .lsb = 0, .width = 1 },
                    .{ .name = "IDR12", .desc = "Pin 12 input data", .lsb = 12, .width = 1 },
                    .{ .name = "IDR13", .desc = "Pin 13 input data", .lsb = 13, .width = 1 },
                    .{ .name = "IDR14", .desc = "Pin 14 input data", .lsb = 14, .width = 1 },
                    .{ .name = "IDR15", .desc = "Pin 15 input data", .lsb = 15, .width = 1 },
                },
            },
            .{
                .name = "ODR",
                .desc = "GPIO port output data register",
                .offset = 0x14,
                .fields = &.{
                    .{ .name = "ODR12", .desc = "Pin 12 output data", .lsb = 12, .width = 1 },
                    .{ .name = "ODR13", .desc = "Pin 13 output data", .lsb = 13, .width = 1 },
                    .{ .name = "ODR14", .desc = "Pin 14 output data", .lsb = 14, .width = 1 },
                    .{ .name = "ODR15", .desc = "Pin 15 output data", .lsb = 15, .width = 1 },
                },
            },
            .{
                .name = "BSRR",
                .desc = "GPIO port bit set/reset register",
                .offset = 0x18,
                .fields = &.{
                    .{ .name = "BS12", .desc = "Set pin 12", .lsb = 12, .width = 1 },
                    .{ .name = "BS13", .desc = "Set pin 13", .lsb = 13, .width = 1 },
                    .{ .name = "BR12", .desc = "Reset pin 12", .lsb = 28, .width = 1 },
                    .{ .name = "BR13", .desc = "Reset pin 13", .lsb = 29, .width = 1 },
                },
            },
        },
    },
    .{
        .name = "USART1",
        .group = "USART",
        .desc = "Universal sync/async receiver transmitter 1",
        .base_addr = 0x4001_1000,
        .regs = &.{
            .{
                .name = "SR",
                .desc = "USART Status Register",
                .offset = 0x00,
                .reset_val = 0x0000_00C0,
                .fields = &.{
                    .{ .name = "PE", .desc = "Parity error", .lsb = 0, .width = 1 },
                    .{ .name = "FE", .desc = "Framing error", .lsb = 1, .width = 1 },
                    .{ .name = "ORE", .desc = "Overrun error", .lsb = 3, .width = 1 },
                    .{ .name = "IDLE", .desc = "IDLE line detected", .lsb = 4, .width = 1 },
                    .{ .name = "RXNE", .desc = "Read data register not empty", .lsb = 5, .width = 1 },
                    .{ .name = "TC", .desc = "Transmission complete", .lsb = 6, .width = 1 },
                    .{ .name = "TXE", .desc = "Transmit data register empty", .lsb = 7, .width = 1 },
                },
            },
            .{
                .name = "DR",
                .desc = "USART Data Register",
                .offset = 0x04,
                .fields = &.{
                    .{ .name = "DR", .desc = "Transmit/Receive data byte", .lsb = 0, .width = 9 },
                },
            },
            .{
                .name = "BRR",
                .desc = "USART Baud Rate Register",
                .offset = 0x08,
                .fields = &.{
                    .{ .name = "DIV_Fraction", .desc = "Fraction of USARTDIV", .lsb = 0, .width = 4 },
                    .{ .name = "DIV_Mantissa", .desc = "Mantissa of USARTDIV", .lsb = 4, .width = 12 },
                },
            },
            .{
                .name = "CR1",
                .desc = "USART Control Register 1",
                .offset = 0x0C,
                .fields = &.{
                    .{ .name = "RE", .desc = "Receiver enable", .lsb = 2, .width = 1 },
                    .{ .name = "TE", .desc = "Transmitter enable", .lsb = 3, .width = 1 },
                    .{ .name = "RXNEIE", .desc = "RXNE interrupt enable", .lsb = 5, .width = 1 },
                    .{ .name = "TXEIE", .desc = "TXE interrupt enable", .lsb = 7, .width = 1 },
                    .{ .name = "UE", .desc = "USART enable", .lsb = 13, .width = 1 },
                },
            },
        },
    },
    .{
        .name = "SPI1",
        .group = "SPI",
        .desc = "Serial Peripheral Interface 1",
        .base_addr = 0x4001_3000,
        .regs = &.{
            .{
                .name = "CR1",
                .desc = "SPI Control Register 1",
                .offset = 0x00,
                .fields = &.{
                    .{ .name = "CPHA", .desc = "Clock phase", .lsb = 0, .width = 1 },
                    .{ .name = "CPOL", .desc = "Clock polarity", .lsb = 1, .width = 1 },
                    .{ .name = "MSTR", .desc = "Master selection", .lsb = 2, .width = 1 },
                    .{ .name = "BR", .desc = "Baud rate prescaler", .lsb = 3, .width = 3 },
                    .{ .name = "SPE", .desc = "SPI enable", .lsb = 6, .width = 1 },
                    .{ .name = "SSM", .desc = "Software slave management", .lsb = 9, .width = 1 },
                    .{ .name = "DFF", .desc = "Data frame format (0=8b,1=16b)", .lsb = 11, .width = 1 },
                },
            },
            .{
                .name = "CR2",
                .desc = "SPI Control Register 2",
                .offset = 0x04,
                .fields = &.{
                    .{ .name = "RXDMAEN", .desc = "Rx buffer DMA enable", .lsb = 0, .width = 1 },
                    .{ .name = "TXDMAEN", .desc = "Tx buffer DMA enable", .lsb = 1, .width = 1 },
                    .{ .name = "SSOE", .desc = "SS output enable", .lsb = 2, .width = 1 },
                    .{ .name = "ERRIE", .desc = "Error interrupt enable", .lsb = 5, .width = 1 },
                    .{ .name = "RXNEIE", .desc = "RX buffer not empty IE", .lsb = 6, .width = 1 },
                    .{ .name = "TXEIE", .desc = "TX buffer empty IE", .lsb = 7, .width = 1 },
                },
            },
            .{
                .name = "SR",
                .desc = "SPI Status Register",
                .offset = 0x08,
                .reset_val = 0x0000_0002,
                .fields = &.{
                    .{ .name = "RXNE", .desc = "Receive buffer not empty", .lsb = 0, .width = 1 },
                    .{ .name = "TXE", .desc = "Transmit buffer empty", .lsb = 1, .width = 1 },
                    .{ .name = "OVR", .desc = "Overrun flag", .lsb = 6, .width = 1 },
                    .{ .name = "BSY", .desc = "Busy flag", .lsb = 7, .width = 1 },
                },
            },
            .{
                .name = "DR",
                .desc = "SPI Data Register",
                .offset = 0x0C,
                .fields = &.{
                    .{ .name = "DR", .desc = "Data register", .lsb = 0, .width = 16 },
                },
            },
        },
    },
};

const RP2040_PRESET = [_]PresetPeriphSpec{
    .{
        .name = "SIO",
        .group = "GPIO",
        .desc = "Single-cycle IO block",
        .base_addr = 0xD000_0000,
        .regs = &.{
            .{
                .name = "CPUID",
                .desc = "Processor core identifier (0 or 1)",
                .offset = 0x000,
                .fields = &.{
                    .{ .name = "CPUID", .desc = "Core ID", .lsb = 0, .width = 32 },
                },
            },
            .{
                .name = "GPIO_IN",
                .desc = "Input value for GPIO pins",
                .offset = 0x004,
                .fields = &.{
                    .{ .name = "GPIO_IN", .desc = "GPIO 0..29 input state", .lsb = 0, .width = 30 },
                },
            },
            .{
                .name = "GPIO_OUT",
                .desc = "GPIO output value",
                .offset = 0x010,
                .fields = &.{
                    .{ .name = "GPIO_OUT", .desc = "GPIO 0..29 output level", .lsb = 0, .width = 30 },
                },
            },
            .{
                .name = "GPIO_OE",
                .desc = "GPIO output enable",
                .offset = 0x020,
                .fields = &.{
                    .{ .name = "GPIO_OE", .desc = "GPIO 0..29 direction", .lsb = 0, .width = 30 },
                },
            },
        },
    },
    .{
        .name = "UART0",
        .group = "UART",
        .desc = "PL011 UART0 Controller",
        .base_addr = 0x4003_4000,
        .regs = &.{
            .{
                .name = "UARTDR",
                .desc = "Data Register",
                .offset = 0x000,
                .fields = &.{
                    .{ .name = "DATA", .desc = "Receive/Transmit data", .lsb = 0, .width = 8 },
                    .{ .name = "FE", .desc = "Framing error", .lsb = 8, .width = 1 },
                    .{ .name = "PE", .desc = "Parity error", .lsb = 9, .width = 1 },
                    .{ .name = "OE", .desc = "Overrun error", .lsb = 11, .width = 1 },
                },
            },
            .{
                .name = "UARTFR",
                .desc = "Flag Register",
                .offset = 0x018,
                .reset_val = 0x0000_0090,
                .fields = &.{
                    .{ .name = "CTS", .desc = "Clear to send", .lsb = 0, .width = 1 },
                    .{ .name = "BUSY", .desc = "UART busy", .lsb = 3, .width = 1 },
                    .{ .name = "RXFE", .desc = "Receive FIFO empty", .lsb = 4, .width = 1 },
                    .{ .name = "TXFF", .desc = "Transmit FIFO full", .lsb = 5, .width = 1 },
                    .{ .name = "RXFF", .desc = "Receive FIFO full", .lsb = 6, .width = 1 },
                    .{ .name = "TXFE", .desc = "Transmit FIFO empty", .lsb = 7, .width = 1 },
                },
            },
            .{
                .name = "UARTCR",
                .desc = "Control Register",
                .offset = 0x030,
                .reset_val = 0x0000_0300,
                .fields = &.{
                    .{ .name = "UARTEN", .desc = "UART enable", .lsb = 0, .width = 1 },
                    .{ .name = "LBE", .desc = "Loopback enable", .lsb = 7, .width = 1 },
                    .{ .name = "TXE", .desc = "Transmit enable", .lsb = 8, .width = 1 },
                    .{ .name = "RXE", .desc = "Receive enable", .lsb = 9, .width = 1 },
                },
            },
        },
    },
    .{
        .name = "WATCHDOG",
        .group = "Timer",
        .desc = "RP2040 Watchdog Timer",
        .base_addr = 0x4005_8000,
        .regs = &.{
            .{
                .name = "CTRL",
                .desc = "Watchdog Control",
                .offset = 0x00,
                .reset_val = 0x0700_0000,
                .fields = &.{
                    .{ .name = "TIME", .desc = "Remaining us ticks x2", .lsb = 0, .width = 24 },
                    .{ .name = "PAUSE_JTAG", .desc = "Pause on JTAG debug", .lsb = 24, .width = 1 },
                    .{ .name = "PAUSE_DBG0", .desc = "Pause when core 0 halted", .lsb = 25, .width = 1 },
                    .{ .name = "PAUSE_DBG1", .desc = "Pause when core 1 halted", .lsb = 26, .width = 1 },
                    .{ .name = "ENABLE", .desc = "Watchdog enable", .lsb = 30, .width = 1 },
                    .{ .name = "TRIGGER", .desc = "Trigger watchdog reset", .lsb = 31, .width = 1 },
                },
            },
            .{
                .name = "LOAD",
                .desc = "Load Watchdog Counter",
                .offset = 0x04,
                .fields = &.{
                    .{ .name = "LOAD", .desc = "Reload tick count", .lsb = 0, .width = 24 },
                },
            },
            .{
                .name = "REASON",
                .desc = "Logs the reason for last reset",
                .offset = 0x08,
                .fields = &.{
                    .{ .name = "TIMER", .desc = "Watchdog timer expired", .lsb = 0, .width = 1 },
                    .{ .name = "FORCE", .desc = "Forced reset via CTRL", .lsb = 1, .width = 1 },
                },
            },
            .{
                .name = "TICK",
                .desc = "Tick generator control",
                .offset = 0x2C,
                .reset_val = 0x0000_0200,
                .fields = &.{
                    .{ .name = "CYCLES", .desc = "Clock cycles per us tick", .lsb = 0, .width = 9 },
                    .{ .name = "ENABLE", .desc = "Start tick generator", .lsb = 9, .width = 1 },
                    .{ .name = "RUNNING", .desc = "Tick generator running", .lsb = 10, .width = 1 },
                },
            },
        },
    },
};

const RISCV_MACHINE_PRESET = [_]PresetPeriphSpec{
    .{
        .name = "CLINT",
        .group = "Interrupt",
        .desc = "Core-Local Interruptor",
        .base_addr = 0x0200_0000,
        .regs = &.{
            .{
                .name = "MSIP",
                .desc = "Hart 0 machine software interrupt",
                .offset = 0x0000,
                .fields = &.{
                    .{ .name = "MSIP", .desc = "Software interrupt pending", .lsb = 0, .width = 1 },
                },
            },
            .{
                .name = "MTIMECMP_LO",
                .desc = "Timer compare low 32 bits",
                .offset = 0x4000,
                .reset_val = 0xFFFF_FFFF,
                .fields = &.{
                    .{ .name = "MTIMECMP_LO", .desc = "Low word of mtimecmp", .lsb = 0, .width = 32 },
                },
            },
            .{
                .name = "MTIMECMP_HI",
                .desc = "Timer compare high 32 bits",
                .offset = 0x4004,
                .reset_val = 0xFFFF_FFFF,
                .fields = &.{
                    .{ .name = "MTIMECMP_HI", .desc = "High word of mtimecmp", .lsb = 0, .width = 32 },
                },
            },
            .{
                .name = "MTIME_LO",
                .desc = "Real-time counter low 32 bits",
                .offset = 0xBFF8,
                .fields = &.{
                    .{ .name = "MTIME_LO", .desc = "Low word of mtime", .lsb = 0, .width = 32 },
                },
            },
            .{
                .name = "MTIME_HI",
                .desc = "Real-time counter high 32 bits",
                .offset = 0xBFFC,
                .fields = &.{
                    .{ .name = "MTIME_HI", .desc = "High word of mtime", .lsb = 0, .width = 32 },
                },
            },
        },
    },
    .{
        .name = "PLIC",
        .group = "Interrupt",
        .desc = "Platform-Level Interrupt Controller",
        .base_addr = 0x0C00_0000,
        .regs = &.{
            .{
                .name = "PRIORITY_1",
                .desc = "Interrupt source 1 priority",
                .offset = 0x0004,
                .fields = &.{
                    .{ .name = "PRIORITY", .desc = "Priority level (0..7)", .lsb = 0, .width = 3 },
                },
            },
            .{
                .name = "PENDING_0",
                .desc = "Interrupt pending bits [31:0]",
                .offset = 0x1000,
                .fields = &.{
                    .{ .name = "PENDING", .desc = "Pending bitmap", .lsb = 0, .width = 32 },
                },
            },
            .{
                .name = "ENABLE_M0",
                .desc = "Hart 0 M-mode enable [31:0]",
                .offset = 0x2000,
                .fields = &.{
                    .{ .name = "ENABLE", .desc = "Enable bitmap", .lsb = 0, .width = 32 },
                },
            },
            .{
                .name = "THRESHOLD_M0",
                .desc = "Hart 0 M-mode priority threshold",
                .offset = 0x0020_0000,
                .fields = &.{
                    .{ .name = "THRESHOLD", .desc = "Minimum priority", .lsb = 0, .width = 3 },
                },
            },
            .{
                .name = "CLAIM_M0",
                .desc = "Hart 0 M-mode claim/complete",
                .offset = 0x0020_0004,
                .fields = &.{
                    .{ .name = "CLAIM_ID", .desc = "Active external IRQ ID", .lsb = 0, .width = 10 },
                },
            },
        },
    },
    .{
        .name = "UART0",
        .group = "UART",
        .desc = "16550A NS16550 Serial UART",
        .base_addr = 0x1000_0000,
        .regs = &.{
            .{
                .name = "RBR_THR",
                .desc = "Receive Buffer / Transmit Holding",
                .offset = 0x00,
                .size_bits = 8,
                .fields = &.{
                    .{ .name = "DATA", .desc = "8-bit serial byte", .lsb = 0, .width = 8 },
                },
            },
            .{
                .name = "IER",
                .desc = "Interrupt Enable Register",
                .offset = 0x01,
                .size_bits = 8,
                .fields = &.{
                    .{ .name = "ERBFI", .desc = "Received data available IE", .lsb = 0, .width = 1 },
                    .{ .name = "ETBEI", .desc = "TX holding register empty IE", .lsb = 1, .width = 1 },
                    .{ .name = "ELSI", .desc = "Receiver line status IE", .lsb = 2, .width = 1 },
                },
            },
            .{
                .name = "LCR",
                .desc = "Line Control Register",
                .offset = 0x03,
                .size_bits = 8,
                .fields = &.{
                    .{ .name = "WLS", .desc = "Word length select (3=8N1)", .lsb = 0, .width = 2 },
                    .{ .name = "STB", .desc = "Stop bits", .lsb = 2, .width = 1 },
                    .{ .name = "PEN", .desc = "Parity enable", .lsb = 3, .width = 1 },
                    .{ .name = "DLAB", .desc = "Divisor latch access bit", .lsb = 7, .width = 1 },
                },
            },
            .{
                .name = "LSR",
                .desc = "Line Status Register",
                .offset = 0x05,
                .size_bits = 8,
                .reset_val = 0x0000_0060,
                .fields = &.{
                    .{ .name = "DR", .desc = "Data ready", .lsb = 0, .width = 1 },
                    .{ .name = "OE", .desc = "Overrun error", .lsb = 1, .width = 1 },
                    .{ .name = "THRE", .desc = "Transmitter holding empty", .lsb = 5, .width = 1 },
                    .{ .name = "TEMT", .desc = "Transmitter empty", .lsb = 6, .width = 1 },
                },
            },
        },
    },
};

pub fn loadPreset(preset: SvdPreset, out: *SvdCatalog) void {
    switch (preset) {
        .stm32f4_cortex_m => populatePresetCatalog(out, &STM32F4_PRESET),
        .rp2040_cortex_m0p => populatePresetCatalog(out, &RP2040_PRESET),
        .riscv_machine => populatePresetCatalog(out, &RISCV_MACHINE_PRESET),
    }
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn selectPresetForDevice(device_name: []const u8, svd_path: []const u8) ?SvdPreset {
    const inputs = [_][]const u8{ device_name, svd_path };
    for (inputs) |s| {
        if (s.len == 0) continue;
        if (containsIgnoreCase(s, "rp2040") or
            containsIgnoreCase(s, "pico") or
            containsIgnoreCase(s, "cortex-m0"))
        {
            return .rp2040_cortex_m0p;
        }
        if (containsIgnoreCase(s, "riscv") or
            containsIgnoreCase(s, "rv32") or
            containsIgnoreCase(s, "rv64") or
            containsIgnoreCase(s, "fe310") or
            containsIgnoreCase(s, "esp32c") or
            containsIgnoreCase(s, "hifive"))
        {
            return .riscv_machine;
        }
        if (containsIgnoreCase(s, "stm32") or
            containsIgnoreCase(s, "cortex-m") or
            containsIgnoreCase(s, "nrf52") or
            containsIgnoreCase(s, "tm4c") or
            containsIgnoreCase(s, "samd"))
        {
            return .stm32f4_cortex_m;
        }
    }
    return null;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "parseSvdXml parses peripherals, nested registers, derivedFrom, bitRange, lsb/msb, and entities" {
    const sample_svd =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<device schemaVersion="1.1">
        \\  <name>STM32F407</name>
        \\  <peripherals>
        \\    <!-- Primary GPIO Port -->
        \\    <peripheral>
        \\      <name>GPIOD</name>
        \\      <groupName>GPIO</groupName>
        \\      <description>General-purpose I/Os &amp; LEDs</description>
        \\      <baseAddress>0x40020C00</baseAddress>
        \\      <interrupt>
        \\        <name>EXTI0</name>
        \\        <description>Should NOT overwrite GPIOD description</description>
        \\        <value>6</value>
        \\      </interrupt>
        \\      <registers>
        \\        <register>
        \\          <name>MODER</name>
        \\          <description>Port mode register</description>
        \\          <addressOffset>0x00</addressOffset>
        \\          <size>0x20</size>
        \\          <resetValue>0x00000000</resetValue>
        \\          <fields>
        \\            <field>
        \\              <name>MODER12</name>
        \\              <description>Pin 12 mode</description>
        \\              <bitOffset>24</bitOffset>
        \\              <bitWidth>2</bitWidth>
        \\              <enumeratedValues>
        \\                <enumeratedValue>
        \\                  <name>Output</name>
        \\                  <description>Should NOT overwrite field desc</description>
        \\                  <value>1</value>
        \\                </enumeratedValue>
        \\              </enumeratedValues>
        \\            </field>
        \\            <field>
        \\              <name>MODER13</name>
        \\              <description>Pin 13 mode</description>
        \\              <bitRange>[27:26]</bitRange>
        \\            </field>
        \\            <field>
        \\              <name>MODER14</name>
        \\              <description>Pin 14 mode</description>
        \\              <lsb>28</lsb>
        \\              <msb>29</msb>
        \\            </field>
        \\          </fields>
        \\        </register>
        \\        <register>
        \\          <name>ODR</name>
        \\          <description>Output data</description>
        \\          <addressOffset>20</addressOffset>
        \\          <size>32</size>
        \\          <resetValue>#0000</resetValue>
        \\          <fields>
        \\            <field>
        \\              <name>ODR12</name>
        \\              <bitOffset>12</bitOffset>
        \\            </field>
        \\          </fields>
        \\        </register>
        \\      </registers>
        \\    </peripheral>
        \\    <peripheral derivedFrom="GPIOD">
        \\      <name>GPIOE</name>
        \\      <baseAddress>0x40021000</baseAddress>
        \\    </peripheral>
        \\  </peripherals>
        \\</device>
    ;

    var cat = SvdCatalog{};
    parseSvdXml(sample_svd, &cat);

    try std.testing.expectEqual(@as(u16, 2), cat.peripheral_count);

    // GPIOD checks (ensuring <interrupt> did not overwrite <name>/<description>)
    const gpiod = &cat.peripherals[0];
    try std.testing.expectEqualStrings("GPIOD", gpiod.name.slice());
    try std.testing.expectEqualStrings("GPIO", gpiod.group.slice());
    try std.testing.expectEqualStrings("General-purpose I/Os & LEDs", gpiod.desc.slice());
    try std.testing.expectEqual(@as(u32, 0x40020C00), gpiod.base_addr);
    try std.testing.expectEqual(@as(u16, 2), gpiod.reg_count);

    const moder_idx = cat.findRegister(0, "MODER").?;
    const moder = &cat.registers[moder_idx];
    try std.testing.expectEqual(@as(u8, 32), moder.size_bits);
    try std.testing.expectEqual(@as(u16, 3), moder.field_count);

    const f0 = &cat.fields[moder.field_start + 0];
    try std.testing.expectEqualStrings("MODER12", f0.name.slice());
    try std.testing.expectEqualStrings("Pin 12 mode", f0.desc.slice());
    try std.testing.expectEqual(@as(u8, 24), f0.lsb);
    try std.testing.expectEqual(@as(u8, 2), f0.width);

    const f1 = &cat.fields[moder.field_start + 1];
    try std.testing.expectEqualStrings("MODER13", f1.name.slice());
    try std.testing.expectEqual(@as(u8, 26), f1.lsb);
    try std.testing.expectEqual(@as(u8, 2), f1.width);

    const f2 = &cat.fields[moder.field_start + 2];
    try std.testing.expectEqualStrings("MODER14", f2.name.slice());
    try std.testing.expectEqual(@as(u8, 28), f2.lsb);
    try std.testing.expectEqual(@as(u8, 2), f2.width);

    // ODR single-bit field default width=1 and decimal addressOffset=20
    const odr_idx = cat.findRegister(0, "ODR").?;
    try std.testing.expectEqual(@as(u32, 20), cat.registers[odr_idx].offset);
    try std.testing.expectEqual(@as(u8, 1), cat.fields[cat.registers[odr_idx].field_start].width);

    // GPIOE derivedFrom="GPIOD" inherits group, desc, registers, and fields
    const gpioe = &cat.peripherals[1];
    try std.testing.expectEqualStrings("GPIOE", gpioe.name.slice());
    try std.testing.expectEqualStrings("GPIO", gpioe.group.slice());
    try std.testing.expectEqual(@as(u32, 0x40021000), gpioe.base_addr);
    try std.testing.expectEqual(@as(u16, 2), gpioe.reg_count);

    const gpioe_moder_idx = cat.findRegister(1, "MODER").?;
    try std.testing.expectEqual(@as(u32, 0x40021000), cat.registerAbsAddr(gpioe_moder_idx));
    try std.testing.expectEqual(@as(u16, 3), cat.registers[gpioe_moder_idx].field_count);
}

test "bitfield extraction, formatting, and live SVD register value updates" {
    try std.testing.expectEqual(@as(u32, 0b10), extractField(0x0200_0000, 24, 2));
    try std.testing.expectEqual(@as(u32, 1), extractField(0x0000_00C0, 7, 1));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), extractField(0x1234_5678, 0, 32));
    try std.testing.expectEqual(@as(u32, 0), extractField(0xFFFF_FFFF, 32, 4));
    try std.testing.expectEqual(@as(u32, 0), extractField(0xFFFF_FFFF, 4, 0));

    var cat = SvdCatalog{};
    loadPreset(.stm32f4_cortex_m, &cat);
    try std.testing.expectEqual(@as(u16, 5), cat.peripheral_count);
    try std.testing.expect(cat.findPeripheral("SCB") != null);
    try std.testing.expect(cat.findPeripheral("SysTick") != null);
    try std.testing.expect(cat.findPeripheral("GPIOD") != null);
    try std.testing.expect(cat.findPeripheral("USART1") != null);
    try std.testing.expect(cat.findPeripheral("SPI1") != null);

    // Update USART1->SR (0x40011000 + 0x00)
    const usart_idx = cat.findPeripheral("USART1").?;
    const sr_idx = cat.findRegister(usart_idx, "SR").?;
    try std.testing.expectEqual(@as(u32, 0x4001_1000), cat.registerAbsAddr(sr_idx));

    try std.testing.expect(updateRegisterValue(&cat, 0x4001_1000, 0x0000_00E0));
    try std.testing.expect(cat.registers[sr_idx].has_live_val);
    try std.testing.expect(!cat.registers[sr_idx].dirty);
    try std.testing.expectEqual(@as(u32, 0x0000_00E0), cat.registers[sr_idx].current_val);

    // Second update with changed value marks dirty = true and preserves prev_val
    try std.testing.expect(updateRegisterValue(&cat, 0x4001_1000, 0x0000_00C0));
    try std.testing.expect(cat.registers[sr_idx].dirty);
    try std.testing.expectEqual(@as(u32, 0x0000_00E0), cat.registers[sr_idx].prev_val);
    try std.testing.expectEqual(@as(u32, 0x0000_00C0), cat.registers[sr_idx].current_val);

    // Unknown address returns false
    try std.testing.expect(!updateRegisterValue(&cat, 0xDEAD_BEEF, 0));

    // Format field values
    var out: [48]u8 = undefined;
    const f1 = SvdField{ .name = FixedString(24).init("TXE"), .lsb = 7, .width = 1 };
    try std.testing.expectEqualStrings("1", formatFieldValue(f1, 0x0000_00C0, &out));

    const f_multi = SvdField{ .name = FixedString(24).init("PARTNO"), .lsb = 4, .width = 12 };
    try std.testing.expectEqualStrings("0xC24 (3108)", formatFieldValue(f_multi, 0x410F_C241, &out));
}

test "RP2040, RISC-V presets and selectPresetForDevice matching" {
    var cat = SvdCatalog{};

    loadPreset(.rp2040_cortex_m0p, &cat);
    try std.testing.expectEqual(@as(u16, 3), cat.peripheral_count);
    try std.testing.expect(cat.findPeripheral("SIO") != null);
    try std.testing.expect(cat.findPeripheral("UART0") != null);
    try std.testing.expect(cat.findPeripheral("WATCHDOG") != null);

    loadPreset(.riscv_machine, &cat);
    try std.testing.expectEqual(@as(u16, 3), cat.peripheral_count);
    try std.testing.expect(cat.findPeripheral("CLINT") != null);
    try std.testing.expect(cat.findPeripheral("PLIC") != null);
    try std.testing.expect(cat.findPeripheral("UART0") != null);

    try std.testing.expectEqual(@as(?SvdPreset, .stm32f4_cortex_m), selectPresetForDevice("STM32F407VG", ""));
    try std.testing.expectEqual(@as(?SvdPreset, .rp2040_cortex_m0p), selectPresetForDevice("RP2040", ""));
    try std.testing.expectEqual(@as(?SvdPreset, .riscv_machine), selectPresetForDevice("", "vendor/riscv_virt.svd"));
    try std.testing.expectEqual(@as(?SvdPreset, null), selectPresetForDevice("x86_64", "local.json"));

    // Verify <cluster> inside <registers> and SvdCatalog compact size
    const cluster_svd =
        \\<device><peripherals><peripheral>
        \\  <name>DMA1</name><baseAddress>0x40026000</baseAddress>
        \\  <registers><cluster><name>CH0</name>
        \\    <register><name>CR</name><addressOffset>0x10</addressOffset><size>32</size><resetValue>0x0</resetValue>
        \\      <fields><field><name>EN</name><bitOffset>0</bitOffset><bitWidth>1</bitWidth></field></fields>
        \\    </register>
        \\  </cluster></registers>
        \\</peripheral></peripherals></device>
    ;
    parseSvdXml(cluster_svd, &cat);
    try std.testing.expectEqual(@as(u16, 1), cat.peripheral_count);
    try std.testing.expectEqual(@as(u16, 1), cat.register_count);
    try std.testing.expectEqualStrings("CR", cat.registers[0].name.slice());
    try std.testing.expectEqual(@as(u32, 0x4002_6010), cat.registerAbsAddr(0));
    try std.testing.expect(@sizeOf(SvdCatalog) <= 44 * 1024);
}
