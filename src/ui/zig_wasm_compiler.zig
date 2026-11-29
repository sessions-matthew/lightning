//! Embedded Zig-to-WebAssembly (`wasm32-wasi`) Compiler & AST/ZIR Diagnostics
//! (`src/ui/zig_wasm_compiler.zig`).
//!
//! Uses Zig 0.17.0's built-in `std.zig` frontend (`Ast`, `AstGen`, `Zir`,
//! `ErrorBundle`, `number_literal`, `string_literal`) to provide on-device
//! `zig fmt`, `zig ast-check`, `zig build-exe`, `zig run`, and `zig test`
//! targeting runnable WASI 1.0 `.wasm` binaries inside `WasmShell`.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const has_embedded_zig_compiler = (builtin.os.tag == .ios) or
    (builtin.os.tag == .linux and (builtin.abi == .android or builtin.abi == .androideabi));
const Ast = std.zig.Ast;
const Zir = std.zig.Zir;
const AstGen = std.zig.AstGen;
const ErrorBundle = std.zig.ErrorBundle;

/// Invokes the real embedded Zig 0.17.0 self-hosted (`-Dno-llvm`) stage3 compiler
/// in-process on an isolated worker thread, capturing all stdout/stderr into
/// `output_buf` and returning the CLI exit code.
pub fn invokeRealZigCompiler(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    zig_lib_dir: []const u8,
    cache_dir: []const u8,
    output_buf: *std.ArrayListUnmanaged(u8),
) !u8 {
    return invokeRealZigCompilerStreaming(allocator, argv, zig_lib_dir, cache_dir, output_buf, .{});
}

/// Invokes the embedded Zig 0.17.0 compiler (or host `zig` CLI fallback), streaming
/// compiler output chunks live to `stream` and optionally appending into `output_buf`.
pub fn invokeRealZigCompilerStreaming(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    zig_lib_dir: []const u8,
    cache_dir: []const u8,
    output_buf: ?*std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) !u8 {
    if (argv.len == 0) return 1;

    var args_list = std.ArrayListUnmanaged([:0]const u8).empty;
    defer {
        for (args_list.items) |s| allocator.free(s);
        args_list.deinit(allocator);
    }

    try args_list.append(allocator, try allocator.dupeSentinel(u8, "zig", 0));

    const sub = argv[0];
    const is_compile_cmd = std.mem.eql(u8, sub, "build-exe") or
        std.mem.eql(u8, sub, "build-lib") or
        std.mem.eql(u8, sub, "build-obj") or
        std.mem.eql(u8, sub, "test") or
        std.mem.eql(u8, sub, "test-obj") or
        std.mem.eql(u8, sub, "run") or
        std.mem.eql(u8, sub, "cc") or
        std.mem.eql(u8, sub, "c++") or
        std.mem.eql(u8, sub, "translate-c");

    var has_llvm_flag = false;
    var has_lld_flag = false;
    var has_jobs_flag = false;
    var has_color_flag = false;
    var has_lib_dir = false;
    var has_cache_dir = false;
    var has_global_cache_dir = false;
    var sep_index: usize = argv.len;

    for (argv, 0..) |a, idx| {
        if (idx > 0 and std.mem.eql(u8, a, "--")) {
            sep_index = idx;
            break;
        }
        if (std.mem.eql(u8, a, "-fno-llvm") or std.mem.eql(u8, a, "-fllvm")) has_llvm_flag = true;
        if (std.mem.eql(u8, a, "-fno-lld") or std.mem.eql(u8, a, "-flld")) has_lld_flag = true;
        if (std.mem.startsWith(u8, a, "-j")) has_jobs_flag = true;
        if (std.mem.eql(u8, a, "--color") or std.mem.startsWith(u8, a, "--color=")) has_color_flag = true;
        if (std.mem.eql(u8, a, "--zig-lib-dir") or std.mem.startsWith(u8, a, "--zig-lib-dir=")) has_lib_dir = true;
        if (std.mem.eql(u8, a, "--cache-dir") or std.mem.startsWith(u8, a, "--cache-dir=")) has_cache_dir = true;
        if (std.mem.eql(u8, a, "--global-cache-dir") or std.mem.startsWith(u8, a, "--global-cache-dir=")) has_global_cache_dir = true;
    }

    for (argv[0..sep_index]) |a| {
        try args_list.append(allocator, try allocator.dupeSentinel(u8, a, 0));
    }

    if (is_compile_cmd) {
        if (!has_llvm_flag) try args_list.append(allocator, try allocator.dupeSentinel(u8, "-fno-llvm", 0));
        if (!has_lld_flag) try args_list.append(allocator, try allocator.dupeSentinel(u8, "-fno-lld", 0));
        if (!has_jobs_flag) try args_list.append(allocator, try allocator.dupeSentinel(u8, "-j1", 0));
        if (!has_color_flag) {
            try args_list.append(allocator, try allocator.dupeSentinel(u8, "--color", 0));
            try args_list.append(allocator, try allocator.dupeSentinel(u8, "off", 0));
        }
        if (!has_lib_dir and zig_lib_dir.len > 0) {
            try args_list.append(allocator, try allocator.dupeSentinel(u8, "--zig-lib-dir", 0));
            try args_list.append(allocator, try allocator.dupeSentinel(u8, zig_lib_dir, 0));
        }
        if (!has_cache_dir and cache_dir.len > 0) {
            try args_list.append(allocator, try allocator.dupeSentinel(u8, "--cache-dir", 0));
            try args_list.append(allocator, try allocator.dupeSentinel(u8, cache_dir, 0));
        }
        if (!has_global_cache_dir and cache_dir.len > 0) {
            try args_list.append(allocator, try allocator.dupeSentinel(u8, "--global-cache-dir", 0));
            try args_list.append(allocator, try allocator.dupeSentinel(u8, cache_dir, 0));
        }
    }

    if (sep_index < argv.len) {
        for (argv[sep_index..]) |a| {
            try args_list.append(allocator, try allocator.dupeSentinel(u8, a, 0));
        }
    }

    const env_pairs = [_][2][]const u8{
        .{ "ZIG_LIB_DIR", zig_lib_dir },
        .{ "ZIG_LOCAL_CACHE_DIR", cache_dir },
        .{ "ZIG_GLOBAL_CACHE_DIR", cache_dir },
        .{ "XDG_CACHE_HOME", cache_dir },
        .{ "HOME", cache_dir },
        .{ "NO_COLOR", "1" },
    };

    if (comptime builtin.cpu.arch.isWasm()) {
        const msg = "Real Zig subprocess compilation is unavailable inside the WebAssembly runtime.\n";
        if (output_buf) |ob| ob.appendSlice(allocator, msg) catch {};
        stream.write(msg);
        return error.UnsupportedOnWasm;
    } else if (comptime has_embedded_zig_compiler) {
        const zig_stage3 = @import("zig_compiler");
        return try zig_stage3.runInProcessStreaming(
            args_list.items,
            &env_pairs,
            output_buf,
            allocator,
            stream.ctx,
            stream.write_fn,
        );
    }

    var cli_argv = std.ArrayListUnmanaged([]const u8).empty;
    defer cli_argv.deinit(allocator);
    for (args_list.items) |a| {
        try cli_argv.append(allocator, a);
    }
    var threaded = std.Io.Threaded.init(allocator, .{
        .environ = if (builtin.os.tag == .windows) .empty else .{ .block = .{ .slice = std.mem.span(std.c.environ) } },
    });
    defer threaded.deinit();
    const res = try std.process.run(allocator, threaded.io(), .{
        .argv = cli_argv.items,
    });
    defer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }
    if (res.stdout.len > 0) {
        if (output_buf) |ob| try ob.appendSlice(allocator, res.stdout);
        stream.write(res.stdout);
    }
    if (res.stderr.len > 0) {
        if (output_buf) |ob| try ob.appendSlice(allocator, res.stderr);
        stream.write(res.stderr);
    }
    return switch (res.term) {
        .exited => |code| code,
        else => 1,
    };
}

pub const WasmValType = enum(u8) {
    i32 = 0x7F,
    i64 = 0x7E,
    f32 = 0x7D,
    f64 = 0x7C,
};

pub const CompileOptions = struct {
    src_path: []const u8 = "main.zig",
    include_tests: bool = false,
};

pub const CompileResult = struct {
    wasm_bytes: []u8,
    test_names: [][]u8 = &.{},

    pub fn deinit(self: *CompileResult, allocator: std.mem.Allocator) void {
        allocator.free(self.wasm_bytes);
        for (self.test_names) |tn| allocator.free(tn);
        if (self.test_names.len > 0) allocator.free(self.test_names);
        self.* = undefined;
    }
};

// ============================================================================
// LEB128 & WASM Binary Section Writers
// ============================================================================

fn appendUleb(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, val: u32) !void {
    var v = val;
    while (true) {
        var b: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try list.append(alloc, b);
        if (v == 0) break;
    }
}

fn appendSleb64(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, val: i64) !void {
    var v = val;
    while (true) {
        var b: u8 = @intCast(v & 0x7F);
        v >>= 7;
        const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
        if (!done) b |= 0x80;
        try list.append(alloc, b);
        if (done) break;
    }
}

fn appendSleb32(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, val: i32) !void {
    try appendSleb64(list, alloc, val);
}

fn appendStrWithLen(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    try appendUleb(list, alloc, @intCast(s.len));
    try list.appendSlice(alloc, s);
}

fn appendSection(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, sec_id: u8, payload: []const u8) !void {
    try out.append(alloc, sec_id);
    try appendUleb(out, alloc, @intCast(payload.len));
    try out.appendSlice(alloc, payload);
}

// ============================================================================
// Official Zig 0.17.0 Formatting & AST/ZIR Diagnostics
// ============================================================================

fn appendParseErrors(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    src_path: []const u8,
    diag_out: *std.ArrayListUnmanaged(u8),
) !void {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    for (tree.errors) |err| {
        const loc = tree.tokenLocation(0, err.token);
        aw.writer.print("{s}:{d}:{d}: error: ", .{ src_path, loc.line + 1, loc.column + 1 }) catch return error.OutOfMemory;
        tree.renderError(err, &aw.writer) catch return error.OutOfMemory;
        aw.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    try diag_out.appendSlice(allocator, aw.written());
}

/// Formats Zig source code using `std.zig.Ast.parse` and `Ast.renderAlloc`.
/// Returns `null` and writes diagnostics to `diag_out` if syntax errors exist.
pub fn formatZigSource(
    allocator: std.mem.Allocator,
    source: []const u8,
    diag_out: *std.ArrayListUnmanaged(u8),
) !?[]u8 {
    const source_z = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(source_z);

    var tree = try Ast.parse(allocator, source_z, .{ .mode = .zig });
    defer tree.deinit(allocator);

    if (tree.errors.len > 0) {
        try appendParseErrors(allocator, &tree, "source.zig", diag_out);
        return null;
    }
    return try tree.renderAlloc(allocator);
}

/// Runs Zig 0.17.0 `Ast.parse` + `AstGen.generate` (ZIR lowering) and formats any
/// diagnostics with `std.zig.ErrorBundle` into `diag_out`.
pub fn astCheckZigSource(
    allocator: std.mem.Allocator,
    src_path: []const u8,
    source: []const u8,
    diag_out: *std.ArrayListUnmanaged(u8),
) !bool {
    const source_z = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(source_z);

    var tree = try Ast.parse(allocator, source_z, .{ .mode = .zig });
    defer tree.deinit(allocator);

    if (tree.errors.len > 0) {
        try appendParseErrors(allocator, &tree, src_path, diag_out);
        return false;
    }

    var zir = try AstGen.generate(allocator, tree);
    defer zir.deinit(allocator);

    if (zir.hasCompileErrors()) {
        var wip = try ErrorBundle.Wip.init(allocator);
        var wip_active = true;
        defer if (wip_active) wip.deinit();

        try wip.addZirErrorMessages(zir, tree, source_z, src_path);
        var eb = try wip.toOwnedBundle("");
        wip_active = false;
        defer eb.deinit(allocator);

        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        eb.renderToWriter(.{}, &aw.writer) catch return error.OutOfMemory;
        try diag_out.appendSlice(allocator, aw.written());
        return false;
    }
    return true;
}

// ============================================================================
// Compiler IR Metadata & Type Mapping
// ============================================================================

const FnSigKey = struct {
    param_len: u8 = 0,
    params: [16]WasmValType = @splat(.i32),
    result_len: u8 = 0,
    result: WasmValType = .i32,

    fn eql(a: FnSigKey, b: FnSigKey) bool {
        if (a.param_len != b.param_len or a.result_len != b.result_len) return false;
        if (a.result_len > 0 and a.result != b.result) return false;
        for (0..a.param_len) |i| {
            if (a.params[i] != b.params[i]) return false;
        }
        return true;
    }
};

const ConstKind = union(enum) {
    int: i64,
    float: f64,
    bool_val: bool,
    str: []const u8,
};

const ConstDef = struct {
    name: []const u8,
    kind: ConstKind,
};

const ParamInfo = struct {
    name: []const u8,
    ty: WasmValType,
};

const FnDef = struct {
    name: []const u8,
    is_pub: bool = false,
    is_export: bool = false,
    is_test: bool = false,
    param_count: u8 = 0,
    params: [16]ParamInfo = undefined,
    ret_ty: ?WasmValType = null,
    body_node: Ast.Node.Index,
    wasm_func_idx: u32 = 0,
    type_idx: u32 = 0,
};

const LocalVar = struct {
    name: []const u8,
    slot: u32,
    ty: WasmValType,
};

const LoopCtx = struct {
    break_ctrl_depth: usize,
    continue_ctrl_depth: usize,
};

const DataSlice = struct {
    ptr: u32,
    len: u32,
};

const LowerError = error{
    OutOfMemory,
    CompileError,
};

const FuncIdxImportCount: u32 = 2; // 0: fd_write, 1: proc_exit
const HelperWriteBytesIdx: u32 = 2;
const HelperWriteI64Idx: u32 = 3;
const FirstUserFuncIdx: u32 = 4;

// ============================================================================
// AST-to-WASM 1.0 Bytecode Compiler
// ============================================================================

const Compiler = struct {
    alloc: std.mem.Allocator,
    tree: *const Ast,
    src_path: []const u8,
    diag_out: *std.ArrayListUnmanaged(u8),

    types: std.ArrayListUnmanaged(FnSigKey) = .empty,
    consts: std.ArrayListUnmanaged(ConstDef) = .empty,
    funcs: std.ArrayListUnmanaged(FnDef) = .empty,
    test_names: std.ArrayListUnmanaged([]u8) = .empty,
    data_bytes: std.ArrayListUnmanaged(u8) = .empty,
    data_base_addr: u32 = 256,

    fn deinit(self: *Compiler) void {
        self.types.deinit(self.alloc);
        for (self.consts.items) |cd| {
            switch (cd.kind) {
                .str => |s| self.alloc.free(s),
                else => {},
            }
        }
        self.consts.deinit(self.alloc);
        self.funcs.deinit(self.alloc);
        for (self.test_names.items) |tn| self.alloc.free(tn);
        self.test_names.deinit(self.alloc);
        self.data_bytes.deinit(self.alloc);
    }

    fn failAtNode(self: *Compiler, node: Ast.Node.Index, comptime fmt: []const u8, args: anytype) LowerError {
        const tok = self.tree.nodeMainToken(node);
        const loc = self.tree.tokenLocation(0, tok);
        var buf: [512]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "{s}:{d}:{d}: error: ", .{
            self.src_path,
            loc.line + 1,
            loc.column + 1,
        }) catch "error: ";
        try self.diag_out.appendSlice(self.alloc, head);
        var msg_buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, fmt, args) catch "unsupported Zig construct for wasm32-wasi target";
        try self.diag_out.appendSlice(self.alloc, msg);
        try self.diag_out.append(self.alloc, '\n');
        return error.CompileError;
    }

    fn internSig(self: *Compiler, key: FnSigKey) !u32 {
        for (self.types.items, 0..) |existing, i| {
            if (existing.eql(key)) return @intCast(i);
        }
        const idx: u32 = @intCast(self.types.items.len);
        try self.types.append(self.alloc, key);
        return idx;
    }

    fn internData(self: *Compiler, slice: []const u8) !DataSlice {
        if (slice.len == 0) return .{ .ptr = self.data_base_addr, .len = 0 };
        if (std.mem.indexOf(u8, self.data_bytes.items, slice)) |pos| {
            return .{
                .ptr = self.data_base_addr + @as(u32, @intCast(pos)),
                .len = @intCast(slice.len),
            };
        }
        const ptr = self.data_base_addr + @as(u32, @intCast(self.data_bytes.items.len));
        try self.data_bytes.appendSlice(self.alloc, slice);
        return .{ .ptr = ptr, .len = @intCast(slice.len) };
    }

    fn findConst(self: *const Compiler, name: []const u8) ?ConstDef {
        for (self.consts.items) |cd| {
            if (std.mem.eql(u8, cd.name, name)) return cd;
        }
        return null;
    }

    fn findUserFunc(self: *const Compiler, name: []const u8) ?*const FnDef {
        for (self.funcs.items) |*f| {
            if (!f.is_test and std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }

    fn parseTypeNode(self: *const Compiler, opt_node: Ast.Node.OptionalIndex) ?WasmValType {
        const node = opt_node.unwrap() orelse return .i32;
        return self.parseTypeExpr(node);
    }

    fn parseTypeExpr(self: *const Compiler, node: Ast.Node.Index) ?WasmValType {
        switch (self.tree.nodeTag(node)) {
            .identifier => {
                const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
                if (std.mem.eql(u8, name, "void") or std.mem.eql(u8, name, "noreturn")) return null;
                if (std.mem.eql(u8, name, "i64") or std.mem.eql(u8, name, "u64")) return .i64;
                if (std.mem.eql(u8, name, "f32")) return .f32;
                if (std.mem.eql(u8, name, "f64") or std.mem.eql(u8, name, "comptime_float")) return .f64;
                return .i32;
            },
            .error_union => {
                _, const payload = self.tree.nodeData(node).node_and_node;
                return self.parseTypeExpr(payload);
            },
            .optional_type => return .i32,
            .ptr_type, .ptr_type_aligned, .ptr_type_sentinel, .ptr_type_bit_range => return .i32,
            else => return .i32,
        }
    }

    fn evalConstExpr(self: *Compiler, node: Ast.Node.Index) ?ConstKind {
        switch (self.tree.nodeTag(node)) {
            .number_literal => {
                const slice = self.tree.tokenSlice(self.tree.nodeMainToken(node));
                switch (std.zig.number_literal.parseNumberLiteral(slice)) {
                    .int => |u| return .{ .int = @bitCast(u) },
                    .float => return .{ .float = std.fmt.parseFloat(f64, slice) catch 0.0 },
                    else => return null,
                }
            },
            .char_literal => {
                const slice = self.tree.tokenSlice(self.tree.nodeMainToken(node));
                switch (std.zig.string_literal.parseCharLiteral(slice)) {
                    .success => |cp| return .{ .int = @intCast(cp) },
                    else => return null,
                }
            },
            .string_literal => {
                const raw = self.tree.tokenSlice(self.tree.nodeMainToken(node));
                const unesc = std.zig.string_literal.parseAlloc(self.alloc, raw) catch return null;
                return .{ .str = unesc };
            },
            .identifier => {
                const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
                if (std.mem.eql(u8, name, "true")) return .{ .bool_val = true };
                if (std.mem.eql(u8, name, "false")) return .{ .bool_val = false };
                if (self.findConst(name)) |cd| {
                    return switch (cd.kind) {
                        .str => |s| .{ .str = self.alloc.dupe(u8, s) catch return null },
                        else => cd.kind,
                    };
                }
                return null;
            },
            .negation, .negation_wrap => {
                const inner = self.evalConstExpr(self.tree.nodeData(node).node) orelse return null;
                return switch (inner) {
                    .int => |v| .{ .int = -%v },
                    .float => |v| .{ .float = -v },
                    else => null,
                };
            },
            .grouped_expression => {
                const inner, _ = self.tree.nodeData(node).node_and_token;
                return self.evalConstExpr(inner);
            },
            else => return null,
        }
    }

    fn collectRootDecls(self: *Compiler, include_tests: bool) !void {
        // Reserve fixed signatures 0..3 matching imports + runtime helpers
        _ = try self.internSig(.{
            .param_len = 4,
            .params = .{ .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32 },
            .result_len = 1,
            .result = .i32,
        }); // 0: fd_write
        _ = try self.internSig(.{
            .param_len = 1,
            .params = .{ .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32 },
            .result_len = 0,
        }); // 1: proc_exit
        _ = try self.internSig(.{
            .param_len = 2,
            .params = .{ .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32 },
            .result_len = 0,
        }); // 2: __zig_write_bytes
        _ = try self.internSig(.{
            .param_len = 1,
            .params = .{ .i64, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32 },
            .result_len = 0,
        }); // 3: __zig_write_i64

        for (self.tree.rootDecls()) |decl| {
            switch (self.tree.nodeTag(decl)) {
                .global_var_decl, .local_var_decl, .aligned_var_decl, .simple_var_decl => {
                    const vd = self.tree.fullVarDecl(decl) orelse continue;
                    const name_tok = vd.ast.mut_token + 1;
                    const name = self.tree.tokenSlice(name_tok);
                    if (vd.ast.init_node.unwrap()) |init_node| {
                        if (self.evalConstExpr(init_node)) |ck| {
                            try self.consts.append(self.alloc, .{ .name = name, .kind = ck });
                        }
                    }
                },
                .fn_decl => {
                    var pbuf: [1]Ast.Node.Index = undefined;
                    const fp = self.tree.fullFnProto(&pbuf, decl) orelse continue;
                    const name_tok = fp.name_token orelse continue;
                    const fn_name = self.tree.tokenSlice(name_tok);
                    _, const body_node = self.tree.nodeData(decl).node_and_node;

                    var fdef = FnDef{
                        .name = fn_name,
                        .is_pub = (fp.visib_token != null),
                        .is_export = (fp.extern_export_inline_token != null and
                            self.tree.tokenTag(fp.extern_export_inline_token.?) == .keyword_export),
                        .ret_ty = self.parseTypeNode(fp.ast.return_type),
                        .body_node = body_node,
                        .wasm_func_idx = FirstUserFuncIdx + @as(u32, @intCast(self.funcs.items.len)),
                    };

                    var sig_key = FnSigKey{
                        .result_len = if (fdef.ret_ty != null) 1 else 0,
                        .result = fdef.ret_ty orelse .i32,
                    };
                    var it = fp.iterate(self.tree);
                    while (it.next()) |param| {
                        if (fdef.param_count >= 16) break;
                        const p_name = if (param.name_token) |nt| self.tree.tokenSlice(nt) else "_";
                        const p_ty = if (param.type_expr) |tn| (self.parseTypeExpr(tn) orelse .i32) else .i32;
                        fdef.params[fdef.param_count] = .{ .name = p_name, .ty = p_ty };
                        sig_key.params[fdef.param_count] = p_ty;
                        fdef.param_count += 1;
                    }
                    sig_key.param_len = fdef.param_count;
                    fdef.type_idx = try self.internSig(sig_key);
                    try self.funcs.append(self.alloc, fdef);
                },
                .test_decl => {
                    if (!include_tests) continue;
                    const opt_tok, const body_node = self.tree.nodeData(decl).opt_token_and_node;
                    const test_idx = self.test_names.items.len;
                    const raw_tname = if (opt_tok.unwrap()) |tok| blk: {
                        const sl = self.tree.tokenSlice(tok);
                        if (sl.len >= 2 and sl[0] == '"') {
                            break :blk std.zig.string_literal.parseAlloc(self.alloc, sl) catch try self.alloc.dupe(u8, sl);
                        }
                        break :blk try self.alloc.dupe(u8, sl);
                    } else try std.fmt.allocPrint(self.alloc, "test_{d}", .{test_idx});
                    try self.test_names.append(self.alloc, raw_tname);

                    const tidx = try self.internSig(.{});
                    try self.funcs.append(self.alloc, .{
                        .name = raw_tname,
                        .is_pub = true,
                        .is_export = true,
                        .is_test = true,
                        .ret_ty = null,
                        .body_node = body_node,
                        .wasm_func_idx = FirstUserFuncIdx + @as(u32, @intCast(self.funcs.items.len)),
                        .type_idx = tidx,
                    });
                },
                else => {},
            }
        }
    }
};

// ============================================================================
// Function Body Lowerer
// ============================================================================

const FnLowerer = struct {
    comp: *Compiler,
    fn_def: *const FnDef,
    code: std.ArrayListUnmanaged(u8) = .empty,
    locals: std.ArrayListUnmanaged(LocalVar) = .empty,
    loops: std.ArrayListUnmanaged(LoopCtx) = .empty,
    ctrl_depth: usize = 0,

    // Preallocated scratch locals (beyond declared locals)
    scratch_i32_a: u32 = 0,
    scratch_i32_b: u32 = 0,
    scratch_i64_a: u32 = 0,
    scratch_i64_b: u32 = 0,
    next_for_id: u32 = 0,

    fn deinit(self: *FnLowerer) void {
        self.code.deinit(self.comp.alloc);
        self.locals.deinit(self.comp.alloc);
        self.loops.deinit(self.comp.alloc);
    }

    fn allocLocal(self: *FnLowerer, name: []const u8, ty: WasmValType) !u32 {
        const slot: u32 = self.fn_def.param_count + @as(u32, @intCast(self.locals.items.len));
        try self.locals.append(self.comp.alloc, .{
            .name = name,
            .slot = slot,
            .ty = ty,
        });
        return slot;
    }

    fn lookupVar(self: *const FnLowerer, name: []const u8) ?struct { slot: u32, ty: WasmValType } {
        var i = self.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.locals.items[i].name, name)) {
                return .{ .slot = self.locals.items[i].slot, .ty = self.locals.items[i].ty };
            }
        }
        for (self.fn_def.params[0..self.fn_def.param_count], 0..) |p, pi| {
            if (std.mem.eql(u8, p.name, name)) {
                return .{ .slot = @intCast(pi), .ty = p.ty };
            }
        }
        return null;
    }

    fn prescanLocals(self: *FnLowerer, node: Ast.Node.Index) LowerError!void {
        const tree = self.comp.tree;
        switch (tree.nodeTag(node)) {
            .block_two, .block_two_semicolon, .block, .block_semicolon => {
                var bbuf: [2]Ast.Node.Index = undefined;
                if (tree.blockStatements(&bbuf, node)) |stmts| {
                    for (stmts) |st| try self.prescanLocals(st);
                }
            },
            .global_var_decl, .local_var_decl, .aligned_var_decl, .simple_var_decl => {
                if (tree.fullVarDecl(node)) |vd| {
                    const name = tree.tokenSlice(vd.ast.mut_token + 1);
                    const ty = if (vd.ast.type_node.unwrap()) |tn|
                        (self.comp.parseTypeExpr(tn) orelse .i32)
                    else if (vd.ast.init_node.unwrap()) |in_n|
                        self.inferExprType(in_n)
                    else
                        .i32;
                    _ = try self.allocLocal(name, ty);
                    if (vd.ast.init_node.unwrap()) |in_n| try self.prescanLocals(in_n);
                }
            },
            .if_simple, .@"if" => {
                if (tree.fullIf(node)) |if_f| {
                    try self.prescanLocals(if_f.ast.then_expr);
                    if (if_f.ast.else_expr.unwrap()) |en| try self.prescanLocals(en);
                }
            },
            .while_simple, .while_cont, .@"while" => {
                if (tree.fullWhile(node)) |wh| {
                    try self.prescanLocals(wh.ast.then_expr);
                    if (wh.ast.cont_expr.unwrap()) |cn| try self.prescanLocals(cn);
                    if (wh.ast.else_expr.unwrap()) |en| try self.prescanLocals(en);
                }
            },
            .for_simple, .@"for" => {
                if (tree.fullFor(node)) |ff| {
                    const vname = tree.tokenSlice(ff.payload_token);
                    _ = try self.allocLocal(vname, .i32);
                    _ = try self.allocLocal("", .i32); // hidden loop end bound local
                    try self.prescanLocals(ff.ast.then_expr);
                    if (ff.ast.else_expr.unwrap()) |en| try self.prescanLocals(en);
                }
            },
            .@"switch", .switch_comma => {
                if (tree.fullSwitch(node)) |sw| {
                    for (sw.ast.cases) |cs| {
                        if (tree.fullSwitchCase(cs)) |sc| {
                            try self.prescanLocals(sc.ast.target_expr);
                        }
                    }
                }
            },
            else => {},
        }
    }

    fn inferExprType(self: *const FnLowerer, node: Ast.Node.Index) WasmValType {
        const tree = self.comp.tree;
        switch (tree.nodeTag(node)) {
            .number_literal => {
                const slice = tree.tokenSlice(tree.nodeMainToken(node));
                return switch (std.zig.number_literal.parseNumberLiteral(slice)) {
                    .float => .f64,
                    .int => |v| if (v > std.math.maxInt(i32)) .i64 else .i32,
                    else => .i32,
                };
            },
            .identifier => {
                const name = tree.tokenSlice(tree.nodeMainToken(node));
                if (self.lookupVar(name)) |v| return v.ty;
                if (self.comp.findConst(name)) |cd| {
                    return switch (cd.kind) {
                        .float => .f64,
                        .int => |iv| if (iv > std.math.maxInt(i32) or iv < std.math.minInt(i32)) .i64 else .i32,
                        else => .i32,
                    };
                }
                return .i32;
            },
            .grouped_expression => {
                const inner, _ = tree.nodeData(node).node_and_token;
                return self.inferExprType(inner);
            },
            .negation, .negation_wrap, .bit_not => {
                return self.inferExprType(tree.nodeData(node).node);
            },
            .@"try", .@"comptime" => {
                return self.inferExprType(tree.nodeData(node).node);
            },
            .add, .add_wrap, .sub, .sub_wrap, .mul, .mul_wrap, .div, .mod, .shl, .shr, .bit_and, .bit_or, .bit_xor => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                const lt = self.inferExprType(lhs);
                const rt = self.inferExprType(rhs);
                if (lt == .f64 or rt == .f64) return .f64;
                if (lt == .f32 or rt == .f32) return .f32;
                if (lt == .i64 or rt == .i64) return .i64;
                return .i32;
            },
            .equal_equal, .bang_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal, .bool_and, .bool_or, .bool_not => return .i32,
            .call_one, .call_one_comma, .call, .call_comma => {
                var cbuf: [1]Ast.Node.Index = undefined;
                if (tree.fullCall(&cbuf, node)) |fc| {
                    var name_buf: [128]u8 = undefined;
                    if (resolveFieldPath(tree, fc.ast.fn_expr, &name_buf)) |cname| {
                        if (self.comp.findUserFunc(cname)) |uf| {
                            return uf.ret_ty orelse .i32;
                        }
                    }
                }
                return .i32;
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                var abuf: [2]Ast.Node.Index = undefined;
                if (tree.builtinCallParams(&abuf, node)) |params| {
                    const bname = tree.tokenSlice(tree.nodeMainToken(node));
                    if (std.mem.eql(u8, bname, "@as") and params.len >= 2) {
                        return self.comp.parseTypeExpr(params[0]) orelse .i32;
                    }
                    if (params.len >= 1) return self.inferExprType(params[0]);
                }
                return .i32;
            },
            .if_simple, .@"if" => {
                if (tree.fullIf(node)) |if_f| return self.inferExprType(if_f.ast.then_expr);
                return .i32;
            },
            else => return .i32,
        }
    }

    fn emitOp(self: *FnLowerer, op: u8) !void {
        try self.code.append(self.comp.alloc, op);
    }

    fn emitLocalGet(self: *FnLowerer, slot: u32) !void {
        try self.emitOp(0x20);
        try appendUleb(&self.code, self.comp.alloc, slot);
    }

    fn emitLocalSet(self: *FnLowerer, slot: u32) !void {
        try self.emitOp(0x21);
        try appendUleb(&self.code, self.comp.alloc, slot);
    }

    fn emitConstI32(self: *FnLowerer, val: i32) !void {
        try self.emitOp(0x41);
        try appendSleb32(&self.code, self.comp.alloc, val);
    }

    fn emitConstI64(self: *FnLowerer, val: i64) !void {
        try self.emitOp(0x42);
        try appendSleb64(&self.code, self.comp.alloc, val);
    }

    fn emitConstF32(self: *FnLowerer, val: f32) !void {
        try self.emitOp(0x43);
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, @bitCast(val), .little);
        try self.code.appendSlice(self.comp.alloc, &bytes);
    }

    fn emitConstF64(self: *FnLowerer, val: f64) !void {
        try self.emitOp(0x44);
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, @bitCast(val), .little);
        try self.code.appendSlice(self.comp.alloc, &bytes);
    }

    fn emitCall(self: *FnLowerer, wasm_func_idx: u32) !void {
        try self.emitOp(0x10);
        try appendUleb(&self.code, self.comp.alloc, wasm_func_idx);
    }

    fn emitCoerce(self: *FnLowerer, from_ty: WasmValType, to_ty: WasmValType) !void {
        if (from_ty == to_ty) return;
        switch (from_ty) {
            .i32 => switch (to_ty) {
                .i64 => try self.emitOp(0xAC), // i64.extend_i32_s
                .f32 => try self.emitOp(0xB2), // f32.convert_i32_s
                .f64 => try self.emitOp(0xB7), // f64.convert_i32_s
                .i32 => {},
            },
            .i64 => switch (to_ty) {
                .i32 => try self.emitOp(0xA7), // i32.wrap_i64
                else => return,
            },
            else => {},
        }
    }

    fn emitZero(self: *FnLowerer, ty: WasmValType) !void {
        switch (ty) {
            .i32 => try self.emitConstI32(0),
            .i64 => try self.emitConstI64(0),
            .f32 => try self.emitConstF32(0.0),
            .f64 => try self.emitConstF64(0.0),
        }
    }

    fn lowerStmt(self: *FnLowerer, node: Ast.Node.Index) LowerError!bool {
        const tree = self.comp.tree;
        switch (tree.nodeTag(node)) {
            .block_two, .block_two_semicolon, .block, .block_semicolon => {
                var bbuf: [2]Ast.Node.Index = undefined;
                var terminated = false;
                if (tree.blockStatements(&bbuf, node)) |stmts| {
                    for (stmts) |st| {
                        terminated = try self.lowerStmt(st);
                    }
                }
                return terminated;
            },
            .global_var_decl, .local_var_decl, .aligned_var_decl, .simple_var_decl => {
                const vd = tree.fullVarDecl(node) orelse return false;
                const name = tree.tokenSlice(vd.ast.mut_token + 1);
                if (vd.ast.init_node.unwrap()) |init_n| {
                    if (self.lookupVar(name)) |v| {
                        try self.lowerExprAs(init_n, v.ty);
                        try self.emitLocalSet(v.slot);
                    } else {
                        _ = try self.lowerExprOrVoid(init_n);
                    }
                }
                return false;
            },
            .assign => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (tree.nodeTag(lhs) == .identifier) {
                    const name = tree.tokenSlice(tree.nodeMainToken(lhs));
                    if (std.mem.eql(u8, name, "_")) {
                        if (try self.lowerExprOrVoid(rhs) != null) try self.emitOp(0x1A);
                        return false;
                    }
                    if (self.lookupVar(name)) |v| {
                        try self.lowerExprAs(rhs, v.ty);
                        try self.emitLocalSet(v.slot);
                        return false;
                    }
                }
                return self.comp.failAtNode(node, "unsupported assignment target", .{});
            },
            .assign_add, .assign_sub, .assign_mul, .assign_div, .assign_mod, .assign_bit_and, .assign_bit_or, .assign_bit_xor, .assign_shl, .assign_shr, .assign_add_wrap, .assign_sub_wrap, .assign_mul_wrap => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (tree.nodeTag(lhs) != .identifier) return self.comp.failAtNode(node, "expected variable identifier", .{});
                const name = tree.tokenSlice(tree.nodeMainToken(lhs));
                const v = self.lookupVar(name) orelse return self.comp.failAtNode(node, "unknown variable '{s}'", .{name});
                try self.emitLocalGet(v.slot);
                try self.lowerExprAs(rhs, v.ty);
                const bin_op: u8 = switch (tree.nodeTag(node)) {
                    .assign_add, .assign_add_wrap => if (v.ty == .i64) 0x7C else if (v.ty == .f64) 0xA0 else if (v.ty == .f32) 0x92 else 0x6A,
                    .assign_sub, .assign_sub_wrap => if (v.ty == .i64) 0x7D else if (v.ty == .f64) 0xA1 else if (v.ty == .f32) 0x93 else 0x6B,
                    .assign_mul, .assign_mul_wrap => if (v.ty == .i64) 0x7E else if (v.ty == .f64) 0xA2 else if (v.ty == .f32) 0x94 else 0x6C,
                    .assign_div => if (v.ty == .i64) 0x7F else if (v.ty == .f64) 0xA3 else if (v.ty == .f32) 0x95 else 0x6D,
                    .assign_mod => if (v.ty == .i64) 0x81 else 0x6F,
                    .assign_bit_and => if (v.ty == .i64) 0x83 else 0x71,
                    .assign_bit_or => if (v.ty == .i64) 0x84 else 0x72,
                    .assign_bit_xor => if (v.ty == .i64) 0x85 else 0x73,
                    .assign_shl => if (v.ty == .i64) 0x86 else 0x74,
                    .assign_shr => if (v.ty == .i64) 0x87 else 0x75,
                    else => 0x6A,
                };
                try self.emitOp(bin_op);
                try self.emitLocalSet(v.slot);
                return false;
            },
            .@"return" => {
                const opt_val = tree.nodeData(node).opt_node;
                if (self.fn_def.ret_ty) |rt| {
                    if (opt_val.unwrap()) |val_n| {
                        try self.lowerExprAs(val_n, rt);
                    } else {
                        try self.emitZero(rt);
                    }
                } else if (opt_val.unwrap()) |val_n| {
                    if (try self.lowerExprOrVoid(val_n) != null) try self.emitOp(0x1A);
                }
                try self.emitOp(0x0F); // return
                return true;
            },
            .if_simple, .@"if" => {
                const if_f = tree.fullIf(node).?;
                try self.lowerExprAs(if_f.ast.cond_expr, .i32);
                try self.emitOp(0x04);
                try self.emitOp(0x40); // void block
                self.ctrl_depth += 1;
                _ = try self.lowerStmt(if_f.ast.then_expr);
                if (if_f.ast.else_expr.unwrap()) |en| {
                    try self.emitOp(0x05);
                    _ = try self.lowerStmt(en);
                }
                try self.emitOp(0x0B);
                self.ctrl_depth -= 1;
                return false;
            },
            .while_simple, .while_cont, .@"while" => {
                const wh = tree.fullWhile(node).?;
                try self.emitOp(0x02);
                try self.emitOp(0x40); // block $break
                const break_depth = self.ctrl_depth;
                self.ctrl_depth += 1;

                try self.emitOp(0x03);
                try self.emitOp(0x40); // loop $loop
                const loop_depth = self.ctrl_depth;
                self.ctrl_depth += 1;

                try self.lowerExprAs(wh.ast.cond_expr, .i32);
                try self.emitOp(0x45); // i32.eqz
                try self.emitOp(0x0D); // br_if $break
                try appendUleb(&self.code, self.comp.alloc, @intCast(self.ctrl_depth - break_depth - 1));

                try self.emitOp(0x02);
                try self.emitOp(0x40); // block $continue
                const cont_depth = self.ctrl_depth;
                self.ctrl_depth += 1;

                try self.loops.append(self.comp.alloc, .{
                    .break_ctrl_depth = break_depth,
                    .continue_ctrl_depth = cont_depth,
                });
                _ = try self.lowerStmt(wh.ast.then_expr);
                _ = self.loops.pop();

                try self.emitOp(0x0B); // end $continue
                self.ctrl_depth -= 1;

                if (wh.ast.cont_expr.unwrap()) |cn| {
                    _ = try self.lowerStmt(cn);
                }
                try self.emitOp(0x0C); // br $loop
                try appendUleb(&self.code, self.comp.alloc, @intCast(self.ctrl_depth - loop_depth - 1));

                try self.emitOp(0x0B); // end $loop
                self.ctrl_depth -= 1;
                try self.emitOp(0x0B); // end $break
                self.ctrl_depth -= 1;
                return false;
            },
            .for_simple, .@"for" => {
                const ff = tree.fullFor(node).?;
                if (ff.ast.inputs.len != 1 or tree.nodeTag(ff.ast.inputs[0]) != .for_range) {
                    return self.comp.failAtNode(node, "only range `for (start..end)` loops are supported", .{});
                }
                const start_n, const opt_end_n = tree.nodeData(ff.ast.inputs[0]).node_and_opt_node;
                const end_n = opt_end_n.unwrap() orelse return self.comp.failAtNode(node, "unbounded range in `for` loop", .{});
                const vname = tree.tokenSlice(ff.payload_token);
                const idx_v = self.lookupVar(vname) orelse return self.comp.failAtNode(node, "internal for local missing", .{});
                const end_slot = idx_v.slot + 1;

                try self.lowerExprAs(start_n, .i32);
                try self.emitLocalSet(idx_v.slot);
                try self.lowerExprAs(end_n, .i32);
                try self.emitLocalSet(end_slot);

                try self.emitOp(0x02);
                try self.emitOp(0x40); // block $break
                const break_depth = self.ctrl_depth;
                self.ctrl_depth += 1;

                try self.emitOp(0x03);
                try self.emitOp(0x40); // loop $loop
                const loop_depth = self.ctrl_depth;
                self.ctrl_depth += 1;

                try self.emitLocalGet(idx_v.slot);
                try self.emitLocalGet(end_slot);
                try self.emitOp(0x4E); // i32.ge_s
                try self.emitOp(0x0D);
                try appendUleb(&self.code, self.comp.alloc, @intCast(self.ctrl_depth - break_depth - 1));

                try self.emitOp(0x02);
                try self.emitOp(0x40); // block $continue
                const cont_depth = self.ctrl_depth;
                self.ctrl_depth += 1;

                try self.loops.append(self.comp.alloc, .{
                    .break_ctrl_depth = break_depth,
                    .continue_ctrl_depth = cont_depth,
                });
                _ = try self.lowerStmt(ff.ast.then_expr);
                _ = self.loops.pop();

                try self.emitOp(0x0B); // end $continue
                self.ctrl_depth -= 1;

                try self.emitLocalGet(idx_v.slot);
                try self.emitConstI32(1);
                try self.emitOp(0x6A);
                try self.emitLocalSet(idx_v.slot);

                try self.emitOp(0x0C);
                try appendUleb(&self.code, self.comp.alloc, @intCast(self.ctrl_depth - loop_depth - 1));

                try self.emitOp(0x0B);
                self.ctrl_depth -= 1;
                try self.emitOp(0x0B);
                self.ctrl_depth -= 1;
                return false;
            },
            .@"break" => {
                if (self.loops.items.len == 0) return self.comp.failAtNode(node, "`break` outside loop", .{});
                const lp = self.loops.items[self.loops.items.len - 1];
                try self.emitOp(0x0C);
                try appendUleb(&self.code, self.comp.alloc, @intCast(self.ctrl_depth - lp.break_ctrl_depth - 1));
                return true;
            },
            .@"continue" => {
                if (self.loops.items.len == 0) return self.comp.failAtNode(node, "`continue` outside loop", .{});
                const lp = self.loops.items[self.loops.items.len - 1];
                try self.emitOp(0x0C);
                try appendUleb(&self.code, self.comp.alloc, @intCast(self.ctrl_depth - lp.continue_ctrl_depth - 1));
                return true;
            },
            .@"switch", .switch_comma => {
                _ = try self.lowerSwitch(node, null);
                return false;
            },
            .@"try" => {
                if (try self.lowerExprOrVoid(tree.nodeData(node).node) != null) {
                    try self.emitOp(0x1A); // drop
                }
                return false;
            },
            else => {
                if (try self.lowerExprOrVoid(node) != null) {
                    try self.emitOp(0x1A); // drop unused expression value
                }
                return false;
            },
        }
    }

    fn lowerSwitch(self: *FnLowerer, node: Ast.Node.Index, res_ty: ?WasmValType) LowerError!?WasmValType {
        const tree = self.comp.tree;
        const sw = tree.fullSwitch(node).?;
        const cond_ty = self.inferExprType(sw.ast.condition);
        const cond_slot = if (cond_ty == .i64) self.scratch_i64_a else self.scratch_i32_a;
        try self.lowerExprAs(sw.ast.condition, cond_ty);
        try self.emitLocalSet(cond_slot);

        var else_case: ?Ast.full.SwitchCase = null;
        var val_cases: [32]Ast.full.SwitchCase = undefined;
        var vc: usize = 0;
        for (sw.ast.cases) |cs| {
            const sc = tree.fullSwitchCase(cs) orelse continue;
            if (sc.ast.values.len == 0) {
                else_case = sc;
            } else if (vc < val_cases.len) {
                val_cases[vc] = sc;
                vc += 1;
            }
        }

        const block_ty: u8 = if (res_ty) |rt| @intFromEnum(rt) else 0x40;
        var open_ifs: usize = 0;
        for (val_cases[0..vc]) |sc| {
            for (sc.ast.values, 0..) |vnode, vi| {
                if (tree.nodeTag(vnode) == .switch_range) {
                    const lo, const hi = tree.nodeData(vnode).node_and_node;
                    try self.emitLocalGet(cond_slot);
                    try self.lowerExprAs(lo, cond_ty);
                    try self.emitOp(if (cond_ty == .i64) 0x59 else 0x4E); // >=s
                    try self.emitLocalGet(cond_slot);
                    try self.lowerExprAs(hi, cond_ty);
                    try self.emitOp(if (cond_ty == .i64) 0x57 else 0x4C); // <=s
                    try self.emitOp(0x71); // i32.and
                } else {
                    try self.emitLocalGet(cond_slot);
                    try self.lowerExprAs(vnode, cond_ty);
                    try self.emitOp(if (cond_ty == .i64) 0x51 else 0x46); // eq
                }
                if (vi > 0) try self.emitOp(0x72); // i32.or
            }
            try self.emitOp(0x04);
            try self.emitOp(block_ty);
            self.ctrl_depth += 1;
            open_ifs += 1;

            if (res_ty) |rt| {
                try self.lowerExprAs(sc.ast.target_expr, rt);
            } else {
                _ = try self.lowerStmt(sc.ast.target_expr);
            }
            try self.emitOp(0x05); // else
        }

        if (else_case) |ec| {
            if (res_ty) |rt| {
                try self.lowerExprAs(ec.ast.target_expr, rt);
            } else {
                _ = try self.lowerStmt(ec.ast.target_expr);
            }
        } else if (res_ty) |rt| {
            try self.emitZero(rt);
        }

        for (0..open_ifs) |_| {
            try self.emitOp(0x0B);
            self.ctrl_depth -= 1;
        }
        return res_ty;
    }

    fn lowerExprAs(self: *FnLowerer, node: Ast.Node.Index, target: WasmValType) LowerError!void {
        const got = (try self.lowerExprOrVoid(node)) orelse blk: {
            try self.emitZero(target);
            break :blk target;
        };
        try self.emitCoerce(got, target);
    }

    fn lowerExprOrVoid(self: *FnLowerer, node: Ast.Node.Index) LowerError!?WasmValType {
        const tree = self.comp.tree;
        switch (tree.nodeTag(node)) {
            .number_literal => {
                const slice = tree.tokenSlice(tree.nodeMainToken(node));
                switch (std.zig.number_literal.parseNumberLiteral(slice)) {
                    .int => |u| {
                        const iv: i64 = @bitCast(u);
                        if (iv >= std.math.minInt(i32) and iv <= std.math.maxInt(i32)) {
                            try self.emitConstI32(@intCast(iv));
                            return .i32;
                        }
                        try self.emitConstI64(iv);
                        return .i64;
                    },
                    .float => {
                        const fv = std.fmt.parseFloat(f64, slice) catch 0.0;
                        try self.emitConstF64(fv);
                        return .f64;
                    },
                    else => return self.comp.failAtNode(node, "unsupported number literal '{s}'", .{slice}),
                }
            },
            .char_literal => {
                const slice = tree.tokenSlice(tree.nodeMainToken(node));
                switch (std.zig.string_literal.parseCharLiteral(slice)) {
                    .success => |cp| {
                        try self.emitConstI32(@intCast(cp));
                        return .i32;
                    },
                    else => return self.comp.failAtNode(node, "invalid char literal", .{}),
                }
            },
            .identifier => {
                const name = tree.tokenSlice(tree.nodeMainToken(node));
                if (std.mem.eql(u8, name, "true")) {
                    try self.emitConstI32(1);
                    return .i32;
                }
                if (std.mem.eql(u8, name, "false")) {
                    try self.emitConstI32(0);
                    return .i32;
                }
                if (self.lookupVar(name)) |v| {
                    try self.emitLocalGet(v.slot);
                    return v.ty;
                }
                if (self.comp.findConst(name)) |cd| {
                    switch (cd.kind) {
                        .bool_val => |b| {
                            try self.emitConstI32(if (b) 1 else 0);
                            return .i32;
                        },
                        .int => |iv| {
                            if (iv >= std.math.minInt(i32) and iv <= std.math.maxInt(i32)) {
                                try self.emitConstI32(@intCast(iv));
                                return .i32;
                            }
                            try self.emitConstI64(iv);
                            return .i64;
                        },
                        .float => |fv| {
                            try self.emitConstF64(fv);
                            return .f64;
                        },
                        .str => |s| {
                            const ds = try self.comp.internData(s);
                            try self.emitConstI32(@bitCast(ds.ptr));
                            return .i32;
                        },
                    }
                }
                return self.comp.failAtNode(node, "undeclared identifier '{s}'", .{name});
            },
            .grouped_expression => {
                const inner, _ = tree.nodeData(node).node_and_token;
                return self.lowerExprOrVoid(inner);
            },
            .@"try", .@"comptime" => {
                return self.lowerExprOrVoid(tree.nodeData(node).node);
            },
            .negation, .negation_wrap => {
                const sub = tree.nodeData(node).node;
                const ty = self.inferExprType(sub);
                if (ty == .f64) {
                    try self.emitConstF64(0.0);
                    try self.lowerExprAs(sub, .f64);
                    try self.emitOp(0xA1); // f64.sub
                    return .f64;
                } else if (ty == .f32) {
                    try self.emitConstF32(0.0);
                    try self.lowerExprAs(sub, .f32);
                    try self.emitOp(0x93); // f32.sub
                    return .f32;
                } else if (ty == .i64) {
                    try self.emitConstI64(0);
                    try self.lowerExprAs(sub, .i64);
                    try self.emitOp(0x7D);
                    return .i64;
                }
                try self.emitConstI32(0);
                try self.lowerExprAs(sub, .i32);
                try self.emitOp(0x6B);
                return .i32;
            },
            .bool_not => {
                try self.lowerExprAs(tree.nodeData(node).node, .i32);
                try self.emitOp(0x45);
                return .i32;
            },
            .bit_not => {
                const sub = tree.nodeData(node).node;
                const ty = self.inferExprType(sub);
                if (ty == .i64) {
                    try self.lowerExprAs(sub, .i64);
                    try self.emitConstI64(-1);
                    try self.emitOp(0x85);
                    return .i64;
                }
                try self.lowerExprAs(sub, .i32);
                try self.emitConstI32(-1);
                try self.emitOp(0x73);
                return .i32;
            },
            .add, .add_wrap, .sub, .sub_wrap, .mul, .mul_wrap, .div, .mod, .shl, .shr, .bit_and, .bit_or, .bit_xor, .equal_equal, .bang_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                const lt = self.inferExprType(lhs);
                const rt = self.inferExprType(rhs);
                const op_ty: WasmValType = if (lt == .f64 or rt == .f64)
                    .f64
                else if (lt == .f32 or rt == .f32)
                    .f32
                else if (lt == .i64 or rt == .i64)
                    .i64
                else
                    .i32;

                try self.lowerExprAs(lhs, op_ty);
                try self.lowerExprAs(rhs, op_ty);
                const tag = tree.nodeTag(node);
                switch (tag) {
                    .equal_equal, .bang_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal => {
                        const cmp_op: u8 = switch (op_ty) {
                            .i32 => switch (tag) {
                                .equal_equal => 0x46,
                                .bang_equal => 0x47,
                                .less_than => 0x48,
                                .greater_than => 0x4A,
                                .less_or_equal => 0x4C,
                                .greater_or_equal => 0x4E,
                                else => 0x46,
                            },
                            .i64 => switch (tag) {
                                .equal_equal => 0x51,
                                .bang_equal => 0x52,
                                .less_than => 0x53,
                                .greater_than => 0x55,
                                .less_or_equal => 0x57,
                                .greater_or_equal => 0x59,
                                else => 0x51,
                            },
                            .f32 => switch (tag) {
                                .equal_equal => 0x5B,
                                .bang_equal => 0x5C,
                                .less_than => 0x5D,
                                .greater_than => 0x5E,
                                .less_or_equal => 0x5F,
                                .greater_or_equal => 0x60,
                                else => 0x5B,
                            },
                            .f64 => switch (tag) {
                                .equal_equal => 0x61,
                                .bang_equal => 0x62,
                                .less_than => 0x63,
                                .greater_than => 0x64,
                                .less_or_equal => 0x65,
                                .greater_or_equal => 0x66,
                                else => 0x61,
                            },
                        };
                        try self.emitOp(cmp_op);
                        return .i32;
                    },
                    else => {
                        const math_op: u8 = switch (op_ty) {
                            .i32 => switch (tag) {
                                .add, .add_wrap => 0x6A,
                                .sub, .sub_wrap => 0x6B,
                                .mul, .mul_wrap => 0x6C,
                                .div => 0x6D,
                                .mod => 0x6F,
                                .bit_and => 0x71,
                                .bit_or => 0x72,
                                .bit_xor => 0x73,
                                .shl => 0x74,
                                .shr => 0x75,
                                else => 0x6A,
                            },
                            .i64 => switch (tag) {
                                .add, .add_wrap => 0x7C,
                                .sub, .sub_wrap => 0x7D,
                                .mul, .mul_wrap => 0x7E,
                                .div => 0x7F,
                                .mod => 0x81,
                                .bit_and => 0x83,
                                .bit_or => 0x84,
                                .bit_xor => 0x85,
                                .shl => 0x86,
                                .shr => 0x87,
                                else => 0x7C,
                            },
                            .f32 => switch (tag) {
                                .add => 0x92,
                                .sub => 0x93,
                                .mul => 0x94,
                                .div => 0x95,
                                else => 0x92,
                            },
                            .f64 => switch (tag) {
                                .add => 0xA0,
                                .sub => 0xA1,
                                .mul => 0xA2,
                                .div => 0xA3,
                                else => 0xA0,
                            },
                        };
                        try self.emitOp(math_op);
                        return op_ty;
                    },
                }
            },
            .bool_and => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                try self.lowerExprAs(lhs, .i32);
                try self.emitOp(0x04);
                try self.emitOp(@intFromEnum(WasmValType.i32));
                self.ctrl_depth += 1;
                try self.lowerExprAs(rhs, .i32);
                try self.emitOp(0x45);
                try self.emitOp(0x45); // normalize != 0 to 0/1
                try self.emitOp(0x05);
                try self.emitConstI32(0);
                try self.emitOp(0x0B);
                self.ctrl_depth -= 1;
                return .i32;
            },
            .bool_or => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                try self.lowerExprAs(lhs, .i32);
                try self.emitOp(0x04);
                try self.emitOp(@intFromEnum(WasmValType.i32));
                self.ctrl_depth += 1;
                try self.emitConstI32(1);
                try self.emitOp(0x05);
                try self.lowerExprAs(rhs, .i32);
                try self.emitOp(0x45);
                try self.emitOp(0x45);
                try self.emitOp(0x0B);
                self.ctrl_depth -= 1;
                return .i32;
            },
            .if_simple, .@"if" => {
                const if_f = tree.fullIf(node).?;
                const res_ty = self.inferExprType(if_f.ast.then_expr);
                try self.lowerExprAs(if_f.ast.cond_expr, .i32);
                try self.emitOp(0x04);
                try self.emitOp(@intFromEnum(res_ty));
                self.ctrl_depth += 1;
                try self.lowerExprAs(if_f.ast.then_expr, res_ty);
                try self.emitOp(0x05);
                if (if_f.ast.else_expr.unwrap()) |en| {
                    try self.lowerExprAs(en, res_ty);
                } else {
                    try self.emitZero(res_ty);
                }
                try self.emitOp(0x0B);
                self.ctrl_depth -= 1;
                return res_ty;
            },
            .@"switch", .switch_comma => {
                const sw = tree.fullSwitch(node).?;
                var res_ty: WasmValType = .i32;
                if (sw.ast.cases.len > 0) {
                    if (tree.fullSwitchCase(sw.ast.cases[0])) |sc| {
                        res_ty = self.inferExprType(sc.ast.target_expr);
                    }
                }
                return try self.lowerSwitch(node, res_ty);
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                return self.lowerCall(node);
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                return self.lowerBuiltin(node);
            },
            else => return self.comp.failAtNode(node, "unsupported Zig expression `{s}` for wasm32-wasi", .{@tagName(tree.nodeTag(node))}),
        }
    }

    fn lowerBuiltin(self: *FnLowerer, node: Ast.Node.Index) LowerError!?WasmValType {
        const tree = self.comp.tree;
        var abuf: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&abuf, node) orelse &.{};
        const bname = tree.tokenSlice(tree.nodeMainToken(node));

        if (std.mem.eql(u8, bname, "@as") and params.len >= 2) {
            const target = self.comp.parseTypeExpr(params[0]) orelse .i32;
            try self.lowerExprAs(params[1], target);
            return target;
        } else if ((std.mem.eql(u8, bname, "@intCast") or
            std.mem.eql(u8, bname, "@truncate") or
            std.mem.eql(u8, bname, "@bitCast")) and params.len >= 1)
        {
            return self.lowerExprOrVoid(params[0]);
        } else if (std.mem.eql(u8, bname, "@abs") and params.len >= 1) {
            const ty = self.inferExprType(params[0]);
            const is_i64 = (ty == .i64);
            const slot = if (is_i64) self.scratch_i64_a else self.scratch_i32_a;
            try self.lowerExprAs(params[0], if (is_i64) .i64 else .i32);
            try self.emitLocalSet(slot);
            try self.emitLocalGet(slot);
            if (is_i64) {
                try self.emitConstI64(0);
                try self.emitOp(0x53); // i64.lt_s
            } else {
                try self.emitConstI32(0);
                try self.emitOp(0x48); // i32.lt_s
            }
            try self.emitOp(0x04);
            try self.emitOp(@intFromEnum(if (is_i64) WasmValType.i64 else WasmValType.i32));
            self.ctrl_depth += 1;
            if (is_i64) {
                try self.emitConstI64(0);
                try self.emitLocalGet(slot);
                try self.emitOp(0x7D);
            } else {
                try self.emitConstI32(0);
                try self.emitLocalGet(slot);
                try self.emitOp(0x6B);
            }
            try self.emitOp(0x05);
            try self.emitLocalGet(slot);
            try self.emitOp(0x0B);
            self.ctrl_depth -= 1;
            return if (is_i64) .i64 else .i32;
        } else if ((std.mem.eql(u8, bname, "@min") or std.mem.eql(u8, bname, "@max")) and params.len >= 2) {
            const ty = self.inferExprType(params[0]);
            const is_i64 = (ty == .i64);
            const wt: WasmValType = if (is_i64) .i64 else .i32;
            const sa = if (is_i64) self.scratch_i64_a else self.scratch_i32_a;
            const sb = if (is_i64) self.scratch_i64_b else self.scratch_i32_b;
            try self.lowerExprAs(params[0], wt);
            try self.emitLocalSet(sa);
            try self.lowerExprAs(params[1], wt);
            try self.emitLocalSet(sb);
            try self.emitLocalGet(sa);
            try self.emitLocalGet(sb);
            if (std.mem.eql(u8, bname, "@min")) {
                try self.emitOp(if (is_i64) 0x53 else 0x48); // lt_s
            } else {
                try self.emitOp(if (is_i64) 0x55 else 0x4A); // gt_s
            }
            try self.emitOp(0x04);
            try self.emitOp(@intFromEnum(wt));
            self.ctrl_depth += 1;
            try self.emitLocalGet(sa);
            try self.emitOp(0x05);
            try self.emitLocalGet(sb);
            try self.emitOp(0x0B);
            self.ctrl_depth -= 1;
            return wt;
        }
        return self.comp.failAtNode(node, "unsupported builtin `{s}`", .{bname});
    }

    fn lowerCall(self: *FnLowerer, node: Ast.Node.Index) LowerError!?WasmValType {
        const tree = self.comp.tree;
        var cbuf: [1]Ast.Node.Index = undefined;
        const fc = tree.fullCall(&cbuf, node).?;
        var name_buf: [128]u8 = undefined;
        const cname = resolveFieldPath(tree, fc.ast.fn_expr, &name_buf) orelse
            return self.comp.failAtNode(node, "unsupported indirect call", .{});

        if (std.mem.eql(u8, cname, "std.debug.print") or std.mem.eql(u8, cname, "debug.print") or std.mem.eql(u8, cname, "print")) {
            if (fc.ast.params.len >= 2) {
                try self.lowerDebugPrint(fc.ast.params[0], fc.ast.params[1]);
            }
            return null;
        }
        if (std.mem.eql(u8, cname, "std.testing.expect") or std.mem.eql(u8, cname, "testing.expect") or std.mem.eql(u8, cname, "expect")) {
            if (fc.ast.params.len >= 1) {
                try self.lowerExprAs(fc.ast.params[0], .i32);
                try self.emitOp(0x45); // i32.eqz
                try self.emitOp(0x04);
                try self.emitOp(0x40);
                self.ctrl_depth += 1;
                try self.emitConstI32(1);
                try self.emitCall(1); // proc_exit(1)
                try self.emitOp(0x0B);
                self.ctrl_depth -= 1;
            }
            return null;
        }
        if (std.mem.eql(u8, cname, "std.testing.expectEqual") or std.mem.eql(u8, cname, "testing.expectEqual") or std.mem.eql(u8, cname, "expectEqual")) {
            if (fc.ast.params.len >= 2) {
                const t0 = self.inferExprType(fc.ast.params[0]);
                const t1 = self.inferExprType(fc.ast.params[1]);
                const wt: WasmValType = if (t0 == .i64 or t1 == .i64) .i64 else .i32;
                try self.lowerExprAs(fc.ast.params[0], wt);
                try self.lowerExprAs(fc.ast.params[1], wt);
                try self.emitOp(if (wt == .i64) 0x52 else 0x47); // ne
                try self.emitOp(0x04);
                try self.emitOp(0x40);
                self.ctrl_depth += 1;
                try self.emitConstI32(1);
                try self.emitCall(1); // proc_exit(1)
                try self.emitOp(0x0B);
                self.ctrl_depth -= 1;
            }
            return null;
        }
        if (std.mem.eql(u8, cname, "std.debug.assert") or std.mem.eql(u8, cname, "os.wasi.proc_exit")) {
            if (std.mem.eql(u8, cname, "std.debug.assert") and fc.ast.params.len >= 1) {
                try self.lowerExprAs(fc.ast.params[0], .i32);
                try self.emitOp(0x45);
                try self.emitOp(0x04);
                try self.emitOp(0x40);
                self.ctrl_depth += 1;
                try self.emitConstI32(1);
                try self.emitCall(1);
                try self.emitOp(0x0B);
                self.ctrl_depth -= 1;
                return null;
            } else if (fc.ast.params.len >= 1) {
                try self.lowerExprAs(fc.ast.params[0], .i32);
                try self.emitCall(1);
                return null;
            }
        }
        if (std.mem.eql(u8, cname, "std.math.max") or std.mem.eql(u8, cname, "math.max") or
            std.mem.eql(u8, cname, "std.math.min") or std.mem.eql(u8, cname, "math.min"))
        {
            const offset: usize = if (fc.ast.params.len >= 3) 1 else 0;
            if (fc.ast.params.len >= offset + 2) {
                const is_min = std.mem.endsWith(u8, cname, ".min");
                const wt: WasmValType = if (offset == 1)
                    (self.comp.parseTypeExpr(fc.ast.params[0]) orelse .i32)
                else
                    self.inferExprType(fc.ast.params[0]);
                const is_i64 = (wt == .i64);
                const sa = if (is_i64) self.scratch_i64_a else self.scratch_i32_a;
                const sb = if (is_i64) self.scratch_i64_b else self.scratch_i32_b;
                try self.lowerExprAs(fc.ast.params[offset], if (is_i64) .i64 else .i32);
                try self.emitLocalSet(sa);
                try self.lowerExprAs(fc.ast.params[offset + 1], if (is_i64) .i64 else .i32);
                try self.emitLocalSet(sb);
                try self.emitLocalGet(sa);
                try self.emitLocalGet(sb);
                if (is_min) {
                    try self.emitOp(if (is_i64) 0x53 else 0x48);
                } else {
                    try self.emitOp(if (is_i64) 0x55 else 0x4A);
                }
                try self.emitOp(0x04);
                try self.emitOp(@intFromEnum(if (is_i64) WasmValType.i64 else WasmValType.i32));
                self.ctrl_depth += 1;
                try self.emitLocalGet(sa);
                try self.emitOp(0x05);
                try self.emitLocalGet(sb);
                try self.emitOp(0x0B);
                self.ctrl_depth -= 1;
                return if (is_i64) .i64 else .i32;
            }
        }

        const uf = self.comp.findUserFunc(cname) orelse
            return self.comp.failAtNode(node, "unknown function `{s}`", .{cname});
        const expected_args = @min(fc.ast.params.len, uf.param_count);
        for (0..expected_args) |pi| {
            try self.lowerExprAs(fc.ast.params[pi], uf.params[pi].ty);
        }
        try self.emitCall(uf.wasm_func_idx);
        return uf.ret_ty;
    }

    fn lowerDebugPrint(self: *FnLowerer, fmt_node: Ast.Node.Index, args_node: Ast.Node.Index) LowerError!void {
        const tree = self.comp.tree;
        if (tree.nodeTag(fmt_node) != .string_literal) {
            return self.comp.failAtNode(fmt_node, "std.debug.print format must be a string literal", .{});
        }
        const raw_fmt = tree.tokenSlice(tree.nodeMainToken(fmt_node));
        const fmt_str = std.zig.string_literal.parseAlloc(self.comp.alloc, raw_fmt) catch
            return self.comp.failAtNode(fmt_node, "invalid format string literal", .{});
        defer self.comp.alloc.free(fmt_str);

        var abuf: [2]Ast.Node.Index = undefined;
        var arg_nodes: []const Ast.Node.Index = &.{};
        if (tree.fullArrayInit(&abuf, args_node)) |ai| {
            arg_nodes = ai.ast.elements;
        } else if (tree.fullStructInit(&abuf, args_node)) |si| {
            arg_nodes = si.ast.fields;
        }

        var arg_i: usize = 0;
        var pos: usize = 0;
        while (pos < fmt_str.len) {
            if (std.mem.indexOfScalarPos(u8, fmt_str, pos, '{')) |lbrace| {
                if (lbrace + 1 < fmt_str.len and fmt_str[lbrace + 1] == '{') {
                    const chunk = fmt_str[pos .. lbrace + 1];
                    const ds = try self.comp.internData(chunk);
                    try self.emitConstI32(@bitCast(ds.ptr));
                    try self.emitConstI32(@bitCast(ds.len));
                    try self.emitCall(HelperWriteBytesIdx);
                    pos = lbrace + 2;
                    continue;
                }
                if (lbrace > pos) {
                    const ds = try self.comp.internData(fmt_str[pos..lbrace]);
                    try self.emitConstI32(@bitCast(ds.ptr));
                    try self.emitConstI32(@bitCast(ds.len));
                    try self.emitCall(HelperWriteBytesIdx);
                }
                const rbrace = std.mem.indexOfScalarPos(u8, fmt_str, lbrace, '}') orelse fmt_str.len - 1;
                const spec = fmt_str[lbrace + 1 .. rbrace];
                if (arg_i < arg_nodes.len) {
                    try self.lowerPrintArg(arg_nodes[arg_i], spec);
                    arg_i += 1;
                }
                pos = rbrace + 1;
            } else {
                const ds = try self.comp.internData(fmt_str[pos..]);
                try self.emitConstI32(@bitCast(ds.ptr));
                try self.emitConstI32(@bitCast(ds.len));
                try self.emitCall(HelperWriteBytesIdx);
                break;
            }
        }
    }

    fn lowerPrintArg(self: *FnLowerer, arg_node: Ast.Node.Index, spec: []const u8) LowerError!void {
        const tree = self.comp.tree;
        if (tree.nodeTag(arg_node) == .string_literal) {
            const raw = tree.tokenSlice(tree.nodeMainToken(arg_node));
            const s = std.zig.string_literal.parseAlloc(self.comp.alloc, raw) catch "";
            defer self.comp.alloc.free(s);
            const ds = try self.comp.internData(s);
            try self.emitConstI32(@bitCast(ds.ptr));
            try self.emitConstI32(@bitCast(ds.len));
            try self.emitCall(HelperWriteBytesIdx);
            return;
        }
        if (std.mem.eql(u8, spec, "c")) {
            try self.emitConstI32(48);
            try self.lowerExprAs(arg_node, .i32);
            try self.emitOp(0x3A); // i32.store8
            try self.emitOp(0x00);
            try self.emitOp(0x00);
            try self.emitConstI32(48);
            try self.emitConstI32(1);
            try self.emitCall(HelperWriteBytesIdx);
            return;
        }
        try self.lowerExprAs(arg_node, .i64);
        try self.emitCall(HelperWriteI64Idx);
    }
};

fn resolveFieldPath(tree: *const Ast, expr: Ast.Node.Index, out_buf: *[128]u8) ?[]const u8 {
    switch (tree.nodeTag(expr)) {
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(expr));
            if (name.len > out_buf.len) return null;
            @memcpy(out_buf[0..name.len], name);
            return out_buf[0..name.len];
        },
        .field_access => {
            const lhs, const field_tok = tree.nodeData(expr).node_and_token;
            var left_buf: [128]u8 = undefined;
            const left = resolveFieldPath(tree, lhs, &left_buf) orelse return null;
            const right = tree.tokenSlice(field_tok);
            return std.fmt.bufPrint(out_buf, "{s}.{s}", .{ left, right }) catch null;
        },
        else => return null,
    }
}

// ============================================================================
// Runtime Print Helpers Bytecode Generation (__zig_write_bytes, __zig_write_i64)
// ============================================================================

fn buildWriteBytesBody(alloc: std.mem.Allocator) ![]u8 {
    var b = std.ArrayListUnmanaged(u8).empty;
    errdefer b.deinit(alloc);
    try b.append(alloc, 0); // 0 local decl groups
    // mem[0] = ptr (local 0)
    try b.appendSlice(alloc, &.{ 0x41, 0x00, 0x20, 0x00, 0x36, 0x02, 0x00 });
    // mem[4] = len (local 1)
    try b.appendSlice(alloc, &.{ 0x41, 0x04, 0x20, 0x01, 0x36, 0x02, 0x00 });
    // fd_write(1, 0, 1, 8); drop
    try b.appendSlice(alloc, &.{ 0x41, 0x01, 0x41, 0x00, 0x41, 0x01, 0x41, 0x08, 0x10, 0x00, 0x1A, 0x0B });
    return b.toOwnedSlice(alloc);
}

fn buildWriteI64Body(alloc: std.mem.Allocator) ![]u8 {
    // param 0: val(i64)
    // locals: 1:pos(i32), 2:neg(i32), 3:digit(i32), 4:uval(i64)
    var b = std.ArrayListUnmanaged(u8).empty;
    errdefer b.deinit(alloc);
    try b.appendSlice(alloc, &.{ 2, 3, 0x7F, 1, 0x7E }); // 3 i32, 1 i64
    // pos = 47
    try b.appendSlice(alloc, &.{ 0x41, 0x2F, 0x21, 0x01 });
    // if val < 0: neg = 1, uval = 0 - val else neg = 0, uval = val
    try b.appendSlice(alloc, &.{ 0x20, 0x00, 0x42, 0x00, 0x53, 0x04, 0x40 });
    try b.appendSlice(alloc, &.{ 0x41, 0x01, 0x21, 0x02, 0x42, 0x00, 0x20, 0x00, 0x7D, 0x21, 0x04 });
    try b.appendSlice(alloc, &.{0x05});
    try b.appendSlice(alloc, &.{ 0x41, 0x00, 0x21, 0x02, 0x20, 0x00, 0x21, 0x04 });
    try b.appendSlice(alloc, &.{0x0B});
    // if uval == 0: store '0', pos-- else loop digits
    try b.appendSlice(alloc, &.{ 0x20, 0x04, 0x50, 0x04, 0x40 });
    try b.appendSlice(alloc, &.{ 0x20, 0x01, 0x41, '0', 0x3A, 0x00, 0x00 });
    try b.appendSlice(alloc, &.{ 0x20, 0x01, 0x41, 0x01, 0x6B, 0x21, 0x01 });
    try b.appendSlice(alloc, &.{0x05});
    try b.appendSlice(alloc, &.{ 0x02, 0x40, 0x03, 0x40 });
    try b.appendSlice(alloc, &.{ 0x20, 0x04, 0x50, 0x0D, 0x01 }); // uval == 0 -> br_if 1
    try b.appendSlice(alloc, &.{ 0x20, 0x04, 0x42, 0x0A, 0x82, 0xA7, 0x41, '0', 0x6A, 0x21, 0x03 });
    try b.appendSlice(alloc, &.{ 0x20, 0x01, 0x20, 0x03, 0x3A, 0x00, 0x00 });
    try b.appendSlice(alloc, &.{ 0x20, 0x01, 0x41, 0x01, 0x6B, 0x21, 0x01 });
    try b.appendSlice(alloc, &.{ 0x20, 0x04, 0x42, 0x0A, 0x80, 0x21, 0x04 });
    try b.appendSlice(alloc, &.{ 0x0C, 0x00, 0x0B, 0x0B, 0x0B });
    // if neg != 0: store '-', pos--
    try b.appendSlice(alloc, &.{ 0x20, 0x02, 0x04, 0x40 });
    try b.appendSlice(alloc, &.{ 0x20, 0x01, 0x41, '-', 0x3A, 0x00, 0x00 });
    try b.appendSlice(alloc, &.{ 0x20, 0x01, 0x41, 0x01, 0x6B, 0x21, 0x01, 0x0B });
    // call __zig_write_bytes(pos + 1, 47 - pos)
    try b.appendSlice(alloc, &.{ 0x20, 0x01, 0x41, 0x01, 0x6A, 0x41, 0x2F, 0x20, 0x01, 0x6B, 0x10, 0x02, 0x0B });
    return b.toOwnedSlice(alloc);
}

fn assembleCodeBody(
    alloc: std.mem.Allocator,
    locals: []const LocalVar,
    instr_bytes: []const u8,
) ![]u8 {
    var body = std.ArrayListUnmanaged(u8).empty;
    errdefer body.deinit(alloc);

    if (locals.len == 0) {
        try body.append(alloc, 0);
    } else {
        try appendUleb(&body, alloc, @intCast(locals.len));
        for (locals) |lv| {
            try body.append(alloc, 1);
            try body.append(alloc, @intFromEnum(lv.ty));
        }
    }
    try body.appendSlice(alloc, instr_bytes);
    return body.toOwnedSlice(alloc);
}

// ============================================================================
// Public Compile Entrypoint
// ============================================================================

/// Compiles Zig source code into an executable WebAssembly 1.0 (`wasm32-wasi`)
/// module using `std.zig.Ast` + `std.zig.AstGen` for syntax & ZIR checks and
/// lowering functions, control flow, WASI printing, and tests directly to `.wasm`.
pub fn compileZigToWasm(
    allocator: std.mem.Allocator,
    source: []const u8,
    opts: CompileOptions,
    diag_out: *std.ArrayListUnmanaged(u8),
) !?CompileResult {
    const valid = try astCheckZigSource(allocator, opts.src_path, source, diag_out);
    if (!valid) return null;

    const source_z = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(source_z);

    var tree = try Ast.parse(allocator, source_z, .{ .mode = .zig });
    defer tree.deinit(allocator);

    var comp = Compiler{
        .alloc = allocator,
        .tree = &tree,
        .src_path = opts.src_path,
        .diag_out = diag_out,
    };
    defer comp.deinit();

    try comp.collectRootDecls(opts.include_tests);

    var def_type_indices = std.ArrayListUnmanaged(u32).empty;
    defer def_type_indices.deinit(allocator);
    var def_bodies = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (def_bodies.items) |b| allocator.free(b);
        def_bodies.deinit(allocator);
    }

    // 1. Runtime helper functions (idx 2 = __zig_write_bytes, idx 3 = __zig_write_i64)
    try def_type_indices.append(allocator, 2);
    try def_bodies.append(allocator, try buildWriteBytesBody(allocator));
    try def_type_indices.append(allocator, 3);
    try def_bodies.append(allocator, try buildWriteI64Body(allocator));

    // 2. User functions and optional test functions
    var main_func: ?FnDef = null;
    var has_explicit_start = false;

    for (comp.funcs.items) |*fdef| {
        if (!fdef.is_test and std.mem.eql(u8, fdef.name, "main")) main_func = fdef.*;
        if (!fdef.is_test and std.mem.eql(u8, fdef.name, "_start")) has_explicit_start = true;

        var low = FnLowerer{
            .comp = &comp,
            .fn_def = fdef,
        };
        defer low.deinit();

        low.prescanLocals(fdef.body_node) catch |err| switch (err) {
            error.CompileError => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        low.scratch_i32_a = try low.allocLocal("", .i32);
        low.scratch_i32_b = try low.allocLocal("", .i32);
        low.scratch_i64_a = try low.allocLocal("", .i64);
        low.scratch_i64_b = try low.allocLocal("", .i64);

        const terminated = low.lowerStmt(fdef.body_node) catch |err| switch (err) {
            error.CompileError => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (fdef.ret_ty) |rt| {
            if (!terminated) try low.emitZero(rt);
        }
        try low.emitOp(0x0B); // end func

        try def_type_indices.append(allocator, fdef.type_idx);
        try def_bodies.append(allocator, try assembleCodeBody(allocator, low.locals.items, low.code.items));
    }

    // 3. Optional synthetic `_start` wrapper for `pub fn main()`
    var start_func_idx: ?u32 = null;
    if (!has_explicit_start) {
        if (main_func) |mf| {
            const void_sig = try comp.internSig(.{});
            const sidx: u32 = FuncIdxImportCount + @as(u32, @intCast(def_bodies.items.len));
            start_func_idx = sidx;
            try def_type_indices.append(allocator, void_sig);

            var sb = std.ArrayListUnmanaged(u8).empty;
            errdefer sb.deinit(allocator);
            try sb.append(allocator, 0); // 0 locals
            try sb.append(allocator, 0x10);
            try appendUleb(&sb, allocator, mf.wasm_func_idx);
            if (mf.ret_ty != null) try sb.append(allocator, 0x1A); // drop main return
            try sb.append(allocator, 0x0B);
            try def_bodies.append(allocator, try sb.toOwnedSlice(allocator));
        }
    }

    // 4. Encode WASM binary sections
    var wasm = std.ArrayListUnmanaged(u8).empty;
    errdefer wasm.deinit(allocator);
    try wasm.appendSlice(allocator, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });

    // Type section (1)
    {
        var sec = std.ArrayListUnmanaged(u8).empty;
        defer sec.deinit(allocator);
        try appendUleb(&sec, allocator, @intCast(comp.types.items.len));
        for (comp.types.items) |sig| {
            try sec.append(allocator, 0x60);
            try appendUleb(&sec, allocator, sig.param_len);
            for (0..sig.param_len) |pi| try sec.append(allocator, @intFromEnum(sig.params[pi]));
            try appendUleb(&sec, allocator, sig.result_len);
            if (sig.result_len > 0) try sec.append(allocator, @intFromEnum(sig.result));
        }
        try appendSection(&wasm, allocator, 1, sec.items);
    }

    // Import section (2): fd_write & proc_exit
    {
        var sec = std.ArrayListUnmanaged(u8).empty;
        defer sec.deinit(allocator);
        try appendUleb(&sec, allocator, 2);
        try appendStrWithLen(&sec, allocator, "wasi_snapshot_preview1");
        try appendStrWithLen(&sec, allocator, "fd_write");
        try sec.appendSlice(allocator, &.{ 0x00, 0x00 });
        try appendStrWithLen(&sec, allocator, "wasi_snapshot_preview1");
        try appendStrWithLen(&sec, allocator, "proc_exit");
        try sec.appendSlice(allocator, &.{ 0x00, 0x01 });
        try appendSection(&wasm, allocator, 2, sec.items);
    }

    // Function section (3)
    {
        var sec = std.ArrayListUnmanaged(u8).empty;
        defer sec.deinit(allocator);
        try appendUleb(&sec, allocator, @intCast(def_type_indices.items.len));
        for (def_type_indices.items) |ti| try appendUleb(&sec, allocator, ti);
        try appendSection(&wasm, allocator, 3, sec.items);
    }

    // Memory section (5)
    const total_data_end = comp.data_base_addr + @as(u32, @intCast(comp.data_bytes.items.len));
    const min_pages: u32 = @max(1, (total_data_end + 65535) / 65536);
    {
        var sec = std.ArrayListUnmanaged(u8).empty;
        defer sec.deinit(allocator);
        try sec.appendSlice(allocator, &.{ 0x01, 0x00 });
        try appendUleb(&sec, allocator, min_pages);
        try appendSection(&wasm, allocator, 5, sec.items);
    }

    // Export section (7)
    {
        var exp_count: u32 = 1; // memory
        for (comp.funcs.items) |fdef| {
            if (fdef.is_pub or fdef.is_export or fdef.is_test) exp_count += 1;
        }
        if (start_func_idx != null) exp_count += 1;

        var sec = std.ArrayListUnmanaged(u8).empty;
        defer sec.deinit(allocator);
        try appendUleb(&sec, allocator, exp_count);

        try appendStrWithLen(&sec, allocator, "memory");
        try sec.appendSlice(allocator, &.{ 0x02, 0x00 });

        var t_i: usize = 0;
        for (comp.funcs.items) |fdef| {
            if (fdef.is_test) {
                var tname_buf: [64]u8 = undefined;
                const ename = std.fmt.bufPrint(&tname_buf, "__zig_test_{d}", .{t_i}) catch "__zig_test";
                t_i += 1;
                try appendStrWithLen(&sec, allocator, ename);
                try sec.append(allocator, 0x00);
                try appendUleb(&sec, allocator, fdef.wasm_func_idx);
            } else if (fdef.is_pub or fdef.is_export) {
                try appendStrWithLen(&sec, allocator, fdef.name);
                try sec.append(allocator, 0x00);
                try appendUleb(&sec, allocator, fdef.wasm_func_idx);
            }
        }
        if (start_func_idx) |sidx| {
            try appendStrWithLen(&sec, allocator, "_start");
            try sec.append(allocator, 0x00);
            try appendUleb(&sec, allocator, sidx);
        }
        try appendSection(&wasm, allocator, 7, sec.items);
    }

    // Code section (10)
    {
        var sec = std.ArrayListUnmanaged(u8).empty;
        defer sec.deinit(allocator);
        try appendUleb(&sec, allocator, @intCast(def_bodies.items.len));
        for (def_bodies.items) |body| try appendStrWithLen(&sec, allocator, body);
        try appendSection(&wasm, allocator, 10, sec.items);
    }

    // Data section (11)
    if (comp.data_bytes.items.len > 0) {
        var sec = std.ArrayListUnmanaged(u8).empty;
        defer sec.deinit(allocator);
        try sec.appendSlice(allocator, &.{ 0x01, 0x00, 0x41 });
        try appendSleb32(&sec, allocator, @bitCast(comp.data_base_addr));
        try sec.append(allocator, 0x0B);
        try appendStrWithLen(&sec, allocator, comp.data_bytes.items);
        try appendSection(&wasm, allocator, 11, sec.items);
    }

    const out_names = try comp.test_names.toOwnedSlice(allocator);
    return CompileResult{
        .wasm_bytes = try wasm.toOwnedSlice(allocator),
        .test_names = out_names,
    };
}

// ============================================================================
// Unit Tests
// ============================================================================

test "zig_wasm_compiler: formatZigSource and astCheckZigSource report diagnostics and format valid code" {
    var diag = std.ArrayListUnmanaged(u8).empty;
    defer diag.deinit(std.testing.allocator);

    const messy = "pub fn  add(a:i32,b:i32)i32{return a+b;}\n";
    const formatted = (try formatZigSource(std.testing.allocator, messy, &diag)).?;
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("pub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n", formatted);
    try std.testing.expectEqual(@as(usize, 0), diag.items.len);

    // Valid source passes AST + ZIR check
    try std.testing.expect(try astCheckZigSource(std.testing.allocator, "valid.zig", formatted, &diag));

    // Unused variable triggers ZIR diagnostic via ErrorBundle
    const bad_zir = "pub fn broken() i32 {\n    const unused = 123;\n    return 0;\n}\n";
    diag.clearRetainingCapacity();
    try std.testing.expect(!(try astCheckZigSource(std.testing.allocator, "bad.zig", bad_zir, &diag)));
    try std.testing.expect(std.mem.indexOf(u8, diag.items, "bad.zig:2:") != null);
}

test "zig_wasm_compiler: compileZigToWasm compiles functions, loops, std.debug.print, and unit tests to runnable WASI wasm" {
    const wasm_shell = @import("wasm_shell.zig");
    const src =
        \\const std = @import("std");
        \\
        \\pub export fn computeFib(n: i32) i32 {
        \\    var a: i32 = 0;
        \\    var b: i32 = 1;
        \\    var i: i32 = 0;
        \\    while (i < n) : (i += 1) {
        \\        const next = a + b;
        \\        a = b;
        \\        b = next;
        \\    }
        \\    return a;
        \\}
        \\
        \\pub fn main() void {
        \\    const ans = computeFib(12);
        \\    std.debug.print("Zig -> WASM: fib({d}) = {d}\n", .{ 12, ans });
        \\}
        \\
        \\test "computeFib" {
        \\    try std.testing.expectEqual(144, computeFib(12));
        \\}
    ;

    var diag = std.ArrayListUnmanaged(u8).empty;
    defer diag.deinit(std.testing.allocator);

    var res = (try compileZigToWasm(std.testing.allocator, src, .{
        .src_path = "src/hello.zig",
        .include_tests = true,
    }, &diag)) orelse {
        std.debug.print("Compiler diagnostics:\n{s}\n", .{diag.items});
        return error.CompileFailed;
    };
    defer res.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), res.test_names.len);
    try std.testing.expectEqualStrings("computeFib", res.test_names[0]);

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(std.testing.allocator);

    // 1. Run _start (main)
    const run_res = try wasm_shell.executeWasmModule(
        std.testing.allocator,
        res.wasm_bytes,
        "_start",
        &.{},
        &.{"hello.wasm"},
        &.{},
        &out,
    );
    try std.testing.expectEqual(@as(i32, 0), run_res.exit_code);
    try std.testing.expectEqualStrings("Zig -> WASM: fib(12) = 144\n", out.items);

    // 2. Call exported function directly
    out.clearRetainingCapacity();
    const call_res = try wasm_shell.executeWasmModule(
        std.testing.allocator,
        res.wasm_bytes,
        "computeFib",
        &.{"12"},
        &.{"hello.wasm"},
        &.{},
        &out,
    );
    try std.testing.expectEqual(@as(i32, 144), call_res.return_val.?.i32);

    // 3. Execute embedded unit test
    out.clearRetainingCapacity();
    const test_res = try wasm_shell.executeWasmModule(
        std.testing.allocator,
        res.wasm_bytes,
        "__zig_test_0",
        &.{},
        &.{"hello.wasm"},
        &.{},
        &out,
    );
    try std.testing.expectEqual(@as(i32, 0), test_res.exit_code);
}

test "zig_wasm_compiler: real Zig 0.17.0 stage3 compiles std wasm32-wasi and x86_64-windows-gnu" {
    const wasm_shell = @import("wasm_shell.zig");
    const fs_util = platform.fs_util;
    const bundle = platform.bundle;

    var lib_buf: [512]u8 = undefined;
    const lib_dir = bundle.getBundledZigLibDir(&lib_buf);

    var prev_cwd_buf: [512]u8 = undefined;
    const prev_cwd = if (fs_util.getcwd(&prev_cwd_buf, prev_cwd_buf.len)) |p| std.mem.sliceTo(p, 0) else ".";
    var prev_cwd_z: [512:0]u8 = @splat(0);
    @memcpy(prev_cwd_z[0..prev_cwd.len], prev_cwd);
    defer _ = fs_util.chdir(&prev_cwd_z);

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var abs_buf: [512]u8 = undefined;
    const abs_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &abs_buf);
    var abs_z: [512:0]u8 = @splat(0);
    @memcpy(abs_z[0..abs_len], abs_buf[0..abs_len]);
    try std.testing.expectEqual(@as(c_int, 0), fs_util.chdir(&abs_z));

    const cache_dir = try std.fmt.allocPrint(std.testing.allocator, "{s}/.zig-cache", .{abs_buf[0..abs_len]});
    defer std.testing.allocator.free(cache_dir);
    var cache_z: [512:0]u8 = @splat(0);
    @memcpy(cache_z[0..cache_dir.len], cache_dir);
    _ = fs_util.mkdir(&cache_z, 0o755);

    const prog_src =
        \\const std = @import("std");
        \\fn fib(comptime T: type, n: T) T {
        \\    var a: T = 0;
        \\    var b: T = 1;
        \\    var i: T = 0;
        \\    while (i < n) : (i += 1) {
        \\        const nxt = a + b;
        \\        a = b;
        \\        b = nxt;
        \\    }
        \\    return a;
        \\}
        \\pub fn main() void {
        \\    std.debug.print("Stage3 Fib(12)={d}\n", .{fib(u32, 12)});
        \\}
    ;
    try bundle.writeFileZ("main.zig", prog_src);

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(std.testing.allocator);

    // 1. Compile to wasm32-wasi via real Zig 0.17.0 stage3 and execute in WasmShell
    const rc_wasm = try invokeRealZigCompiler(
        std.testing.allocator,
        &.{ "build-exe", "main.zig", "-target", "wasm32-wasi", "-OReleaseSmall", "--stack", "65536", "-femit-bin=out.wasm" },
        lib_dir,
        cache_dir,
        &out,
    );
    if (rc_wasm != 0) std.debug.print("Stage3 wasm output:\n{s}\n", .{out.items});
    try std.testing.expectEqual(@as(u8, 0), rc_wasm);

    const wasm_bytes = try bundle.readFileAllocZ(std.testing.allocator, "out.wasm");
    defer std.testing.allocator.free(wasm_bytes);
    out.clearRetainingCapacity();
    const run_res = try wasm_shell.executeWasmModule(
        std.testing.allocator,
        wasm_bytes,
        "_start",
        &.{},
        &.{"out.wasm"},
        &.{},
        &out,
    );
    try std.testing.expectEqual(@as(i32, 0), run_res.exit_code);
    try std.testing.expectEqualStrings("Stage3 Fib(12)=144\n", out.items);

    // 2. Cross-compile to x86_64-windows-gnu PE32+ executable
    out.clearRetainingCapacity();
    const rc_win = try invokeRealZigCompiler(
        std.testing.allocator,
        &.{ "build-exe", "main.zig", "-target", "x86_64-windows-gnu", "-fno-emit-implib", "-femit-bin=out.exe" },
        lib_dir,
        cache_dir,
        &out,
    );
    if (rc_win != 0) std.debug.print("Stage3 win output:\n{s}\n", .{out.items});
    try std.testing.expectEqual(@as(u8, 0), rc_win);

    const exe_bytes = try bundle.readFileAllocZ(std.testing.allocator, "out.exe");
    defer std.testing.allocator.free(exe_bytes);
    try std.testing.expect(exe_bytes.len > 1024);
    try std.testing.expectEqualStrings("MZ", exe_bytes[0..2]);
    const pe_off = std.mem.readInt(u32, exe_bytes[0x3C..0x40], .little);
    try std.testing.expectEqualStrings("PE\x00\x00", exe_bytes[pe_off .. pe_off + 4]);
}
