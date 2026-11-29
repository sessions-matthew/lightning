//! Go-to-Definition resolver for Zig (`@import`, `build.zig` modules, re-exports,
//! typed receivers, locals, workspace symbols) and C/C++ (`#include`, multiline
//! `typedef struct`, `ptr->field`/`Class::method`, locals, `.h` ↔ `.c` toggle).

const std = @import("std");
const ui = @import("ui");
const platform = @import("platform");
const state_mod = @import("state.zig");
const EditorState = state_mod.EditorState;
const CodeLanguage = ui.CodeLanguage;

const MAX_SCAN_FILE_BYTES: usize = 1024 * 1024;
const MAX_CHAIN_PARTS: usize = 6;
const MAX_REEXPORT_HOPS: usize = 8;

const ScanBudget = struct {
    deadline_ns: u64,
    disk_reads_left: usize = 96,

    fn initDefault() ScanBudget {
        return .{
            .deadline_ns = platform.profiler.nowNs() +| (120 * std.time.ns_per_ms),
        };
    }

    fn exhausted(self: *const ScanBudget) bool {
        return platform.profiler.nowNs() >= self.deadline_ns;
    }
};

pub const TargetRef = struct {
    file_idx: ?usize = null,
    disk_path_buf: [512]u8 = @splat(0),
    disk_path_len: usize = 0,

    pub fn fromFileIdx(idx: usize) TargetRef {
        return .{ .file_idx = idx };
    }

    pub fn fromDiskPath(path: []const u8) TargetRef {
        var r = TargetRef{};
        const n = @min(path.len, r.disk_path_buf.len - 1);
        if (n > 0) @memcpy(r.disk_path_buf[0..n], path[0..n]);
        r.disk_path_buf[n] = 0;
        r.disk_path_len = n;
        return r;
    }

    pub fn diskPath(self: *const TargetRef) []const u8 {
        return self.disk_path_buf[0..self.disk_path_len];
    }

    pub fn sameAs(self: *const TargetRef, other: *const TargetRef, state: *const EditorState) bool {
        if (self.file_idx != null and other.file_idx != null) {
            return self.file_idx.? == other.file_idx.?;
        }
        const a_path = if (self.file_idx) |fi| state.workspaceFiles()[fi].path else self.diskPath();
        const b_path = if (other.file_idx) |fi| state.workspaceFiles()[fi].path else other.diskPath();
        return a_path.len > 0 and std.mem.eql(u8, a_path, b_path);
    }
};

pub const DefinitionLocation = struct {
    target: TargetRef = .{},
    line_1based: u32 = 1,
    col_1based: u32 = 1,
    is_prototype: bool = false,
    score: i32 = 0,
    kind_label: []const u8 = "definition",
};

const QueryKind = enum {
    include_path,
    import_path,
    symbol,
};

const MemberSep = enum {
    none,
    dot,
    arrow,
    scope,
};

const CursorQuery = struct {
    kind: QueryKind,
    text: []const u8,
    chain: [MAX_CHAIN_PARTS][]const u8 = @splat(""),
    chain_len: usize = 0,
    sep: MemberSep = .none,
    line_1based: u32 = 1,
    col_1based: u32 = 1,
    cursor_byte: usize = 0,
    line_slice: []const u8 = "",
};

fn isIdentByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

fn isCKeyword(tok: []const u8) bool {
    const kws = [_][]const u8{
        "auto",     "break",    "case",    "char",     "const",    "continue", "default", "do",
        "double",   "else",     "enum",    "extern",   "float",    "for",      "goto",    "if",
        "inline",   "int",      "long",    "register", "restrict", "return",   "short",   "signed",
        "sizeof",   "static",   "struct",  "switch",   "typedef",  "union",    "unsigned", "void",
        "volatile", "while",    "bool",    "true",     "false",    "NULL",     "nullptr", "class",
        "namespace", "public",  "private", "protected", "virtual", "override", "using",   "template",
        "typename", "new",      "delete",  "try",      "catch",    "throw",    "constexpr",
    };
    for (kws) |kw| {
        if (std.mem.eql(u8, tok, kw)) return true;
    }
    return false;
}

fn isZigKeyword(tok: []const u8) bool {
    const kws = [_][]const u8{
        "addrspace", "align",  "allowzero", "and",        "anyframe", "anytype", "asm",      "break",
        "catch",     "comptime", "const",   "continue",   "defer",    "else",    "enum",     "errdefer",
        "error",     "export", "extern",    "fn",         "for",      "if",      "inline",   "linksection",
        "noalias",   "noinline", "nosuspend", "opaque",   "or",       "orelse",  "packed",   "pub",
        "resume",    "return", "struct",    "suspend",    "switch",   "test",    "threadlocal", "try",
        "union",     "unreachable", "var",  "volatile",   "while",    "true",    "false",    "null",
        "undefined", "void",   "bool",      "usize",      "isize",
    };
    for (kws) |kw| {
        if (std.mem.eql(u8, tok, kw)) return true;
    }
    return false;
}

fn lineRangeContaining(src: []const u8, offset: usize) struct { line_idx: usize, start: usize, end: usize } {
    const pos = @min(offset, src.len);
    var line_idx: usize = 0;
    var i: usize = 0;
    var line_start: usize = 0;
    while (i < pos) : (i += 1) {
        if (src[i] == '\n') {
            line_idx += 1;
            line_start = i + 1;
        }
    }
    var line_end = pos;
    while (line_end < src.len and src[line_end] != '\n') : (line_end += 1) {}
    return .{ .line_idx = line_idx, .start = line_start, .end = line_end };
}

fn offsetToLineCol1Based(src: []const u8, offset: usize) struct { line_1based: u32, col_1based: u32 } {
    const pos = @min(offset, src.len);
    var line: u32 = 1;
    var last_nl: usize = 0;
    for (src[0..pos], 0..) |ch, i| {
        if (ch == '\n') {
            line += 1;
            last_nl = i + 1;
        }
    }
    return .{
        .line_1based = line,
        .col_1based = @intCast((pos - last_nl) + 1),
    };
}

/// Extracts what `#include`, `@import`, or symbol/member chain the cursor rests on.
pub fn extractCursorQuery(src: []const u8, cursor_offset: usize, lang: CodeLanguage) ?CursorQuery {
    const lr = lineRangeContaining(src, cursor_offset);
    const line_slice = src[lr.start..lr.end];
    const col = @min(cursor_offset, lr.end) - lr.start;
    const trimmed = std.mem.trimStart(u8, line_slice, " \t");

    // C/C++ #include "..." or <...>
    if ((lang == .cpp or lang == .devicetree) and std.mem.startsWith(u8, trimmed, "#include")) {
        const inc_pos = std.mem.indexOf(u8, line_slice, "#include").? + "#include".len;
        if (std.mem.indexOfAnyPos(u8, line_slice, inc_pos, "\"<")) |q1| {
            const close_ch: u8 = if (line_slice[q1] == '"') '"' else '>';
            if (std.mem.indexOfScalarPos(u8, line_slice, q1 + 1, close_ch)) |q2| {
                if (q2 > q1 + 1) {
                    return .{
                        .kind = .include_path,
                        .text = line_slice[q1 + 1 .. q2],
                        .line_1based = @intCast(lr.line_idx + 1),
                        .col_1based = @intCast(col + 1),
                        .cursor_byte = cursor_offset,
                        .line_slice = line_slice,
                    };
                }
            }
        }
    }

    // Zig @import("..."), @cInclude("..."), @embedFile("...")
    if (lang == .zig) {
        const builtins = [_][]const u8{ "@import(", "@cInclude(", "@embedFile(" };
        for (builtins) |b_pat| {
            var search_from: usize = 0;
            while (std.mem.indexOfPos(u8, line_slice, search_from, b_pat)) |b_idx| {
                if (std.mem.indexOfScalarPos(u8, line_slice, b_idx + b_pat.len, '"')) |q1| {
                    if (std.mem.indexOfScalarPos(u8, line_slice, q1 + 1, '"')) |q2| {
                        const close_p = std.mem.indexOfScalarPos(u8, line_slice, q2 + 1, ')') orelse (q2 + 1);
                        if (col >= b_idx and col <= close_p and q2 > q1 + 1) {
                            return .{
                                .kind = .import_path,
                                .text = line_slice[q1 + 1 .. q2],
                                .line_1based = @intCast(lr.line_idx + 1),
                                .col_1based = @intCast(col + 1),
                                .cursor_byte = cursor_offset,
                                .line_slice = line_slice,
                            };
                        }
                    }
                }
                search_from = b_idx + b_pat.len;
            }
        }
    }

    if (line_slice.len == 0) return null;
    const probe_idx: usize = if (col < line_slice.len and isIdentByte(line_slice[col]))
        col
    else if (col > 0 and isIdentByte(line_slice[col - 1]))
        col - 1
    else
        return null;

    var start = probe_idx;
    while (start > 0 and isIdentByte(line_slice[start - 1])) : (start -= 1) {}
    var end = probe_idx + 1;
    while (end < line_slice.len and isIdentByte(line_slice[end])) : (end += 1) {}
    if (std.ascii.isDigit(line_slice[start])) return null;

    const ident = line_slice[start..end];
    if (lang == .cpp) {
        if (isCKeyword(ident)) return null;
    } else if (lang == .zig) {
        if (isZigKeyword(ident)) return null;
    }

    // Walk backward across `.`, `->`, `::` separators to build qualified chain
    var rev_parts: [MAX_CHAIN_PARTS][]const u8 = undefined;
    var rev_len: usize = 0;
    var immediate_sep: MemberSep = .none;
    var p = start;
    while (rev_len < MAX_CHAIN_PARTS) {
        while (p > 0 and (line_slice[p - 1] == ' ' or line_slice[p - 1] == '\t')) : (p -= 1) {}
        var step_sep: MemberSep = .none;
        var sep_len: usize = 0;
        if (p >= 2 and line_slice[p - 2] == '-' and line_slice[p - 1] == '>') {
            step_sep = .arrow;
            sep_len = 2;
        } else if (p >= 2 and line_slice[p - 2] == ':' and line_slice[p - 1] == ':') {
            step_sep = .scope;
            sep_len = 2;
        } else if (p >= 1 and line_slice[p - 1] == '.') {
            step_sep = .dot;
            sep_len = 1;
        } else {
            break;
        }
        p -= sep_len;
        while (p > 0 and (line_slice[p - 1] == ' ' or line_slice[p - 1] == '\t')) : (p -= 1) {}
        if (p == 0 or !isIdentByte(line_slice[p - 1])) break;
        const tok_end = p;
        while (p > 0 and isIdentByte(line_slice[p - 1])) : (p -= 1) {}
        if (std.ascii.isDigit(line_slice[p])) break;
        if (rev_len == 0) immediate_sep = step_sep;
        rev_parts[rev_len] = line_slice[p..tok_end];
        rev_len += 1;
    }

    var q = CursorQuery{
        .kind = .symbol,
        .text = ident,
        .sep = immediate_sep,
        .line_1based = @intCast(lr.line_idx + 1),
        .col_1based = @intCast(col + 1),
        .cursor_byte = cursor_offset,
        .line_slice = line_slice,
    };
    for (0..rev_len) |i| {
        q.chain[i] = rev_parts[rev_len - 1 - i];
    }
    q.chain_len = rev_len;
    return q;
}

// ============================================================================
// Path Normalization & File Loading Helpers
// ============================================================================

fn dirnameOf(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| {
        return path[0..idx];
    }
    return "";
}

fn joinAndNormalizePath(base_dir: []const u8, rel: []const u8, out: []u8) []const u8 {
    var raw_buf: [768]u8 = undefined;
    const raw: []const u8 = if (platform.fs_util.isAbsolutePath(rel))
        rel
    else if (base_dir.len > 0)
        std.fmt.bufPrint(&raw_buf, "{s}/{s}", .{ base_dir, rel }) catch rel
    else
        rel;

    const is_abs = raw.len > 0 and raw[0] == '/';
    var segs: [48][]const u8 = undefined;
    var seg_count: usize = 0;

    var it = std.mem.splitScalar(u8, raw, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (seg_count > 0 and !std.mem.eql(u8, segs[seg_count - 1], "..")) {
                seg_count -= 1;
            } else if (!is_abs and seg_count < segs.len) {
                segs[seg_count] = seg;
                seg_count += 1;
            }
            continue;
        }
        if (seg_count < segs.len) {
            segs[seg_count] = seg;
            seg_count += 1;
        }
    }

    var pos: usize = 0;
    if (is_abs and pos < out.len) {
        out[pos] = '/';
        pos += 1;
    }
    for (segs[0..seg_count], 0..) |s, idx| {
        if (idx > 0 and pos < out.len) {
            out[pos] = '/';
            pos += 1;
        }
        const cp = @min(s.len, out.len - pos);
        if (cp > 0) @memcpy(out[pos .. pos + cp], s[0..cp]);
        pos += cp;
    }
    return out[0..pos];
}

fn readDiskFileArena(alloc: std.mem.Allocator, ws_root: []const u8, rel_or_abs: []const u8) ?[]const u8 {
    if (rel_or_abs.len == 0 or rel_or_abs.len >= 500) return null;
    var path_z: [512:0]u8 = @splat(0);
    const resolved_z = platform.fs_util.resolvePathInDirZ(ws_root, rel_or_abs, &path_z) orelse return null;
    if (platform.fs_util.isDatalessFileOnDisk(resolved_z.ptr)) return null;

    const raw_sz = platform.fs_util.regularFileSizeOnDisk(resolved_z.ptr) orelse return null;
    if (raw_sz == 0) return null;
    const sz: usize = @min(raw_sz, MAX_SCAN_FILE_BYTES);

    const fp = std.c.fopen(resolved_z.ptr, "rb") orelse return null;
    defer _ = std.c.fclose(fp);
    const buf = alloc.alloc(u8, sz) catch return null;
    const n = std.c.fread(buf.ptr, 1, sz, fp);
    return buf[0..n];
}

fn loadSourceForTarget(state: *const EditorState, alloc: std.mem.Allocator, target: TargetRef) ?[]const u8 {
    const wfs = state.workspaceFiles();
    if (target.file_idx) |fi| {
        if (fi >= wfs.len) return null;
        if (state.buffer_initialized[fi] and (state.loaded_from_disk[fi] or state.buffers[fi].len > 0)) {
            return state.buffers[fi].slice();
        }
        if (readDiskFileArena(alloc, state.workspaceRoot(), wfs[fi].path)) |disk_bytes| {
            return disk_bytes;
        }
        if (wfs[fi].initial_source.len > 0) return wfs[fi].initial_source;
        if (state.buffer_initialized[fi]) return state.buffers[fi].slice();
        return null;
    }
    if (target.disk_path_len > 0) {
        return readDiskFileArena(alloc, state.workspaceRoot(), target.diskPath());
    }
    return null;
}

fn resolveWorkspaceOrDiskTarget(state: *const EditorState, norm_path: []const u8) ?TargetRef {
    if (norm_path.len == 0) return null;
    if (state.findWorkspaceFileIndexByPath(norm_path)) |fi| {
        return TargetRef.fromFileIdx(fi);
    }
    if (norm_path.len < 254 and EditorState.fileExistsInWorkspace(state.workspaceRoot(), norm_path)) {
        return TargetRef.fromDiskPath(norm_path);
    }
    if (platform.fs_util.isAbsolutePath(norm_path) and EditorState.fileExistsOnDisk(norm_path)) {
        return TargetRef.fromDiskPath(norm_path);
    }
    return null;
}

// ============================================================================
// Zig Language Resolver
// ============================================================================

fn resolveZigModuleFromBuildZig(state: *const EditorState, alloc: std.mem.Allocator, mod_name: []const u8) ?TargetRef {
    const build_target = state.findWorkspaceFileIndexByPath("build.zig");
    const build_src: []const u8 = if (build_target) |bi|
        loadSourceForTarget(state, alloc, TargetRef.fromFileIdx(bi)) orelse ""
    else
        readDiskFileArena(alloc, state.workspaceRoot(), "build.zig") orelse "";

    if (build_src.len > 0) {
        var mod_pat_buf: [96]u8 = undefined;
        const mod_pat = std.fmt.bufPrint(&mod_pat_buf, "\"{s}\"", .{mod_name}) catch "";
        if (mod_pat.len > 0) {
            var pos: usize = 0;
            while (std.mem.indexOfPos(u8, build_src, pos, mod_pat)) |hit| {
                const win_end = @min(build_src.len, hit + 320);
                const win = build_src[hit..win_end];
                if (std.mem.indexOf(u8, win, "b.path(\"")) |bp| {
                    const p_start = bp + "b.path(\"".len;
                    if (std.mem.indexOfScalarPos(u8, win, p_start, '"')) |p_end| {
                        const rel = win[p_start..p_end];
                        if (resolveWorkspaceOrDiskTarget(state, rel)) |t| return t;
                    }
                }
                pos = hit + mod_pat.len;
            }
        }
    }

    var fallback1: [128]u8 = undefined;
    if (std.fmt.bufPrint(&fallback1, "src/{s}/root.zig", .{mod_name})) |p| {
        if (resolveWorkspaceOrDiskTarget(state, p)) |t| return t;
    } else |_| {}

    var fallback2: [128]u8 = undefined;
    if (std.fmt.bufPrint(&fallback2, "src/{s}.zig", .{mod_name})) |p| {
        if (resolveWorkspaceOrDiskTarget(state, p)) |t| return t;
    } else |_| {}

    return null;
}

fn resolveZigImportTarget(
    state: *const EditorState,
    alloc: std.mem.Allocator,
    cur_file_path: []const u8,
    import_str: []const u8,
) ?TargetRef {
    if (import_str.len == 0) return null;

    if (std.mem.eql(u8, import_str, "std")) {
        const std_cands = [_][]const u8{
            "assets/zig/lib/std/std.zig",
            "/opt/homebrew/Cellar/zig/0.17.0/lib/zig/std/std.zig",
            "/usr/local/lib/zig/std/std.zig",
        };
        for (std_cands) |cand| {
            if (resolveWorkspaceOrDiskTarget(state, cand)) |t| return t;
        }
        return null;
    }

    // Relative `.zig`/`.zon`/file import
    if (std.mem.endsWith(u8, import_str, ".zig") or std.mem.endsWith(u8, import_str, ".zon") or
        std.mem.indexOfScalar(u8, import_str, '/') != null)
    {
        var norm_buf: [512]u8 = undefined;
        const norm = joinAndNormalizePath(dirnameOf(cur_file_path), import_str, &norm_buf);
        if (resolveWorkspaceOrDiskTarget(state, norm)) |t| return t;
        if (resolveWorkspaceOrDiskTarget(state, import_str)) |t| return t;
        return null;
    }

    return resolveZigModuleFromBuildZig(state, alloc, import_str);
}

fn extractIdentAt(src: []const u8, pos: usize) ?struct { text: []const u8, next: usize } {
    if (pos >= src.len or (!std.ascii.isAlphabetic(src[pos]) and src[pos] != '_')) return null;
    var end = pos + 1;
    while (end < src.len and isIdentByte(src[end])) : (end += 1) {}
    return .{ .text = src[pos..end], .next = end };
}

fn skipWsAndComments(src: []const u8, start_pos: usize) usize {
    var i = start_pos;
    while (i < src.len) {
        if (src[i] == ' ' or src[i] == '\t' or src[i] == '\r' or src[i] == '\n') {
            i += 1;
            continue;
        }
        if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        break;
    }
    return i;
}

fn containsIdentToken(haystack: []const u8, ident: []const u8) bool {
    if (ident.len == 0 or haystack.len < ident.len) return false;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, ident)) |idx| {
        const before_ok = (idx == 0) or !isIdentByte(haystack[idx - 1]);
        const end_idx = idx + ident.len;
        const after_ok = (end_idx >= haystack.len) or !isIdentByte(haystack[end_idx]);
        if (before_ok and after_ok) return true;
        pos = idx + 1;
    }
    return false;
}

fn isBundledOrVendorPath(path: []const u8) bool {
    const prefixes = [_][]const u8{
        "assets/",
        "vendor/",
        "third_party/",
        "docs/",
        ".zig-cache/",
        "zig-out/",
        "node_modules/",
    };
    for (prefixes) |pfx| {
        if (std.mem.startsWith(u8, path, pfx)) return true;
    }
    return false;
}

fn shareBundledRoot(a: []const u8, b: []const u8) bool {
    const prefixes = [_][]const u8{
        "assets/",
        "vendor/",
        "third_party/",
        "docs/",
    };
    for (prefixes) |pfx| {
        if (std.mem.startsWith(u8, a, pfx) and std.mem.startsWith(u8, b, pfx)) return true;
    }
    return false;
}

fn loadWorkspaceCandidateSource(
    state: *const EditorState,
    alloc: std.mem.Allocator,
    fi: usize,
    origin_path: []const u8,
    loaded_only: bool,
    budget: *ScanBudget,
) ?[]const u8 {
    if (budget.exhausted()) return null;
    const wfs = state.workspaceFiles();
    if (fi >= wfs.len) return null;
    const wf = wfs[fi];
    if (isBundledOrVendorPath(wf.path) and !shareBundledRoot(wf.path, origin_path)) {
        return null;
    }
    const is_in_mem = state.buffer_initialized[fi] and
        (state.loaded_from_disk[fi] or state.buffers[fi].len > 0 or wf.initial_source.len > 0);
    if (loaded_only) {
        if (!is_in_mem) return null;
        return loadSourceForTarget(state, alloc, TargetRef.fromFileIdx(fi));
    }
    if (is_in_mem) return null;
    if (budget.disk_reads_left == 0) return null;
    budget.disk_reads_left -= 1;
    return loadSourceForTarget(state, alloc, TargetRef.fromFileIdx(fi));
}

const ZigDeclOffset = struct {
    offset: usize,
    is_pub: bool,
    kind_label: []const u8,
};

fn scanZigBraceDecls(
    src: []const u8,
    range_start: usize,
    range_end: usize,
    target_depth: i32,
    ident: []const u8,
    include_fields: bool,
) ?ZigDeclOffset {
    const end_lim = @min(range_end, src.len);
    var i = @min(range_start, end_lim);
    if (ident.len == 0 or i >= end_lim) return null;
    if (!containsIdentToken(src[i..end_lim], ident)) return null;
    var depth: i32 = 0;

    while (i < end_lim) {
        const ch = src[i];
        // Skip comments & string literals
        if (ch == '/' and i + 1 < end_lim and src[i + 1] == '/') {
            i += 2;
            while (i < end_lim and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (ch == '\\' and i + 1 < end_lim and src[i + 1] == '\\') {
            i += 2;
            while (i < end_lim and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (ch == '"' or ch == '\'') {
            const q = ch;
            i += 1;
            while (i < end_lim) {
                if (src[i] == '\\' and i + 1 < end_lim) {
                    i += 2;
                    continue;
                }
                if (src[i] == q or src[i] == '\n') {
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if (ch == '{') {
            depth += 1;
            i += 1;
            continue;
        }
        if (ch == '}') {
            if (depth == 0) break;
            depth -= 1;
            i += 1;
            continue;
        }

        if (depth == target_depth and (i == range_start or !isIdentByte(src[i - 1]))) {
            const can_start_kw = (ch == 'p' or ch == 'e' or ch == 'i' or ch == 'f' or ch == 'c' or ch == 'v' or
                (include_fields and ch == ident[0]));
            if (can_start_kw) {
                var p = i;
                var is_pub = false;
                if (std.mem.startsWith(u8, src[p..end_lim], "pub") and p + 3 < end_lim and (src[p + 3] == ' ' or src[p + 3] == '\t')) {
                    is_pub = true;
                    p = skipWsAndComments(src, p + 3);
                }
                if (std.mem.startsWith(u8, src[p..end_lim], "export") or std.mem.startsWith(u8, src[p..end_lim], "inline") or std.mem.startsWith(u8, src[p..end_lim], "extern")) {
                    const kw_end = p + 6;
                    if (kw_end < end_lim and (src[kw_end] == ' ' or src[kw_end] == '\t' or src[kw_end] == '"')) {
                        if (src[kw_end] == '"') {
                            const q2 = std.mem.indexOfScalarPos(u8, src, kw_end + 1, '"') orelse kw_end;
                            p = skipWsAndComments(src, q2 + 1);
                        } else {
                            p = skipWsAndComments(src, kw_end);
                        }
                    }
                }

                if (p + 3 <= end_lim and std.mem.startsWith(u8, src[p..end_lim], "fn") and (p + 2 < end_lim and (src[p + 2] == ' ' or src[p + 2] == '\t'))) {
                    const name_pos = skipWsAndComments(src, p + 2);
                    if (extractIdentAt(src, name_pos)) |id| {
                        if (std.mem.eql(u8, id.text, ident)) {
                            return .{ .offset = name_pos, .is_pub = is_pub, .kind_label = "function" };
                        }
                    }
                } else if ((p + 6 <= end_lim and std.mem.startsWith(u8, src[p..end_lim], "const") and (src[p + 5] == ' ' or src[p + 5] == '\t')) or
                    (p + 4 <= end_lim and std.mem.startsWith(u8, src[p..end_lim], "var") and (src[p + 3] == ' ' or src[p + 3] == '\t')))
                {
                    const kw_len: usize = if (src[p] == 'c') 5 else 3;
                    const name_pos = skipWsAndComments(src, p + kw_len);
                    if (extractIdentAt(src, name_pos)) |id| {
                        if (std.mem.eql(u8, id.text, ident)) {
                            const after = skipWsAndComments(src, id.next);
                            if (after < end_lim and (src[after] == '=' or src[after] == ':')) {
                                return .{ .offset = name_pos, .is_pub = is_pub, .kind_label = if (src[p] == 'c') "const" else "var" };
                            }
                        }
                    }
                } else if (include_fields) {
                    if (extractIdentAt(src, i)) |id| {
                        if (std.mem.eql(u8, id.text, ident)) {
                            const after = skipWsAndComments(src, id.next);
                            if (after < end_lim and src[after] == ':' and !(after + 1 < end_lim and src[after + 1] == '=')) {
                                // Confirm start of statement/field line (avoid ternary `:` or labels)
                                var back = i;
                                while (back > range_start and (src[back - 1] == ' ' or src[back - 1] == '\t')) : (back -= 1) {}
                                if (back == range_start or src[back - 1] == '\n' or src[back - 1] == ',' or src[back - 1] == '{') {
                                    return .{ .offset = i, .is_pub = false, .kind_label = "field" };
                                }
                            }
                        }
                    }
                }
            }
        }
        if (isIdentByte(ch)) {
            while (i < end_lim and isIdentByte(src[i])) : (i += 1) {}
        } else {
            i += 1;
        }
    }
    return null;
}

fn findZigDeclRhsInRange(src: []const u8, range_start: usize, ident: []const u8) ?[]const u8 {
    if (scanZigBraceDecls(src, range_start, src.len, 0, ident, false)) |decl| {
        const after_id = skipWsAndComments(src, decl.offset + ident.len);
        var p = after_id;
        if (p < src.len and src[p] == ':') {
            const next_p = skipWsAndComments(src, p + 1);
            var eq_search = next_p;
            while (eq_search < src.len and src[eq_search] != '=' and src[eq_search] != ',' and src[eq_search] != ';') : (eq_search += 1) {}
            if (eq_search < src.len and src[eq_search] == '=') {
                p = eq_search;
            } else return null;
        }
        if (p < src.len and src[p] == '=') {
            const rhs_start = skipWsAndComments(src, p + 1);
            const semi = std.mem.indexOfScalarPos(u8, src, rhs_start, ';') orelse return null;
            return std.mem.trim(u8, src[rhs_start..semi], " \t\r\n");
        }
    }
    return null;
}

fn findZigDeclRhs(src: []const u8, ident: []const u8) ?[]const u8 {
    return findZigDeclRhsInRange(src, 0, ident);
}

fn findZigEnclosingFnBody(src: []const u8, cursor_byte: usize) ?struct { param_start: usize, body_open_brace: usize } {
    const cur = @min(cursor_byte, src.len);
    // Scan forward/backward from `fn` occurrences before cursor, tracking brace nesting
    var best_param: usize = 0;
    var best_brace: ?usize = null;

    var i: usize = 0;
    var depth: i32 = 0;
    while (i < cur) {
        const ch = src[i];
        if (ch == '/' and i + 1 < cur and src[i + 1] == '/') {
            while (i < cur and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (ch == '"' or ch == '\'') {
            i += 1;
            while (i < cur) {
                if (src[i] == '\\' and i + 1 < cur) {
                    i += 2;
                    continue;
                }
                if (src[i] == ch or src[i] == '\n') {
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if (ch == '{') depth += 1 else if (ch == '}') depth -|= 1;

        if ((depth == 0 or depth == 1) and i + 3 <= src.len and std.mem.startsWith(u8, src[i..], "fn") and
            (i == 0 or !isIdentByte(src[i - 1])) and (src[i + 2] == ' ' or src[i + 2] == '\t'))
        {
            if (std.mem.indexOfScalarPos(u8, src, i, '(')) |lp| {
                // Find matching `)`
                var p = lp + 1;
                var pd: i32 = 1;
                while (p < src.len and pd > 0) : (p += 1) {
                    if (src[p] == '(') pd += 1 else if (src[p] == ')') pd -= 1;
                }
                // Find `{` of body (before any `;`)
                var b = p;
                while (b < src.len and src[b] != '{' and src[b] != ';') : (b += 1) {}
                if (b < src.len and src[b] == '{' and b <= cur) {
                    // Check `{` doesn't close before `cur`
                    var q = b + 1;
                    var bd: i32 = 1;
                    while (q < src.len and bd > 0) : (q += 1) {
                        if (src[q] == '{') bd += 1 else if (src[q] == '}') bd -= 1;
                    }
                    if (cur <= q) {
                        best_param = lp;
                        best_brace = b;
                    }
                }
            }
        }
        i += 1;
    }

    if (best_brace) |bb| {
        return .{ .param_start = best_param, .body_open_brace = bb };
    }
    return null;
}

fn findZigLocalOrParam(src: []const u8, cursor_byte: usize, ident: []const u8) ?ZigDeclOffset {
    const fn_ctx = findZigEnclosingFnBody(src, cursor_byte) orelse return null;

    // 1. Check parameters in `fn name(...)`
    var p = fn_ctx.param_start + 1;
    while (p < fn_ctx.body_open_brace) {
        if (src[p] == ')') break;
        if (extractIdentAt(src, p)) |id| {
            const after = skipWsAndComments(src, id.next);
            if (after < fn_ctx.body_open_brace and src[after] == ':' and std.mem.eql(u8, id.text, ident)) {
                return .{ .offset = p, .is_pub = false, .kind_label = "parameter" };
            }
            p = id.next;
            continue;
        }
        p += 1;
    }

    // 2. Check `const` / `var` / `|capture|` in function body before `cursor_byte`
    const scan_end = @min(cursor_byte, src.len);
    var i = fn_ctx.body_open_brace + 1;
    var best_local: ?ZigDeclOffset = null;
    while (i < scan_end) {
        const ch = src[i];
        if (ch == '/' and i + 1 < scan_end and src[i + 1] == '/') {
            while (i < scan_end and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (ch == '"' or ch == '\'') {
            i += 1;
            while (i < scan_end) {
                if (src[i] == '\\' and i + 1 < scan_end) {
                    i += 2;
                    continue;
                }
                if (src[i] == ch or src[i] == '\n') {
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if ((i == 0 or !isIdentByte(src[i - 1])) and
            ((std.mem.startsWith(u8, src[i..scan_end], "const") and i + 5 < scan_end and (src[i + 5] == ' ' or src[i + 5] == '\t')) or
            (std.mem.startsWith(u8, src[i..scan_end], "var") and i + 3 < scan_end and (src[i + 3] == ' ' or src[i + 3] == '\t'))))
        {
            const kw_len: usize = if (src[i] == 'c') 5 else 3;
            const np = skipWsAndComments(src, i + kw_len);
            if (extractIdentAt(src, np)) |id| {
                if (std.mem.eql(u8, id.text, ident)) {
                    best_local = .{ .offset = np, .is_pub = false, .kind_label = "local" };
                }
            }
        } else if (ch == '|' and (i == 0 or src[i - 1] != '|')) {
            if (std.mem.indexOfScalarPos(u8, src[0..scan_end], i + 1, '|')) |pipe2| {
                if (pipe2 - i < 64) {
                    var cp = i + 1;
                    while (cp < pipe2) {
                        if (extractIdentAt(src, cp)) |id| {
                            if (std.mem.eql(u8, id.text, ident)) {
                                best_local = .{ .offset = cp, .is_pub = false, .kind_label = "capture" };
                            }
                            cp = id.next;
                        } else {
                            cp += 1;
                        }
                    }
                }
            }
        }
        i += 1;
    }
    return best_local;
}

fn cleanZigTypeExpr(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    while (true) {
        if (std.mem.startsWith(u8, s, "*const ")) {
            s = std.mem.trimStart(u8, s[7..], " \t");
        } else if (std.mem.startsWith(u8, s, "*")) {
            s = std.mem.trimStart(u8, s[1..], " \t");
        } else if (std.mem.startsWith(u8, s, "const ")) {
            s = std.mem.trimStart(u8, s[6..], " \t");
        } else if (std.mem.startsWith(u8, s, "?")) {
            s = std.mem.trimStart(u8, s[1..], " \t");
        } else if (std.mem.startsWith(u8, s, "[]const ")) {
            s = std.mem.trimStart(u8, s[8..], " \t");
        } else if (std.mem.startsWith(u8, s, "[]")) {
            s = std.mem.trimStart(u8, s[2..], " \t");
        } else break;
    }
    var end: usize = 0;
    while (end < s.len and (isIdentByte(s[end]) or s[end] == '.')) : (end += 1) {}
    return s[0..end];
}

const ZigContainerTarget = struct {
    target: TargetRef,
    src: []const u8,
    range_start: usize = 0,
};

fn findZigTypeContainerStartInRange(src: []const u8, range_start: usize, type_name: []const u8) ?usize {
    const decl = scanZigBraceDecls(src, range_start, src.len, 0, type_name, false) orelse return null;
    const eq = std.mem.indexOfScalarPos(u8, src, decl.offset + type_name.len, '=') orelse return null;
    const semi = std.mem.indexOfScalarPos(u8, src, eq, ';') orelse src.len;
    const lbrace = std.mem.indexOfScalarPos(u8, src, eq, '{') orelse return null;
    if (lbrace > semi) return null;
    const head = src[eq..lbrace];
    if (std.mem.indexOf(u8, head, "struct") != null or
        std.mem.indexOf(u8, head, "union") != null or
        std.mem.indexOf(u8, head, "enum") != null)
    {
        return lbrace;
    }
    return null;
}

fn findZigTypeContainerStart(src: []const u8, type_name: []const u8) ?usize {
    return findZigTypeContainerStartInRange(src, 0, type_name);
}

fn parseImportAndTailFromRhs(rhs: []const u8) ?struct { import_path: []const u8, tail: []const u8 } {
    const trimmed = std.mem.trimStart(u8, rhs, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "@import(")) return null;
    const q1 = std.mem.indexOfScalarPos(u8, trimmed, "@import(".len, '"') orelse return null;
    const q2 = std.mem.indexOfScalarPos(u8, trimmed, q1 + 1, '"') orelse return null;
    const close_p = std.mem.indexOfScalarPos(u8, trimmed, q2 + 1, ')') orelse return null;
    const rest = std.mem.trim(u8, trimmed[close_p + 1 ..], " \t\r\n");
    const tail = if (std.mem.startsWith(u8, rest, ".")) cleanZigTypeExpr(rest[1..]) else "";
    return .{ .import_path = trimmed[q1 + 1 .. q2], .tail = tail };
}

fn resolveZigTypePathToContainer(
    state: *const EditorState,
    alloc: std.mem.Allocator,
    type_path: []const u8,
    origin_target: TargetRef,
    origin_src: []const u8,
    origin_range_start: usize,
) ?ZigContainerTarget {
    if (type_path.len == 0) return null;

    var cur_target = origin_target;
    var cur_src = origin_src;
    var cur_range_start = origin_range_start;

    var pending: [12][]const u8 = undefined;
    var pending_len: usize = 0;
    var it = std.mem.splitScalar(u8, type_path, '.');
    while (it.next()) |seg| {
        if (seg.len > 0 and pending_len < pending.len) {
            pending[pending_len] = seg;
            pending_len += 1;
        }
    }
    if (pending_len == 0) return null;

    var idx: usize = 0;
    var hops: usize = 0;
    while (idx < pending_len and hops < MAX_REEXPORT_HOPS) {
        hops += 1;
        const seg = pending[idx];
        idx += 1;

        if (findZigTypeContainerStartInRange(cur_src, cur_range_start, seg)) |lbrace| {
            cur_range_start = lbrace + 1;
            continue;
        }

        const rhs = findZigDeclRhsInRange(cur_src, cur_range_start, seg) orelse
            (if (cur_range_start != 0) findZigDeclRhsInRange(cur_src, 0, seg) else null) orelse
            return null;

        if (parseImportAndTailFromRhs(rhs)) |imp| {
            const path_now = if (cur_target.file_idx) |fi| state.workspaceFiles()[fi].path else cur_target.diskPath();
            cur_target = resolveZigImportTarget(state, alloc, path_now, imp.import_path) orelse return null;
            cur_src = loadSourceForTarget(state, alloc, cur_target) orelse return null;
            cur_range_start = 0;
            if (imp.tail.len > 0) {
                var sub_it = std.mem.splitScalar(u8, imp.tail, '.');
                var tail_parts: [6][]const u8 = undefined;
                var tail_len: usize = 0;
                while (sub_it.next()) |tp| {
                    if (tp.len > 0 and tail_len < tail_parts.len) {
                        tail_parts[tail_len] = tp;
                        tail_len += 1;
                    }
                }
                if (tail_len > 0 and pending_len + tail_len <= pending.len) {
                    const rem = pending_len - idx;
                    var m: usize = rem;
                    while (m > 0) {
                        m -= 1;
                        pending[idx + tail_len + m] = pending[idx + m];
                    }
                    @memcpy(pending[idx .. idx + tail_len], tail_parts[0..tail_len]);
                    pending_len += tail_len;
                }
            }
            continue;
        }

        // Alias `pub const Alias = Other.Sub;` -> prepend `Other.Sub` segments and continue
        const alias_path = cleanZigTypeExpr(rhs);
        if (alias_path.len > 0 and !std.mem.eql(u8, alias_path, seg)) {
            var alias_it = std.mem.splitScalar(u8, alias_path, '.');
            var alias_parts: [6][]const u8 = undefined;
            var alias_len: usize = 0;
            while (alias_it.next()) |ap| {
                if (ap.len > 0 and alias_len < alias_parts.len) {
                    alias_parts[alias_len] = ap;
                    alias_len += 1;
                }
            }
            if (alias_len > 0 and pending_len + alias_len <= pending.len) {
                const rem = pending_len - idx;
                var m: usize = rem;
                while (m > 0) {
                    m -= 1;
                    pending[idx + alias_len + m] = pending[idx + m];
                }
                @memcpy(pending[idx .. idx + alias_len], alias_parts[0..alias_len]);
                pending_len += alias_len;
                if (cur_range_start != 0 and findZigTypeContainerStartInRange(cur_src, 0, alias_parts[0]) != null or
                    findZigDeclRhsInRange(cur_src, 0, alias_parts[0]) != null)
                {
                    cur_range_start = 0;
                }
                continue;
            }
        }
        return null;
    }

    return .{
        .target = cur_target,
        .src = cur_src,
        .range_start = cur_range_start,
    };
}

fn extractZigFnReturnType(src: []const u8, fn_name_offset: usize) ?[]const u8 {
    const lp = std.mem.indexOfScalarPos(u8, src, fn_name_offset, '(') orelse return null;
    var p = lp + 1;
    var pd: i32 = 1;
    var guard: usize = 0;
    while (p < src.len and pd > 0 and guard < 4096) : (guard += 1) {
        const ch = src[p];
        if (ch == '/' and p + 1 < src.len and src[p + 1] == '/') {
            while (p < src.len and src[p] != '\n') : (p += 1) {}
            continue;
        }
        if (ch == '"' or ch == '\'') {
            p += 1;
            while (p < src.len) {
                if (src[p] == '\\' and p + 1 < src.len) {
                    p += 2;
                    continue;
                }
                if (src[p] == ch or src[p] == '\n') {
                    p += 1;
                    break;
                }
                p += 1;
            }
            continue;
        }
        if (ch == '(') pd += 1 else if (ch == ')') pd -= 1;
        p += 1;
    }
    if (pd != 0) return null;

    var ret_s = skipWsAndComments(src, p);
    var ret_e = ret_s;
    while (ret_e < src.len and src[ret_e] != '{' and src[ret_e] != ';') : (ret_e += 1) {}
    var raw = std.mem.trim(u8, src[ret_s..ret_e], " \t\r\n");
    if (std.mem.indexOfScalar(u8, raw, '!')) |bang| {
        raw = std.mem.trim(u8, raw[bang + 1 ..], " \t\r\n");
    }
    ret_s = 0;
    const cleaned = cleanZigTypeExpr(raw);
    return if (cleaned.len > 0) cleaned else null;
}

fn findZigMemberInTypeBody(
    state: *const EditorState,
    alloc: std.mem.Allocator,
    type_path: []const u8,
    member_name: []const u8,
    origin_target: TargetRef,
    origin_src: []const u8,
    origin_range_start: usize,
    budget: *ScanBudget,
) ?DefinitionLocation {
    if (resolveZigTypePathToContainer(state, alloc, type_path, origin_target, origin_src, origin_range_start)) |container| {
        if (scanZigBraceDecls(container.src, container.range_start, container.src.len, 0, member_name, true)) |m| {
            const lc = offsetToLineCol1Based(container.src, m.offset);
            return .{
                .target = container.target,
                .line_1based = lc.line_1based,
                .col_1based = lc.col_1based,
                .kind_label = m.kind_label,
            };
        }
    }

    // Fallback: bounded 2-pass workspace scan for leaf struct name across non-bundled Zig files
    const leaf_type = if (std.mem.lastIndexOfScalar(u8, type_path, '.')) |dot| type_path[dot + 1 ..] else type_path;
    const origin_path = if (origin_target.file_idx) |fi| state.workspaceFiles()[fi].path else origin_target.diskPath();
    const wfs = state.workspaceFiles();
    for (0..2) |pass| {
        const loaded_only = (pass == 0);
        for (wfs, 0..) |wf, fi| {
            if (budget.exhausted()) break;
            if (wf.isSpecial() or wf.language != .zig) continue;
            const cand_src = loadWorkspaceCandidateSource(state, alloc, fi, origin_path, loaded_only, budget) orelse continue;
            if (findZigTypeContainerStart(cand_src, leaf_type)) |body_brace| {
                if (scanZigBraceDecls(cand_src, body_brace + 1, cand_src.len, 0, member_name, true)) |m| {
                    const lc = offsetToLineCol1Based(cand_src, m.offset);
                    return .{
                        .target = TargetRef.fromFileIdx(fi),
                        .line_1based = lc.line_1based,
                        .col_1based = lc.col_1based,
                        .kind_label = m.kind_label,
                    };
                }
            }
        }
    }
    return null;
}

fn inferZigVarContainer(
    state: *const EditorState,
    alloc: std.mem.Allocator,
    origin_target: TargetRef,
    origin_src: []const u8,
    cursor_byte: usize,
    var_name: []const u8,
    depth: u8,
) ?ZigContainerTarget {
    if (depth > 2) return null;

    const decl_offset: usize = if (findZigLocalOrParam(origin_src, cursor_byte, var_name)) |loc|
        loc.offset
    else if (scanZigBraceDecls(origin_src, 0, origin_src.len, 0, var_name, false)) |top|
        top.offset
    else
        return null;

    const after_id = skipWsAndComments(origin_src, decl_offset + var_name.len);
    if (after_id < origin_src.len and origin_src[after_id] == ':') {
        var e = after_id + 1;
        while (e < origin_src.len and origin_src[e] != ',' and origin_src[e] != ')' and origin_src[e] != '=' and origin_src[e] != ';' and origin_src[e] != '\n') : (e += 1) {}
        const cleaned = cleanZigTypeExpr(origin_src[after_id + 1 .. e]);
        if (cleaned.len > 0) {
            return resolveZigTypePathToContainer(state, alloc, cleaned, origin_target, origin_src, 0);
        }
    } else if (after_id < origin_src.len and origin_src[after_id] == '=') {
        const rhs_s = skipWsAndComments(origin_src, after_id + 1);
        const semi = std.mem.indexOfScalarPos(u8, origin_src, rhs_s, ';') orelse origin_src.len;
        const rhs = std.mem.trim(u8, origin_src[rhs_s..semi], " \t\r\n");
        if (std.mem.indexOfAny(u8, rhs, "{(")) |br| {
            var prefix = std.mem.trim(u8, rhs[0..br], " \t\r\n");
            if (std.mem.startsWith(u8, prefix, "try ")) {
                prefix = std.mem.trimStart(u8, prefix[4..], " \t");
            }
            if (rhs[br] == '{' and prefix.len > 0) {
                return resolveZigTypePathToContainer(state, alloc, cleanZigTypeExpr(prefix), origin_target, origin_src, 0);
            }
            if (rhs[br] == '(') {
                if (std.mem.lastIndexOfScalar(u8, prefix, '.')) |dot_p| {
                    const recv_expr = cleanZigTypeExpr(prefix[0..dot_p]);
                    const method_name = cleanZigTypeExpr(prefix[dot_p + 1 ..]);
                    if (recv_expr.len > 0 and method_name.len > 0) {
                        const recv_container: ?ZigContainerTarget = if (std.mem.indexOfScalar(u8, recv_expr, '.') == null)
                            (inferZigVarContainer(state, alloc, origin_target, origin_src, cursor_byte, recv_expr, depth + 1) orelse
                                resolveZigTypePathToContainer(state, alloc, recv_expr, origin_target, origin_src, 0))
                        else
                            resolveZigTypePathToContainer(state, alloc, recv_expr, origin_target, origin_src, 0);

                        if (recv_container) |rc| {
                            if (std.mem.eql(u8, method_name, "init") or std.mem.eql(u8, method_name, "initFromSlice")) {
                                return rc;
                            }
                            if (scanZigBraceDecls(rc.src, rc.range_start, rc.src.len, 0, method_name, false)) |fn_decl| {
                                if (extractZigFnReturnType(rc.src, fn_decl.offset)) |ret_ty| {
                                    return resolveZigTypePathToContainer(state, alloc, ret_ty, rc.target, rc.src, rc.range_start) orelse
                                        resolveZigTypePathToContainer(state, alloc, ret_ty, rc.target, rc.src, 0);
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    return null;
}

fn resolveZigChain(
    state: *const EditorState,
    alloc: std.mem.Allocator,
    start_target: TargetRef,
    start_src: []const u8,
    query: CursorQuery,
    budget: *ScanBudget,
) ?DefinitionLocation {
    if (query.chain_len == 0) return null;

    var cur_target = start_target;
    var cur_src = start_src;
    var cur_range_start: usize = 0;

    // 1. Try following `chain[0..]` directly as `@import` / type / namespace path
    var i: usize = 0;
    while (i < query.chain_len) : (i += 1) {
        const part = query.chain[i];
        if (findZigDeclRhsInRange(cur_src, cur_range_start, part)) |rhs| {
            if (parseImportAndTailFromRhs(rhs)) |imp| {
                const cur_path = if (cur_target.file_idx) |fi| state.workspaceFiles()[fi].path else cur_target.diskPath();
                if (resolveZigImportTarget(state, alloc, cur_path, imp.import_path)) |next_t| {
                    cur_target = next_t;
                    cur_src = loadSourceForTarget(state, alloc, cur_target) orelse return null;
                    cur_range_start = 0;
                    if (imp.tail.len > 0) {
                        if (resolveZigTypePathToContainer(state, alloc, imp.tail, cur_target, cur_src, 0)) |sub_c| {
                            cur_target = sub_c.target;
                            cur_src = sub_c.src;
                            cur_range_start = sub_c.range_start;
                        }
                    }
                    continue;
                }
            }
        }

        // Handle inline struct/type name inside current container (e.g. `EditorState.openFile`)
        if (findZigTypeContainerStartInRange(cur_src, cur_range_start, part)) |body_brace| {
            cur_range_start = body_brace + 1;
            continue;
        }

        // Not a static namespace hop: if last prefix part, resolve variable / receiver container (e.g. `b.standardTargetOptions`, `skia_mod.addLibraryPath`)
        if (i == query.chain_len - 1) {
            if (inferZigVarContainer(state, alloc, cur_target, cur_src, query.cursor_byte, part, 0)) |recv_c| {
                if (scanZigBraceDecls(recv_c.src, recv_c.range_start, recv_c.src.len, 0, query.text, true)) |m| {
                    const lc = offsetToLineCol1Based(recv_c.src, m.offset);
                    return .{
                        .target = recv_c.target,
                        .line_1based = lc.line_1based,
                        .col_1based = lc.col_1based,
                        .kind_label = m.kind_label,
                    };
                }
            }
        }
        return null;
    }

    // Reached target container/file: if `query.text` is itself an `@import` re-export (`pub const Build = @import("Build.zig");`), jump directly to that file
    if (findZigDeclRhsInRange(cur_src, cur_range_start, query.text)) |leaf_rhs| {
        if (parseImportAndTailFromRhs(leaf_rhs)) |imp| {
            const cur_path = if (cur_target.file_idx) |fi| state.workspaceFiles()[fi].path else cur_target.diskPath();
            if (resolveZigImportTarget(state, alloc, cur_path, imp.import_path)) |next_t| {
                if (imp.tail.len == 0) {
                    return .{
                        .target = next_t,
                        .line_1based = 1,
                        .col_1based = 1,
                        .kind_label = "module",
                    };
                }
                if (loadSourceForTarget(state, alloc, next_t)) |next_src| {
                    if (scanZigBraceDecls(next_src, 0, next_src.len, 0, imp.tail, true)) |sub_d| {
                        const lc = offsetToLineCol1Based(next_src, sub_d.offset);
                        return .{
                            .target = next_t,
                            .line_1based = lc.line_1based,
                            .col_1based = lc.col_1based,
                            .kind_label = sub_d.kind_label,
                        };
                    }
                }
            }
        }
    }

    if (scanZigBraceDecls(cur_src, cur_range_start, cur_src.len, 0, query.text, true)) |decl| {
        const lc = offsetToLineCol1Based(cur_src, decl.offset);
        return .{
            .target = cur_target,
            .line_1based = lc.line_1based,
            .col_1based = lc.col_1based,
            .kind_label = decl.kind_label,
        };
    }

    // Silence unused parameter if no workspace fallback needed inside chain
    _ = findZigMemberInTypeBody;
    _ = budget;
    return null;
}

fn resolveZig(
    state: *const EditorState,
    alloc: std.mem.Allocator,
    origin_target: TargetRef,
    origin_src: []const u8,
    query: CursorQuery,
    budget: *ScanBudget,
) ?DefinitionLocation {
    const origin_path = if (origin_target.file_idx) |fi| state.workspaceFiles()[fi].path else origin_target.diskPath();

    if (query.kind == .import_path) {
        const t = resolveZigImportTarget(state, alloc, origin_path, query.text) orelse return null;
        return .{ .target = t, .line_1based = 1, .col_1based = 1, .kind_label = "import" };
    }

    if (query.chain_len > 0) {
        if (resolveZigChain(state, alloc, origin_target, origin_src, query, budget)) |loc| return loc;
        return null;
    }

    // 1. Enclosing function params, locals, captures
    if (findZigLocalOrParam(origin_src, query.cursor_byte, query.text)) |loc| {
        const lc = offsetToLineCol1Based(origin_src, loc.offset);
        return .{
            .target = origin_target,
            .line_1based = lc.line_1based,
            .col_1based = lc.col_1based,
            .kind_label = loc.kind_label,
        };
    }

    // 2. Current file top-level declaration
    if (scanZigBraceDecls(origin_src, 0, origin_src.len, 0, query.text, false)) |decl| {
        const lc = offsetToLineCol1Based(origin_src, decl.offset);
        return .{
            .target = origin_target,
            .line_1based = lc.line_1based,
            .col_1based = lc.col_1based,
            .kind_label = decl.kind_label,
        };
    }

    // 3. Bounded 2-pass workspace `.zig` fallback (in-memory first, then non-bundled files on disk)
    const wfs = state.workspaceFiles();
    var best: ?DefinitionLocation = null;
    for (0..2) |pass| {
        const loaded_only = (pass == 0);
        for (wfs, 0..) |wf, fi| {
            if (budget.exhausted()) break;
            if (wf.isSpecial() or wf.language != .zig) continue;
            const cand_src = loadWorkspaceCandidateSource(state, alloc, fi, origin_path, loaded_only, budget) orelse continue;
            if (scanZigBraceDecls(cand_src, 0, cand_src.len, 0, query.text, false)) |decl| {
                const lc = offsetToLineCol1Based(cand_src, decl.offset);
                var score: i32 = if (decl.is_pub) 40 else 15;
                if (std.mem.indexOf(u8, origin_src, wf.name) != null) score += 30;
                if (best == null or score > best.?.score) {
                    best = .{
                        .target = TargetRef.fromFileIdx(fi),
                        .line_1based = lc.line_1based,
                        .col_1based = lc.col_1based,
                        .score = score,
                        .kind_label = decl.kind_label,
                    };
                }
            }
        }
    }
    return best;
}

// ============================================================================
// C / C++ Language Resolver
// ============================================================================

fn resolveCIncludeTarget(
    state: *const EditorState,
    cur_file_path: []const u8,
    inc_name: []const u8,
) ?TargetRef {
    if (inc_name.len == 0) return null;

    var norm_buf: [512]u8 = undefined;
    const rel_norm = joinAndNormalizePath(dirnameOf(cur_file_path), inc_name, &norm_buf);
    if (resolveWorkspaceOrDiskTarget(state, rel_norm)) |t| return t;
    if (resolveWorkspaceOrDiskTarget(state, inc_name)) |t| return t;

    const search_prefixes = [_][]const u8{ "include", "inc", "src" };
    for (search_prefixes) |pref| {
        var join_buf: [512]u8 = undefined;
        if (std.fmt.bufPrint(&join_buf, "{s}/{s}", .{ pref, inc_name })) |cand| {
            if (resolveWorkspaceOrDiskTarget(state, cand)) |t| return t;
        } else |_| {}
    }

    // Suffix match in workspace files
    const wfs = state.workspaceFiles();
    for (wfs, 0..) |wf, fi| {
        if (wf.isSpecial() or wf.language != .cpp) continue;
        if (std.mem.eql(u8, wf.path, inc_name) or
            (std.mem.endsWith(u8, wf.path, inc_name) and
            wf.path.len > inc_name.len and
            wf.path[wf.path.len - inc_name.len - 1] == '/'))
        {
            return TargetRef.fromFileIdx(fi);
        }
    }

    // Standard system include directories
    const sys_dirs = [_][]const u8{
        "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include",
        "/usr/include",
        "/opt/homebrew/include",
        "/usr/local/include",
    };
    for (sys_dirs) |sd| {
        var sys_buf: [512]u8 = undefined;
        if (std.fmt.bufPrint(&sys_buf, "{s}/{s}", .{ sd, inc_name })) |cand| {
            if (EditorState.fileExistsOnDisk(cand)) {
                return TargetRef.fromDiskPath(cand);
            }
        } else |_| {}
    }
    return null;
}

fn findCSiblingFile(state: *const EditorState, cur_file_path: []const u8) ?usize {
    const dot_idx = std.mem.lastIndexOfScalar(u8, cur_file_path, '.') orelse return null;
    const stem = cur_file_path[0..dot_idx];
    const ext = cur_file_path[dot_idx..];

    const is_header = std.mem.eql(u8, ext, ".h") or std.mem.eql(u8, ext, ".hpp") or std.mem.eql(u8, ext, ".hxx");
    const alt_exts = if (is_header)
        &[_][]const u8{ ".c", ".cpp", ".cc", ".cxx" }
    else
        &[_][]const u8{ ".h", ".hpp", ".hxx" };

    for (alt_exts) |ae| {
        var cand_buf: [512]u8 = undefined;
        if (std.fmt.bufPrint(&cand_buf, "{s}{s}", .{ stem, ae })) |cand| {
            if (state.findWorkspaceFileIndexByPath(cand)) |fi| return fi;
        } else |_| {}
    }
    return null;
}

fn scanNextCCodeByte(src: []const u8, start_pos: usize) ?usize {
    var i = start_pos;
    while (i < src.len) {
        if (src[i] == ' ' or src[i] == '\t' or src[i] == '\r' or src[i] == '\n') {
            i += 1;
            continue;
        }
        if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            i = if (i + 1 < src.len) i + 2 else src.len;
            continue;
        }
        return i;
    }
    return null;
}

const CSymbolMatch = struct {
    offset: usize,
    line_1based: u32,
    is_prototype: bool,
    kind_label: []const u8,
};

fn scanCTopLevelSymbols(src: []const u8, ident: []const u8, out_buf: *[16]CSymbolMatch) usize {
    if (!containsIdentToken(src, ident)) return 0;
    var count: usize = 0;
    var i: usize = 0;
    var brace_depth: i32 = 0;
    var last_typedef_at_depth0: bool = false;

    while (i < src.len and count < out_buf.len) {
        const ch = src[i];
        // Skip comments and strings
        if (ch == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (ch == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            i = if (i + 1 < src.len) i + 2 else src.len;
            continue;
        }
        if (ch == '"' or ch == '\'') {
            const q = ch;
            i += 1;
            while (i < src.len) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    i += 2;
                    continue;
                }
                if (src[i] == q or src[i] == '\n') {
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }

        // Preprocessor `#define NAME`
        if (ch == '#') {
            const p = scanNextCCodeByte(src, i + 1) orelse break;
            if (std.mem.startsWith(u8, src[p..], "define") and p + 6 < src.len and (src[p + 6] == ' ' or src[p + 6] == '\t')) {
                const np = scanNextCCodeByte(src, p + 6) orelse break;
                if (extractIdentAt(src, np)) |id| {
                    if (std.mem.eql(u8, id.text, ident)) {
                        const lc = offsetToLineCol1Based(src, np);
                        out_buf[count] = .{ .offset = np, .line_1based = lc.line_1based, .is_prototype = false, .kind_label = "macro" };
                        count += 1;
                    }
                }
            }
            while (i < src.len) {
                if (src[i] == '\n') {
                    if (i == 0 or src[i - 1] != '\\') break;
                }
                i += 1;
            }
            continue;
        }

        if (ch == '{') {
            brace_depth += 1;
            i += 1;
            continue;
        }
        if (ch == '}') {
            if (brace_depth > 0) brace_depth -= 1;
            if (brace_depth == 0 and last_typedef_at_depth0) {
                // Capture multiline `typedef struct { ... } Name;`
                var ap = scanNextCCodeByte(src, i + 1) orelse break;
                if (extractIdentAt(src, ap)) |id| {
                    if (std.mem.eql(u8, id.text, ident)) {
                        const semi_check = scanNextCCodeByte(src, id.next) orelse id.next;
                        if (semi_check < src.len and src[semi_check] == ';') {
                            const lc = offsetToLineCol1Based(src, ap);
                            out_buf[count] = .{ .offset = ap, .line_1based = lc.line_1based, .is_prototype = false, .kind_label = "typedef" };
                            count += 1;
                        }
                    }
                    ap = id.next;
                }
                last_typedef_at_depth0 = false;
            }
            i += 1;
            continue;
        }
        if (ch == ';') {
            if (brace_depth == 0) last_typedef_at_depth0 = false;
            i += 1;
            continue;
        }

        if (brace_depth == 0 and (i == 0 or !isIdentByte(src[i - 1]))) {
            if (extractIdentAt(src, i)) |id| {
                if (std.mem.eql(u8, id.text, "typedef")) {
                    last_typedef_at_depth0 = true;
                }
                if (std.mem.eql(u8, id.text, ident)) {
                    // Check preceding token for `struct/union/enum/class/namespace`
                    var bp = i;
                    while (bp > 0 and (src[bp - 1] == ' ' or src[bp - 1] == '\t' or src[bp - 1] == '\n')) : (bp -= 1) {}
                    var kw_start = bp;
                    while (kw_start > 0 and isIdentByte(src[kw_start - 1])) : (kw_start -= 1) {}
                    const prev_kw = src[kw_start..bp];
                    const after = scanNextCCodeByte(src, id.next) orelse src.len;

                    if (std.mem.eql(u8, prev_kw, "struct") or std.mem.eql(u8, prev_kw, "union") or
                        std.mem.eql(u8, prev_kw, "enum") or std.mem.eql(u8, prev_kw, "class") or
                        std.mem.eql(u8, prev_kw, "namespace"))
                    {
                        if (after < src.len and src[after] == '{') {
                            const lc = offsetToLineCol1Based(src, i);
                            out_buf[count] = .{ .offset = i, .line_1based = lc.line_1based, .is_prototype = false, .kind_label = "type" };
                            count += 1;
                        }
                    } else if (after < src.len and src[after] == '(') {
                        // Function definition (`{`) vs prototype (`;`) — also verify preceded by type/return token, not assignment
                        var p = after + 1;
                        var pd: i32 = 1;
                        var guard: usize = 0;
                        while (p < src.len and pd > 0 and guard < 2048) : ({
                            p += 1;
                            guard += 1;
                        }) {
                            if (src[p] == '(') pd += 1 else if (src[p] == ')') pd -= 1;
                        }
                        var post = scanNextCCodeByte(src, p) orelse src.len;
                        // Skip optional `const`, `noexcept`, `override`
                        while (post < src.len and isIdentByte(src[post])) {
                            const tid = extractIdentAt(src, post) orelse break;
                            if (std.mem.eql(u8, tid.text, "const") or std.mem.eql(u8, tid.text, "noexcept") or
                                std.mem.eql(u8, tid.text, "override") or std.mem.eql(u8, tid.text, "final"))
                            {
                                post = scanNextCCodeByte(src, tid.next) orelse src.len;
                            } else break;
                        }
                        if (post < src.len and src[post] == '{') {
                            const lc = offsetToLineCol1Based(src, i);
                            out_buf[count] = .{ .offset = i, .line_1based = lc.line_1based, .is_prototype = false, .kind_label = "function" };
                            count += 1;
                        } else if (post < src.len and src[post] == ';') {
                            const lc = offsetToLineCol1Based(src, i);
                            out_buf[count] = .{ .offset = i, .line_1based = lc.line_1based, .is_prototype = true, .kind_label = "declaration" };
                            count += 1;
                        }
                    } else if (after < src.len and (src[after] == ';' or src[after] == '=' or src[after] == '[')) {
                        // Global or single-line typedef `typedef foo Name;` (exclude right-hand-side calls)
                        const lr = lineRangeContaining(src, i);
                        const trimmed_line = std.mem.trimStart(u8, src[lr.start..lr.end], " \t");
                        const kind_lbl: []const u8 = if (std.mem.startsWith(u8, trimmed_line, "typedef ")) "typedef" else "global";
                        if (src[after] == ';' or src[after] == '[' or
                            (i > lr.start and std.mem.indexOfScalarPos(u8, src, lr.start, '=') == null) or
                            std.mem.startsWith(u8, trimmed_line, "typedef "))
                        {
                            const lc = offsetToLineCol1Based(src, i);
                            out_buf[count] = .{ .offset = i, .line_1based = lc.line_1based, .is_prototype = false, .kind_label = kind_lbl };
                            count += 1;
                        }
                    }
                }
                i = id.next;
                continue;
            }
        }
        i += 1;
    }
    return count;
}

fn findCEnclosingFnAndLocals(src: []const u8, cursor_byte: usize, ident: []const u8) ?CSymbolMatch {
    const cur = @min(cursor_byte, src.len);
    // Walk up from enclosing top-level `{`
    var fn_open_brace: ?usize = null;
    var depth: i32 = 0;
    var i: usize = 0;
    while (i < cur) : (i += 1) {
        if (src[i] == '{') {
            if (depth == 0) fn_open_brace = i;
            depth += 1;
        } else if (src[i] == '}') {
            if (depth > 0) depth -= 1;
        }
    }
    if (depth == 0) return null;
    const body_brace = fn_open_brace orelse return null;

    // 1. Scan function header `(...)` just before `body_brace`
    var scan_back = body_brace;
    while (scan_back > 0 and (src[scan_back - 1] == ' ' or src[scan_back - 1] == '\t' or src[scan_back - 1] == '\n')) : (scan_back -= 1) {}
    if (scan_back > 0 and src[scan_back - 1] == ')') {
        var lp = scan_back - 1;
        var pd: i32 = 1;
        while (lp > 0 and pd > 0) {
            lp -= 1;
            if (src[lp] == ')') pd += 1 else if (src[lp] == '(') pd -= 1;
        }
        var p = lp + 1;
        while (p < scan_back - 1) {
            if (extractIdentAt(src, p)) |id| {
                const after = scanNextCCodeByte(src, id.next) orelse id.next;
                if (std.mem.eql(u8, id.text, ident) and (after >= scan_back - 1 or src[after] == ',' or src[after] == ')')) {
                    const lc = offsetToLineCol1Based(src, p);
                    return .{ .offset = p, .line_1based = lc.line_1based, .is_prototype = false, .kind_label = "parameter" };
                }
                p = id.next;
            } else p += 1;
        }
    }

    // 2. Scan local variable statements inside function body up to `cur`
    var k = body_brace + 1;
    var best: ?CSymbolMatch = null;
    while (k < cur) {
        const ch = src[k];
        if (ch == '/' and k + 1 < cur and src[k + 1] == '/') {
            while (k < cur and src[k] != '\n') : (k += 1) {}
            continue;
        }
        if (ch == '"' or ch == '\'') {
            k += 1;
            while (k < cur) {
                if (src[k] == '\\' and k + 1 < cur) {
                    k += 2;
                    continue;
                }
                if (src[k] == ch or src[k] == '\n') {
                    k += 1;
                    break;
                }
                k += 1;
            }
            continue;
        }
        if ((k == body_brace + 1 or !isIdentByte(src[k - 1]))) {
            if (extractIdentAt(src, k)) |id| {
                if (std.mem.eql(u8, id.text, ident)) {
                    // Confirm preceded on the same statement by a type/qualifier token (not `return x`, `sizeof`, or rhs)
                    const lr = lineRangeContaining(src, k);
                    const prefix = std.mem.trim(u8, src[lr.start..k], " \t*(&");
                    if (prefix.len > 0 and std.mem.indexOfScalar(u8, prefix, '=') == null and
                        !std.mem.startsWith(u8, prefix, "return") and
                        !std.mem.startsWith(u8, prefix, "if") and
                        !std.mem.startsWith(u8, prefix, "while") and
                        !std.mem.startsWith(u8, prefix, "switch"))
                    {
                        const prev_last_ok = isIdentByte(prefix[prefix.len - 1]) or std.mem.endsWith(u8, src[lr.start..k], "*") or
                            std.mem.indexOfScalar(u8, src[lr.start..k], '*') != null;
                        const after = scanNextCCodeByte(src, id.next) orelse cur;
                        if (prev_last_ok and after < src.len and (src[after] == '=' or src[after] == ';' or src[after] == '[' or src[after] == ')')) {
                            const lc = offsetToLineCol1Based(src, k);
                            best = .{ .offset = k, .line_1based = lc.line_1based, .is_prototype = false, .kind_label = "local" };
                        }
                    }
                }
                k = id.next;
                continue;
            }
        }
        k += 1;
    }
    return best;
}

fn findCStructBodyAndMember(src: []const u8, type_name: []const u8, member_name: []const u8) ?CSymbolMatch {
    if (!containsIdentToken(src, type_name) or !containsIdentToken(src, member_name)) return null;
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (src[i] == '"' or src[i] == '\'') {
            const q = src[i];
            i += 1;
            while (i < src.len) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    i += 2;
                    continue;
                }
                if (src[i] == q or src[i] == '\n') {
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if ((i == 0 or !isIdentByte(src[i - 1])) and
            (std.mem.startsWith(u8, src[i..], "struct") or std.mem.startsWith(u8, src[i..], "union") or std.mem.startsWith(u8, src[i..], "class")))
        {
            const kw_id = extractIdentAt(src, i) orelse {
                i += 1;
                continue;
            };
            const p = scanNextCCodeByte(src, kw_id.next) orelse break;
            var body_open: ?usize = null;
            var matches_type = false;

            if (p < src.len and src[p] == '{') {
                body_open = p;
            } else if (extractIdentAt(src, p)) |tag_id| {
                if (std.mem.eql(u8, tag_id.text, type_name)) {
                    const after_tag = scanNextCCodeByte(src, tag_id.next) orelse src.len;
                    if (after_tag < src.len and src[after_tag] == '{') {
                        body_open = after_tag;
                        matches_type = true;
                    }
                } else {
                    const after_tag = scanNextCCodeByte(src, tag_id.next) orelse src.len;
                    if (after_tag < src.len and src[after_tag] == '{') {
                        body_open = after_tag;
                    }
                }
            }

            if (body_open) |bo| {
                // Find matching `}`
                var q = bo + 1;
                var bd: i32 = 1;
                while (q < src.len and bd > 0) : (q += 1) {
                    if (src[q] == '{') bd += 1 else if (src[q] == '}') bd -= 1;
                }
                const body_close = q -| 1;
                if (!matches_type and body_close + 1 < src.len) {
                    if (scanNextCCodeByte(src, body_close + 1)) |ap| {
                        if (extractIdentAt(src, ap)) |alias| {
                            if (std.mem.eql(u8, alias.text, type_name)) matches_type = true;
                        }
                    }
                }
                if (matches_type) {
                    var m = bo + 1;
                    while (m < body_close) {
                        if (extractIdentAt(src, m)) |mid| {
                            if (std.mem.eql(u8, mid.text, member_name)) {
                                const after_m = scanNextCCodeByte(src, mid.next) orelse body_close;
                                if (after_m < body_close and (src[after_m] == ';' or src[after_m] == '[' or src[after_m] == ':' or src[after_m] == '(')) {
                                    const lc = offsetToLineCol1Based(src, m);
                                    return .{ .offset = m, .line_1based = lc.line_1based, .is_prototype = false, .kind_label = "member" };
                                }
                            }
                            m = mid.next;
                        } else m += 1;
                    }
                }
            }
        }
        i += 1;
    }
    return null;
}

fn inferCReceiverType(src: []const u8, cursor_byte: usize, recv_name: []const u8) ?[]const u8 {
    const loc = findCEnclosingFnAndLocals(src, cursor_byte, recv_name) orelse return null;
    const lr = lineRangeContaining(src, loc.offset);
    var prefix = std.mem.trim(u8, src[lr.start..loc.offset], " \t*(&");
    if (std.mem.lastIndexOfScalar(u8, prefix, '(')) |lp| {
        prefix = std.mem.trim(u8, prefix[lp + 1 ..], " \t*(&");
    }
    if (std.mem.lastIndexOfScalar(u8, prefix, ',')) |cm| {
        prefix = std.mem.trim(u8, prefix[cm + 1 ..], " \t*(&");
    }
    // Extract trailing identifier (e.g. `const struct Node *` -> `Node`)
    var end = prefix.len;
    while (end > 0 and !isIdentByte(prefix[end - 1])) : (end -= 1) {}
    var start = end;
    while (start > 0 and isIdentByte(prefix[start - 1])) : (start -= 1) {}
    return if (end > start) prefix[start..end] else null;
}

fn resolveCpp(
    state: *const EditorState,
    alloc: std.mem.Allocator,
    origin_target: TargetRef,
    origin_src: []const u8,
    query: CursorQuery,
    budget: *ScanBudget,
) ?DefinitionLocation {
    const origin_path = if (origin_target.file_idx) |fi| state.workspaceFiles()[fi].path else origin_target.diskPath();

    if (query.kind == .include_path) {
        const t = resolveCIncludeTarget(state, origin_path, query.text) orelse return null;
        return .{ .target = t, .line_1based = 1, .col_1based = 1, .kind_label = "include" };
    }

    // Collect included targets from `origin_src`
    var inc_targets: [24]TargetRef = undefined;
    var inc_count: usize = 0;
    {
        var li: usize = 0;
        while (li < origin_src.len and inc_count < inc_targets.len) {
            const le = std.mem.indexOfScalarPos(u8, origin_src, li, '\n') orelse origin_src.len;
            const ln = std.mem.trimStart(u8, origin_src[li..le], " \t");
            if (std.mem.startsWith(u8, ln, "#include")) {
                if (std.mem.indexOfAny(u8, ln, "\"<")) |q1| {
                    const c2: u8 = if (ln[q1] == '"') '"' else '>';
                    if (std.mem.indexOfScalarPos(u8, ln, q1 + 1, c2)) |q2| {
                        if (resolveCIncludeTarget(state, origin_path, ln[q1 + 1 .. q2])) |itgt| {
                            inc_targets[inc_count] = itgt;
                            inc_count += 1;
                        }
                    }
                }
            }
            li = if (le < origin_src.len) le + 1 else origin_src.len;
        }
    }

    // Member access: `ptr->field`, `obj.field`, or `Class::method`
    if (query.chain_len > 0) {
        const wfs = state.workspaceFiles();
        if (query.sep == .scope) {
            const cls = query.chain[query.chain_len - 1];
            var pat_buf: [128]u8 = undefined;
            const scoped_pat = std.fmt.bufPrint(&pat_buf, "{s}::{s}", .{ cls, query.text }) catch "";
            if (scoped_pat.len > 0) {
                if (std.mem.indexOf(u8, origin_src, scoped_pat)) |pos| {
                    const lc = offsetToLineCol1Based(origin_src, pos + cls.len + 2);
                    return .{ .target = origin_target, .line_1based = lc.line_1based, .col_1based = lc.col_1based, .kind_label = "method" };
                }
                for (0..2) |pass| {
                    const loaded_only = (pass == 0);
                    for (wfs, 0..) |wf, fi| {
                        if (budget.exhausted()) break;
                        if (wf.isSpecial() or wf.language != .cpp) continue;
                        const cs = loadWorkspaceCandidateSource(state, alloc, fi, origin_path, loaded_only, budget) orelse continue;
                        if (std.mem.indexOf(u8, cs, scoped_pat)) |pos| {
                            const lc = offsetToLineCol1Based(cs, pos + cls.len + 2);
                            return .{ .target = TargetRef.fromFileIdx(fi), .line_1based = lc.line_1based, .col_1based = lc.col_1based, .kind_label = "method" };
                        }
                    }
                }
            }
        } else if (query.sep == .arrow or query.sep == .dot) {
            const recv = query.chain[query.chain_len - 1];
            if (inferCReceiverType(origin_src, query.cursor_byte, recv)) |type_name| {
                if (findCStructBodyAndMember(origin_src, type_name, query.text)) |m| {
                    const lc = offsetToLineCol1Based(origin_src, m.offset);
                    return .{ .target = origin_target, .line_1based = lc.line_1based, .col_1based = lc.col_1based, .kind_label = m.kind_label };
                }
                for (inc_targets[0..inc_count]) |itgt| {
                    const cs = loadSourceForTarget(state, alloc, itgt) orelse continue;
                    if (findCStructBodyAndMember(cs, type_name, query.text)) |m| {
                        const lc = offsetToLineCol1Based(cs, m.offset);
                        return .{ .target = itgt, .line_1based = lc.line_1based, .col_1based = lc.col_1based, .kind_label = m.kind_label };
                    }
                }
                for (0..2) |pass| {
                    const loaded_only = (pass == 0);
                    for (wfs, 0..) |wf, fi| {
                        if (budget.exhausted()) break;
                        if (wf.isSpecial() or wf.language != .cpp) continue;
                        const cs = loadWorkspaceCandidateSource(state, alloc, fi, origin_path, loaded_only, budget) orelse continue;
                        if (findCStructBodyAndMember(cs, type_name, query.text)) |m| {
                            const lc = offsetToLineCol1Based(cs, m.offset);
                            return .{ .target = TargetRef.fromFileIdx(fi), .line_1based = lc.line_1based, .col_1based = lc.col_1based, .kind_label = m.kind_label };
                        }
                    }
                }
            }
        }
    }

    // Check if cursor is ALREADY on a C/C++ `{` definition line -> toggle to `;` prototype in header!
    var origin_syms: [16]CSymbolMatch = undefined;
    const origin_sym_n = scanCTopLevelSymbols(origin_src, query.text, &origin_syms);
    var already_on_definition = false;
    for (origin_syms[0..origin_sym_n]) |sm| {
        if (!sm.is_prototype and sm.line_1based == query.line_1based) {
            already_on_definition = true;
            break;
        }
    }

    // 1. Locals / params (when not on top-level def line)
    if (!already_on_definition and query.chain_len == 0) {
        if (findCEnclosingFnAndLocals(origin_src, query.cursor_byte, query.text)) |loc| {
            const lc = offsetToLineCol1Based(origin_src, loc.offset);
            return .{ .target = origin_target, .line_1based = lc.line_1based, .col_1based = lc.col_1based, .kind_label = loc.kind_label };
        }
    }

    // 2. Gather and rank top-level C/C++ candidates across origin, sibling `.c`/`.h`, `#include`s, and workspace
    const wfs = state.workspaceFiles();
    const sibling_idx = findCSiblingFile(state, origin_path);

    var best: ?DefinitionLocation = null;
    const considerSource = struct {
        fn check(
            st: *const EditorState,
            target: TargetRef,
            src_txt: []const u8,
            sym_name: []const u8,
            base_bonus: i32,
            prefer_proto: bool,
            skip_line: u32,
            same_file: bool,
            cur_best: *?DefinitionLocation,
        ) void {
            var syms: [16]CSymbolMatch = undefined;
            const n = scanCTopLevelSymbols(src_txt, sym_name, &syms);
            for (syms[0..n]) |sm| {
                if (same_file and sm.line_1based == skip_line) continue;
                var score: i32 = base_bonus;
                if (prefer_proto) {
                    score += if (sm.is_prototype) 100 else -20;
                } else {
                    score += if (!sm.is_prototype) 100 else 10;
                }
                if (cur_best.* == null or score > cur_best.*.?.score) {
                    const lc = offsetToLineCol1Based(src_txt, sm.offset);
                    cur_best.* = .{
                        .target = target,
                        .line_1based = lc.line_1based,
                        .col_1based = lc.col_1based,
                        .is_prototype = sm.is_prototype,
                        .score = score,
                        .kind_label = sm.kind_label,
                    };
                }
            }
            _ = st;
        }
    }.check;

    considerSource(state, origin_target, origin_src, query.text, 25, already_on_definition, query.line_1based, true, &best);

    if (sibling_idx) |si| {
        if (loadSourceForTarget(state, alloc, TargetRef.fromFileIdx(si))) |sib_src| {
            considerSource(state, TargetRef.fromFileIdx(si), sib_src, query.text, 40, already_on_definition, 0, false, &best);
        }
    }

    for (inc_targets[0..inc_count]) |itgt| {
        if (itgt.sameAs(&origin_target, state)) continue;
        if (loadSourceForTarget(state, alloc, itgt)) |inc_src| {
            considerSource(state, itgt, inc_src, query.text, 30, already_on_definition, 0, false, &best);
        }
    }

    for (0..2) |pass| {
        const loaded_only = (pass == 0);
        for (wfs, 0..) |wf, fi| {
            if (budget.exhausted()) break;
            if (wf.isSpecial() or wf.language != .cpp) continue;
            const ft = TargetRef.fromFileIdx(fi);
            if (ft.sameAs(&origin_target, state)) continue;
            if (sibling_idx != null and sibling_idx.? == fi) continue;
            const ws_src = loadWorkspaceCandidateSource(state, alloc, fi, origin_path, loaded_only, budget) orelse continue;
            considerSource(state, ft, ws_src, query.text, 10, already_on_definition, 0, false, &best);
        }
    }

    return best;
}

// ============================================================================
// Navigation Execution & State Entrypoint
// ============================================================================

fn materializeTargetFileIdx(state: *EditorState, target: TargetRef) ?usize {
    if (target.file_idx) |fi| {
        state.ensureFileLoaded(fi);
        return fi;
    }
    const p = target.diskPath();
    if (p.len == 0 or p.len >= 254) return null;
    if (state.findWorkspaceFileIndexByPath(p)) |existing| {
        state.ensureFileLoaded(existing);
        return existing;
    }
    const new_idx = state.ensureFreeDynamicFileSlot() orelse return null;
    const lang = EditorState.detectLanguageForPath(p);
    state.storeDynamicFileSlot(new_idx, p, lang, false, false, "");
    state.file_count += 1;
    state.rebuildFilePathIndex();
    state.loadFileFromDiskOrFallback(new_idx);
    state.ensureFileLoaded(new_idx);
    return new_idx;
}

/// Resolves Go-to-Definition for C/C++ and Zig at `cursor_offset` inside `pane_slot`
/// and navigates (pushing the current location to `JumpHistory`).
pub fn goToDefinitionAt(
    state: *EditorState,
    pane_slot: usize,
    file_idx_opt: ?usize,
    cursor_offset: usize,
    split_to_side: bool,
) bool {
    const f_idx = file_idx_opt orelse {
        const scratch_txt = state.scratch_buf.slice();
        if (extractCursorQuery(scratch_txt, cursor_offset, .zig)) |q| {
            var notice: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(&notice, "No definition found for '{s}'", .{q.text}) catch "No definition found";
            state.setStatusNotice(msg);
        }
        return false;
    };
    const wfs = state.workspaceFiles();
    if (f_idx >= wfs.len) return false;

    const wf = wfs[f_idx];
    const lang = wf.language;
    if (lang != .zig and lang != .cpp) {
        if (extractCursorQuery(state.buffers[f_idx].slice(), cursor_offset, lang)) |q| {
            if (state.openLinkOrFileUrl(q.text)) return true;
        }
        state.setStatusNotice("Go to Definition currently supports Zig and C/C++ files");
        return false;
    }

    state.ensureFileLoaded(f_idx);
    const origin_buf = &state.buffers[f_idx];
    const origin_src = origin_buf.slice();
    const query = extractCursorQuery(origin_src, cursor_offset, lang) orelse {
        state.setStatusNotice("Place cursor on a symbol, #include, or @import");
        return false;
    };

    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();

    const origin_target = TargetRef.fromFileIdx(f_idx);
    var budget = ScanBudget.initDefault();
    const def_opt: ?DefinitionLocation = switch (lang) {
        .zig => resolveZig(state, arena.allocator(), origin_target, origin_src, query, &budget),
        .cpp => resolveCpp(state, arena.allocator(), origin_target, origin_src, query, &budget),
        else => null,
    };

    const def = def_opt orelse {
        var notice: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&notice, "No definition found for '{s}'", .{query.text}) catch "No definition found";
        state.setStatusNotice(msg);
        return false;
    };

    const dest_idx = materializeTargetFileIdx(state, def.target) orelse {
        state.setStatusNotice("Unable to open target definition file");
        return false;
    };

    // Save current jump point so `Ctrl+-` (`navigateBack`) returns here cleanly
    const cur_lc = origin_buf.offsetToLineCol(@min(cursor_offset, origin_buf.len));
    state.pushJumpHistory(
        pane_slot,
        wf.path,
        @intCast(cur_lc.line + 1),
        @intCast(cur_lc.col + 1),
    );

    if (split_to_side) {
        state.ensureBufferInOpenList(dest_idx);
        state.splitPaneDirection(pane_slot, false, false, dest_idx, null);
    } else {
        state.openFileInPane(pane_slot, dest_idx);
    }

    const dest_buf = &state.buffers[dest_idx];
    dest_buf.jumpToLineCol(def.line_1based, def.col_1based);
    state.doc.cursor_line = def.line_1based;
    state.doc.cursor_col = def.col_1based;
    state.ui_ctx.focused_id = EditorState.editorWidgetIdForPane(state.effectiveActivePaneSlot());

    const dest_name = state.workspaceFiles()[dest_idx].name;
    var notice_buf: [96]u8 = undefined;
    const msg = std.fmt.bufPrint(&notice_buf, "Go to {s}: {s}:{d}", .{
        def.kind_label,
        dest_name,
        def.line_1based,
    }) catch "Navigated to definition";
    state.setStatusNotice(msg);
    state.ui_ctx.invalidateWindow();
    return true;
}

// ============================================================================
// Unit Tests
// ============================================================================

fn initTestEditorState(pctx: *platform.PlatformContext) !*EditorState {
    const state = try std.testing.allocator.create(EditorState);
    state.* = .{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    state.initResources(pctx);
    const iso_ws = "/__nonexistent_goto_def_test_ws__";
    @memcpy(state.doc.workspace_root_buf[0..iso_ws.len], iso_ws);
    state.doc.workspace_root_buf[iso_ws.len] = 0;
    state.doc.workspace_root_len = @intCast(iso_ws.len);
    return state;
}

fn addTestWorkspaceFile(state: *EditorState, rel_path: []const u8, lang: CodeLanguage, src: []const u8) usize {
    const idx = state.file_count;
    state.ensureFileSlot(idx);
    state.storeDynamicFileSlot(idx, rel_path, lang, false, false, src);
    const b = state.ensureBufferSlotInit(idx);
    b.resetWithSlice(src);
    state.saved_versions[idx] = b.edit_version;
    state.loaded_from_disk[idx] = true;
    state.file_count += 1;
    state.rebuildFilePathIndex();
    return idx;
}

test "GoToDefinition: Zig @import, build.zig modules, typed receiver methods, and locals" {
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0, .start_empty_workspace = true };
    pctx.bindHostStores(&store, &snap);

    const state = try initTestEditorState(&pctx);
    defer {
        state.deinitResources();
        std.testing.allocator.destroy(state);
    }

    const build_src =
        "const std = @import(\"std\");\n" ++
        "pub fn build(b: *std.Build) void {\n" ++
        "    const core = b.addModule(\"corelib\", .{ .root_source_file = b.path(\"src/core/mod.zig\") });\n" ++
        "    _ = core;\n" ++
        "}\n";
    _ = addTestWorkspaceFile(state, "build.zig", .zig, build_src);

    const core_src =
        "pub const Buffer = struct {\n" ++
        "    len: usize = 0,\n" ++
        "    pub fn reset(self: *Buffer, n: usize) void {\n" ++
        "        self.len = n;\n" ++
        "    }\n" ++
        "};\n";
    const core_idx = addTestWorkspaceFile(state, "src/core/mod.zig", .zig, core_src);

    const helper_src =
        "pub fn addOne(v: usize) usize {\n" ++
        "    return v + 1;\n" ++
        "}\n";
    const helper_idx = addTestWorkspaceFile(state, "src/helper.zig", .zig, helper_src);

    const main_src =
        "const core = @import(\"corelib\");\n" ++
        "const helper = @import(\"./helper.zig\");\n" ++
        "pub fn run(item_count: usize) void {\n" ++
        "    var b: core.Buffer = .{};\n" ++
        "    b.reset(item_count);\n" ++
        "    _ = helper.addOne(item_count);\n" ++
        "}\n";
    const main_idx = addTestWorkspaceFile(state, "src/main.zig", .zig, main_src);

    // 1. `@import("corelib")` -> build.zig module `src/core/mod.zig`
    state.openFileInPane(0, main_idx);
    const imp_off = std.mem.indexOf(u8, main_src, "corelib").?;
    try std.testing.expect(goToDefinitionAt(state, 0, main_idx, imp_off, false));
    try std.testing.expectEqual(@as(?usize, core_idx), state.paneActiveFile(0));

    // Navigate back (`Ctrl+-`) returns cleanly to `src/main.zig`
    state.navigateBack();
    try std.testing.expectEqual(@as(?usize, main_idx), state.paneActiveFile(0));

    // 2. Typed receiver `b.reset(item_count)` -> `Buffer.reset` in `src/core/mod.zig:3`
    const reset_off = std.mem.indexOf(u8, main_src, "reset").?;
    try std.testing.expect(goToDefinitionAt(state, 0, main_idx, reset_off, false));
    try std.testing.expectEqual(@as(?usize, core_idx), state.paneActiveFile(0));
    try std.testing.expectEqual(@as(usize, 2), state.buffers[core_idx].offsetToLineCol(state.buffers[core_idx].cursor).line); // 0-based line 2 == line 3

    // 3. Qualified import call `helper.addOne(...)` -> `src/helper.zig:1`
    state.openFileInPane(0, main_idx);
    const add_off = std.mem.indexOf(u8, main_src, "addOne").?;
    try std.testing.expect(goToDefinitionAt(state, 0, main_idx, add_off, false));
    try std.testing.expectEqual(@as(?usize, helper_idx), state.paneActiveFile(0));

    // 4. Local parameter `item_count` inside `main.zig` -> stays in `main.zig` at parameter line 3
    state.openFileInPane(0, main_idx);
    const ic_call = std.mem.lastIndexOf(u8, main_src, "item_count").?;
    try std.testing.expect(goToDefinitionAt(state, 0, main_idx, ic_call, false));
    try std.testing.expectEqual(@as(?usize, main_idx), state.paneActiveFile(0));
    try std.testing.expectEqual(@as(usize, 2), state.buffers[main_idx].offsetToLineCol(state.buffers[main_idx].cursor).line);
}

test "GoToDefinition: C #include, multiline typedef struct, ptr->field, and bidirectional .h <-> .c toggle" {
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0, .start_empty_workspace = true };
    pctx.bindHostStores(&store, &snap);

    const state = try initTestEditorState(&pctx);
    defer {
        state.deinitResources();
        std.testing.allocator.destroy(state);
    }

    const hdr_src =
        "#ifndef WIDGET_H\n" ++
        "#define WIDGET_H\n" ++
        "#define MAX_WIDGETS 16\n" ++
        "typedef struct {\n" ++
        "    int width;\n" ++
        "    int height;\n" ++
        "} Widget;\n" ++
        "int compute_area(const Widget *w);\n" ++
        "#endif\n";
    const hdr_idx = addTestWorkspaceFile(state, "include/widget.h", .cpp, hdr_src);

    const c_src =
        "#include \"widget.h\"\n" ++
        "int compute_area(const Widget *w) {\n" ++
        "    return w->height + MAX_WIDGETS;\n" ++
        "}\n";
    const c_idx = addTestWorkspaceFile(state, "src/widget.c", .cpp, c_src);

    // 1. `#include "widget.h"` opens `include/widget.h`
    state.openFileInPane(0, c_idx);
    const inc_off = std.mem.indexOf(u8, c_src, "widget.h").?;
    try std.testing.expect(goToDefinitionAt(state, 0, c_idx, inc_off, false));
    try std.testing.expectEqual(@as(?usize, hdr_idx), state.paneActiveFile(0));

    // 2. From prototype `compute_area` in `widget.h` -> jumps to definition `{` in `widget.c:2`
    const proto_off = std.mem.indexOf(u8, hdr_src, "compute_area").?;
    try std.testing.expect(goToDefinitionAt(state, 0, hdr_idx, proto_off, false));
    try std.testing.expectEqual(@as(?usize, c_idx), state.paneActiveFile(0));
    try std.testing.expectEqual(@as(usize, 1), state.buffers[c_idx].offsetToLineCol(state.buffers[c_idx].cursor).line);

    // 3. Pressing F12 again while ON the `{` definition line in `widget.c` toggles back to prototype in `widget.h:8`!
    const def_off = std.mem.indexOf(u8, c_src, "compute_area").?;
    try std.testing.expect(goToDefinitionAt(state, 0, c_idx, def_off, false));
    try std.testing.expectEqual(@as(?usize, hdr_idx), state.paneActiveFile(0));
    try std.testing.expectEqual(@as(usize, 7), state.buffers[hdr_idx].offsetToLineCol(state.buffers[hdr_idx].cursor).line);

    // 4. `w->height` inside `widget.c` resolves multiline `typedef struct { ... } Widget;` -> `int height;` (line 6 / 0-based 5)
    state.openFileInPane(0, c_idx);
    const field_off = std.mem.indexOf(u8, c_src, "height").?;
    try std.testing.expect(goToDefinitionAt(state, 0, c_idx, field_off, false));
    try std.testing.expectEqual(@as(?usize, hdr_idx), state.paneActiveFile(0));
    try std.testing.expectEqual(@as(usize, 5), state.buffers[hdr_idx].offsetToLineCol(state.buffers[hdr_idx].cursor).line);

    // 5. `#define MAX_WIDGETS` resolves to `widget.h:3` (0-based 2)
    state.openFileInPane(0, c_idx);
    const macro_off = std.mem.indexOf(u8, c_src, "MAX_WIDGETS").?;
    try std.testing.expect(goToDefinitionAt(state, 0, c_idx, macro_off, false));
    try std.testing.expectEqual(@as(?usize, hdr_idx), state.paneActiveFile(0));
    try std.testing.expectEqual(@as(usize, 2), state.buffers[hdr_idx].offsetToLineCol(state.buffers[hdr_idx].cursor).line);
}

test "GoToDefinition: Zig file-as-struct std.Build methods, return-type inference, and ScanBudget stall prevention" {
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0, .start_empty_workspace = true };
    pctx.bindHostStores(&store, &snap);

    const state = try initTestEditorState(&pctx);
    defer {
        state.deinitResources();
        std.testing.allocator.destroy(state);
    }

    const std_src =
        "pub const Build = @import(\"Build.zig\");\n";
    _ = addTestWorkspaceFile(state, "assets/zig/lib/std/std.zig", .zig, std_src);

    const module_src =
        "pub fn addLibraryPath(self: *Module, path: []const u8) void {\n" ++
        "    _ = self;\n" ++
        "    _ = path;\n" ++
        "}\n";
    const mod_idx = addTestWorkspaceFile(state, "assets/zig/lib/std/Build/Module.zig", .zig, module_src);

    const std_build_src =
        "pub const Module = @import(\"Build/Module.zig\");\n" ++
        "pub fn addModule(b: *@This(), name: []const u8) *Module {\n" ++
        "    _ = b;\n" ++
        "    _ = name;\n" ++
        "    return undefined;\n" ++
        "}\n" ++
        "pub fn standardTargetOptions(b: *@This()) u32 {\n" ++
        "    _ = b;\n" ++
        "    return 0;\n" ++
        "}\n";
    const std_build_idx = addTestWorkspaceFile(state, "assets/zig/lib/std/Build.zig", .zig, std_build_src);

    const user_build_src =
        "const std = @import(\"std\");\n" ++
        "pub fn build(b: *std.Build) void {\n" ++
        "    _ = b.standardTargetOptions();\n" ++
        "    const skia_mod = b.addModule(\"skia\");\n" ++
        "    skia_mod.addLibraryPath(\"lib\");\n" ++
        "    _ = completelyUnknownSymbolXYZ;\n" ++
        "}\n";
    const user_build_idx = addTestWorkspaceFile(state, "build.zig", .zig, user_build_src);

    // Populate 600 synthetic files under `assets/zig/lib/` to reproduce large workspace conditions
    for (0..600) |i| {
        const slot = state.ensureFreeDynamicFileSlot() orelse break;
        var pbuf: [64]u8 = undefined;
        const rel = std.fmt.bufPrint(&pbuf, "assets/zig/lib/unused_{d}.zig", .{i}) catch continue;
        state.storeDynamicFileSlot(slot, rel, .zig, false, false, "");
        state.file_count += 1;
    }
    state.rebuildFilePathIndex();

    // 1. Clicking `Build` in `b: *std.Build` follows `pub const Build = @import("Build.zig")`
    state.openFileInPane(0, user_build_idx);
    const build_tok = std.mem.indexOf(u8, user_build_src, "std.Build").? + "std.".len;
    try std.testing.expect(goToDefinitionAt(state, 0, user_build_idx, build_tok, false));
    try std.testing.expectEqual(@as(?usize, std_build_idx), state.paneActiveFile(0));

    // 2. `b.standardTargetOptions()` resolves `*std.Build` -> file-as-struct `assets/zig/lib/std/Build.zig:7`
    state.openFileInPane(0, user_build_idx);
    const sto_off = std.mem.indexOf(u8, user_build_src, "standardTargetOptions").?;
    try std.testing.expect(goToDefinitionAt(state, 0, user_build_idx, sto_off, false));
    try std.testing.expectEqual(@as(?usize, std_build_idx), state.paneActiveFile(0));
    try std.testing.expectEqual(@as(usize, 6), state.buffers[std_build_idx].offsetToLineCol(state.buffers[std_build_idx].cursor).line);

    // 3. `const skia_mod = b.addModule(...); skia_mod.addLibraryPath(...)` infers return type `*Module` -> `Build/Module.zig:1`
    state.openFileInPane(0, user_build_idx);
    const alp_off = std.mem.indexOf(u8, user_build_src, "addLibraryPath").?;
    try std.testing.expect(goToDefinitionAt(state, 0, user_build_idx, alp_off, false));
    try std.testing.expectEqual(@as(?usize, mod_idx), state.paneActiveFile(0));
    try std.testing.expectEqual(@as(usize, 0), state.buffers[mod_idx].offsetToLineCol(state.buffers[mod_idx].cursor).line);

    // 4. Unresolved symbol in a 600+ file workspace must complete well inside watchdog budget (< 150ms)
    state.openFileInPane(0, user_build_idx);
    const unk_off = std.mem.indexOf(u8, user_build_src, "completelyUnknownSymbolXYZ").?;
    const t0 = platform.profiler.nowNs();
    try std.testing.expect(!goToDefinitionAt(state, 0, user_build_idx, unk_off, false));
    const elapsed_ms = (platform.profiler.nowNs() - t0) / std.time.ns_per_ms;
    try std.testing.expect(elapsed_ms < 150);
}
