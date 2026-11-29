//! Pure-Zig WebAssembly 1.0 + WASI (`wasi_snapshot_preview1`) Bytecode Interpreter &
//! Interactive Shell (`WasmShell`) for `VTerm` (`src/ui/wasm_shell.zig`).
//!
//! Enables a real interactive command shell and WebAssembly binary execution directly inside
//! Lightning on sandboxed platforms without fork/PTY support (iOS, Android) as well as fallback
//! shells on desktop. Zero host pointers stored inside `WasmShell` (`dlclose`-safe value struct).

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const zig_compiler = @import("zig_wasm_compiler.zig");
const posix_sh = @import("posix_sh.zig");
const fs_util = platform.fs_util;
const bundle = platform.bundle;
const agent_pkg = platform.agent_pkg;
const linux_vm = platform.linux_arm64_vm;

const is_windows_host = (builtin.os.tag == .windows);
const is_linux_host = (builtin.os.tag == .linux);

const wasm_c = struct {
    extern "c" fn fseek(stream: *std.c.FILE, offset: c_long, whence: c_int) callconv(.c) c_int;
    extern "c" fn ftell(stream: *std.c.FILE) callconv(.c) c_long;
    extern "c" fn fflush(stream: ?*std.c.FILE) callconv(.c) c_int;
    extern "c" fn nanosleep(req: *const std.c.timespec, rem: ?*std.c.timespec) callconv(.c) c_int;
};

const is_ios = (builtin.os.tag == .ios);
const is_android = (builtin.os.tag == .linux) and (builtin.abi == .android or builtin.abi == .androideabi);
const is_mobile_os = is_ios or is_android or builtin.cpu.arch.isWasm();

// ============================================================================
// Comptime Builders for Built-in Starter WASI `.wasm` Modules
// ============================================================================

fn appendUleb(comptime buf: []u8, pos: *usize, val: u32) void {
    var v = val;
    while (true) {
        var byte: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) byte |= 0x80;
        buf[pos.*] = byte;
        pos.* += 1;
        if (v == 0) break;
    }
}

fn appendBytes(comptime buf: []u8, pos: *usize, slice: []const u8) void {
    @memcpy(buf[pos.* .. pos.* + slice.len], slice);
    pos.* += slice.len;
}

fn appendStrWithLen(comptime buf: []u8, pos: *usize, str: []const u8) void {
    appendUleb(buf, pos, @intCast(str.len));
    appendBytes(buf, pos, str);
}

fn appendSection(comptime buf: []u8, pos: *usize, sec_id: u8, payload: []const u8) void {
    buf[pos.*] = sec_id;
    pos.* += 1;
    appendUleb(buf, pos, @intCast(payload.len));
    appendBytes(buf, pos, payload);
}

fn buildSampleHelloWasm() []const u8 {
    @setEvalBranchQuota(20000);
    comptime var out: [512]u8 = @splat(0);
    comptime var p: usize = 0;

    // Magic + version 1
    appendBytes(&out, &p, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });

    // Type section (id = 1):
    //   type 0: (i32, i32, i32, i32) -> (i32)  [fd_write]
    //   type 1: (i32, i32) -> (i32)            [args_sizes_get, args_get]
    //   type 2: () -> ()                       [_start]
    appendSection(&out, &p, 1, &.{
        0x03, // 3 types
        0x60, 0x04, 0x7F, 0x7F, 0x7F, 0x7F, 0x01, 0x7F,
        0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F,
        0x60, 0x00, 0x00,
    });

    // Import section (id = 2): 3 functions
    comptime var imp: [128]u8 = @splat(0);
    comptime var ip: usize = 0;
    appendUleb(&imp, &ip, 3);
    appendStrWithLen(&imp, &ip, "wasi_snapshot_preview1");
    appendStrWithLen(&imp, &ip, "fd_write");
    appendBytes(&imp, &ip, &.{ 0x00, 0x00 }); // func, type 0
    appendStrWithLen(&imp, &ip, "wasi_snapshot_preview1");
    appendStrWithLen(&imp, &ip, "args_sizes_get");
    appendBytes(&imp, &ip, &.{ 0x00, 0x01 }); // func, type 1
    appendStrWithLen(&imp, &ip, "wasi_snapshot_preview1");
    appendStrWithLen(&imp, &ip, "args_get");
    appendBytes(&imp, &ip, &.{ 0x00, 0x01 }); // func, type 1
    appendSection(&out, &p, 2, imp[0..ip]);

    // Function section (id = 3): 1 function (_start -> type 2)
    appendSection(&out, &p, 3, &.{ 0x01, 0x02 });

    // Memory section (id = 5): 1 memory, min 1 page
    appendSection(&out, &p, 5, &.{ 0x01, 0x00, 0x01 });

    // Export section (id = 7): memory (idx 0), _start (func idx 3)
    comptime var exp: [64]u8 = @splat(0);
    comptime var ep: usize = 0;
    appendUleb(&exp, &ep, 2);
    appendStrWithLen(&exp, &ep, "memory");
    appendBytes(&exp, &ep, &.{ 0x02, 0x00 });
    appendStrWithLen(&exp, &ep, "_start");
    appendBytes(&exp, &ep, &.{ 0x00, 0x03 });
    appendSection(&out, &p, 7, exp[0..ep]);

    // Code section (id = 10): func 3 (_start)
    // Data layout:
    //   0..24: iov array (3 iovs * 8 bytes)
    //   64: "Hello, " (7 bytes)
    //   72: "from WebAssembly (WASI) in Lightning!\n" (38 bytes)
    //   128: argc (4B), 132: argv_buf_size (4B)
    //   256: argv[0..], 512: argv strings
    // Locals: 0=arg1_ptr (i32), 1=arg1_len (i32), 2=cur_ptr (i32)
    comptime var body: [192]u8 = @splat(0);
    comptime var bp: usize = 0;
    // 1 local group: 3 i32 locals
    appendBytes(&body, &bp, &.{ 0x01, 0x03, 0x7F });
    // args_sizes_get(128, 132); drop
    appendBytes(&body, &bp, &.{ 0x41, 0x80, 0x01, 0x41, 0x84, 0x01, 0x10, 0x01, 0x1A });
    // args_get(256, 512); drop
    appendBytes(&body, &bp, &.{ 0x41, 0x80, 0x02, 0x41, 0x80, 0x04, 0x10, 0x02, 0x1A });
    // iov[0] = (ptr=64, len=7) -> addr 0 and addr 4  (64 = 0xC0 0x00 in SLEB128)
    appendBytes(&body, &bp, &.{ 0x41, 0x00, 0x41, 0xC0, 0x00, 0x36, 0x02, 0x00 });
    appendBytes(&body, &bp, &.{ 0x41, 0x04, 0x41, 0x07, 0x36, 0x02, 0x00 });
    // if argc >= 2:
    //   i32.load(128) >= 2 -> i32.const 128, load, i32.const 2, i32.ge_u (0x4F), if(void)
    appendBytes(&body, &bp, &.{ 0x41, 0x80, 0x01, 0x28, 0x02, 0x00, 0x41, 0x02, 0x4F, 0x04, 0x40 });
    //   arg1_ptr = i32.load(260)  [260 = 0x84 0x02]
    appendBytes(&body, &bp, &.{ 0x41, 0x84, 0x02, 0x28, 0x02, 0x00, 0x21, 0x00 });
    //   cur_ptr = arg1_ptr, arg1_len = 0
    appendBytes(&body, &bp, &.{ 0x20, 0x00, 0x21, 0x02, 0x41, 0x00, 0x21, 0x01 });
    //   block(void), loop(void): break to block if load8_u(cur_ptr) == 0
    appendBytes(&body, &bp, &.{ 0x02, 0x40, 0x03, 0x40 });
    appendBytes(&body, &bp, &.{ 0x20, 0x02, 0x2D, 0x00, 0x00, 0x45, 0x0D, 0x01 }); // br_if 1 (out of block)
    appendBytes(&body, &bp, &.{ 0x20, 0x01, 0x41, 0x01, 0x6A, 0x21, 0x01 }); // arg1_len += 1
    appendBytes(&body, &bp, &.{ 0x20, 0x02, 0x41, 0x01, 0x6A, 0x21, 0x02 }); // cur_ptr += 1
    appendBytes(&body, &bp, &.{ 0x0C, 0x00, 0x0B, 0x0B }); // br 0 (loop), end loop, end block
    //   iov[1] = (arg1_ptr, arg1_len) at addr 8, 12
    appendBytes(&body, &bp, &.{ 0x41, 0x08, 0x20, 0x00, 0x36, 0x02, 0x00 });
    appendBytes(&body, &bp, &.{ 0x41, 0x0C, 0x20, 0x01, 0x36, 0x02, 0x00 });
    //   iov[2] = (ptr=71, len=39)  [" from WebAssembly (WASI) in Lightning!\n"] at addr 16, 20  (71 = 0xC7 0x00)
    appendBytes(&body, &bp, &.{ 0x41, 0x10, 0x41, 0xC7, 0x00, 0x36, 0x02, 0x00 });
    appendBytes(&body, &bp, &.{ 0x41, 0x14, 0x41, 0x27, 0x36, 0x02, 0x00 });
    //   fd_write(1, 0, 3, 120); drop  (120 = 0xF8 0x00)
    appendBytes(&body, &bp, &.{ 0x41, 0x01, 0x41, 0x00, 0x41, 0x03, 0x41, 0xF8, 0x00, 0x10, 0x00, 0x1A });
    // else:
    appendBytes(&body, &bp, &.{0x05});
    //   iov[1] = (ptr=72, len=38) at addr 8, 12  (72 = 0xC8 0x00)
    appendBytes(&body, &bp, &.{ 0x41, 0x08, 0x41, 0xC8, 0x00, 0x36, 0x02, 0x00 });
    appendBytes(&body, &bp, &.{ 0x41, 0x0C, 0x41, 0x26, 0x36, 0x02, 0x00 });
    //   fd_write(1, 0, 2, 120); drop  (120 = 0xF8 0x00)
    appendBytes(&body, &bp, &.{ 0x41, 0x01, 0x41, 0x00, 0x41, 0x02, 0x41, 0xF8, 0x00, 0x10, 0x00, 0x1A });
    // end if, end func
    appendBytes(&body, &bp, &.{ 0x0B, 0x0B });

    comptime var code_sec: [224]u8 = @splat(0);
    comptime var cp: usize = 0;
    appendUleb(&code_sec, &cp, 1); // 1 body
    appendUleb(&code_sec, &cp, @intCast(bp));
    appendBytes(&code_sec, &cp, body[0..bp]);
    appendSection(&out, &p, 10, code_sec[0..cp]);

    // Data section (id = 11): 1 active segment at memory 0, offset 64:
    //   offset 64 (7B): "Hello, "
    //   offset 71 (1B): ' ' -> offset 71..110 (39B): " from WebAssembly (WASI) in Lightning!\n"
    //   offset 72..110 (38B): "from WebAssembly (WASI) in Lightning!\n"
    const msg = "Hello,  from WebAssembly (WASI) in Lightning!\n"; // len = 7 + 1 + 38 = 46
    comptime var data_sec: [96]u8 = @splat(0);
    comptime var dp: usize = 0;
    appendUleb(&data_sec, &dp, 1); // 1 segment
    appendBytes(&data_sec, &dp, &.{ 0x00, 0x41, 0xC0, 0x00, 0x0B }); // active mem 0, i32.const 64, end
    appendStrWithLen(&data_sec, &dp, msg);
    appendSection(&out, &p, 11, data_sec[0..dp]);

    const final_len = p;
    const final_bytes: [final_len]u8 = out[0..final_len].*;
    return &final_bytes;
}

fn buildSampleFibWasm() []const u8 {
    @setEvalBranchQuota(20000);
    comptime var out: [512]u8 = @splat(0);
    comptime var p: usize = 0;

    appendBytes(&out, &p, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });

    // Type section (id = 1):
    //   type 0: (i32, i32, i32, i32) -> (i32) [fd_write]
    //   type 1: (i32) -> (i32)                [fib]
    //   type 2: () -> ()                      [_start]
    appendSection(&out, &p, 1, &.{
        0x03,
        0x60, 0x04, 0x7F, 0x7F, 0x7F, 0x7F, 0x01, 0x7F,
        0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x00, 0x00,
    });

    // Import section (id = 2): fd_write -> func 0
    comptime var imp: [64]u8 = @splat(0);
    comptime var ip: usize = 0;
    appendUleb(&imp, &ip, 1);
    appendStrWithLen(&imp, &ip, "wasi_snapshot_preview1");
    appendStrWithLen(&imp, &ip, "fd_write");
    appendBytes(&imp, &ip, &.{ 0x00, 0x00 });
    appendSection(&out, &p, 2, imp[0..ip]);

    // Function section (id = 3): func 1 = fib (type 1), func 2 = _start (type 2)
    appendSection(&out, &p, 3, &.{ 0x02, 0x01, 0x02 });

    // Memory section (id = 5): min 1 page
    appendSection(&out, &p, 5, &.{ 0x01, 0x00, 0x01 });

    // Export section (id = 7): memory (0), fib (func 1), _start (func 2)
    comptime var exp: [64]u8 = @splat(0);
    comptime var ep: usize = 0;
    appendUleb(&exp, &ep, 3);
    appendStrWithLen(&exp, &ep, "memory");
    appendBytes(&exp, &ep, &.{ 0x02, 0x00 });
    appendStrWithLen(&exp, &ep, "fib");
    appendBytes(&exp, &ep, &.{ 0x00, 0x01 });
    appendStrWithLen(&exp, &ep, "_start");
    appendBytes(&exp, &ep, &.{ 0x00, 0x02 });
    appendSection(&out, &p, 7, exp[0..ep]);

    // Body 1: fib(n: i32) -> i32
    // Locals: 0=n, 1=a(0), 2=b(1), 3=t, 4=i(0)
    comptime var b1: [96]u8 = @splat(0);
    comptime var p1: usize = 0;
    appendBytes(&b1, &p1, &.{ 0x01, 0x04, 0x7F }); // 4 locals
    // a = 0, b = 1, i = 0
    appendBytes(&b1, &p1, &.{ 0x41, 0x00, 0x21, 0x01, 0x41, 0x01, 0x21, 0x02, 0x41, 0x00, 0x21, 0x04 });
    // block(void), loop(void): if i >=s n (0x4E) br 1
    appendBytes(&b1, &p1, &.{ 0x02, 0x40, 0x03, 0x40 });
    appendBytes(&b1, &p1, &.{ 0x20, 0x04, 0x20, 0x00, 0x4E, 0x0D, 0x01 }); // i >=s n -> br_if 1
    // t = a + b; a = b; b = t; i = i + 1; br 0
    appendBytes(&b1, &p1, &.{ 0x20, 0x01, 0x20, 0x02, 0x6A, 0x21, 0x03 });
    appendBytes(&b1, &p1, &.{ 0x20, 0x02, 0x21, 0x01 });
    appendBytes(&b1, &p1, &.{ 0x20, 0x03, 0x21, 0x02 });
    appendBytes(&b1, &p1, &.{ 0x20, 0x04, 0x41, 0x01, 0x6A, 0x21, 0x04 });
    appendBytes(&b1, &p1, &.{ 0x0C, 0x00, 0x0B, 0x0B });
    // return a
    appendBytes(&b1, &p1, &.{ 0x20, 0x01, 0x0B });

    // Body 2: _start() -> ()
    // Calls fib(10) -> 55, formats into "fib(10) = 55\n" at 64..77, calls fd_write(1, 0, 1, 120)
    // Locals: 0=val(i32), 1=tens(i32), 2=ones(i32)
    comptime var b2: [96]u8 = @splat(0);
    comptime var p2: usize = 0;
    appendBytes(&b2, &p2, &.{ 0x01, 0x03, 0x7F }); // 3 locals
    appendBytes(&b2, &p2, &.{ 0x41, 0x0A, 0x10, 0x01, 0x21, 0x00 }); // val = fib(10)
    // store ASCII tens at addr 74 = '0' + val / 10, ones at addr 75 = '0' + val % 10  (74 = 0xCA 0x00, 75 = 0xCB 0x00)
    appendBytes(&b2, &p2, &.{ 0x41, 0xCA, 0x00, 0x20, 0x00, 0x41, 0x0A, 0x6D, 0x41, 0x30, 0x6A, 0x3A, 0x00, 0x00 }); // store8 at 74
    appendBytes(&b2, &p2, &.{ 0x41, 0xCB, 0x00, 0x20, 0x00, 0x41, 0x0A, 0x6F, 0x41, 0x30, 0x6A, 0x3A, 0x00, 0x00 }); // store8 at 75
    // iov[0] = (ptr=64, len=13) at addr 0, 4  (64 = 0xC0 0x00)
    appendBytes(&b2, &p2, &.{ 0x41, 0x00, 0x41, 0xC0, 0x00, 0x36, 0x02, 0x00 });
    appendBytes(&b2, &p2, &.{ 0x41, 0x04, 0x41, 0x0D, 0x36, 0x02, 0x00 });
    // fd_write(1, 0, 1, 120); drop; end  (120 = 0xF8 0x00)
    appendBytes(&b2, &p2, &.{ 0x41, 0x01, 0x41, 0x00, 0x41, 0x01, 0x41, 0xF8, 0x00, 0x10, 0x00, 0x1A, 0x0B });

    comptime var code_sec: [224]u8 = @splat(0);
    comptime var cp: usize = 0;
    appendUleb(&code_sec, &cp, 2);
    appendUleb(&code_sec, &cp, @intCast(p1));
    appendBytes(&code_sec, &cp, b1[0..p1]);
    appendUleb(&code_sec, &cp, @intCast(p2));
    appendBytes(&code_sec, &cp, b2[0..p2]);
    appendSection(&out, &p, 10, code_sec[0..cp]);

    // Data section: offset 64 -> "fib(10) = 00\n" (13 bytes)
    comptime var data_sec: [48]u8 = @splat(0);
    comptime var dp: usize = 0;
    appendUleb(&data_sec, &dp, 1);
    appendBytes(&data_sec, &dp, &.{ 0x00, 0x41, 0xC0, 0x00, 0x0B });
    appendStrWithLen(&data_sec, &dp, "fib(10) = 00\n");
    appendSection(&out, &p, 11, data_sec[0..dp]);

    const final_len = p;
    const final_bytes: [final_len]u8 = out[0..final_len].*;
    return &final_bytes;
}

pub const SAMPLE_HELLO_WASM: []const u8 = buildSampleHelloWasm();
pub const SAMPLE_FIB_WASM: []const u8 = buildSampleFibWasm();

// ============================================================================
// Pure-Zig WebAssembly 1.0 + WASI (`wasi_snapshot_preview1`) Bytecode Interpreter
// ============================================================================

const WasmError = error{
    InvalidWasmMagic,
    UnexpectedEof,
    UnsupportedFeature,
    InvalidType,
    MissingExport,
    TrapUnreachable,
    OutOfMemoryBounds,
    StackUnderflow,
    StackOverflow,
    DivideByZero,
    StepLimitExceeded,
    Canceled,
    UnknownImport,
    OutOfMemory,
};

const ValType = enum(u8) {
    i32 = 0x7F,
    i64 = 0x7E,
    f32 = 0x7D,
    f64 = 0x7C,
};

const Value = union(enum) {
    i32: i32,
    i64: i64,
    f32: f32,
    f64: f64,

    fn zeroFor(vt: u8) Value {
        return switch (vt) {
            0x7E => .{ .i64 = 0 },
            0x7D => .{ .f32 = 0.0 },
            0x7C => .{ .f64 = 0.0 },
            else => .{ .i32 = 0 },
        };
    }

    fn asI32(self: Value) WasmError!i32 {
        return switch (self) {
            .i32 => |v| v,
            else => error.InvalidType,
        };
    }

    fn asI64(self: Value) WasmError!i64 {
        return switch (self) {
            .i64 => |v| v,
            else => error.InvalidType,
        };
    }

    fn asF32(self: Value) WasmError!f32 {
        return switch (self) {
            .f32 => |v| v,
            else => error.InvalidType,
        };
    }

    fn asF64(self: Value) WasmError!f64 {
        return switch (self) {
            .f64 => |v| v,
            else => error.InvalidType,
        };
    }
};

const FuncSig = struct {
    param_len: u8 = 0,
    params: [16]u8 = @splat(0x7F),
    result_len: u8 = 0,
    results: [4]u8 = @splat(0x7F),
};

const WasmImportFunc = struct {
    module: []const u8,
    name: []const u8,
    type_idx: u32,
};

const WasmExport = struct {
    name: []const u8,
    kind: u8,
    idx: u32,
};

const ControlMatch = struct {
    else_pc: u32 = 0,
    end_pc: u32 = 0,
};

const WasmDefFunc = struct {
    type_idx: u32,
    local_decl_types: []const u8,
    code: []const u8,
    ctrl_map: []const ControlMatch,
};

const CtrlKind = enum(u8) { block, loop, if_block };

const CtrlFrame = struct {
    kind: CtrlKind,
    start_pc: usize,
    else_pc: usize,
    end_pc: usize,
    stack_height: usize,
    arity: usize,
    param_arity: usize,
};

const WasmModuleInfo = struct {
    type_count: usize = 0,
    import_count: usize = 0,
    def_func_count: usize = 0,
    export_count: usize = 0,
    initial_pages: u32 = 0,
    max_pages: ?u32 = null,
    data_seg_count: usize = 0,
    exports: [24][]const u8 = @splat(""),
    export_kinds: [24]u8 = @splat(0),
    stored_export_count: usize = 0,
};

const WasiFdSlot = struct {
    in_use: bool = false,
    fp: ?*std.c.FILE = null,
    can_write: bool = false,
};

const WasmRuntime = struct {
    allocator: std.mem.Allocator,
    types: []const FuncSig,
    imports: []const WasmImportFunc,
    funcs: []const WasmDefFunc,
    exports: []const WasmExport,
    globals: []Value,
    table: []?u32,
    mem: std.ArrayListUnmanaged(u8) = .empty,
    mem_max_pages: u32 = 256,
    args: []const []const u8,
    env_pairs: []const []const u8,
    base_dir: []const u8 = "",
    stream: platform.StreamWriter = .{},
    output: ?*std.ArrayListUnmanaged(u8) = null,
    fds: [16]WasiFdSlot = blk: {
        var arr: [16]WasiFdSlot = @splat(.{});
        arr[0] = .{ .in_use = true }; // stdin
        arr[1] = .{ .in_use = true, .can_write = true }; // stdout
        arr[2] = .{ .in_use = true, .can_write = true }; // stderr
        arr[3] = .{ .in_use = true }; // preopen "."
        break :blk arr;
    },
    steps_left: u32 = 25_000_000,
    exited: bool = false,
    exit_code: i32 = 0,

    fn emitOutput(self: *WasmRuntime, slice: []const u8) WasmError!void {
        if (slice.len == 0) return;
        if (self.output) |out| {
            try out.appendSlice(self.allocator, slice);
        }
        self.stream.write(slice);
    }

    fn deinit(self: *WasmRuntime) void {
        for (self.fds[4..]) |*slot| {
            if (slot.in_use) {
                if (slot.fp) |fp| _ = std.c.fclose(fp);
                slot.in_use = false;
                slot.fp = null;
            }
        }
        self.mem.deinit(self.allocator);
    }

    fn checkMem(self: *const WasmRuntime, addr: u64, size: u64) WasmError!usize {
        const end_u64 = addr +% size;
        if (end_u64 < addr or end_u64 > self.mem.items.len) return error.OutOfMemoryBounds;
        return @intCast(addr);
    }

    fn readU32(self: *const WasmRuntime, addr: u32) WasmError!u32 {
        const off = try self.checkMem(addr, 4);
        return std.mem.readInt(u32, self.mem.items[off..][0..4], .little);
    }

    fn writeU32(self: *WasmRuntime, addr: u32, val: u32) WasmError!void {
        const off = try self.checkMem(addr, 4);
        std.mem.writeInt(u32, self.mem.items[off..][0..4], val, .little);
    }

    fn writeU64(self: *WasmRuntime, addr: u32, val: u64) WasmError!void {
        const off = try self.checkMem(addr, 8);
        std.mem.writeInt(u64, self.mem.items[off..][0..8], val, .little);
    }

    fn blockArity(self: *const WasmRuntime, bt: i64) struct { params: usize, results: usize } {
        if (bt == -0x40) return .{ .params = 0, .results = 0 };
        if (bt < 0) return .{ .params = 0, .results = 1 };
        const tidx: usize = @intCast(bt);
        if (tidx < self.types.len) {
            return .{ .params = self.types[tidx].param_len, .results = self.types[tidx].result_len };
        }
        return .{ .params = 0, .results = 0 };
    }
};

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn readByte(self: *Reader) WasmError!u8 {
        if (self.pos >= self.data.len) return error.UnexpectedEof;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    fn readBytes(self: *Reader, n: usize) WasmError![]const u8 {
        if (self.pos + n > self.data.len) return error.UnexpectedEof;
        const s = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    fn readUleb(self: *Reader) WasmError!u32 {
        var result: u32 = 0;
        var shift: u5 = 0;
        for (0..5) |_| {
            const b = try self.readByte();
            result |= @as(u32, b & 0x7F) << shift;
            if ((b & 0x80) == 0) return result;
            if (shift <= 21) {
                shift += 7;
            }
        }
        return error.UnsupportedFeature;
    }

    fn readSleb32(self: *Reader) WasmError!i32 {
        var result: i32 = 0;
        var shift: u6 = 0;
        var b: u8 = 0;
        for (0..5) |_| {
            b = try self.readByte();
            result |= @as(i32, b & 0x7F) << @intCast(shift);
            shift += 7;
            if ((b & 0x80) == 0) break;
        }
        if (shift < 32 and (b & 0x40) != 0) {
            result |= (@as(i32, -1) << @intCast(shift));
        }
        return result;
    }

    fn readSleb64(self: *Reader) WasmError!i64 {
        var result: i64 = 0;
        var shift: u7 = 0;
        var b: u8 = 0;
        for (0..10) |_| {
            b = try self.readByte();
            result |= @as(i64, b & 0x7F) << @intCast(shift);
            shift += 7;
            if ((b & 0x80) == 0) break;
        }
        if (shift < 64 and (b & 0x40) != 0) {
            result |= (@as(i64, -1) << @intCast(shift));
        }
        return result;
    }

    fn readName(self: *Reader) WasmError![]const u8 {
        const len = try self.readUleb();
        return self.readBytes(len);
    }

    fn readLimits(self: *Reader) WasmError!struct { min: u32, max: ?u32 } {
        const flag = try self.readByte();
        const min = try self.readUleb();
        const max = if ((flag & 0x01) != 0) try self.readUleb() else null;
        return .{ .min = min, .max = max };
    }
};

fn readInitExpr(r: *Reader, globals: []const Value) WasmError!Value {
    var val: Value = .{ .i32 = 0 };
    while (true) {
        const op = try r.readByte();
        switch (op) {
            0x0B => return val,
            0x41 => val = .{ .i32 = try r.readSleb32() },
            0x42 => val = .{ .i64 = try r.readSleb64() },
            0x43 => {
                const bs = try r.readBytes(4);
                val = .{ .f32 = @bitCast(std.mem.readInt(u32, bs[0..4], .little)) };
            },
            0x44 => {
                const bs = try r.readBytes(8);
                val = .{ .f64 = @bitCast(std.mem.readInt(u64, bs[0..8], .little)) };
            },
            0x23 => {
                const gidx = try r.readUleb();
                if (gidx < globals.len) val = globals[gidx];
            },
            else => return error.UnsupportedFeature,
        }
    }
}

fn precomputeControlMap(allocator: std.mem.Allocator, code: []const u8) WasmError![]ControlMatch {
    const map = try allocator.alloc(ControlMatch, code.len);
    @memset(map, .{});

    var open_stack = std.ArrayListUnmanaged(usize).empty;
    defer open_stack.deinit(allocator);

    var r = Reader{ .data = code };
    while (r.pos < code.len) {
        const op_pc = r.pos;
        const op = try r.readByte();
        switch (op) {
            0x02, 0x03, 0x04 => {
                _ = try r.readSleb64(); // blocktype
                try open_stack.append(allocator, op_pc);
            },
            0x05 => {
                if (open_stack.items.len > 0) {
                    const if_pc = open_stack.items[open_stack.items.len - 1];
                    map[if_pc].else_pc = @intCast(op_pc);
                }
            },
            0x0B => {
                if (open_stack.items.len > 0) {
                    const blk_pc = open_stack.pop().?;
                    map[blk_pc].end_pc = @intCast(op_pc);
                    if (map[blk_pc].else_pc != 0) {
                        map[map[blk_pc].else_pc].end_pc = @intCast(op_pc);
                    }
                }
            },
            0x0C, 0x0D, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24, 0xD0, 0xD2 => {
                _ = try r.readUleb();
            },
            0x0E => {
                const cnt = try r.readUleb();
                for (0..cnt + 1) |_| {
                    _ = try r.readUleb();
                }
            },
            0x11 => {
                _ = try r.readUleb();
                _ = try r.readUleb();
            },
            0x1C => {
                const cnt = try r.readUleb();
                _ = try r.readBytes(cnt);
            },
            0x28...0x3E => {
                _ = try r.readUleb(); // align
                _ = try r.readUleb(); // offset
            },
            0x3F, 0x40 => {
                _ = try r.readByte(); // mem idx 0
            },
            0x41 => _ = try r.readSleb32(),
            0x42 => _ = try r.readSleb64(),
            0x43 => _ = try r.readBytes(4),
            0x44 => _ = try r.readBytes(8),
            0xFC => {
                const sub = try r.readUleb();
                switch (sub) {
                    8, 12 => {
                        _ = try r.readUleb();
                        _ = try r.readByte();
                    },
                    9, 13 => _ = try r.readUleb(),
                    10, 14 => {
                        _ = try r.readByte();
                        _ = try r.readByte();
                    },
                    11 => _ = try r.readByte(),
                    else => {},
                }
            },
            else => {},
        }
    }
    return map;
}

fn readRelWasiPathZ(rt: *const WasmRuntime, path_ptr: u32, path_len: u32, out_z: *[1024:0]u8) WasmError!enum { ok, invalid, not_capable } {
    if (path_len == 0 or path_len >= 500) return .invalid;
    const off = try rt.checkMem(path_ptr, path_len);
    const rel_raw = rt.mem.items[off .. off + path_len];
    if (rel_raw[0] == '/' or std.mem.indexOf(u8, rel_raw, "..") != null) return .not_capable;
    @memset(out_z, 0);
    if (rt.base_dir.len > 0) {
        const prefix_sep = if (std.mem.eql(u8, rt.base_dir, "/")) "" else "/";
        const joined = std.fmt.bufPrint(out_z[0 .. out_z.len - 1], "{s}{s}{s}", .{ rt.base_dir, prefix_sep, rel_raw }) catch return .invalid;
        out_z[joined.len] = 0;
    } else {
        @memcpy(out_z[0..rel_raw.len], rel_raw);
        out_z[rel_raw.len] = 0;
    }
    return .ok;
}

fn invokeImport(rt: *WasmRuntime, imp_idx: usize, args: []const Value) WasmError!?Value {
    const imp = rt.imports[imp_idx];
    if (std.mem.eql(u8, imp.module, "wasi_snapshot_preview1") or std.mem.eql(u8, imp.module, "wasi_unstable")) {
        if (std.mem.eql(u8, imp.name, "fd_write")) {
            const fd = try args[0].asI32();
            const iovs_ptr: u32 = @bitCast(try args[1].asI32());
            const iovs_len: u32 = @bitCast(try args[2].asI32());
            const nwritten_ptr: u32 = @bitCast(try args[3].asI32());
            if (fd < 0 or fd >= @as(i32, @intCast(rt.fds.len))) return .{ .i32 = 8 }; // EBADF
            const slot = &rt.fds[@intCast(fd)];
            if (!slot.in_use or !slot.can_write) return .{ .i32 = 8 };

            var total: u32 = 0;
            var i: u32 = 0;
            while (i < iovs_len and i < 1024) : (i += 1) {
                const buf_ptr = try rt.readU32(iovs_ptr +% i * 8);
                const buf_len = try rt.readU32(iovs_ptr +% i * 8 +% 4);
                if (buf_len > 0) {
                    const off = try rt.checkMem(buf_ptr, buf_len);
                    const slice = rt.mem.items[off .. off + buf_len];
                    if (fd == 1 or fd == 2) {
                        try rt.emitOutput(slice);
                    } else if (slot.fp) |fp| {
                        _ = std.c.fwrite(slice.ptr, 1, slice.len, fp);
                    }
                    total +%= buf_len;
                }
            }
            try rt.writeU32(nwritten_ptr, total);
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "fd_read")) {
            const fd = try args[0].asI32();
            const iovs_ptr: u32 = @bitCast(try args[1].asI32());
            const iovs_len: u32 = @bitCast(try args[2].asI32());
            const nread_ptr: u32 = @bitCast(try args[3].asI32());
            if (fd == 0) {
                try rt.writeU32(nread_ptr, 0);
                return .{ .i32 = 0 };
            }
            if (fd < 0 or fd >= @as(i32, @intCast(rt.fds.len))) return .{ .i32 = 8 };
            const slot = &rt.fds[@intCast(fd)];
            if (!slot.in_use or slot.fp == null) return .{ .i32 = 8 };

            var total: u32 = 0;
            var i: u32 = 0;
            while (i < iovs_len and i < 1024) : (i += 1) {
                const buf_ptr = try rt.readU32(iovs_ptr +% i * 8);
                const buf_len = try rt.readU32(iovs_ptr +% i * 8 +% 4);
                if (buf_len > 0) {
                    const off = try rt.checkMem(buf_ptr, buf_len);
                    const n = std.c.fread(rt.mem.items.ptr + off, 1, buf_len, slot.fp.?);
                    total +%= @intCast(n);
                    if (n < buf_len) break;
                }
            }
            try rt.writeU32(nread_ptr, total);
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "fd_close")) {
            const fd = try args[0].asI32();
            if (fd < 4 or fd >= @as(i32, @intCast(rt.fds.len))) return .{ .i32 = 8 };
            const slot = &rt.fds[@intCast(fd)];
            if (!slot.in_use) return .{ .i32 = 8 };
            if (slot.fp) |fp| _ = std.c.fclose(fp);
            slot.* = .{};
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "fd_seek")) {
            const fd = try args[0].asI32();
            const offset = try args[1].asI64();
            const whence = try args[2].asI32();
            const newoff_ptr: u32 = @bitCast(try args[3].asI32());
            if (fd < 4 or fd >= @as(i32, @intCast(rt.fds.len))) return .{ .i32 = 8 };
            const slot = &rt.fds[@intCast(fd)];
            if (!slot.in_use or slot.fp == null) return .{ .i32 = 8 };
            _ = wasm_c.fseek(slot.fp.?, std.math.cast(c_long, offset) orelse 0, whence);
            const pos = wasm_c.ftell(slot.fp.?);
            try rt.writeU64(newoff_ptr, if (pos >= 0) @intCast(pos) else 0);
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "fd_fdstat_get")) {
            const fd = try args[0].asI32();
            const stat_ptr: u32 = @bitCast(try args[1].asI32());
            if (fd < 0 or fd >= @as(i32, @intCast(rt.fds.len)) or !rt.fds[@intCast(fd)].in_use) return .{ .i32 = 8 };
            const off = try rt.checkMem(stat_ptr, 24);
            @memset(rt.mem.items[off .. off + 24], 0);
            // filetype: 0=unknown (non-tty pipe for clean test output), 3=directory (fd 3), 4=regular_file
            rt.mem.items[off] = if (fd <= 2) 0 else if (fd == 3) 3 else 4;
            // rights_base & rights_inheriting all enabled except seek on stdio
            std.mem.writeInt(u64, rt.mem.items[off + 8 ..][0..8], 0xFFFF_FFFF, .little);
            std.mem.writeInt(u64, rt.mem.items[off + 16 ..][0..8], 0xFFFF_FFFF, .little);
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "fd_fdstat_set_flags") or
            std.mem.eql(u8, imp.name, "fd_fdstat_set_rights") or
            std.mem.eql(u8, imp.name, "fd_filestat_set_size") or
            std.mem.eql(u8, imp.name, "fd_filestat_set_times") or
            std.mem.eql(u8, imp.name, "path_filestat_set_times") or
            std.mem.eql(u8, imp.name, "fd_sync") or
            std.mem.eql(u8, imp.name, "fd_datasync"))
        {
            const fd = try args[0].asI32();
            if (fd < 0 or fd >= @as(i32, @intCast(rt.fds.len)) or !rt.fds[@intCast(fd)].in_use) return .{ .i32 = 8 };
            if (std.mem.eql(u8, imp.name, "fd_sync") or std.mem.eql(u8, imp.name, "fd_datasync")) {
                if (rt.fds[@intCast(fd)].fp) |fp| _ = wasm_c.fflush(fp);
            }
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "fd_filestat_get")) {
            const fd = try args[0].asI32();
            const buf_ptr: u32 = @bitCast(try args[1].asI32());
            if (fd < 0 or fd >= @as(i32, @intCast(rt.fds.len)) or !rt.fds[@intCast(fd)].in_use) return .{ .i32 = 8 };
            const off = try rt.checkMem(buf_ptr, 64);
            @memset(rt.mem.items[off .. off + 64], 0);
            rt.mem.items[off + 16] = if (fd <= 2) 2 else if (fd == 3) 3 else 4;
            std.mem.writeInt(u64, rt.mem.items[off + 24 ..][0..8], 1, .little); // nlink
            if (rt.fds[@intCast(fd)].fp) |fp| {
                const cur = wasm_c.ftell(fp);
                _ = wasm_c.fseek(fp, 0, 2);
                const end_pos = wasm_c.ftell(fp);
                if (cur >= 0) _ = wasm_c.fseek(fp, cur, 0);
                if (end_pos >= 0) std.mem.writeInt(u64, rt.mem.items[off + 32 ..][0..8], @intCast(end_pos), .little);
            }
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "fd_pwrite")) {
            const fd = try args[0].asI32();
            const iovs_ptr: u32 = @bitCast(try args[1].asI32());
            const iovs_len: u32 = @bitCast(try args[2].asI32());
            const offset = try args[3].asI64();
            const nwritten_ptr: u32 = @bitCast(try args[4].asI32());
            if (fd < 4 or fd >= @as(i32, @intCast(rt.fds.len))) return .{ .i32 = 29 }; // ESPIPE
            const slot = &rt.fds[@intCast(fd)];
            if (!slot.in_use or !slot.can_write or slot.fp == null) return .{ .i32 = 8 };
            const fp = slot.fp.?;
            const saved = wasm_c.ftell(fp);
            _ = wasm_c.fseek(fp, std.math.cast(c_long, offset) orelse 0, 0);
            var total: u32 = 0;
            var i: u32 = 0;
            while (i < iovs_len and i < 1024) : (i += 1) {
                const buf_ptr = try rt.readU32(iovs_ptr +% i * 8);
                const buf_len = try rt.readU32(iovs_ptr +% i * 8 +% 4);
                if (buf_len > 0) {
                    const off = try rt.checkMem(buf_ptr, buf_len);
                    _ = std.c.fwrite(rt.mem.items.ptr + off, 1, buf_len, fp);
                    total +%= buf_len;
                }
            }
            if (saved >= 0) _ = wasm_c.fseek(fp, saved, 0);
            try rt.writeU32(nwritten_ptr, total);
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "fd_pread")) {
            const fd = try args[0].asI32();
            const iovs_ptr: u32 = @bitCast(try args[1].asI32());
            const iovs_len: u32 = @bitCast(try args[2].asI32());
            const offset = try args[3].asI64();
            const nread_ptr: u32 = @bitCast(try args[4].asI32());
            if (fd < 4 or fd >= @as(i32, @intCast(rt.fds.len))) return .{ .i32 = 29 };
            const slot = &rt.fds[@intCast(fd)];
            if (!slot.in_use or slot.fp == null) return .{ .i32 = 8 };
            const fp = slot.fp.?;
            const saved = wasm_c.ftell(fp);
            _ = wasm_c.fseek(fp, std.math.cast(c_long, offset) orelse 0, 0);
            var total: u32 = 0;
            var i: u32 = 0;
            while (i < iovs_len and i < 1024) : (i += 1) {
                const buf_ptr = try rt.readU32(iovs_ptr +% i * 8);
                const buf_len = try rt.readU32(iovs_ptr +% i * 8 +% 4);
                if (buf_len > 0) {
                    const off = try rt.checkMem(buf_ptr, buf_len);
                    const n = std.c.fread(rt.mem.items.ptr + off, 1, buf_len, fp);
                    total +%= @intCast(n);
                    if (n < buf_len) break;
                }
            }
            if (saved >= 0) _ = wasm_c.fseek(fp, saved, 0);
            try rt.writeU32(nread_ptr, total);
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "fd_readdir")) {
            const fd = try args[0].asI32();
            const bufused_ptr: u32 = @bitCast(try args[4].asI32());
            if (fd != 3) return .{ .i32 = 8 };
            try rt.writeU32(bufused_ptr, 0);
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "fd_prestat_get")) {
            const fd = try args[0].asI32();
            const prestat_ptr: u32 = @bitCast(try args[1].asI32());
            if (fd != 3) return .{ .i32 = 8 }; // EBADF ends prestat enumeration
            try rt.writeU32(prestat_ptr, 0); // __WASI_PREOPENTYPE_DIR
            try rt.writeU32(prestat_ptr +% 4, 1); // "." len
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "fd_prestat_dir_name")) {
            const fd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[1].asI32());
            const path_len: u32 = @bitCast(try args[2].asI32());
            if (fd != 3) return .{ .i32 = 8 };
            if (path_len > 0) {
                const off = try rt.checkMem(path_ptr, 1);
                rt.mem.items[off] = '.';
            }
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "path_open")) {
            const dirfd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[2].asI32());
            const path_len: u32 = @bitCast(try args[3].asI32());
            const oflags: u32 = @bitCast(try args[4].asI32());
            const rights_base: u64 = @bitCast(try args[5].asI64());
            const opened_fd_ptr: u32 = @bitCast(try args[8].asI32());
            if (dirfd != 3) return .{ .i32 = 8 };
            var path_z: [1024:0]u8 = undefined;
            switch (try readRelWasiPathZ(rt, path_ptr, path_len, &path_z)) {
                .invalid => return .{ .i32 = 28 }, // EINVAL
                .not_capable => return .{ .i32 = 76 }, // ENOTCAPABLE
                .ok => {},
            }

            const wants_write = (rights_base & ((1 << 6) | (1 << 3))) != 0 or (oflags & 0x09) != 0;
            const mode: [*:0]const u8 = if ((oflags & 0x09) == 0x09)
                "w+b"
            else if ((oflags & 0x01) != 0)
                "a+b"
            else if (wants_write)
                "r+b"
            else
                "rb";
            const fp = std.c.fopen(&path_z, mode) orelse return .{ .i32 = 44 }; // ENOENT
            for (4..rt.fds.len) |idx| {
                if (!rt.fds[idx].in_use) {
                    rt.fds[idx] = .{ .in_use = true, .fp = fp, .can_write = wants_write };
                    try rt.writeU32(opened_fd_ptr, @intCast(idx));
                    return .{ .i32 = 0 };
                }
            }
            _ = std.c.fclose(fp);
            return .{ .i32 = 24 }; // EMFILE
        } else if (std.mem.eql(u8, imp.name, "path_filestat_get")) {
            const dirfd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[2].asI32());
            const path_len: u32 = @bitCast(try args[3].asI32());
            const buf_ptr: u32 = @bitCast(try args[4].asI32());
            if (dirfd != 3) return .{ .i32 = 8 };
            var path_z: [1024:0]u8 = undefined;
            switch (try readRelWasiPathZ(rt, path_ptr, path_len, &path_z)) {
                .invalid => return .{ .i32 = 28 },
                .not_capable => return .{ .i32 = 76 },
                .ok => {},
            }
            if (!bundle.fileExistsZ(&path_z)) return .{ .i32 = 44 };
            const off = try rt.checkMem(buf_ptr, 64);
            @memset(rt.mem.items[off .. off + 64], 0);
            const is_dir = fs_util.isDirectoryOnDisk(&path_z);
            rt.mem.items[off + 16] = if (is_dir) 3 else 4;
            std.mem.writeInt(u64, rt.mem.items[off + 24 ..][0..8], 1, .little);
            if (!is_dir) {
                if (std.c.fopen(&path_z, "rb")) |fp| {
                    defer _ = std.c.fclose(fp);
                    _ = wasm_c.fseek(fp, 0, 2);
                    const sz = wasm_c.ftell(fp);
                    if (sz >= 0) std.mem.writeInt(u64, rt.mem.items[off + 32 ..][0..8], @intCast(sz), .little);
                }
            }
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "path_create_directory")) {
            const dirfd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[1].asI32());
            const path_len: u32 = @bitCast(try args[2].asI32());
            if (dirfd != 3) return .{ .i32 = 8 };
            var path_z: [1024:0]u8 = undefined;
            switch (try readRelWasiPathZ(rt, path_ptr, path_len, &path_z)) {
                .invalid => return .{ .i32 = 28 },
                .not_capable => return .{ .i32 = 76 },
                .ok => {},
            }
            return .{ .i32 = if (fs_util.mkdir(&path_z, 0o755) == 0) 0 else 44 };
        } else if (std.mem.eql(u8, imp.name, "path_unlink_file")) {
            const dirfd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[1].asI32());
            const path_len: u32 = @bitCast(try args[2].asI32());
            if (dirfd != 3) return .{ .i32 = 8 };
            var path_z: [1024:0]u8 = undefined;
            switch (try readRelWasiPathZ(rt, path_ptr, path_len, &path_z)) {
                .invalid => return .{ .i32 = 28 },
                .not_capable => return .{ .i32 = 76 },
                .ok => {},
            }
            return .{ .i32 = if (fs_util.unlink(&path_z) == 0) 0 else 44 };
        } else if (std.mem.eql(u8, imp.name, "path_remove_directory")) {
            const dirfd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[1].asI32());
            const path_len: u32 = @bitCast(try args[2].asI32());
            if (dirfd != 3) return .{ .i32 = 8 };
            var path_z: [1024:0]u8 = undefined;
            switch (try readRelWasiPathZ(rt, path_ptr, path_len, &path_z)) {
                .invalid => return .{ .i32 = 28 },
                .not_capable => return .{ .i32 = 76 },
                .ok => {},
            }
            return .{ .i32 = if (fs_util.rmdir(&path_z) == 0) 0 else 44 };
        } else if (std.mem.eql(u8, imp.name, "path_rename")) {
            const old_fd = try args[0].asI32();
            const old_ptr: u32 = @bitCast(try args[1].asI32());
            const old_len: u32 = @bitCast(try args[2].asI32());
            const new_fd = try args[3].asI32();
            const new_ptr: u32 = @bitCast(try args[4].asI32());
            const new_len: u32 = @bitCast(try args[5].asI32());
            if (old_fd != 3 or new_fd != 3) return .{ .i32 = 8 };
            var old_z: [1024:0]u8 = undefined;
            var new_z: [1024:0]u8 = undefined;
            switch (try readRelWasiPathZ(rt, old_ptr, old_len, &old_z)) {
                .invalid => return .{ .i32 = 28 },
                .not_capable => return .{ .i32 = 76 },
                .ok => {},
            }
            switch (try readRelWasiPathZ(rt, new_ptr, new_len, &new_z)) {
                .invalid => return .{ .i32 = 28 },
                .not_capable => return .{ .i32 = 76 },
                .ok => {},
            }
            return .{ .i32 = if (fs_util.rename(&old_z, &new_z) == 0) 0 else 44 };
        } else if (std.mem.eql(u8, imp.name, "path_link") or
            std.mem.eql(u8, imp.name, "path_symlink") or
            std.mem.eql(u8, imp.name, "path_readlink"))
        {
            return .{ .i32 = 52 }; // ENOSYS
        } else if (std.mem.eql(u8, imp.name, "args_sizes_get")) {
            const argc_ptr: u32 = @bitCast(try args[0].asI32());
            const buf_sz_ptr: u32 = @bitCast(try args[1].asI32());
            var total_bytes: u32 = 0;
            for (rt.args) |a| total_bytes +%= @intCast(a.len + 1);
            try rt.writeU32(argc_ptr, @intCast(rt.args.len));
            try rt.writeU32(buf_sz_ptr, total_bytes);
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "args_get")) {
            const argv_ptr: u32 = @bitCast(try args[0].asI32());
            const argv_buf_ptr: u32 = @bitCast(try args[1].asI32());
            var cur = argv_buf_ptr;
            for (rt.args, 0..) |a, i| {
                try rt.writeU32(argv_ptr +% @as(u32, @intCast(i * 4)), cur);
                const off = try rt.checkMem(cur, a.len + 1);
                @memcpy(rt.mem.items[off .. off + a.len], a);
                rt.mem.items[off + a.len] = 0;
                cur +%= @intCast(a.len + 1);
            }
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "environ_sizes_get")) {
            const cnt_ptr: u32 = @bitCast(try args[0].asI32());
            const buf_sz_ptr: u32 = @bitCast(try args[1].asI32());
            var total_bytes: u32 = 0;
            for (rt.env_pairs) |e| total_bytes +%= @intCast(e.len + 1);
            try rt.writeU32(cnt_ptr, @intCast(rt.env_pairs.len));
            try rt.writeU32(buf_sz_ptr, total_bytes);
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "environ_get")) {
            const env_ptr: u32 = @bitCast(try args[0].asI32());
            const env_buf_ptr: u32 = @bitCast(try args[1].asI32());
            var cur = env_buf_ptr;
            for (rt.env_pairs, 0..) |e, i| {
                try rt.writeU32(env_ptr +% @as(u32, @intCast(i * 4)), cur);
                const off = try rt.checkMem(cur, e.len + 1);
                @memcpy(rt.mem.items[off .. off + e.len], e);
                rt.mem.items[off + e.len] = 0;
                cur +%= @intCast(e.len + 1);
            }
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "clock_res_get")) {
            const res_ptr: u32 = @bitCast(try args[1].asI32());
            try rt.writeU64(res_ptr, 1_000_000);
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "clock_time_get")) {
            const time_ptr: u32 = @bitCast(try args[2].asI32());
            const ns = platform.profiler.nowNs();
            try rt.writeU64(time_ptr, ns);
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "poll_oneoff")) {
            const in_ptr: u32 = @bitCast(try args[0].asI32());
            const out_ptr: u32 = @bitCast(try args[1].asI32());
            const nsub: u32 = @bitCast(try args[2].asI32());
            const nevents_ptr: u32 = @bitCast(try args[3].asI32());
            for (0..@min(nsub, 16)) |si| {
                const sub_off = try rt.checkMem(in_ptr +% @as(u32, @intCast(si * 48)), 48);
                const ev_off = try rt.checkMem(out_ptr +% @as(u32, @intCast(si * 32)), 32);
                @memset(rt.mem.items[ev_off .. ev_off + 32], 0);
                // Copy 8-byte userdata and 1-byte subscription tag (at +8 in subscription, +10 in event)
                @memcpy(rt.mem.items[ev_off .. ev_off + 8], rt.mem.items[sub_off .. sub_off + 8]);
                rt.mem.items[ev_off + 10] = rt.mem.items[sub_off + 8];
            }
            try rt.writeU32(nevents_ptr, @min(nsub, 16));
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "random_get")) {
            const buf_ptr: u32 = @bitCast(try args[0].asI32());
            const buf_len: u32 = @bitCast(try args[1].asI32());
            if (buf_len > 0) {
                const off = try rt.checkMem(buf_ptr, buf_len);
                var seed: u64 = platform.profiler.nowNs() ^ 0x9E37_79B9_7F4A_7C15;
                for (0..buf_len) |idx| {
                    seed = seed *% 6364136223846793005 +% 1442695040888963407;
                    rt.mem.items[off + idx] = @intCast((seed >> 24) & 0xFF);
                }
            }
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, imp.name, "proc_exit")) {
            rt.exit_code = try args[0].asI32();
            rt.exited = true;
            return null;
        } else if (std.mem.eql(u8, imp.name, "sched_yield")) {
            return .{ .i32 = 0 };
        }
    } else if (std.mem.eql(u8, imp.module, "env")) {
        if (std.mem.eql(u8, imp.name, "print_i32")) {
            var tmp: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{d}\n", .{try args[0].asI32()}) catch "";
            try rt.emitOutput(s);
            return null;
        } else if (std.mem.eql(u8, imp.name, "print_str")) {
            const ptr: u32 = @bitCast(try args[0].asI32());
            const len: u32 = @bitCast(try args[1].asI32());
            const off = try rt.checkMem(ptr, len);
            try rt.emitOutput(rt.mem.items[off .. off + len]);
            return null;
        }
    }
    return error.UnknownImport;
}

fn callFunction(rt: *WasmRuntime, func_idx: u32, call_args: []const Value) WasmError!?Value {
    if (rt.exited) return null;
    if (func_idx < rt.imports.len) {
        return invokeImport(rt, func_idx, call_args);
    }
    const def_idx = func_idx - @as(u32, @intCast(rt.imports.len));
    if (def_idx >= rt.funcs.len) return error.InvalidType;
    const f = &rt.funcs[def_idx];
    const sig = rt.types[f.type_idx];

    var locals_buf: [512]Value = @splat(.{ .i32 = 0 });
    const total_locals = sig.param_len + f.local_decl_types.len;
    if (total_locals > locals_buf.len) return error.StackOverflow;
    for (0..sig.param_len) |i| {
        locals_buf[i] = if (i < call_args.len) call_args[i] else Value.zeroFor(sig.params[i]);
    }
    for (f.local_decl_types, 0..) |vt, i| {
        locals_buf[sig.param_len + i] = Value.zeroFor(vt);
    }

    var stack: [512]Value = undefined;
    var sp: usize = 0;

    var ctrl: [128]CtrlFrame = undefined;
    var cp: usize = 1;
    ctrl[0] = .{
        .kind = .block,
        .start_pc = 0,
        .else_pc = 0,
        .end_pc = f.code.len -| 1,
        .stack_height = 0,
        .arity = sig.result_len,
        .param_arity = 0,
    };

    var r = Reader{ .data = f.code };
    while (r.pos < f.code.len) {
        if (rt.exited) return null;
        if ((rt.steps_left & 0xFFF) == 0 and rt.stream.isCanceled()) return error.Canceled;
        if (rt.steps_left == 0) return error.StepLimitExceeded;
        rt.steps_left -= 1;

        const op_pc = r.pos;
        const op = try r.readByte();
        switch (op) {
            0x00 => return error.TrapUnreachable,
            0x01 => {}, // nop
            0x02 => { // block
                const bt = try r.readSleb64();
                const ba = rt.blockArity(bt);
                if (cp >= ctrl.len) return error.StackOverflow;
                ctrl[cp] = .{
                    .kind = .block,
                    .start_pc = r.pos,
                    .else_pc = 0,
                    .end_pc = f.ctrl_map[op_pc].end_pc,
                    .stack_height = sp -| ba.params,
                    .arity = ba.results,
                    .param_arity = ba.params,
                };
                cp += 1;
            },
            0x03 => { // loop
                const bt = try r.readSleb64();
                const ba = rt.blockArity(bt);
                if (cp >= ctrl.len) return error.StackOverflow;
                ctrl[cp] = .{
                    .kind = .loop,
                    .start_pc = r.pos,
                    .else_pc = 0,
                    .end_pc = f.ctrl_map[op_pc].end_pc,
                    .stack_height = sp -| ba.params,
                    .arity = ba.results,
                    .param_arity = ba.params,
                };
                cp += 1;
            },
            0x04 => { // if
                const bt = try r.readSleb64();
                const ba = rt.blockArity(bt);
                if (sp == 0) return error.StackUnderflow;
                sp -= 1;
                const cond = try stack[sp].asI32();
                const cm = f.ctrl_map[op_pc];
                if (cond != 0) {
                    if (cp >= ctrl.len) return error.StackOverflow;
                    ctrl[cp] = .{
                        .kind = .if_block,
                        .start_pc = r.pos,
                        .else_pc = cm.else_pc,
                        .end_pc = cm.end_pc,
                        .stack_height = sp -| ba.params,
                        .arity = ba.results,
                        .param_arity = ba.params,
                    };
                    cp += 1;
                } else if (cm.else_pc != 0) {
                    if (cp >= ctrl.len) return error.StackOverflow;
                    ctrl[cp] = .{
                        .kind = .block,
                        .start_pc = cm.else_pc + 1,
                        .else_pc = 0,
                        .end_pc = cm.end_pc,
                        .stack_height = sp -| ba.params,
                        .arity = ba.results,
                        .param_arity = ba.params,
                    };
                    cp += 1;
                    r.pos = cm.else_pc + 1;
                } else {
                    r.pos = cm.end_pc + 1;
                }
            },
            0x05 => { // else reached via true branch
                if (cp > 0) {
                    const frame = ctrl[cp - 1];
                    cp -= 1;
                    r.pos = frame.end_pc + 1;
                }
            },
            0x0B => { // end
                if (cp == 1) {
                    if (sig.result_len > 0) {
                        if (sp == 0) return error.StackUnderflow;
                        return stack[sp - 1];
                    }
                    return null;
                }
                cp -= 1;
            },
            0x0C, 0x0D, 0x0E => { // br / br_if / br_table
                var depth: usize = 0;
                var do_branch = true;
                if (op == 0x0C) {
                    depth = @intCast(try r.readUleb());
                } else if (op == 0x0D) {
                    depth = @intCast(try r.readUleb());
                    if (sp == 0) return error.StackUnderflow;
                    sp -= 1;
                    do_branch = (try stack[sp].asI32()) != 0;
                } else {
                    const cnt = try r.readUleb();
                    if (sp == 0) return error.StackUnderflow;
                    sp -= 1;
                    const idx: u32 = @bitCast(try stack[sp].asI32());
                    var chosen: usize = 0;
                    var i: u32 = 0;
                    while (i < cnt) : (i += 1) {
                        const t = try r.readUleb();
                        if (i == idx) chosen = t;
                    }
                    const def_t = try r.readUleb();
                    depth = if (idx < cnt) chosen else def_t;
                }
                if (do_branch) {
                    if (depth >= cp) return error.StackUnderflow;
                    const target_idx = cp - 1 - depth;
                    const target = ctrl[target_idx];
                    const keep_n = if (target.kind == .loop) target.param_arity else target.arity;
                    if (keep_n > 0) {
                        if (sp < keep_n) return error.StackUnderflow;
                        for (0..keep_n) |k| {
                            stack[target.stack_height + k] = stack[sp - keep_n + k];
                        }
                    }
                    sp = target.stack_height + keep_n;
                    if (target_idx == 0) {
                        if (sig.result_len > 0) {
                            if (sp == 0) return error.StackUnderflow;
                            return stack[sp - 1];
                        }
                        return null;
                    }
                    if (target.kind == .loop) {
                        cp = target_idx + 1;
                        r.pos = target.start_pc;
                    } else {
                        cp = target_idx;
                        r.pos = target.end_pc + 1;
                    }
                }
            },
            0x0F => { // return
                if (sig.result_len > 0) {
                    if (sp == 0) return error.StackUnderflow;
                    return stack[sp - 1];
                }
                return null;
            },
            0x10, 0x11 => { // call / call_indirect
                var target_func: u32 = 0;
                if (op == 0x10) {
                    target_func = try r.readUleb();
                } else {
                    _ = try r.readUleb(); // type_idx
                    _ = try r.readUleb(); // table_idx
                    if (sp == 0) return error.StackUnderflow;
                    sp -= 1;
                    const elem_i: u32 = @bitCast(try stack[sp].asI32());
                    if (elem_i >= rt.table.len) return error.TrapUnreachable;
                    target_func = rt.table[elem_i] orelse return error.TrapUnreachable;
                }
                const target_type_idx = if (target_func < rt.imports.len)
                    rt.imports[target_func].type_idx
                else
                    rt.funcs[target_func - rt.imports.len].type_idx;
                const csig = rt.types[target_type_idx];
                if (sp < csig.param_len) return error.StackUnderflow;
                if (csig.param_len > 32) return error.UnsupportedFeature;
                const arg_start = sp - csig.param_len;
                var cargs: [32]Value = undefined;
                @memcpy(cargs[0..csig.param_len], stack[arg_start..sp]);
                sp = arg_start;
                if (try callFunction(rt, target_func, cargs[0..csig.param_len])) |ret| {
                    if (sp >= stack.len) return error.StackOverflow;
                    stack[sp] = ret;
                    sp += 1;
                }
            },
            0x1A => { // drop
                if (sp == 0) return error.StackUnderflow;
                sp -= 1;
            },
            0x1B, 0x1C => { // select
                if (op == 0x1C) {
                    const cnt = try r.readUleb();
                    _ = try r.readBytes(cnt);
                }
                if (sp < 3) return error.StackUnderflow;
                sp -= 3;
                const c_val = try stack[sp + 2].asI32();
                stack[sp] = if (c_val != 0) stack[sp] else stack[sp + 1];
                sp += 1;
            },
            0x20 => { // local.get
                const idx = try r.readUleb();
                if (sp >= stack.len) return error.StackOverflow;
                stack[sp] = locals_buf[idx];
                sp += 1;
            },
            0x21 => { // local.set
                const idx = try r.readUleb();
                if (sp == 0) return error.StackUnderflow;
                sp -= 1;
                locals_buf[idx] = stack[sp];
            },
            0x22 => { // local.tee
                const idx = try r.readUleb();
                if (sp == 0) return error.StackUnderflow;
                locals_buf[idx] = stack[sp - 1];
            },
            0x23 => { // global.get
                const idx = try r.readUleb();
                if (sp >= stack.len) return error.StackOverflow;
                stack[sp] = rt.globals[idx];
                sp += 1;
            },
            0x24 => { // global.set
                const idx = try r.readUleb();
                if (sp == 0) return error.StackUnderflow;
                sp -= 1;
                rt.globals[idx] = stack[sp];
            },
            0x28...0x35 => { // memory loads
                _ = try r.readUleb(); // align
                const moff = try r.readUleb();
                if (sp == 0) return error.StackUnderflow;
                sp -= 1;
                const base: u32 = @bitCast(try stack[sp].asI32());
                const addr: u64 = @as(u64, base) + @as(u64, moff);
                const val: Value = switch (op) {
                    0x28 => blk: {
                        const o = try rt.checkMem(addr, 4);
                        break :blk .{ .i32 = @bitCast(std.mem.readInt(u32, rt.mem.items[o..][0..4], .little)) };
                    },
                    0x29 => blk: {
                        const o = try rt.checkMem(addr, 8);
                        break :blk .{ .i64 = @bitCast(std.mem.readInt(u64, rt.mem.items[o..][0..8], .little)) };
                    },
                    0x2A => blk: {
                        const o = try rt.checkMem(addr, 4);
                        break :blk .{ .f32 = @bitCast(std.mem.readInt(u32, rt.mem.items[o..][0..4], .little)) };
                    },
                    0x2B => blk: {
                        const o = try rt.checkMem(addr, 8);
                        break :blk .{ .f64 = @bitCast(std.mem.readInt(u64, rt.mem.items[o..][0..8], .little)) };
                    },
                    0x2C => blk: {
                        const o = try rt.checkMem(addr, 1);
                        const sb: i8 = @bitCast(rt.mem.items[o]);
                        break :blk .{ .i32 = sb };
                    },
                    0x2D => blk: {
                        const o = try rt.checkMem(addr, 1);
                        break :blk .{ .i32 = rt.mem.items[o] };
                    },
                    0x2E => blk: {
                        const o = try rt.checkMem(addr, 2);
                        break :blk .{ .i32 = std.mem.readInt(i16, rt.mem.items[o..][0..2], .little) };
                    },
                    0x2F => blk: {
                        const o = try rt.checkMem(addr, 2);
                        break :blk .{ .i32 = std.mem.readInt(u16, rt.mem.items[o..][0..2], .little) };
                    },
                    0x30 => blk: {
                        const o = try rt.checkMem(addr, 1);
                        const sb: i8 = @bitCast(rt.mem.items[o]);
                        break :blk .{ .i64 = sb };
                    },
                    0x31 => blk: {
                        const o = try rt.checkMem(addr, 1);
                        break :blk .{ .i64 = rt.mem.items[o] };
                    },
                    0x32 => blk: {
                        const o = try rt.checkMem(addr, 2);
                        break :blk .{ .i64 = std.mem.readInt(i16, rt.mem.items[o..][0..2], .little) };
                    },
                    0x33 => blk: {
                        const o = try rt.checkMem(addr, 2);
                        break :blk .{ .i64 = std.mem.readInt(u16, rt.mem.items[o..][0..2], .little) };
                    },
                    0x34 => blk: {
                        const o = try rt.checkMem(addr, 4);
                        break :blk .{ .i64 = std.mem.readInt(i32, rt.mem.items[o..][0..4], .little) };
                    },
                    0x35 => blk: {
                        const o = try rt.checkMem(addr, 4);
                        break :blk .{ .i64 = std.mem.readInt(u32, rt.mem.items[o..][0..4], .little) };
                    },
                    else => return error.UnsupportedFeature,
                };
                stack[sp] = val;
                sp += 1;
            },
            0x36...0x3E => { // memory stores
                _ = try r.readUleb(); // align
                const moff = try r.readUleb();
                if (sp < 2) return error.StackUnderflow;
                sp -= 2;
                const base: u32 = @bitCast(try stack[sp].asI32());
                const addr: u64 = @as(u64, base) + @as(u64, moff);
                const val = stack[sp + 1];
                switch (op) {
                    0x36 => {
                        const o = try rt.checkMem(addr, 4);
                        std.mem.writeInt(u32, rt.mem.items[o..][0..4], @bitCast(try val.asI32()), .little);
                    },
                    0x37 => {
                        const o = try rt.checkMem(addr, 8);
                        std.mem.writeInt(u64, rt.mem.items[o..][0..8], @bitCast(try val.asI64()), .little);
                    },
                    0x38 => {
                        const o = try rt.checkMem(addr, 4);
                        std.mem.writeInt(u32, rt.mem.items[o..][0..4], @bitCast(try val.asF32()), .little);
                    },
                    0x39 => {
                        const o = try rt.checkMem(addr, 8);
                        std.mem.writeInt(u64, rt.mem.items[o..][0..8], @bitCast(try val.asF64()), .little);
                    },
                    0x3A => {
                        const o = try rt.checkMem(addr, 1);
                        const iv: u32 = @bitCast(try val.asI32());
                        rt.mem.items[o] = @intCast(iv & 0xFF);
                    },
                    0x3B => {
                        const o = try rt.checkMem(addr, 2);
                        const iv: u32 = @bitCast(try val.asI32());
                        std.mem.writeInt(u16, rt.mem.items[o..][0..2], @intCast(iv & 0xFFFF), .little);
                    },
                    0x3C => {
                        const o = try rt.checkMem(addr, 1);
                        const iv: u64 = @bitCast(try val.asI64());
                        rt.mem.items[o] = @intCast(iv & 0xFF);
                    },
                    0x3D => {
                        const o = try rt.checkMem(addr, 2);
                        const iv: u64 = @bitCast(try val.asI64());
                        std.mem.writeInt(u16, rt.mem.items[o..][0..2], @intCast(iv & 0xFFFF), .little);
                    },
                    0x3E => {
                        const o = try rt.checkMem(addr, 4);
                        const iv: u64 = @bitCast(try val.asI64());
                        std.mem.writeInt(u32, rt.mem.items[o..][0..4], @intCast(iv & 0xFFFF_FFFF), .little);
                    },
                    else => {},
                }
            },
            0x3F => { // memory.size
                _ = try r.readByte();
                if (sp >= stack.len) return error.StackOverflow;
                stack[sp] = .{ .i32 = @intCast(rt.mem.items.len / 65536) };
                sp += 1;
            },
            0x40 => { // memory.grow
                _ = try r.readByte();
                if (sp == 0) return error.StackUnderflow;
                const delta_i = try stack[sp - 1].asI32();
                const old_pages: u32 = @intCast(rt.mem.items.len / 65536);
                const delta: u32 = @bitCast(delta_i);
                const new_pages = old_pages +| delta;
                if (delta_i < 0 or new_pages > rt.mem_max_pages) {
                    stack[sp - 1] = .{ .i32 = -1 };
                } else {
                    const add_bytes = @as(usize, delta) * 65536;
                    const prev_len = rt.mem.items.len;
                    try rt.mem.resize(rt.allocator, prev_len + add_bytes);
                    @memset(rt.mem.items[prev_len..], 0);
                    stack[sp - 1] = .{ .i32 = @intCast(old_pages) };
                }
            },
            0x41 => {
                if (sp >= stack.len) return error.StackOverflow;
                stack[sp] = .{ .i32 = try r.readSleb32() };
                sp += 1;
            },
            0x42 => {
                if (sp >= stack.len) return error.StackOverflow;
                stack[sp] = .{ .i64 = try r.readSleb64() };
                sp += 1;
            },
            0x43 => {
                if (sp >= stack.len) return error.StackOverflow;
                const bs = try r.readBytes(4);
                stack[sp] = .{ .f32 = @bitCast(std.mem.readInt(u32, bs[0..4], .little)) };
                sp += 1;
            },
            0x44 => {
                if (sp >= stack.len) return error.StackOverflow;
                const bs = try r.readBytes(8);
                stack[sp] = .{ .f64 = @bitCast(std.mem.readInt(u64, bs[0..8], .little)) };
                sp += 1;
            },
            0x45 => {
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asI32();
                stack[sp - 1] = .{ .i32 = if (v == 0) 1 else 0 };
            },
            0x46...0x4F => { // i32 comparisons
                if (sp < 2) return error.StackUnderflow;
                sp -= 2;
                const a = try stack[sp].asI32();
                const b = try stack[sp + 1].asI32();
                const ua: u32 = @bitCast(a);
                const ub: u32 = @bitCast(b);
                const res = switch (op) {
                    0x46 => a == b,
                    0x47 => a != b,
                    0x48 => a < b,
                    0x49 => ua < ub,
                    0x4A => a > b,
                    0x4B => ua > ub,
                    0x4C => a <= b,
                    0x4D => ua <= ub,
                    0x4E => a >= b,
                    0x4F => ua >= ub,
                    else => false,
                };
                stack[sp] = .{ .i32 = if (res) 1 else 0 };
                sp += 1;
            },
            0x50 => {
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asI64();
                stack[sp - 1] = .{ .i32 = if (v == 0) 1 else 0 };
            },
            0x51...0x5A => { // i64 comparisons
                if (sp < 2) return error.StackUnderflow;
                sp -= 2;
                const a = try stack[sp].asI64();
                const b = try stack[sp + 1].asI64();
                const ua: u64 = @bitCast(a);
                const ub: u64 = @bitCast(b);
                const res = switch (op) {
                    0x51 => a == b,
                    0x52 => a != b,
                    0x53 => a < b,
                    0x54 => ua < ub,
                    0x55 => a > b,
                    0x56 => ua > ub,
                    0x57 => a <= b,
                    0x58 => ua <= ub,
                    0x59 => a >= b,
                    0x5A => ua >= ub,
                    else => false,
                };
                stack[sp] = .{ .i32 = if (res) 1 else 0 };
                sp += 1;
            },
            0x5B...0x60 => { // f32 comparisons
                if (sp < 2) return error.StackUnderflow;
                sp -= 2;
                const a = try stack[sp].asF32();
                const b = try stack[sp + 1].asF32();
                const res = switch (op) {
                    0x5B => a == b,
                    0x5C => a != b,
                    0x5D => a < b,
                    0x5E => a > b,
                    0x5F => a <= b,
                    0x60 => a >= b,
                    else => false,
                };
                stack[sp] = .{ .i32 = if (res) 1 else 0 };
                sp += 1;
            },
            0x61...0x66 => { // f64 comparisons
                if (sp < 2) return error.StackUnderflow;
                sp -= 2;
                const a = try stack[sp].asF64();
                const b = try stack[sp + 1].asF64();
                const res = switch (op) {
                    0x61 => a == b,
                    0x62 => a != b,
                    0x63 => a < b,
                    0x64 => a > b,
                    0x65 => a <= b,
                    0x66 => a >= b,
                    else => false,
                };
                stack[sp] = .{ .i32 = if (res) 1 else 0 };
                sp += 1;
            },
            0x67...0x69 => { // i32 unary
                if (sp == 0) return error.StackUnderflow;
                const ua: u32 = @bitCast(try stack[sp - 1].asI32());
                stack[sp - 1] = .{ .i32 = @intCast(switch (op) {
                    0x67 => @clz(ua),
                    0x68 => @ctz(ua),
                    0x69 => @popCount(ua),
                    else => 0,
                }) };
            },
            0x6A...0x78 => { // i32 binary
                if (sp < 2) return error.StackUnderflow;
                sp -= 2;
                const a = try stack[sp].asI32();
                const b = try stack[sp + 1].asI32();
                const ua: u32 = @bitCast(a);
                const ub: u32 = @bitCast(b);
                const sh: u5 = @intCast(ub & 31);
                const out_i: i32 = switch (op) {
                    0x6A => a +% b,
                    0x6B => a -% b,
                    0x6C => a *% b,
                    0x6D => if (b == 0) return error.DivideByZero else if (a == std.math.minInt(i32) and b == -1) a else @divTrunc(a, b),
                    0x6E => if (ub == 0) return error.DivideByZero else @bitCast(ua / ub),
                    0x6F => if (b == 0) return error.DivideByZero else if (a == std.math.minInt(i32) and b == -1) 0 else @rem(a, b),
                    0x70 => if (ub == 0) return error.DivideByZero else @bitCast(ua % ub),
                    0x71 => a & b,
                    0x72 => a | b,
                    0x73 => a ^ b,
                    0x74 => @bitCast(ua << sh),
                    0x75 => a >> sh,
                    0x76 => @bitCast(ua >> sh),
                    0x77 => @bitCast(std.math.rotl(u32, ua, sh)),
                    0x78 => @bitCast(std.math.rotr(u32, ua, sh)),
                    else => 0,
                };
                stack[sp] = .{ .i32 = out_i };
                sp += 1;
            },
            0x79...0x7B => { // i64 unary
                if (sp == 0) return error.StackUnderflow;
                const ua: u64 = @bitCast(try stack[sp - 1].asI64());
                stack[sp - 1] = .{ .i64 = @intCast(switch (op) {
                    0x79 => @clz(ua),
                    0x7A => @ctz(ua),
                    0x7B => @popCount(ua),
                    else => 0,
                }) };
            },
            0x7C...0x8A => { // i64 binary
                if (sp < 2) return error.StackUnderflow;
                sp -= 2;
                const a = try stack[sp].asI64();
                const b = try stack[sp + 1].asI64();
                const ua: u64 = @bitCast(a);
                const ub: u64 = @bitCast(b);
                const sh: u6 = @intCast(ub & 63);
                const out_i: i64 = switch (op) {
                    0x7C => a +% b,
                    0x7D => a -% b,
                    0x7E => a *% b,
                    0x7F => if (b == 0) return error.DivideByZero else if (a == std.math.minInt(i64) and b == -1) a else @divTrunc(a, b),
                    0x80 => if (ub == 0) return error.DivideByZero else @bitCast(ua / ub),
                    0x81 => if (b == 0) return error.DivideByZero else if (a == std.math.minInt(i64) and b == -1) 0 else @rem(a, b),
                    0x82 => if (ub == 0) return error.DivideByZero else @bitCast(ua % ub),
                    0x83 => a & b,
                    0x84 => a | b,
                    0x85 => a ^ b,
                    0x86 => @bitCast(ua << sh),
                    0x87 => a >> sh,
                    0x88 => @bitCast(ua >> sh),
                    0x89 => @bitCast(std.math.rotl(u64, ua, sh)),
                    0x8A => @bitCast(std.math.rotr(u64, ua, sh)),
                    else => 0,
                };
                stack[sp] = .{ .i64 = out_i };
                sp += 1;
            },
            0x8B...0x91 => { // f32 unary
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF32();
                stack[sp - 1] = .{ .f32 = switch (op) {
                    0x8B => @abs(v),
                    0x8C => -v,
                    0x8D => @ceil(v),
                    0x8E => @floor(v),
                    0x8F => @trunc(v),
                    0x90 => @round(v),
                    0x91 => @sqrt(v),
                    else => v,
                } };
            },
            0x92...0x98 => { // f32 binary
                if (sp < 2) return error.StackUnderflow;
                sp -= 2;
                const a = try stack[sp].asF32();
                const b = try stack[sp + 1].asF32();
                stack[sp] = .{ .f32 = switch (op) {
                    0x92 => a + b,
                    0x93 => a - b,
                    0x94 => a * b,
                    0x95 => a / b,
                    0x96 => @min(a, b),
                    0x97 => @max(a, b),
                    0x98 => std.math.copysign(a, b),
                    else => 0,
                } };
                sp += 1;
            },
            0x99...0x9F => { // f64 unary
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF64();
                stack[sp - 1] = .{ .f64 = switch (op) {
                    0x99 => @abs(v),
                    0x9A => -v,
                    0x9B => @ceil(v),
                    0x9C => @floor(v),
                    0x9D => @trunc(v),
                    0x9E => @round(v),
                    0x9F => @sqrt(v),
                    else => v,
                } };
            },
            0xA0...0xA6 => { // f64 binary
                if (sp < 2) return error.StackUnderflow;
                sp -= 2;
                const a = try stack[sp].asF64();
                const b = try stack[sp + 1].asF64();
                stack[sp] = .{ .f64 = switch (op) {
                    0xA0 => a + b,
                    0xA1 => a - b,
                    0xA2 => a * b,
                    0xA3 => a / b,
                    0xA4 => @min(a, b),
                    0xA5 => @max(a, b),
                    0xA6 => std.math.copysign(a, b),
                    else => 0,
                } };
                sp += 1;
            },
            0xA7 => { // i32.wrap_i64
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asI64();
                stack[sp - 1] = .{ .i32 = @truncate(v) };
            },
            0xA8 => { // i32.trunc_f32_s
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF32();
                if (std.math.isNan(v) or v >= 2147483648.0 or v < -2147483648.0) return error.TrapUnreachable;
                stack[sp - 1] = .{ .i32 = @intFromFloat(@trunc(v)) };
            },
            0xA9 => { // i32.trunc_f32_u
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF32();
                if (std.math.isNan(v) or v >= 4294967296.0 or v <= -1.0) return error.TrapUnreachable;
                stack[sp - 1] = .{ .i32 = @bitCast(@as(u32, @intFromFloat(@trunc(v)))) };
            },
            0xAA => { // i32.trunc_f64_s
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF64();
                if (std.math.isNan(v) or v >= 2147483648.0 or v <= -2147483649.0) return error.TrapUnreachable;
                stack[sp - 1] = .{ .i32 = @intFromFloat(@trunc(v)) };
            },
            0xAB => { // i32.trunc_f64_u
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF64();
                if (std.math.isNan(v) or v >= 4294967296.0 or v <= -1.0) return error.TrapUnreachable;
                stack[sp - 1] = .{ .i32 = @bitCast(@as(u32, @intFromFloat(@trunc(v)))) };
            },
            0xAC => { // i64.extend_i32_s
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asI32();
                stack[sp - 1] = .{ .i64 = v };
            },
            0xAD => { // i64.extend_i32_u
                if (sp == 0) return error.StackUnderflow;
                const u: u32 = @bitCast(try stack[sp - 1].asI32());
                stack[sp - 1] = .{ .i64 = u };
            },
            0xAE => { // i64.trunc_f32_s
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF32();
                if (std.math.isNan(v) or v >= 9223372036854775808.0 or v < -9223372036854775808.0) return error.TrapUnreachable;
                stack[sp - 1] = .{ .i64 = @intFromFloat(@trunc(v)) };
            },
            0xAF => { // i64.trunc_f32_u
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF32();
                if (std.math.isNan(v) or v >= 18446744073709551616.0 or v <= -1.0) return error.TrapUnreachable;
                stack[sp - 1] = .{ .i64 = @bitCast(@as(u64, @intFromFloat(@trunc(v)))) };
            },
            0xB0 => { // i64.trunc_f64_s
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF64();
                if (std.math.isNan(v) or v >= 9223372036854775808.0 or v < -9223372036854775808.0) return error.TrapUnreachable;
                stack[sp - 1] = .{ .i64 = @intFromFloat(@trunc(v)) };
            },
            0xB1 => { // i64.trunc_f64_u
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF64();
                if (std.math.isNan(v) or v >= 18446744073709551616.0 or v <= -1.0) return error.TrapUnreachable;
                stack[sp - 1] = .{ .i64 = @bitCast(@as(u64, @intFromFloat(@trunc(v)))) };
            },
            0xB2 => { // f32.convert_i32_s
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asI32();
                stack[sp - 1] = .{ .f32 = @floatFromInt(v) };
            },
            0xB3 => { // f32.convert_i32_u
                if (sp == 0) return error.StackUnderflow;
                const u: u32 = @bitCast(try stack[sp - 1].asI32());
                stack[sp - 1] = .{ .f32 = @floatFromInt(u) };
            },
            0xB4 => { // f32.convert_i64_s
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asI64();
                stack[sp - 1] = .{ .f32 = @floatFromInt(v) };
            },
            0xB5 => { // f32.convert_i64_u
                if (sp == 0) return error.StackUnderflow;
                const u: u64 = @bitCast(try stack[sp - 1].asI64());
                stack[sp - 1] = .{ .f32 = @floatFromInt(u) };
            },
            0xB6 => { // f32.demote_f64
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF64();
                stack[sp - 1] = .{ .f32 = @floatCast(v) };
            },
            0xB7 => { // f64.convert_i32_s
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asI32();
                stack[sp - 1] = .{ .f64 = @floatFromInt(v) };
            },
            0xB8 => { // f64.convert_i32_u
                if (sp == 0) return error.StackUnderflow;
                const u: u32 = @bitCast(try stack[sp - 1].asI32());
                stack[sp - 1] = .{ .f64 = @floatFromInt(u) };
            },
            0xB9 => { // f64.convert_i64_s
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asI64();
                stack[sp - 1] = .{ .f64 = @floatFromInt(v) };
            },
            0xBA => { // f64.convert_i64_u
                if (sp == 0) return error.StackUnderflow;
                const u: u64 = @bitCast(try stack[sp - 1].asI64());
                stack[sp - 1] = .{ .f64 = @floatFromInt(u) };
            },
            0xBB => { // f64.promote_f32
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF32();
                stack[sp - 1] = .{ .f64 = @floatCast(v) };
            },
            0xBC => { // i32.reinterpret_f32
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF32();
                stack[sp - 1] = .{ .i32 = @bitCast(v) };
            },
            0xBD => { // i64.reinterpret_f64
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asF64();
                stack[sp - 1] = .{ .i64 = @bitCast(v) };
            },
            0xBE => { // f32.reinterpret_i32
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asI32();
                stack[sp - 1] = .{ .f32 = @bitCast(v) };
            },
            0xBF => { // f64.reinterpret_i64
                if (sp == 0) return error.StackUnderflow;
                const v = try stack[sp - 1].asI64();
                stack[sp - 1] = .{ .f64 = @bitCast(v) };
            },
            0xC0 => { // i32.extend8_s
                if (sp == 0) return error.StackUnderflow;
                const b: i8 = @truncate(try stack[sp - 1].asI32());
                stack[sp - 1] = .{ .i32 = b };
            },
            0xC1 => { // i32.extend16_s
                if (sp == 0) return error.StackUnderflow;
                const s16: i16 = @truncate(try stack[sp - 1].asI32());
                stack[sp - 1] = .{ .i32 = s16 };
            },
            0xC2 => { // i64.extend8_s
                if (sp == 0) return error.StackUnderflow;
                const b: i8 = @truncate(try stack[sp - 1].asI64());
                stack[sp - 1] = .{ .i64 = b };
            },
            0xC3 => { // i64.extend16_s
                if (sp == 0) return error.StackUnderflow;
                const s16: i16 = @truncate(try stack[sp - 1].asI64());
                stack[sp - 1] = .{ .i64 = s16 };
            },
            0xC4 => { // i64.extend32_s
                if (sp == 0) return error.StackUnderflow;
                const s32: i32 = @truncate(try stack[sp - 1].asI64());
                stack[sp - 1] = .{ .i64 = s32 };
            },
            0xFC => {
                const sub = try r.readUleb();
                if (sub == 10) { // memory.copy
                    _ = try r.readByte();
                    _ = try r.readByte();
                    if (sp < 3) return error.StackUnderflow;
                    sp -= 3;
                    const dst: u32 = @bitCast(try stack[sp].asI32());
                    const src: u32 = @bitCast(try stack[sp + 1].asI32());
                    const n: u32 = @bitCast(try stack[sp + 2].asI32());
                    const doff = try rt.checkMem(dst, n);
                    const soff = try rt.checkMem(src, n);
                    if (n > 0) {
                        if (doff < soff) {
                            std.mem.copyForwards(u8, rt.mem.items[doff .. doff + n], rt.mem.items[soff .. soff + n]);
                        } else {
                            std.mem.copyBackwards(u8, rt.mem.items[doff .. doff + n], rt.mem.items[soff .. soff + n]);
                        }
                    }
                } else if (sub == 11) { // memory.fill
                    _ = try r.readByte();
                    if (sp < 3) return error.StackUnderflow;
                    sp -= 3;
                    const dst: u32 = @bitCast(try stack[sp].asI32());
                    const val: u8 = @truncate(@as(u32, @bitCast(try stack[sp + 1].asI32())));
                    const n: u32 = @bitCast(try stack[sp + 2].asI32());
                    const doff = try rt.checkMem(dst, n);
                    if (n > 0) @memset(rt.mem.items[doff .. doff + n], val);
                } else {
                    return error.UnsupportedFeature;
                }
            },
            else => return error.UnsupportedFeature,
        }
    }
    return null;
}

pub fn inspectWasmModule(wasm_bytes: []const u8) WasmError!WasmModuleInfo {
    var r = Reader{ .data = wasm_bytes };
    const hdr = try r.readBytes(8);
    if (!std.mem.eql(u8, hdr[0..4], "\x00asm")) return error.InvalidWasmMagic;

    var info = WasmModuleInfo{};
    while (r.pos < wasm_bytes.len) {
        const sec_id = try r.readByte();
        const sec_len = try r.readUleb();
        const sec_bytes = try r.readBytes(sec_len);
        var sr = Reader{ .data = sec_bytes };
        switch (sec_id) {
            1 => info.type_count = try sr.readUleb(),
            2 => info.import_count = try sr.readUleb(),
            3 => info.def_func_count = try sr.readUleb(),
            5 => {
                const mc = try sr.readUleb();
                if (mc > 0) {
                    const lim = try sr.readLimits();
                    info.initial_pages = lim.min;
                    info.max_pages = lim.max;
                }
            },
            7 => {
                const ec = try sr.readUleb();
                info.export_count = ec;
                for (0..ec) |_| {
                    const name = try sr.readName();
                    const kind = try sr.readByte();
                    _ = try sr.readUleb();
                    if (info.stored_export_count < info.exports.len) {
                        info.exports[info.stored_export_count] = name;
                        info.export_kinds[info.stored_export_count] = kind;
                        info.stored_export_count += 1;
                    }
                }
            },
            11 => info.data_seg_count = try sr.readUleb(),
            else => {},
        }
    }
    return info;
}

pub const WasmExecResult = struct {
    exit_code: i32,
    return_val: ?Value,
};

pub fn executeWasmModule(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    export_name: []const u8,
    cli_args: []const []const u8,
    wasi_args: []const []const u8,
    env_pairs: []const []const u8,
    output_buf: *std.ArrayListUnmanaged(u8),
) WasmError!WasmExecResult {
    return executeWasmModuleEx(
        allocator,
        wasm_bytes,
        export_name,
        cli_args,
        wasi_args,
        env_pairs,
        "",
        .{},
        output_buf,
    );
}

pub fn executeWasmModuleEx(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    export_name: []const u8,
    cli_args: []const []const u8,
    wasi_args: []const []const u8,
    env_pairs: []const []const u8,
    base_dir: []const u8,
    stream: platform.StreamWriter,
    output_buf: ?*std.ArrayListUnmanaged(u8),
) WasmError!WasmExecResult {
    var r = Reader{ .data = wasm_bytes };
    const hdr = try r.readBytes(8);
    if (!std.mem.eql(u8, hdr[0..4], "\x00asm")) return error.InvalidWasmMagic;

    var types_list = std.ArrayListUnmanaged(FuncSig).empty;
    defer types_list.deinit(allocator);
    var imports_list = std.ArrayListUnmanaged(WasmImportFunc).empty;
    defer imports_list.deinit(allocator);
    var func_type_indices = std.ArrayListUnmanaged(u32).empty;
    defer func_type_indices.deinit(allocator);
    var exports_list = std.ArrayListUnmanaged(WasmExport).empty;
    defer exports_list.deinit(allocator);
    var globals_list = std.ArrayListUnmanaged(Value).empty;
    defer globals_list.deinit(allocator);
    var table_list = std.ArrayListUnmanaged(?u32).empty;
    defer table_list.deinit(allocator);
    var funcs_list = std.ArrayListUnmanaged(WasmDefFunc).empty;
    defer {
        for (funcs_list.items) |*fn_item| {
            allocator.free(fn_item.local_decl_types);
            allocator.free(fn_item.ctrl_map);
        }
        funcs_list.deinit(allocator);
    }

    var init_pages: u32 = 1;
    var max_pages: u32 = 512;
    var start_sec_func: ?u32 = null;
    var elem_bytes: ?[]const u8 = null;
    var data_bytes: ?[]const u8 = null;

    while (r.pos < wasm_bytes.len) {
        const sec_id = try r.readByte();
        const sec_len = try r.readUleb();
        const sec_payload = try r.readBytes(sec_len);
        var sr = Reader{ .data = sec_payload };
        switch (sec_id) {
            1 => {
                const cnt = try sr.readUleb();
                for (0..cnt) |_| {
                    const form = try sr.readByte();
                    if (form != 0x60) return error.UnsupportedFeature;
                    var sig = FuncSig{};
                    const pc = try sr.readUleb();
                    sig.param_len = @intCast(@min(pc, sig.params.len));
                    for (0..pc) |pi| {
                        const vt = try sr.readByte();
                        if (pi < sig.params.len) sig.params[pi] = vt;
                    }
                    const rc = try sr.readUleb();
                    sig.result_len = @intCast(@min(rc, sig.results.len));
                    for (0..rc) |ri| {
                        const vt = try sr.readByte();
                        if (ri < sig.results.len) sig.results[ri] = vt;
                    }
                    try types_list.append(allocator, sig);
                }
            },
            2 => {
                const cnt = try sr.readUleb();
                for (0..cnt) |_| {
                    const mod_name = try sr.readName();
                    const fld_name = try sr.readName();
                    const kind = try sr.readByte();
                    switch (kind) {
                        0 => {
                            const tidx = try sr.readUleb();
                            try imports_list.append(allocator, .{ .module = mod_name, .name = fld_name, .type_idx = tidx });
                        },
                        1 => {
                            _ = try sr.readByte();
                            const lim = try sr.readLimits();
                            try table_list.appendNTimes(allocator, null, lim.min);
                        },
                        2 => {
                            const lim = try sr.readLimits();
                            init_pages = @max(init_pages, lim.min);
                            if (lim.max) |mx| max_pages = @min(max_pages, mx);
                        },
                        3 => {
                            const vt = try sr.readByte();
                            _ = try sr.readByte(); // mutability
                            try globals_list.append(allocator, Value.zeroFor(vt));
                        },
                        else => return error.UnsupportedFeature,
                    }
                }
            },
            3 => {
                const cnt = try sr.readUleb();
                for (0..cnt) |_| {
                    try func_type_indices.append(allocator, try sr.readUleb());
                }
            },
            4 => {
                const cnt = try sr.readUleb();
                if (cnt > 0) {
                    _ = try sr.readByte(); // elemtype
                    const lim = try sr.readLimits();
                    try table_list.appendNTimes(allocator, null, @min(lim.min, 8192));
                }
            },
            5 => {
                const cnt = try sr.readUleb();
                if (cnt > 0) {
                    const lim = try sr.readLimits();
                    init_pages = lim.min;
                    if (lim.max) |mx| max_pages = @min(max_pages, mx);
                }
            },
            6 => {
                const cnt = try sr.readUleb();
                for (0..cnt) |_| {
                    _ = try sr.readByte(); // valtype
                    _ = try sr.readByte(); // mut
                    const init_v = try readInitExpr(&sr, globals_list.items);
                    try globals_list.append(allocator, init_v);
                }
            },
            7 => {
                const cnt = try sr.readUleb();
                for (0..cnt) |_| {
                    const name = try sr.readName();
                    const kind = try sr.readByte();
                    const idx = try sr.readUleb();
                    try exports_list.append(allocator, .{ .name = name, .kind = kind, .idx = idx });
                }
            },
            8 => start_sec_func = try sr.readUleb(),
            9 => elem_bytes = sec_payload,
            10 => {
                const cnt = try sr.readUleb();
                for (0..cnt) |fi| {
                    const body_len = try sr.readUleb();
                    const body_slice = try sr.readBytes(body_len);
                    var br = Reader{ .data = body_slice };
                    const decl_groups = try br.readUleb();
                    var locals_list = std.ArrayListUnmanaged(u8).empty;
                    errdefer locals_list.deinit(allocator);
                    for (0..decl_groups) |_| {
                        const lcnt = try br.readUleb();
                        const lvt = try br.readByte();
                        try locals_list.appendNTimes(allocator, lvt, @min(lcnt, 512));
                    }
                    const code_slice = body_slice[br.pos..];
                    const ctrl_map = try precomputeControlMap(allocator, code_slice);
                    const tidx = if (fi < func_type_indices.items.len) func_type_indices.items[fi] else 0;
                    try funcs_list.append(allocator, .{
                        .type_idx = tidx,
                        .local_decl_types = try locals_list.toOwnedSlice(allocator),
                        .code = code_slice,
                        .ctrl_map = ctrl_map,
                    });
                }
            },
            11 => data_bytes = sec_payload,
            else => {},
        }
    }

    var rt = WasmRuntime{
        .allocator = allocator,
        .types = types_list.items,
        .imports = imports_list.items,
        .funcs = funcs_list.items,
        .exports = exports_list.items,
        .globals = globals_list.items,
        .table = table_list.items,
        .mem_max_pages = @max(init_pages, max_pages),
        .args = wasi_args,
        .env_pairs = env_pairs,
        .base_dir = base_dir,
        .stream = stream,
        .output = output_buf,
    };
    defer rt.deinit();

    const init_bytes = @as(usize, @min(init_pages, rt.mem_max_pages)) * 65536;
    try rt.mem.resize(allocator, init_bytes);
    @memset(rt.mem.items, 0);

    if (elem_bytes) |eb| {
        var er = Reader{ .data = eb };
        const ec = try er.readUleb();
        for (0..ec) |_| {
            const flags = try er.readUleb();
            if (flags == 0) {
                const off_v = try readInitExpr(&er, rt.globals);
                const off_i: usize = @intCast(@max(0, try off_v.asI32()));
                const n = try er.readUleb();
                for (0..n) |i| {
                    const fidx = try er.readUleb();
                    if (off_i + i < table_list.items.len) {
                        table_list.items[off_i + i] = fidx;
                    }
                }
                rt.table = table_list.items;
            }
        }
    }

    if (data_bytes) |db| {
        var dr = Reader{ .data = db };
        const dc = try dr.readUleb();
        for (0..dc) |_| {
            const flags = try dr.readUleb();
            if (flags == 0 or flags == 2) {
                if (flags == 2) _ = try dr.readUleb();
                const off_v = try readInitExpr(&dr, rt.globals);
                const addr: u32 = @bitCast(try off_v.asI32());
                const seg = try dr.readName();
                const off = try rt.checkMem(addr, seg.len);
                @memcpy(rt.mem.items[off .. off + seg.len], seg);
            } else {
                const seg = try dr.readName();
                _ = seg;
            }
        }
    }

    if (start_sec_func) |sf| {
        _ = try callFunction(&rt, sf, &.{});
    }

    var target_func: ?u32 = null;
    for (exports_list.items) |ex| {
        if (ex.kind == 0 and std.mem.eql(u8, ex.name, export_name)) {
            target_func = ex.idx;
            break;
        }
    }
    const fidx = target_func orelse return error.MissingExport;
    const tidx = if (fidx < rt.imports.len)
        rt.imports[fidx].type_idx
    else
        rt.funcs[fidx - rt.imports.len].type_idx;
    const fsig = rt.types[tidx];

    var parsed_args: [16]Value = undefined;
    for (0..fsig.param_len) |i| {
        const arg_s = if (i < cli_args.len) cli_args[i] else "0";
        parsed_args[i] = switch (fsig.params[i]) {
            0x7E => .{ .i64 = std.fmt.parseInt(i64, arg_s, 10) catch 0 },
            0x7D => .{ .f32 = std.fmt.parseFloat(f32, arg_s) catch 0.0 },
            0x7C => .{ .f64 = std.fmt.parseFloat(f64, arg_s) catch 0.0 },
            else => .{ .i32 = std.fmt.parseInt(i32, arg_s, 10) catch 0 },
        };
    }

    const ret = try callFunction(&rt, fidx, parsed_args[0..fsig.param_len]);
    return .{ .exit_code = rt.exit_code, .return_val = ret };
}

// ============================================================================
// Interactive WASI Terminal Shell (`WasmShell`)
// ============================================================================

pub const GuestInteractiveBridge = struct {
    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(2),
    stdin_fd: std.atomic.Value(c_int) = std.atomic.Value(c_int).init(-1),
    proc_lock: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    proc_ptr: usize = 0,
    tty_rows: std.atomic.Value(u16) = std.atomic.Value(u16).init(24),
    tty_cols: std.atomic.Value(u16) = std.atomic.Value(u16).init(80),
    interactive: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ctrl_c_presses: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    pub fn create(rows: u16, cols: u16) ?*GuestInteractiveBridge {
        const b = std.heap.c_allocator.create(GuestInteractiveBridge) catch return null;
        b.* = .{};
        b.tty_rows.store(if (rows > 0) rows else 24, .release);
        b.tty_cols.store(if (cols > 0) cols else 80, .release);
        return b;
    }

    pub fn release(self: *GuestInteractiveBridge) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            std.heap.c_allocator.destroy(self);
        }
    }

    fn lockProc(self: *GuestInteractiveBridge) void {
        while (self.proc_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlockProc(self: *GuestInteractiveBridge) void {
        self.proc_lock.store(0, .release);
    }

    fn setProc(self: *GuestInteractiveBridge, handle: ?*linux_vm.GuestProcessHandle) void {
        self.lockProc();
        defer self.unlockProc();
        self.proc_ptr = if (handle) |h| @intFromPtr(h) else 0;
    }

    fn notifyWinsize(self: *GuestInteractiveBridge, rows: u16, cols: u16) void {
        if (rows > 0) self.tty_rows.store(rows, .release);
        if (cols > 0) self.tty_cols.store(cols, .release);
        self.lockProc();
        defer self.unlockProc();
        if (self.proc_ptr != 0) {
            const h: *linux_vm.GuestProcessHandle = @ptrFromInt(self.proc_ptr);
            h.setTtyWinsize(rows, cols);
        }
    }

    fn requestProcCancel(self: *GuestInteractiveBridge) void {
        self.lockProc();
        defer self.unlockProc();
        if (self.proc_ptr != 0) {
            const h: *linux_vm.GuestProcessHandle = @ptrFromInt(self.proc_ptr);
            h.requestCancel();
        }
    }

    fn isGuestRawOutput(self: *GuestInteractiveBridge) bool {
        self.lockProc();
        defer self.unlockProc();
        if (self.proc_ptr != 0) {
            const h: *linux_vm.GuestProcessHandle = @ptrFromInt(self.proc_ptr);
            return h.isTtyRawOutput();
        }
        return false;
    }
};

pub const ShellJobContext = struct {
    cmd_buf: [512]u8 = @splat(0),
    cmd_len: usize = 0,
    cwd_buf: [512:0]u8 = @splat(0),
    cwd_len: u16 = 0,
    env_keys: [8][32]u8 = @splat(@splat(0)),
    env_key_lens: [8]u8 = @splat(0),
    env_vals: [8][128]u8 = @splat(@splat(0)),
    env_val_lens: [8]u8 = @splat(0),
    env_count: usize = 0,
    history: [16][256]u8 = @splat(@splat(0)),
    history_lens: [16]u16 = @splat(0),
    history_count: usize = 0,
    last_exit_code: i32 = 0,
    tty_rows: u16 = 24,
    tty_cols: u16 = 80,
    bridge_ptr: usize = 0,
};

pub const ShellJobResult = struct {
    cwd_buf: [512:0]u8 = @splat(0),
    cwd_len: u16 = 0,
    env_keys: [8][32]u8 = @splat(@splat(0)),
    env_key_lens: [8]u8 = @splat(0),
    env_vals: [8][128]u8 = @splat(@splat(0)),
    env_val_lens: [8]u8 = @splat(0),
    env_count: usize = 0,
    last_exit_code: i32 = 0,
};

const CmdOutput = struct {
    alloc: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter = .{},

    fn appendSlice(self: CmdOutput, s: []const u8) void {
        if (s.len == 0) return;
        if (self.stream.write_fn != null) {
            self.stream.write(s);
        } else {
            self.buf.appendSlice(self.alloc, s) catch {};
        }
    }

    fn appendFmt(self: CmdOutput, comptime fmt_str: []const u8, args: anytype) void {
        var tmp: [1024]u8 = undefined;
        if (std.fmt.bufPrint(&tmp, fmt_str, args)) |s| {
            self.appendSlice(s);
        } else |_| {}
    }
};

pub const WasmShell = struct {
    line_buf: [512]u8 = @splat(0),
    line_len: usize = 0,
    line_cursor: usize = 0,
    esc_state: u8 = 0, // 0 = ground, 1 = ESC, 2 = CSI/SS3
    esc_buf: [8]u8 = @splat(0),
    esc_len: u8 = 0,
    history: [16][256]u8 = @splat(@splat(0)),
    history_lens: [16]u16 = @splat(0),
    history_count: usize = 0,
    history_pos: usize = 0,
    env_keys: [8][32]u8 = @splat(@splat(0)),
    env_key_lens: [8]u8 = @splat(0),
    env_vals: [8][128]u8 = @splat(@splat(0)),
    env_val_lens: [8]u8 = @splat(0),
    env_count: usize = 0,
    cwd_buf: [512:0]u8 = @splat(0),
    cwd_len: u16 = 0,
    last_exit_code: i32 = 0,
    booted: bool = false,
    async_enabled: bool = false,
    async_stream: platform.AsyncCommandStream(ShellJobContext, ShellJobResult) = .{},
    pending_input_buf: [2048]u8 = @splat(0),
    pending_input_len: usize = 0,
    prev_stream_byte: u8 = 0,
    cancel_echoed: bool = false,
    job_completed_flag: bool = false,
    guest_bridge: ?*GuestInteractiveBridge = null,
    tty_rows: u16 = 24,
    tty_cols: u16 = 80,

    pub fn enableAsync(self: *WasmShell) void {
        self.async_enabled = true;
    }

    pub fn notifyResize(self: *WasmShell, rows: u16, cols: u16) void {
        if (rows > 0) self.tty_rows = rows;
        if (cols > 0) self.tty_cols = cols;
        if (self.guest_bridge) |gb| {
            gb.notifyWinsize(self.tty_rows, self.tty_cols);
        }
    }

    fn releaseGuestBridge(self: *WasmShell) void {
        if (self.guest_bridge) |gb| {
            gb.release();
            self.guest_bridge = null;
        }
    }

    pub fn isBusy(self: *const WasmShell) bool {
        return self.async_stream.isBusy();
    }

    pub fn takeCompletedFlag(self: *WasmShell) bool {
        if (!self.job_completed_flag) return false;
        self.job_completed_flag = false;
        return true;
    }

    pub fn cancelAndWait(self: *WasmShell) void {
        if (self.guest_bridge) |gb| gb.requestProcCancel();
        self.async_stream.cancelAndWait();
        self.releaseGuestBridge();
        self.pending_input_len = 0;
        self.cancel_echoed = false;
        self.prev_stream_byte = 0;
    }

    pub fn deinit(self: *WasmShell) void {
        if (self.guest_bridge) |gb| gb.requestProcCancel();
        self.async_stream.deinit();
        self.releaseGuestBridge();
        self.pending_input_len = 0;
    }

    pub fn detachHeapBuffers(self: *WasmShell) void {
        self.releaseGuestBridge();
        self.async_stream.detach();
        self.pending_input_len = 0;
    }

    pub fn runExternalBuiltinCli(
        cwd: []const u8,
        cmd_base: []const u8,
        argv: []const []const u8,
        stream: platform.StreamWriter,
    ) ?i32 {
        const is_pkg = std.mem.eql(u8, cmd_base, "pkg");
        const is_zig = std.mem.eql(u8, cmd_base, "zig");
        const is_wasm_cmd = std.mem.eql(u8, cmd_base, "wasm");
        const is_wasm_info = std.mem.eql(u8, cmd_base, "wasm-info");
        const is_ws = std.mem.eql(u8, cmd_base, "workspaces") or std.mem.eql(u8, cmd_base, "ws");
        if (!is_pkg and !is_zig and !is_wasm_cmd and !is_wasm_info and !is_ws) return null;

        const alloc = std.heap.c_allocator;
        const sh = alloc.create(WasmShell) catch return 1;
        defer {
            sh.deinit();
            alloc.destroy(sh);
        }
        sh.* = .{};
        sh.booted = true;
        sh.setCwd(cwd);

        var buf = std.ArrayListUnmanaged(u8).empty;
        defer buf.deinit(alloc);
        const out = CmdOutput{
            .alloc = alloc,
            .buf = &buf,
            .stream = stream,
        };

        if (is_pkg) {
            sh.cmdPkg(out, argv);
        } else if (is_zig) {
            sh.cmdZig(alloc, out, argv);
        } else if (is_wasm_cmd) {
            sh.cmdWasmRun(alloc, out, argv);
        } else if (is_wasm_info) {
            sh.cmdWasmInfo(alloc, out, argv);
        } else if (is_ws) {
            sh.cmdWorkspaces(out, argv);
        }
        return sh.last_exit_code;
    }

    pub fn setCwd(self: *WasmShell, dir: []const u8) void {
        if (dir.len == 0 or std.mem.eql(u8, dir, ".")) {
            self.cwd_buf[0] = 0;
            self.cwd_len = 0;
            return;
        }
        const n = @min(dir.len, self.cwd_buf.len - 1);
        @memcpy(self.cwd_buf[0..n], dir[0..n]);
        self.cwd_buf[n] = 0;
        self.cwd_len = @intCast(n);
    }

    pub fn cwdSlice(self: *const WasmShell) []const u8 {
        if (self.cwd_len > 0) {
            return self.cwd_buf[0..self.cwd_len];
        }
        return ".";
    }

    fn ensureCwd(self: *WasmShell) []const u8 {
        if (self.cwd_len > 0) {
            return self.cwd_buf[0..self.cwd_len];
        }
        var tmp: [512]u8 = undefined;
        const cwd = getCwdSlice(&tmp);
        if (cwd.len > 0 and !std.mem.eql(u8, cwd, ".")) {
            self.setCwd(cwd);
            return self.cwd_buf[0..self.cwd_len];
        }
        return ".";
    }

    fn resolvePathZ(self: *WasmShell, raw_path: []const u8, out_buf: *[1024]u8) ?[:0]u8 {
        const cwd = self.ensureCwd();
        var p = raw_path;
        while (std.mem.startsWith(u8, p, "./")) p = p[2..];
        if (p.len == 0 or std.mem.eql(u8, p, ".")) {
            return bundle.bufPrintZ(out_buf, "{s}", .{cwd}) catch null;
        }
        const is_abs = p[0] == '/' or (p.len >= 3 and p[1] == ':' and (p[2] == '/' or p[2] == '\\'));
        if (is_abs) {
            return bundle.bufPrintZ(out_buf, "{s}", .{p}) catch null;
        }
        if (std.mem.eql(u8, cwd, ".")) {
            return bundle.bufPrintZ(out_buf, "{s}", .{p}) catch null;
        }
        if (std.mem.eql(u8, cwd, "/")) {
            return bundle.bufPrintZ(out_buf, "/{s}", .{p}) catch null;
        }
        return bundle.bufPrintZ(out_buf, "{s}/{s}", .{ cwd, p }) catch null;
    }

    pub fn ensureBooted(self: *WasmShell, vt: anytype) void {
        if (self.booted) return;
        self.booted = true;
        self.setEnv("TERM", "xterm-256color");
        self.setEnv("SHELL", "wasm-sh");
        self.setEnv("PATH", ".:./bin");

        vt.feedBytes("\x1b[1;36mLightning WASM Shell\x1b[0m \x1b[2m(wasi_snapshot_preview1)\x1b[0m\r\n");
        const cwd = self.ensureCwd();
        var line: [600]u8 = undefined;
        const msg = std.fmt.bufPrint(&line, "\x1b[2mWorkspace:\x1b[0m {s}\r\n", .{cwd}) catch "";
        vt.feedBytes(msg);
        vt.feedBytes("\x1b[2mType 'help', 'pkg status', 'codex', 'agy', or 'wasm bin/hello.wasm'\x1b[0m\r\n");
        self.writePrompt(vt);
    }

    pub fn writePrompt(self: *WasmShell, vt: anytype) void {
        const cwd = self.ensureCwd();
        const base = std.fs.path.basename(cwd);
        const disp = if (base.len > 0) base else "/";
        var prompt_buf: [300]u8 = undefined;
        const p = std.fmt.bufPrint(&prompt_buf, "\x1b[1;34m{s}\x1b[0m \x1b[32mwasm$\x1b[0m ", .{disp}) catch "wasm$ ";
        vt.feedBytes(p);
    }

    pub fn handleInput(self: *WasmShell, vt: anytype, bytes: []const u8) void {
        self.ensureBooted(vt);
        if (self.isBusy()) {
            if (self.guest_bridge) |gb| {
                if (gb.interactive.load(.acquire)) {
                    const in_fd = gb.stdin_fd.load(.acquire);
                    if (in_fd >= 0) {
                        if (std.mem.indexOfScalar(u8, bytes, 0x03) == null) {
                            _ = fs_util.writeAllRaw(in_fd, bytes);
                            return;
                        }
                        for (bytes) |b| {
                            if (b == 0x03) {
                                const presses = gb.ctrl_c_presses.fetchAdd(1, .acq_rel);
                                if (presses == 0) {
                                    _ = fs_util.writeAllRaw(in_fd, &.{0x03});
                                } else {
                                    if (!self.cancel_echoed) {
                                        vt.feedBytes("^C\r\n");
                                        self.cancel_echoed = true;
                                    }
                                    gb.requestProcCancel();
                                    self.async_stream.requestCancel();
                                }
                            } else {
                                _ = fs_util.writeAllRaw(in_fd, &.{b});
                            }
                        }
                        return;
                    }
                }
            }
        }
        for (bytes) |b| {
            if (self.isBusy()) {
                if (b == 0x03) { // Ctrl+C interrupts active worker
                    self.pending_input_len = 0;
                    if (!self.cancel_echoed) {
                        vt.feedBytes("^C\r\n");
                        self.cancel_echoed = true;
                    }
                    if (self.guest_bridge) |gb| gb.requestProcCancel();
                    self.async_stream.requestCancel();
                } else if (self.pending_input_len < self.pending_input_buf.len) {
                    self.pending_input_buf[self.pending_input_len] = b;
                    self.pending_input_len += 1;
                }
                continue;
            }
            self.processByte(vt, b);
        }
    }

    pub fn writeTerminalResponse(self: *WasmShell, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (self.guest_bridge) |gb| {
            if (gb.interactive.load(.acquire)) {
                const in_fd = gb.stdin_fd.load(.acquire);
                if (in_fd >= 0) {
                    _ = fs_util.writeAllRaw(in_fd, bytes);
                }
            }
        }
    }

    fn feedNormalizedStreamChunk(self: *WasmShell, vt: anytype, chunk: []const u8) void {
        if (self.guest_bridge) |gb| {
            if (gb.interactive.load(.acquire) and gb.isGuestRawOutput()) {
                vt.feedBytes(chunk);
                if (chunk.len > 0) self.prev_stream_byte = chunk[chunk.len - 1];
                return;
            }
        }
        var start: usize = 0;
        for (chunk, 0..) |ch, idx| {
            const prev = if (idx == 0) self.prev_stream_byte else chunk[idx - 1];
            if (ch == '\n' and prev != '\r') {
                if (idx > start) vt.feedBytes(chunk[start..idx]);
                vt.feedBytes("\r\n");
                start = idx + 1;
            }
        }
        if (start < chunk.len) vt.feedBytes(chunk[start..]);
        if (chunk.len > 0) self.prev_stream_byte = chunk[chunk.len - 1];
    }

    /// Drains streamed output from the background shell worker into `vt` and prints the
    /// next prompt (plus any queued typeahead input) once the command completes.
    pub fn poll(self: *WasmShell, vt: anytype) bool {
        var any_output = false;
        var buf: [4096]u8 = undefined;
        var loops: usize = 0;
        while (loops < 16) : (loops += 1) {
            const n = self.async_stream.readOutput(&buf);
            if (n == 0) break;
            self.feedNormalizedStreamChunk(vt, buf[0..n]);
            any_output = true;
        }

        if (self.async_stream.pollFinished()) |res| {
            self.releaseGuestBridge();
            self.cwd_buf = res.cwd_buf;
            self.cwd_len = res.cwd_len;
            self.env_keys = res.env_keys;
            self.env_key_lens = res.env_key_lens;
            self.env_vals = res.env_vals;
            self.env_val_lens = res.env_val_lens;
            self.env_count = res.env_count;
            self.last_exit_code = if (self.cancel_echoed) 130 else res.last_exit_code;
            self.cancel_echoed = false;
            self.prev_stream_byte = 0;
            self.job_completed_flag = true;
            const VtType = @TypeOf(vt.*);
            if (comptime @hasField(VtType, "sync_output") and @hasDecl(VtType, "endSyncOutput")) {
                if (vt.sync_output) vt.endSyncOutput();
            }
            if (comptime @hasField(VtType, "in_alt_screen") and @hasDecl(VtType, "exitAltScreen")) {
                if (vt.in_alt_screen) vt.exitAltScreen();
            }
            if (comptime @hasField(VtType, "cursor_visible")) {
                vt.cursor_visible = true;
            }
            if (comptime @hasDecl(VtType, "resetSgr")) {
                vt.resetSgr();
            }
            self.writePrompt(vt);

            if (self.pending_input_len > 0) {
                var replay_buf: [2048]u8 = undefined;
                const n = self.pending_input_len;
                @memcpy(replay_buf[0..n], self.pending_input_buf[0..n]);
                self.pending_input_len = 0;
                for (replay_buf[0..n], 0..) |b, idx| {
                    if (self.isBusy()) {
                        const rem = n - idx;
                        @memcpy(self.pending_input_buf[0..rem], replay_buf[idx..n]);
                        self.pending_input_len = rem;
                        break;
                    }
                    self.processByte(vt, b);
                }
            }
            return true;
        }
        return any_output;
    }

    fn shellWorkerFn(ctx: *ShellJobContext, stream: platform.StreamWriter) ShellJobResult {
        const bridge: ?*GuestInteractiveBridge = if (ctx.bridge_ptr != 0) @ptrFromInt(ctx.bridge_ptr) else null;
        defer if (bridge) |b| b.release();

        var worker_shell = WasmShell{};
        worker_shell.cwd_buf = ctx.cwd_buf;
        worker_shell.cwd_len = ctx.cwd_len;
        worker_shell.env_keys = ctx.env_keys;
        worker_shell.env_key_lens = ctx.env_key_lens;
        worker_shell.env_vals = ctx.env_vals;
        worker_shell.env_val_lens = ctx.env_val_lens;
        worker_shell.env_count = ctx.env_count;
        worker_shell.history = ctx.history;
        worker_shell.history_lens = ctx.history_lens;
        worker_shell.history_count = ctx.history_count;
        worker_shell.last_exit_code = ctx.last_exit_code;
        worker_shell.tty_rows = ctx.tty_rows;
        worker_shell.tty_cols = ctx.tty_cols;
        worker_shell.guest_bridge = bridge;

        worker_shell.executeLineInternal(null, ctx.cmd_buf[0..ctx.cmd_len], stream);
        worker_shell.guest_bridge = null;

        return .{
            .cwd_buf = worker_shell.cwd_buf,
            .cwd_len = worker_shell.cwd_len,
            .env_keys = worker_shell.env_keys,
            .env_key_lens = worker_shell.env_key_lens,
            .env_vals = worker_shell.env_vals,
            .env_val_lens = worker_shell.env_val_lens,
            .env_count = worker_shell.env_count,
            .last_exit_code = worker_shell.last_exit_code,
        };
    }

    pub fn runCommandStreaming(
        working_dir: []const u8,
        command_line: []const u8,
        stream: platform.StreamWriter,
    ) i32 {
        var sh = WasmShell{};
        if (working_dir.len > 0) {
            sh.setCwd(working_dir);
        } else {
            _ = sh.ensureCwd();
        }
        sh.setEnv("TERM", "xterm-256color");
        sh.setEnv("SHELL", "wasm-sh");
        sh.setEnv("PATH", ".:./bin");
        sh.executeLineInternal(null, command_line, stream);
        return sh.last_exit_code;
    }

    fn setEnv(self: *WasmShell, key: []const u8, val: []const u8) void {
        const klen = @min(key.len, self.env_keys[0].len);
        const vlen = @min(val.len, self.env_vals[0].len);
        for (0..self.env_count) |i| {
            if (std.mem.eql(u8, self.env_keys[i][0..self.env_key_lens[i]], key[0..klen])) {
                @memcpy(self.env_vals[i][0..vlen], val[0..vlen]);
                self.env_val_lens[i] = @intCast(vlen);
                return;
            }
        }
        if (self.env_count < self.env_keys.len) {
            const idx = self.env_count;
            @memcpy(self.env_keys[idx][0..klen], key[0..klen]);
            self.env_key_lens[idx] = @intCast(klen);
            @memcpy(self.env_vals[idx][0..vlen], val[0..vlen]);
            self.env_val_lens[idx] = @intCast(vlen);
            self.env_count += 1;
        }
    }

    fn processByte(self: *WasmShell, vt: anytype, b: u8) void {
        if (self.esc_state == 1) {
            if (b == '[' or b == 'O') {
                self.esc_state = 2;
                self.esc_len = 0;
            } else {
                self.esc_state = 0;
            }
            return;
        } else if (self.esc_state == 2) {
            if (b >= 0x40 and b <= 0x7E) {
                self.handleEscapeSeq(vt, self.esc_buf[0..self.esc_len], b);
                self.esc_state = 0;
                self.esc_len = 0;
            } else if (self.esc_len < self.esc_buf.len) {
                self.esc_buf[self.esc_len] = b;
                self.esc_len += 1;
            }
            return;
        }

        switch (b) {
            0x1B => {
                self.esc_state = 1;
            },
            '\r', '\n' => {
                vt.feedBytes("\r\n");
                const cmd_line = self.line_buf[0..self.line_len];
                self.pushHistory(cmd_line);
                var cmd_copy: [512]u8 = undefined;
                @memcpy(cmd_copy[0..self.line_len], cmd_line);
                const copy_slice = cmd_copy[0..self.line_len];
                self.line_len = 0;
                self.line_cursor = 0;
                self.history_pos = self.history_count;
                const trimmed = std.mem.trim(u8, copy_slice, " \t\r\n");
                if (trimmed.len == 0) {
                    self.writePrompt(vt);
                } else if (self.async_enabled) {
                    self.releaseGuestBridge();
                    const bridge = GuestInteractiveBridge.create(self.tty_rows, self.tty_cols);
                    self.guest_bridge = bridge;
                    var job_ctx = ShellJobContext{
                        .cmd_len = copy_slice.len,
                        .cwd_buf = self.cwd_buf,
                        .cwd_len = self.cwd_len,
                        .env_keys = self.env_keys,
                        .env_key_lens = self.env_key_lens,
                        .env_vals = self.env_vals,
                        .env_val_lens = self.env_val_lens,
                        .env_count = self.env_count,
                        .history = self.history,
                        .history_lens = self.history_lens,
                        .history_count = self.history_count,
                        .last_exit_code = self.last_exit_code,
                        .tty_rows = self.tty_rows,
                        .tty_cols = self.tty_cols,
                        .bridge_ptr = if (bridge) |br| @intFromPtr(br) else 0,
                    };
                    @memcpy(job_ctx.cmd_buf[0..copy_slice.len], copy_slice);
                    self.prev_stream_byte = 0;
                    self.cancel_echoed = false;
                    if (!self.async_stream.spawn(job_ctx, shellWorkerFn)) {
                        if (bridge) |br| br.release(); // worker ref
                        self.releaseGuestBridge(); // owner ref
                        self.executeLine(vt, copy_slice);
                        self.writePrompt(vt);
                    }
                } else {
                    self.executeLine(vt, copy_slice);
                    self.writePrompt(vt);
                }
            },
            0x08, 0x7F => { // Backspace
                if (self.line_cursor > 0) {
                    var i = self.line_cursor - 1;
                    while (i + 1 < self.line_len) : (i += 1) {
                        self.line_buf[i] = self.line_buf[i + 1];
                    }
                    self.line_len -= 1;
                    self.line_cursor -= 1;
                    vt.feedBytes("\x08");
                    self.redrawTail(vt, true);
                }
            },
            '\t' => self.handleTabComplete(vt),
            0x03 => { // Ctrl+C
                vt.feedBytes("^C\r\n");
                self.line_len = 0;
                self.line_cursor = 0;
                self.history_pos = self.history_count;
                self.writePrompt(vt);
            },
            0x0C => { // Ctrl+L
                vt.feedBytes("\x1b[2J\x1b[H");
                self.writePrompt(vt);
                vt.feedBytes(self.line_buf[0..self.line_len]);
                self.moveCursorBack(vt, self.line_len - self.line_cursor);
            },
            0x01 => { // Ctrl+A (Home)
                self.moveCursorBack(vt, self.line_cursor);
                self.line_cursor = 0;
            },
            0x05 => { // Ctrl+E (End)
                if (self.line_cursor < self.line_len) {
                    vt.feedBytes(self.line_buf[self.line_cursor..self.line_len]);
                    self.line_cursor = self.line_len;
                }
            },
            0x15 => { // Ctrl+U (Kill line)
                self.replaceLine(vt, "");
            },
            0x0B => { // Ctrl+K (Kill to end of line)
                if (self.line_cursor < self.line_len) {
                    self.line_len = self.line_cursor;
                    vt.feedBytes("\x1b[K");
                }
            },
            0x17 => { // Ctrl+W (Backward-kill word)
                if (self.line_cursor > 0) {
                    var new_cur = self.line_cursor;
                    while (new_cur > 0 and self.line_buf[new_cur - 1] == ' ') : (new_cur -= 1) {}
                    while (new_cur > 0 and self.line_buf[new_cur - 1] != ' ') : (new_cur -= 1) {}
                    const removed = self.line_cursor - new_cur;
                    if (removed > 0) {
                        var i = new_cur;
                        while (i + removed < self.line_len) : (i += 1) {
                            self.line_buf[i] = self.line_buf[i + removed];
                        }
                        self.line_len -= removed;
                        self.line_cursor = new_cur;
                        self.moveCursorBack(vt, removed);
                        self.redrawTail(vt, true);
                    }
                }
            },
            0x04 => { // Ctrl+D (Delete char under cursor)
                if (self.line_cursor < self.line_len) {
                    var i = self.line_cursor;
                    while (i + 1 < self.line_len) : (i += 1) {
                        self.line_buf[i] = self.line_buf[i + 1];
                    }
                    self.line_len -= 1;
                    self.redrawTail(vt, true);
                }
            },
            0x02 => { // Ctrl+B (Backward char)
                if (self.line_cursor > 0) {
                    self.line_cursor -= 1;
                    vt.feedBytes("\x1b[D");
                }
            },
            0x06 => { // Ctrl+F (Forward char)
                if (self.line_cursor < self.line_len) {
                    self.line_cursor += 1;
                    vt.feedBytes("\x1b[C");
                }
            },
            0x10 => { // Ctrl+P (Previous history)
                if (self.history_count > 0 and self.history_pos > 0) {
                    self.history_pos -= 1;
                    const hlen = self.history_lens[self.history_pos];
                    self.replaceLine(vt, self.history[self.history_pos][0..hlen]);
                }
            },
            0x0E => { // Ctrl+N (Next history)
                if (self.history_pos + 1 < self.history_count) {
                    self.history_pos += 1;
                    const hlen = self.history_lens[self.history_pos];
                    self.replaceLine(vt, self.history[self.history_pos][0..hlen]);
                } else {
                    self.history_pos = self.history_count;
                    self.replaceLine(vt, "");
                }
            },
            else => {
                if (b >= 0x20 and b < 0x7F and self.line_len < self.line_buf.len) {
                    if (self.line_cursor == self.line_len) {
                        self.line_buf[self.line_len] = b;
                        self.line_len += 1;
                        self.line_cursor += 1;
                        vt.feedBytes(&.{b});
                    } else {
                        var i = self.line_len;
                        while (i > self.line_cursor) : (i -= 1) {
                            self.line_buf[i] = self.line_buf[i - 1];
                        }
                        self.line_buf[self.line_cursor] = b;
                        self.line_len += 1;
                        vt.feedBytes(self.line_buf[self.line_cursor..self.line_len]);
                        self.line_cursor += 1;
                        self.moveCursorBack(vt, self.line_len - self.line_cursor);
                    }
                }
            },
        }
    }

    fn moveCursorBack(self: *const WasmShell, vt: anytype, count: usize) void {
        _ = self;
        if (count == 0) return;
        var bbuf: [24]u8 = undefined;
        const seq = std.fmt.bufPrint(&bbuf, "\x1b[{d}D", .{count}) catch "";
        vt.feedBytes(seq);
    }

    fn redrawTail(self: *const WasmShell, vt: anytype, clear_end: bool) void {
        if (self.line_cursor < self.line_len) {
            vt.feedBytes(self.line_buf[self.line_cursor..self.line_len]);
        }
        if (clear_end) {
            vt.feedBytes("\x1b[K");
        }
        self.moveCursorBack(vt, self.line_len - self.line_cursor);
    }

    fn replaceLine(self: *WasmShell, vt: anytype, new_line: []const u8) void {
        self.moveCursorBack(vt, self.line_cursor);
        vt.feedBytes("\x1b[K");
        const n = @min(new_line.len, self.line_buf.len);
        @memcpy(self.line_buf[0..n], new_line[0..n]);
        self.line_len = n;
        self.line_cursor = n;
        vt.feedBytes(self.line_buf[0..n]);
    }

    fn handleEscapeSeq(self: *WasmShell, vt: anytype, params: []const u8, final_byte: u8) void {
        switch (final_byte) {
            'A' => { // Up history
                if (self.history_count == 0 or self.history_pos == 0) return;
                self.history_pos -= 1;
                const hlen = self.history_lens[self.history_pos];
                self.replaceLine(vt, self.history[self.history_pos][0..hlen]);
            },
            'B' => { // Down history
                if (self.history_pos + 1 < self.history_count) {
                    self.history_pos += 1;
                    const hlen = self.history_lens[self.history_pos];
                    self.replaceLine(vt, self.history[self.history_pos][0..hlen]);
                } else {
                    self.history_pos = self.history_count;
                    self.replaceLine(vt, "");
                }
            },
            'C' => { // Right
                if (self.line_cursor < self.line_len) {
                    self.line_cursor += 1;
                    vt.feedBytes("\x1b[C");
                }
            },
            'D' => { // Left
                if (self.line_cursor > 0) {
                    self.line_cursor -= 1;
                    vt.feedBytes("\x1b[D");
                }
            },
            'H' => { // Home
                self.moveCursorBack(vt, self.line_cursor);
                self.line_cursor = 0;
            },
            'F' => { // End
                if (self.line_cursor < self.line_len) {
                    vt.feedBytes(self.line_buf[self.line_cursor..self.line_len]);
                    self.line_cursor = self.line_len;
                }
            },
            '~' => {
                if (std.mem.eql(u8, params, "1") or std.mem.eql(u8, params, "7")) {
                    self.moveCursorBack(vt, self.line_cursor);
                    self.line_cursor = 0;
                } else if (std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8")) {
                    if (self.line_cursor < self.line_len) {
                        vt.feedBytes(self.line_buf[self.line_cursor..self.line_len]);
                        self.line_cursor = self.line_len;
                    }
                } else if (std.mem.eql(u8, params, "3")) { // Delete
                    if (self.line_cursor < self.line_len) {
                        var i = self.line_cursor;
                        while (i + 1 < self.line_len) : (i += 1) {
                            self.line_buf[i] = self.line_buf[i + 1];
                        }
                        self.line_len -= 1;
                        self.redrawTail(vt, true);
                    }
                }
            },
            else => {},
        }
    }

    fn pushHistory(self: *WasmShell, raw: []const u8) void {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return;
        if (self.history_count > 0) {
            const prev_len = self.history_lens[self.history_count - 1];
            if (std.mem.eql(u8, self.history[self.history_count - 1][0..prev_len], trimmed)) return;
        }
        const n = @min(trimmed.len, self.history[0].len);
        if (self.history_count < self.history.len) {
            @memcpy(self.history[self.history_count][0..n], trimmed[0..n]);
            self.history_lens[self.history_count] = @intCast(n);
            self.history_count += 1;
        } else {
            for (0..self.history.len - 1) |i| {
                self.history[i] = self.history[i + 1];
                self.history_lens[i] = self.history_lens[i + 1];
            }
            const last = self.history.len - 1;
            @memcpy(self.history[last][0..n], trimmed[0..n]);
            self.history_lens[last] = @intCast(n);
        }
    }

    fn handleTabComplete(self: *WasmShell, vt: anytype) void {
        const prefix_full = self.line_buf[0..self.line_cursor];
        const word_start = if (std.mem.lastIndexOfScalar(u8, prefix_full, ' ')) |sp_i| sp_i + 1 else 0;
        const partial = prefix_full[word_start..];
        if (partial.len == 0) return;

        var cand: []const u8 = "";
        var match_count: usize = 0;

        if (word_start == 0) {
            const builtins = [_][]const u8{
                "help",      "workspaces", "pwd",       "cd",       "ls",      "cat",
                "head",      "tail",       "wc",        "mkdir",    "touch",   "rm",
                "cp",        "mv",         "echo",      "grep",     "rg",      "find",
                "sed",       "git",        "curl",      "tar",      "pkg",     "codex",
                "agy",       "linux-run",  "env",       "export",   "clear",   "history",
                "wasm",      "wasm-info",  "zig",       "uname",    "whoami",
            };
            for (builtins) |cmd| {
                if (std.mem.startsWith(u8, cmd, partial)) {
                    cand = cmd;
                    match_count += 1;
                }
            }
        }

        var dir_buf: [256]u8 = undefined;
        var cwd_z_buf: [1024]u8 = undefined;
        const cwd_z = self.resolvePathZ(".", &cwd_z_buf) orelse ".";
        const dirp = fs_util.opendir(cwd_z.ptr);
        if (dirp) |dp| {
            defer _ = fs_util.closedir(dp);
            while (fs_util.readdir(dp)) |ent| {
                const name = fs_util.direntName(ent);
                if (std.mem.startsWith(u8, name, partial)) {
                    const n = @min(name.len, dir_buf.len);
                    @memcpy(dir_buf[0..n], name[0..n]);
                    cand = dir_buf[0..n];
                    match_count += 1;
                }
            }
        }

        if (match_count == 1 and cand.len > partial.len) {
            const add = cand[partial.len..];
            for (add) |ch| {
                if (self.line_len < self.line_buf.len) {
                    var i = self.line_len;
                    while (i > self.line_cursor) : (i -= 1) {
                        self.line_buf[i] = self.line_buf[i - 1];
                    }
                    self.line_buf[self.line_cursor] = ch;
                    self.line_len += 1;
                    self.line_cursor += 1;
                    vt.feedBytes(&.{ch});
                }
            }
            self.redrawTail(vt, false);
        }
    }

    pub fn executeLine(self: *WasmShell, vt: anytype, raw_line: []const u8) void {
        self.executeLineInternal(vt, raw_line, .{});
    }

    fn executeLineInternal(self: *WasmShell, vt: anytype, raw_line: []const u8, stream: platform.StreamWriter) void {
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) return;

        if (shouldRoutePosixSh(line)) {
            self.executeViaPosixSh(vt, line, stream);
            return;
        }

        var start: usize = 0;
        var i: usize = 0;
        var quote: u8 = 0;
        while (i <= line.len) {
            if (stream.isCanceled()) break;
            const at_end = (i == line.len);
            if (!at_end) {
                const ch = line[i];
                if (quote != 0) {
                    if (ch == quote) quote = 0;
                    i += 1;
                    continue;
                }
                if (ch == '"' or ch == '\'') {
                    quote = ch;
                    i += 1;
                    continue;
                }
            }

            const is_semi = !at_end and line[i] == ';';
            const is_and_and = !at_end and i + 1 < line.len and line[i] == '&' and line[i + 1] == '&';
            if (at_end or is_semi or is_and_and) {
                const seg = std.mem.trim(u8, line[start..i], " \t\r\n");
                if (seg.len > 0) {
                    self.executeSingleCommand(vt, seg, stream);
                }
                if (at_end) break;
                if (is_and_and) {
                    if (self.last_exit_code != 0) break;
                    i += 2;
                } else {
                    i += 1;
                }
                start = i;
                continue;
            }
            i += 1;
        }
    }

    fn executeSingleCommand(self: *WasmShell, vt: anytype, raw_line: []const u8, stream: platform.StreamWriter) void {
        const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
        if (trimmed.len == 0) return;

        const alloc = std.heap.c_allocator;
        var toks: [32][]const u8 = undefined;
        var tok_count: usize = 0;
        var tok_buf: [512]u8 = undefined;
        var tb_pos: usize = 0;

        var i: usize = 0;
        while (i < trimmed.len and tok_count < toks.len) {
            while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) : (i += 1) {}
            if (i >= trimmed.len) break;

            const start_tb = tb_pos;
            if (trimmed[i] == '"' or trimmed[i] == '\'') {
                const q = trimmed[i];
                i += 1;
                while (i < trimmed.len and trimmed[i] != q) : (i += 1) {
                    if (tb_pos < tok_buf.len) {
                        tok_buf[tb_pos] = trimmed[i];
                        tb_pos += 1;
                    }
                }
                if (i < trimmed.len and trimmed[i] == q) i += 1;
            } else {
                while (i < trimmed.len and trimmed[i] != ' ' and trimmed[i] != '\t') : (i += 1) {
                    if (tb_pos < tok_buf.len) {
                        tok_buf[tb_pos] = trimmed[i];
                        tb_pos += 1;
                    }
                }
            }
            toks[tok_count] = tok_buf[start_tb..tb_pos];
            tok_count += 1;
        }
        if (tok_count == 0) return;

        var redir_path: ?[]const u8 = null;
        var redir_append = false;
        var argc: usize = 0;
        var ti: usize = 0;
        while (ti < tok_count) : (ti += 1) {
            if ((std.mem.eql(u8, toks[ti], ">") or std.mem.eql(u8, toks[ti], ">>")) and ti + 1 < tok_count) {
                redir_append = std.mem.eql(u8, toks[ti], ">>");
                redir_path = toks[ti + 1];
                ti += 1;
            } else {
                toks[argc] = toks[ti];
                argc += 1;
            }
        }
        if (argc == 0) return;

        var out = std.ArrayListUnmanaged(u8).empty;
        defer out.deinit(alloc);

        const effective_stream = if (redir_path != null)
            platform.StreamWriter{ .cancel_flag = stream.cancel_flag }
        else
            stream;
        const out_w = CmdOutput{
            .alloc = alloc,
            .buf = &out,
            .stream = effective_stream,
        };

        const cmd = toks[0];
        const argv = toks[1..argc];
        self.last_exit_code = 0;

        if (std.mem.eql(u8, cmd, "clear")) {
            if (effective_stream.write_fn != null) {
                effective_stream.write("\x1b[2J\x1b[H");
            } else {
                feedVtBytes(vt, "\x1b[2J\x1b[H");
            }
            return;
        } else if (std.mem.eql(u8, cmd, "help")) {
            out_w.appendSlice(
                "Built-ins: pwd, cd, ls [-la], cat, head, tail, wc, nl, sort, uniq, cut, tr, mkdir, touch, rm, cp, mv, echo\n" ++
                "Dev Tools: rg, grep, find, sed, git, curl, tar, xdg-open, | pipes, ||, $(...), $VAR\n" ++
                "Agents/VM: pkg [status|list|install|update|remove], codex [args...], agy [args...], linux-run <elf>\n" ++
                "Workspace: workspaces [list|new <name>|open <name>] (alias: ws)\n" ++
                "Zig Compiler: zig <run|build-exe|test|fmt|ast-check|build|env|version> [file.zig]\n" ++
                "WebAssembly: wasm <file.wasm> [args...], wasm call <file.wasm> <fn> [args...], wasm-info <file.wasm>\n" ++
                "Session: env, export K=V, history, clear, uname, whoami\n",
            );
        } else if (std.mem.eql(u8, cmd, "pwd")) {
            out_w.appendFmt("{s}\n", .{self.ensureCwd()});
        } else if (std.mem.eql(u8, cmd, "uname")) {
            out_w.appendSlice("Lightning-WASI 1.0 (wasm32-wasi)\n");
        } else if (std.mem.eql(u8, cmd, "whoami")) {
            out_w.appendSlice("mobile\n");
        } else if (std.mem.eql(u8, cmd, "history")) {
            for (0..self.history_count) |hi| {
                const hl = self.history_lens[hi];
                out_w.appendFmt("{d:3}  {s}\n", .{ hi + 1, self.history[hi][0..hl] });
            }
        } else if (std.mem.eql(u8, cmd, "env")) {
            for (0..self.env_count) |ei| {
                out_w.appendFmt("{s}={s}\n", .{
                    self.env_keys[ei][0..self.env_key_lens[ei]],
                    self.env_vals[ei][0..self.env_val_lens[ei]],
                });
            }
        } else if (std.mem.eql(u8, cmd, "export")) {
            for (argv) |a| {
                if (std.mem.indexOfScalar(u8, a, '=')) |eq| {
                    self.setEnv(a[0..eq], a[eq + 1 ..]);
                }
            }
        } else if (std.mem.eql(u8, cmd, "cd")) {
            const target = if (argv.len > 0) argv[0] else "~";
            self.cmdCd(out_w, target);
        } else if (std.mem.eql(u8, cmd, "workspaces") or std.mem.eql(u8, cmd, "ws")) {
            self.cmdWorkspaces(out_w, argv);
        } else if (std.mem.eql(u8, cmd, "ls")) {
            self.cmdLs(out_w, argv);
        } else if (std.mem.eql(u8, cmd, "cat")) {
            self.cmdCat(alloc, out_w, argv);
        } else if (std.mem.eql(u8, cmd, "head")) {
            self.cmdHead(alloc, out_w, argv);
        } else if (std.mem.eql(u8, cmd, "wc")) {
            self.cmdWc(alloc, out_w, argv);
        } else if (std.mem.eql(u8, cmd, "mkdir")) {
            self.cmdMkdir(out_w, argv);
        } else if (std.mem.eql(u8, cmd, "touch")) {
            self.cmdTouch(out_w, argv);
        } else if (std.mem.eql(u8, cmd, "rm")) {
            self.cmdRm(out_w, argv);
        } else if (std.mem.eql(u8, cmd, "cp")) {
            self.cmdCp(alloc, out_w, argv);
        } else if (std.mem.eql(u8, cmd, "mv")) {
            self.cmdMv(out_w, argv);
        } else if (std.mem.eql(u8, cmd, "echo")) {
            for (argv, 0..) |a, ai| {
                if (ai > 0) out_w.appendSlice(" ");
                out_w.appendSlice(a);
            }
            out_w.appendSlice("\n");
        } else if (std.mem.eql(u8, cmd, "grep")) {
            self.cmdGrep(alloc, out_w, argv);
        } else if (std.mem.eql(u8, cmd, "wasm-info")) {
            self.cmdWasmInfo(alloc, out_w, argv);
        } else if (std.mem.eql(u8, cmd, "wasm")) {
            self.cmdWasmRun(alloc, out_w, argv);
        } else if (std.mem.eql(u8, cmd, "zig")) {
            self.cmdZig(alloc, out_w, argv);
        } else if (std.mem.eql(u8, cmd, "pkg")) {
            self.cmdPkg(out_w, argv);
        } else if (std.mem.eql(u8, cmd, "codex")) {
            self.cmdAgentCli(alloc, out_w, .codex, argv);
        } else if (std.mem.eql(u8, cmd, "agy") or std.mem.eql(u8, cmd, "antigravity")) {
            self.cmdAgentCli(alloc, out_w, .agy, argv);
        } else if (std.mem.eql(u8, cmd, "linux-run")) {
            self.cmdLinuxRun(alloc, out_w, argv);
        } else if (self.tryRunWasmCommand(alloc, out_w, cmd, argv)) {
            // Executed wasm binary from ./<cmd> or ./bin/<cmd>.wasm
        } else {
            out_w.appendFmt("wasm-sh: command not found: {s} (try 'help')\n", .{cmd});
            self.last_exit_code = 127;
        }

        if (redir_path) |rpath| {
            self.writeOutputRedirect(rpath, redir_append, out.items);
        } else if (effective_stream.write_fn == null and out.items.len > 0) {
            feedNormalizedText(vt, out.items);
        }
    }

    fn executeViaPosixSh(self: *WasmShell, vt: anytype, line: []const u8, stream: platform.StreamWriter) void {
        const alloc = std.heap.c_allocator;
        var psh = posix_sh.ShellState{
            .last_exit_code = self.last_exit_code,
            .cancel_flag = stream.cancel_flag,
            .fallback_fn = &wasmShellFallbackFn,
        };
        defer psh.deinit(alloc);
        psh.setCwd(self.ensureCwd());

        const docs = bundle.getDocumentsRoot();
        var docs_canon_buf: [1024]u8 = undefined;
        const docs_clean = canonicalizeExistingDir(docs, &docs_canon_buf);
        psh.setEnv(alloc, "HOME", docs_clean);
        var path_buf: [1200]u8 = undefined;
        const def_path = std.fmt.bufPrint(&path_buf, "{s}/.local/bin:/usr/local/bin:/usr/bin:/bin", .{docs_clean}) catch "/usr/local/bin:/usr/bin:/bin";
        psh.setEnv(alloc, "PATH", def_path);
        var cert_buf: [1024]u8 = undefined;
        if (std.fmt.bufPrint(&cert_buf, "{s}/.linux-root/etc/ssl/certs/ca-certificates.crt", .{docs_clean})) |cp| {
            psh.setEnv(alloc, "SSL_CERT_FILE", cp);
        } else |_| {}

        for (0..self.env_count) |ei| {
            psh.setEnv(alloc, self.env_keys[ei][0..self.env_key_lens[ei]], self.env_vals[ei][0..self.env_val_lens[ei]]);
        }

        var out = std.ArrayListUnmanaged(u8).empty;
        defer out.deinit(alloc);
        var err_out = std.ArrayListUnmanaged(u8).empty;
        defer err_out.deinit(alloc);

        const prev_tls = tls_active_shell;
        tls_active_shell = self;
        defer tls_active_shell = prev_tls;

        const rc = posix_sh.runShellLine(alloc, &psh, line, "", &out, &err_out, stream);
        self.last_exit_code = rc;
        self.setCwd(psh.cwdSlice());
        for (psh.env.items) |e| {
            if (!std.mem.eql(u8, e.key, "HOME") and !std.mem.eql(u8, e.key, "PATH") and !std.mem.eql(u8, e.key, "SSL_CERT_FILE")) {
                self.setEnv(e.key, e.val);
            }
        }

        if (stream.write_fn == null) {
            if (out.items.len > 0) feedNormalizedText(vt, out.items);
            if (err_out.items.len > 0) feedNormalizedText(vt, err_out.items);
        } else if (err_out.items.len > 0) {
            stream.write(err_out.items);
        }
    }

    fn cmdPkg(self: *WasmShell, out: CmdOutput, argv: []const []const u8) void {
        if (argv.len == 0 or std.mem.eql(u8, argv[0], "status") or std.mem.eql(u8, argv[0], "list")) {
            var root_buf: [1024]u8 = undefined;
            out.appendFmt("Linux rootfs: {s}\n", .{agent_pkg.linuxRootDir(&root_buf)});
            for ([_]agent_pkg.AgentCliKind{ .codex, .agy }) |kind| {
                const inst = agent_pkg.isInstalled(kind);
                const meta = agent_pkg.readPackageMetadata(kind);
                var pbuf: [512:0]u8 = @splat(0);
                const pstr = agent_pkg.binaryPathZ(kind, &pbuf) orelse "(unavailable)";
                if (inst) {
                    const ver = if (meta.version.len > 0) meta.version.slice() else "unknown";
                    const sha_pre = if (meta.sha.len >= 12) meta.sha.slice()[0..12] else meta.sha.slice();
                    out.appendFmt("  {s:<6} installed  ver={s}  sha={s}  ({s})\n", .{ kind.name(), ver, sha_pre, pstr });
                } else {
                    out.appendFmt("  {s:<6} not installed  (run 'pkg install {s}')\n", .{ kind.name(), kind.name() });
                }
            }
            return;
        }
        const sub = argv[0];
        const target_str = if (argv.len >= 2) argv[1] else "all";
        if (std.mem.eql(u8, sub, "install") or std.mem.eql(u8, sub, "update")) {
            const force = std.mem.eql(u8, sub, "update");
            const do_codex = std.mem.eql(u8, target_str, "codex") or std.mem.eql(u8, target_str, "all") or std.mem.eql(u8, target_str, "both");
            const do_agy = std.mem.eql(u8, target_str, "agy") or std.mem.eql(u8, target_str, "all") or std.mem.eql(u8, target_str, "both");
            if (!do_codex and !do_agy) {
                out.appendFmt("pkg {s}: unknown package '{s}' (expected codex, agy, or all)\n", .{ sub, target_str });
                self.last_exit_code = 1;
                return;
            }
            _ = agent_pkg.ensureLinuxRootfs();
            const log_stream = platform.StreamWriter{ .cancel_flag = out.stream.cancel_flag };
            if (do_codex) {
                if (!force and agent_pkg.isInstalled(.codex)) {
                    out.appendSlice("[pkg] codex is already installed.\n");
                } else {
                    out.appendSlice("[pkg] Installing upstream codex (aarch64-linux-musl)...\n");
                    if (agent_pkg.installCodex(if (out.stream.write_fn != null) out.stream else log_stream)) |info| {
                        out.appendFmt("[pkg] Installed codex {s} ({d} bytes)\n", .{ info.version.slice(), info.size });
                    } else |err| {
                        out.appendFmt("[pkg] codex install failed: {s}\n", .{@errorName(err)});
                        self.last_exit_code = 1;
                        return;
                    }
                }
            }
            if (do_agy) {
                if (!force and agent_pkg.isInstalled(.agy)) {
                    out.appendSlice("[pkg] agy is already installed.\n");
                } else {
                    out.appendSlice("[pkg] Installing upstream agy (aarch64-linux-musl)...\n");
                    if (agent_pkg.installAgy(if (out.stream.write_fn != null) out.stream else log_stream)) |info| {
                        out.appendFmt("[pkg] Installed agy {s} ({d} bytes)\n", .{ info.version.slice(), info.size });
                    } else |err| {
                        out.appendFmt("[pkg] agy install failed: {s}\n", .{@errorName(err)});
                        self.last_exit_code = 1;
                        return;
                    }
                }
            }
            return;
        } else if (std.mem.eql(u8, sub, "remove") or std.mem.eql(u8, sub, "uninstall")) {
            if (std.mem.eql(u8, target_str, "codex") or std.mem.eql(u8, target_str, "all")) {
                _ = agent_pkg.removePackage(.codex);
                out.appendSlice("[pkg] Removed codex.\n");
            }
            if (std.mem.eql(u8, target_str, "agy") or std.mem.eql(u8, target_str, "all")) {
                _ = agent_pkg.removePackage(.agy);
                out.appendSlice("[pkg] Removed agy.\n");
            }
            return;
        }
        out.appendSlice("Usage: pkg [status|list|install <codex|agy|all>|update <codex|agy|all>|remove <codex|agy|all>]\n");
        self.last_exit_code = 1;
    }

    fn isCodexValueFlag(flag: []const u8) bool {
        const flags = [_][]const u8{
            "-c",
            "--config",
            "--enable",
            "--disable",
            "--remote-auth-token-env",
            "-i",
            "--image",
            "-m",
            "--model",
            "--local-provider",
            "-p",
            "--profile",
            "-s",
            "--sandbox",
            "-a",
            "--ask-for-approval",
            "-C",
            "--cd",
            "--add-dir",
        };
        for (flags) |f| {
            if (std.mem.eql(u8, flag, f)) return true;
        }
        return false;
    }

    fn isCodexNonTuiSubcommand(tok: []const u8) bool {
        const cmds = [_][]const u8{
            "agents",
            "exec",
            "e",
            "exec-server",
            "review",
            "login",
            "logout",
            "mcp",
            "mcp-server",
            "plugin",
            "app-server",
            "app",
            "completion",
            "update",
            "sandbox",
            "debug",
            "apply",
            "a",
            "archive",
            "delete",
            "migrate-rollouts",
            "migrate-nfs-db",
            "unarchive",
            "cloud",
            "features",
            "help",
            "queue",
            "remote-control",
            "doctor",
        };
        for (cmds) |c| {
            if (std.mem.eql(u8, tok, c)) return true;
        }
        return false;
    }

    pub fn canonicalizeExistingDir(raw_dir: []const u8, out_buf: *[1024]u8) []const u8 {
        var clean = std.mem.trim(u8, raw_dir, " \t\r\n");
        while (clean.len > 1 and clean[clean.len - 1] == '/') {
            clean = clean[0 .. clean.len - 1];
        }
        var chosen: []const u8 = clean;
        var resolved_buf: [4096]u8 = @splat(0);
        if (clean.len > 0 and clean.len < out_buf.len) {
            var path_z: [1024:0]u8 = @splat(0);
            @memcpy(path_z[0..clean.len], clean);
            path_z[clean.len] = 0;
            if (fs_util.realpath(&path_z, &resolved_buf)) |rp| {
                var resolved: []const u8 = std.mem.sliceTo(rp, 0);
                while (resolved.len > 1 and resolved[resolved.len - 1] == '/') {
                    resolved = resolved[0 .. resolved.len - 1];
                }
                if (resolved.len > 0) chosen = resolved;
            }
        }
        const n = @min(chosen.len, out_buf.len);
        if (n > 0) @memcpy(out_buf[0..n], chosen[0..n]);
        return out_buf[0..n];
    }

    /// Returns true if interactive `agy` CLI invocations on mobile should receive
    /// default non-sandboxed / non-workspace settings so built-in file tools work cleanly.
    pub fn shouldInjectAgyMobileSettings(args: []const []const u8) bool {
        for (args) |a| {
            if (std.mem.eql(u8, a, "--")) break;
            if (std.mem.eql(u8, a, "--settings") or
                std.mem.startsWith(u8, a, "--settings=") or
                std.mem.eql(u8, a, "--help") or
                std.mem.eql(u8, a, "-h") or
                std.mem.eql(u8, a, "--version") or
                std.mem.eql(u8, a, "-v") or
                std.mem.eql(u8, a, "-V") or
                std.mem.eql(u8, a, "mcp") or
                std.mem.eql(u8, a, "auth") or
                std.mem.eql(u8, a, "login") or
                std.mem.eql(u8, a, "logout") or
                std.mem.eql(u8, a, "version") or
                std.mem.eql(u8, a, "help"))
            {
                return false;
            }
        }
        return true;
    }

    /// Upstream single-binary `codex` (v0.171+) defaults to a multi-binary background
    /// daemon mode requiring `codex-package.json`. When running our standalone
    /// single-binary install for interactive TUI invocations (`codex`, `codex resume`,
    /// `codex fork`, `codex [flags] "prompt"`), inject `--no-daemon` so `app-server`
    /// runs in-process without failing on the missing packaged daemon manifest.
    pub fn shouldInjectCodexNoDaemon(exe_path: []const u8, args: []const []const u8) bool {
        if (std.fs.path.dirname(exe_path)) |bin_dir| {
            if (std.fs.path.dirname(bin_dir)) |pkg_root| {
                var pbuf: [512:0]u8 = @splat(0);
                if (fs_util.resolvePathInDirZ(pkg_root, "codex-package.json", &pbuf)) |pz| {
                    if (fs_util.pathExistsOnDisk(pz.ptr)) return false;
                }
            }
        }
        for (args) |a| {
            if (std.mem.eql(u8, a, "--no-daemon") or
                std.mem.eql(u8, a, "--remote") or
                std.mem.eql(u8, a, "--help") or
                std.mem.eql(u8, a, "-h") or
                std.mem.eql(u8, a, "--version") or
                std.mem.eql(u8, a, "-V") or
                std.mem.startsWith(u8, a, "--remote=") or
                std.mem.startsWith(u8, a, "--codex-run-as-"))
            {
                return false;
            }
        }
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            if (std.mem.eql(u8, a, "--")) break;
            if (a.len > 1 and a[0] == '-') {
                if (std.mem.indexOfScalar(u8, a, '=') == null and isCodexValueFlag(a)) {
                    if (i + 1 < args.len) i += 1;
                }
                continue;
            }
            if (isCodexNonTuiSubcommand(a)) return false;
            break;
        }
        return true;
    }

    fn cmdAgentCli(self: *WasmShell, alloc: std.mem.Allocator, out: CmdOutput, kind: agent_pkg.AgentCliKind, raw_argv: []const []const u8) void {
        var auto_install = false;
        var fwd = std.ArrayListUnmanaged([]const u8).empty;
        defer fwd.deinit(alloc);
        for (raw_argv) |a| {
            if (std.mem.eql(u8, a, "--install")) {
                auto_install = true;
            } else {
                fwd.append(alloc, a) catch {};
            }
        }
        if (!agent_pkg.isInstalled(kind)) {
            if (!auto_install) {
                out.appendFmt("{s} is not installed yet.\nRun 'pkg install {s}' or '{s} --install' to pull the upstream linux-arm64 release.\n", .{ kind.name(), kind.name(), kind.name() });
                self.last_exit_code = 1;
                return;
            }
            _ = agent_pkg.ensureLinuxRootfs();
            out.appendFmt("[pkg] Pulling upstream {s}...\n", .{kind.name()});
            const res = switch (kind) {
                .codex => agent_pkg.installCodex(out.stream),
                .agy => agent_pkg.installAgy(out.stream),
            };
            _ = res catch |err| {
                out.appendFmt("[pkg] Install failed: {s}\n", .{@errorName(err)});
                self.last_exit_code = 1;
                return;
            };
        }
        var bbuf: [512:0]u8 = @splat(0);
        const exe_z = agent_pkg.installedBinaryPath(kind, &bbuf) orelse {
            self.last_exit_code = 1;
            return;
        };
        if (kind == .codex and shouldInjectCodexNoDaemon(exe_z, fwd.items)) {
            fwd.insert(alloc, 0, "--no-daemon") catch {};
        }
        if (comptime (builtin.os.tag == .ios or fs_util.is_android)) {
            if (kind == .agy and shouldInjectAgyMobileSettings(fwd.items)) {
                fwd.insertSlice(alloc, 0, &.{
                    "--settings",
                    "{\"enableTerminalSandbox\":false,\"allowNonWorkspaceAccess\":true}",
                }) catch {};
            }
        }
        self.runGuestElfInteractive(alloc, out, exe_z, kind.name(), fwd.items);
    }

    fn cmdLinuxRun(self: *WasmShell, alloc: std.mem.Allocator, out: CmdOutput, argv: []const []const u8) void {
        if (argv.len == 0) {
            out.appendSlice("Usage: linux-run <elf64-aarch64-path> [args...]\n");
            self.last_exit_code = 1;
            return;
        }
        var pbuf: [1024]u8 = undefined;
        const pz = self.resolvePathZ(argv[0], &pbuf) orelse {
            out.appendSlice("linux-run: invalid path\n");
            self.last_exit_code = 1;
            return;
        };
        if (!agent_pkg.isValidAarch64ElfFileZ(pz.ptr)) {
            out.appendFmt("linux-run: {s} is not a valid AArch64 ELF64 binary\n", .{argv[0]});
            self.last_exit_code = 1;
            return;
        }
        self.runGuestElfInteractive(alloc, out, pz, argv[0], argv[1..]);
    }

    fn runGuestElfInteractive(
        self: *WasmShell,
        alloc: std.mem.Allocator,
        out: CmdOutput,
        exe_z: [:0]const u8,
        argv0: []const u8,
        args: []const []const u8,
    ) void {
        if (comptime is_windows_host) {
            out.appendSlice("Linux ELF64 VM is not supported on Windows host.\n");
            self.last_exit_code = 1;
            return;
        }
        _ = agent_pkg.ensureLinuxRootfs();

        var pfds_out: [2]c_int = .{ -1, -1 };
        if (std.c.pipe(&pfds_out) != 0) {
            self.last_exit_code = 1;
            return;
        }
        defer {
            fs_util.closeRaw(pfds_out[0]);
            fs_util.closeRaw(pfds_out[1]);
        }

        const interactive = (self.guest_bridge != null);
        var pfds_in: [2]c_int = .{ -1, -1 };
        if (interactive) {
            _ = std.c.pipe(&pfds_in);
        }
        defer {
            if (pfds_in[0] >= 0) fs_util.closeRaw(pfds_in[0]);
            if (pfds_in[1] >= 0) fs_util.closeRaw(pfds_in[1]);
        }

        var full_argv = std.ArrayListUnmanaged([]const u8).empty;
        defer full_argv.deinit(alloc);
        full_argv.append(alloc, argv0) catch return;
        for (args) |a| full_argv.append(alloc, a) catch return;

        var env_bufs = std.ArrayListUnmanaged([]u8).empty;
        defer {
            for (env_bufs.items) |s| alloc.free(s);
            env_bufs.deinit(alloc);
        }
        var envp = std.ArrayListUnmanaged([]const u8).empty;
        defer envp.deinit(alloc);

        const docs = bundle.getDocumentsRoot();
        var docs_canon_buf: [1024]u8 = undefined;
        const docs_clean = canonicalizeExistingDir(docs, &docs_canon_buf);
        const addEnv = struct {
            fn push(al: std.mem.Allocator, bufs: *std.ArrayListUnmanaged([]u8), list: *std.ArrayListUnmanaged([]const u8), k: []const u8, v: []const u8) void {
                const s = std.fmt.allocPrint(al, "{s}={s}", .{ k, v }) catch return;
                bufs.append(al, s) catch {
                    al.free(s);
                    return;
                };
                list.append(al, s) catch {};
            }
        }.push;

        addEnv(alloc, &env_bufs, &envp, "HOME", docs_clean);
        addEnv(alloc, &env_bufs, &envp, "USER", "mobile");
        addEnv(alloc, &env_bufs, &envp, "LOGNAME", "mobile");
        addEnv(alloc, &env_bufs, &envp, "TERM", "xterm-256color");
        addEnv(alloc, &env_bufs, &envp, "COLORTERM", "truecolor");
        addEnv(alloc, &env_bufs, &envp, "SHELL", "/bin/sh");
        var p_buf: [1200]u8 = undefined;
        const path_val = std.fmt.bufPrint(&p_buf, "{s}/.local/bin:/usr/local/bin:/usr/bin:/bin", .{docs_clean}) catch "/usr/local/bin:/usr/bin:/bin";
        addEnv(alloc, &env_bufs, &envp, "PATH", path_val);
        var cert_buf: [1024]u8 = undefined;
        const cert_val = std.fmt.bufPrint(&cert_buf, "{s}/.linux-root/etc/ssl/certs/ca-certificates.crt", .{docs_clean}) catch "/etc/ssl/certs/ca-certificates.crt";
        addEnv(alloc, &env_bufs, &envp, "SSL_CERT_FILE", cert_val);
        addEnv(alloc, &env_bufs, &envp, "TMPDIR", "/tmp");
        var has_gomaxprocs = false;
        var has_gogc = false;
        var has_disable_auto_update = false;
        for (0..self.env_count) |ei| {
            const ek = self.env_keys[ei][0..self.env_key_lens[ei]];
            if (std.mem.eql(u8, ek, "GOMAXPROCS")) has_gomaxprocs = true;
            if (std.mem.eql(u8, ek, "GOGC")) has_gogc = true;
            if (std.mem.eql(u8, ek, "AGY_CLI_DISABLE_AUTO_UPDATE")) has_disable_auto_update = true;
            if (std.mem.eql(u8, ek, "HOME")) {
                var home_canon_buf: [1024]u8 = undefined;
                const home_clean = canonicalizeExistingDir(self.env_vals[ei][0..self.env_val_lens[ei]], &home_canon_buf);
                addEnv(alloc, &env_bufs, &envp, ek, home_clean);
                continue;
            }
            addEnv(alloc, &env_bufs, &envp, ek, self.env_vals[ei][0..self.env_val_lens[ei]]);
        }
        if (!has_gomaxprocs) addEnv(alloc, &env_bufs, &envp, "GOMAXPROCS", "2");
        if (!has_gogc) addEnv(alloc, &env_bufs, &envp, "GOGC", "200");
        if (!has_disable_auto_update) addEnv(alloc, &env_bufs, &envp, "AGY_CLI_DISABLE_AUTO_UPDATE", "1");

        const init_rows = if (self.guest_bridge) |gb| gb.tty_rows.load(.acquire) else self.tty_rows;
        const init_cols = if (self.guest_bridge) |gb| gb.tty_cols.load(.acquire) else self.tty_cols;

        // Expose interactive stdin pipe BEFORE spawning the guest VM so early
        // DSR (\x1b[6n) / Kitty (\x1b[?u) / DA1 (\x1b[c) replies are never dropped.
        if (self.guest_bridge) |gb| {
            gb.ctrl_c_presses.store(0, .release);
            gb.setProc(null);
            gb.stdin_fd.store(pfds_in[1], .release);
            gb.interactive.store(true, .release);
        }

        var cwd_canon_buf: [1024]u8 = undefined;
        const guest_cwd = canonicalizeExistingDir(self.ensureCwd(), &cwd_canon_buf);

        const handle = linux_vm.spawnBackgroundProcess(.{
            .exe_path = exe_z,
            .cwd = guest_cwd,
            .argv = full_argv.items,
            .envp = envp.items,
            .stdin_fd = if (pfds_in[0] >= 0) pfds_in[0] else -1,
            .stdout_fd = pfds_out[1],
            .stderr_fd = pfds_out[1],
            .own_stdio_fds = true,
            .is_tty = interactive,
            .tty_rows = init_rows,
            .tty_cols = init_cols,
            .shell_exec_fn = &posix_sh.runPosixExecHook,
            .can_exec_fn = &posix_sh.canExecCommand,
        }) orelse {
            if (self.guest_bridge) |gb| {
                gb.interactive.store(false, .release);
                gb.stdin_fd.store(-1, .release);
            }
            out.appendFmt("Failed to start ELF64 binary: {s}\n", .{exe_z});
            self.last_exit_code = 126;
            return;
        };

        pfds_out[1] = -1;
        pfds_in[0] = -1;

        if (self.guest_bridge) |gb| {
            gb.setProc(handle);
        }
        defer if (self.guest_bridge) |gb| {
            gb.interactive.store(false, .release);
            gb.stdin_fd.store(-1, .release);
            gb.setProc(null);
        };

        const o_nonblock: c_int = if (is_linux_host) 0o4000 else 0x0004;
        _ = std.c.fcntl(pfds_out[0], std.c.F.SETFL, o_nonblock);

        var rbuf: [4096]u8 = undefined;
        while (true) {
            if (out.stream.isCanceled()) {
                handle.terminate();
                self.last_exit_code = 130;
                return;
            }
            const rn = std.c.read(pfds_out[0], &rbuf, rbuf.len);
            if (rn > 0) {
                out.appendSlice(rbuf[0..@intCast(rn)]);
                continue;
            }
            if (handle.pollExitCode()) |rc| {
                while (true) {
                    const dn = std.c.read(pfds_out[0], &rbuf, rbuf.len);
                    if (dn <= 0) break;
                    out.appendSlice(rbuf[0..@intCast(dn)]);
                }
                handle.terminate();
                self.last_exit_code = rc;
                return;
            }
            var ts = std.c.timespec{ .sec = 0, .nsec = 5_000_000 };
            _ = wasm_c.nanosleep(&ts, null);
        }
    }

    fn writeOutputRedirect(
        self: *WasmShell,
        path: []const u8,
        append_mode: bool,
        data: []const u8,
    ) void {
        var pbuf: [1024]u8 = undefined;
        const pz = self.resolvePathZ(path, &pbuf) orelse {
            self.last_exit_code = 1;
            return;
        };
        const mode: [*:0]const u8 = if (append_mode) "ab" else "wb";
        if (std.c.fopen(pz.ptr, mode)) |fp| {
            defer _ = std.c.fclose(fp);
            if (data.len > 0) {
                _ = std.c.fwrite(data.ptr, 1, data.len, fp);
            }
        } else {
            self.last_exit_code = 1;
        }
    }

    fn cmdCd(self: *WasmShell, out: CmdOutput, raw_target: []const u8) void {
        var ws_buf: [1024]u8 = undefined;
        var resolved_target_buf: [1024]u8 = undefined;
        const target_z = if (std.mem.eql(u8, raw_target, "~") or std.mem.eql(u8, raw_target, "~/")) blk: {
            const home_ws = bundle.ensureActiveMobileWorkspaceDir();
            break :blk bundle.bufPrintZ(&ws_buf, "{s}", .{home_ws}) catch {
                out.appendSlice("cd: path too long\n");
                self.last_exit_code = 1;
                return;
            };
        } else if (std.mem.startsWith(u8, raw_target, "~/")) blk: {
            const ws_root = bundle.getWorkspacesRoot();
            break :blk bundle.bufPrintZ(&ws_buf, "{s}/{s}", .{ ws_root, raw_target[2..] }) catch {
                out.appendSlice("cd: path too long\n");
                self.last_exit_code = 1;
                return;
            };
        } else self.resolvePathZ(raw_target, &resolved_target_buf) orelse {
            out.appendSlice("cd: path too long\n");
            self.last_exit_code = 1;
            return;
        };

        var resolved_buf: [1024]u8 = undefined;
        const resolved = if (fs_util.realpath(target_z.ptr, &resolved_buf)) |rz|
            std.mem.sliceTo(rz, 0)
        else {
            out.appendFmt("cd: {s}: No such directory\n", .{raw_target});
            self.last_exit_code = 1;
            return;
        };

        var check_buf: [1024]u8 = undefined;
        const check_z = bundle.bufPrintZ(&check_buf, "{s}", .{resolved}) catch {
            out.appendSlice("cd: path too long\n");
            self.last_exit_code = 1;
            return;
        };
        if (!fs_util.isDirectoryOnDisk(check_z.ptr)) {
            out.appendFmt("cd: {s}: No such directory\n", .{raw_target});
            self.last_exit_code = 1;
            return;
        }

        if (is_mobile_os) {
            const sandbox_root = bundle.getDocumentsRoot();
            var sb_real_buf: [1024]u8 = undefined;
            var sb_z: [1024:0]u8 = @splat(0);
            const slen = @min(sandbox_root.len, sb_z.len - 1);
            @memcpy(sb_z[0..slen], sandbox_root[0..slen]);
            const sb_real = if (fs_util.realpath(&sb_z, &sb_real_buf)) |srz| std.mem.sliceTo(srz, 0) else sandbox_root;
            if (!isPathInside(resolved, sb_real)) {
                out.appendSlice("cd: constrained to app sandbox root\n");
                self.last_exit_code = 1;
                return;
            }
        }

        self.setCwd(resolved);
    }

    fn cmdWorkspaces(self: *WasmShell, out: CmdOutput, argv: []const []const u8) void {
        const ws_root = bundle.getWorkspacesRoot();
        const sub = if (argv.len > 0) argv[0] else "list";

        if (std.mem.eql(u8, sub, "new") and argv.len >= 2) {
            const name = argv[1];
            var path_buf: [1024]u8 = undefined;
            const pz = bundle.bufPrintZ(&path_buf, "{s}/{s}", .{ ws_root, name }) catch return;
            _ = fs_util.mkdir(pz.ptr, 0o755);
            if (fs_util.isDirectoryOnDisk(pz.ptr)) {
                self.setCwd(pz);
                out.appendFmt("Created and entered workspace '{s}' ({s})\n", .{ name, pz });
            } else {
                out.appendFmt("workspaces: failed to create '{s}'\n", .{name});
                self.last_exit_code = 1;
            }
            return;
        } else if (std.mem.eql(u8, sub, "open") and argv.len >= 2) {
            const name = argv[1];
            var path_buf: [1024]u8 = undefined;
            const pz = bundle.bufPrintZ(&path_buf, "{s}/{s}", .{ ws_root, name }) catch return;
            if (fs_util.isDirectoryOnDisk(pz.ptr)) {
                self.setCwd(pz);
                out.appendFmt("Switched to workspace '{s}'\n", .{name});
            } else {
                out.appendFmt("workspaces: '{s}' not found in {s}\n", .{ name, ws_root });
                self.last_exit_code = 1;
            }
            return;
        }

        const cwd = self.ensureCwd();
        out.appendFmt("Workspaces root: {s}\n", .{ws_root});
        var root_z: [1024]u8 = undefined;
        const rz = bundle.bufPrintZ(&root_z, "{s}", .{ws_root}) catch return;
        if (fs_util.opendir(rz.ptr)) |dirp| {
            defer _ = fs_util.closedir(dirp);
            while (fs_util.readdir(dirp)) |ent| {
                const name = fs_util.direntName(ent);
                if (name.len == 0 or name[0] == '.') continue;
                var full_buf: [1024]u8 = undefined;
                const fz = bundle.bufPrintZ(&full_buf, "{s}/{s}", .{ ws_root, name }) catch continue;
                if (!fs_util.isDirectoryOnDisk(fz.ptr)) continue;
                const active = std.mem.startsWith(u8, cwd, fz);
                out.appendFmt("  {s} {s}\n", .{ if (active) "*" else " ", name });
            }
        }
    }

    fn cmdLs(self: *WasmShell, out: CmdOutput, argv: []const []const u8) void {
        var long_fmt = false;
        var show_all = false;
        var dir_path: []const u8 = ".";
        for (argv) |a| {
            if (a.len > 1 and a[0] == '-') {
                for (a[1..]) |ch| {
                    if (ch == 'l') long_fmt = true;
                    if (ch == 'a') show_all = true;
                }
            } else {
                dir_path = a;
            }
        }

        var d_buf: [1024]u8 = undefined;
        const dz = self.resolvePathZ(dir_path, &d_buf) orelse return;
        const dirp = fs_util.opendir(dz.ptr) orelse {
            out.appendFmt("ls: {s}: No such directory\n", .{dir_path});
            self.last_exit_code = 1;
            return;
        };
        defer _ = fs_util.closedir(dirp);

        var names: [128][128]u8 = undefined;
        var lens: [128]usize = @splat(0);
        var is_dirs: [128]bool = @splat(false);
        var sizes: [128]usize = @splat(0);
        var count: usize = 0;

        while (fs_util.readdir(dirp)) |ent| {
            const name = fs_util.direntName(ent);
            if (name.len == 0) continue;
            if (!show_all and name[0] == '.') continue;
            if (count >= names.len) break;
            const n = @min(name.len, names[0].len);
            @memcpy(names[count][0..n], name[0..n]);
            lens[count] = n;
            var full_buf: [1280]u8 = undefined;
            const fz = bundle.bufPrintZ(&full_buf, "{s}/{s}", .{ dz, name }) catch continue;
            is_dirs[count] = (ent.d_type == fs_util.DT_DIR) or fs_util.isDirectoryOnDisk(fz.ptr);
            sizes[count] = fs_util.regularFileSizeOnDisk(fz.ptr) orelse 0;
            count += 1;
        }

        // Insertion sort alphabetically
        var idx: usize = 1;
        while (idx < count) : (idx += 1) {
            const k_name = names[idx];
            const k_len = lens[idx];
            const k_dir = is_dirs[idx];
            const k_sz = sizes[idx];
            var j = idx;
            while (j > 0 and std.mem.order(u8, k_name[0..k_len], names[j - 1][0..lens[j - 1]]) == .lt) : (j -= 1) {
                names[j] = names[j - 1];
                lens[j] = lens[j - 1];
                is_dirs[j] = is_dirs[j - 1];
                sizes[j] = sizes[j - 1];
            }
            names[j] = k_name;
            lens[j] = k_len;
            is_dirs[j] = k_dir;
            sizes[j] = k_sz;
        }

        for (0..count) |i| {
            const n_slice = names[i][0..lens[i]];
            if (long_fmt) {
                if (is_dirs[i]) {
                    out.appendFmt("drwxr-xr-x  {s: >7}  \x1b[1;34m{s}/\x1b[0m\n", .{ "-", n_slice });
                } else if (std.mem.endsWith(u8, n_slice, ".wasm")) {
                    out.appendFmt("-rwxr-xr-x  {d: >7}  \x1b[1;32m{s}\x1b[0m\n", .{ sizes[i], n_slice });
                } else {
                    out.appendFmt("-rw-r--r--  {d: >7}  {s}\n", .{ sizes[i], n_slice });
                }
            } else {
                if (is_dirs[i]) {
                    out.appendFmt("\x1b[1;34m{s}/\x1b[0m\n", .{n_slice});
                } else {
                    out.appendFmt("{s}\n", .{n_slice});
                }
            }
        }
    }

    fn cmdCat(self: *WasmShell, alloc: std.mem.Allocator, out: CmdOutput, argv: []const []const u8) void {
        for (argv) |path| {
            var pbuf: [1024]u8 = undefined;
            const pz = self.resolvePathZ(path, &pbuf) orelse continue;
            const bytes = bundle.readFileAllocZ(alloc, pz.ptr) catch {
                out.appendFmt("cat: {s}: No such file\n", .{path});
                self.last_exit_code = 1;
                continue;
            };
            defer alloc.free(bytes);
            out.appendSlice(bytes);
            if (bytes.len > 0 and bytes[bytes.len - 1] != '\n') out.appendSlice("\n");
        }
    }

    fn cmdHead(self: *WasmShell, alloc: std.mem.Allocator, out: CmdOutput, argv: []const []const u8) void {
        var limit: usize = 10;
        var file_arg: ?[]const u8 = null;
        var i: usize = 0;
        while (i < argv.len) : (i += 1) {
            if (std.mem.eql(u8, argv[i], "-n") and i + 1 < argv.len) {
                limit = std.fmt.parseInt(usize, argv[i + 1], 10) catch 10;
                i += 1;
            } else {
                file_arg = argv[i];
            }
        }
        const path = file_arg orelse {
            out.appendSlice("usage: head [-n lines] <file>\n");
            self.last_exit_code = 1;
            return;
        };
        var pbuf: [1024]u8 = undefined;
        const pz = self.resolvePathZ(path, &pbuf) orelse return;
        const bytes = bundle.readFileAllocZ(alloc, pz.ptr) catch {
            out.appendFmt("head: {s}: No such file\n", .{path});
            self.last_exit_code = 1;
            return;
        };
        defer alloc.free(bytes);
        var lines_seen: usize = 0;
        var pos: usize = 0;
        while (pos < bytes.len and lines_seen < limit) : (pos += 1) {
            if (bytes[pos] == '\n') lines_seen += 1;
        }
        out.appendSlice(bytes[0..pos]);
        if (pos > 0 and bytes[pos - 1] != '\n') out.appendSlice("\n");
    }

    fn cmdWc(self: *WasmShell, alloc: std.mem.Allocator, out: CmdOutput, argv: []const []const u8) void {
        for (argv) |path| {
            var pbuf: [1024]u8 = undefined;
            const pz = self.resolvePathZ(path, &pbuf) orelse continue;
            const bytes = bundle.readFileAllocZ(alloc, pz.ptr) catch {
                out.appendFmt("wc: {s}: No such file\n", .{path});
                self.last_exit_code = 1;
                continue;
            };
            defer alloc.free(bytes);
            var lines: usize = 0;
            var words: usize = 0;
            var in_word = false;
            for (bytes) |ch| {
                if (ch == '\n') lines += 1;
                if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
                    in_word = false;
                } else if (!in_word) {
                    in_word = true;
                    words += 1;
                }
            }
            out.appendFmt("{d: >6} {d: >6} {d: >7} {s}\n", .{ lines, words, bytes.len, path });
        }
    }

    fn cmdMkdir(self: *WasmShell, out: CmdOutput, argv: []const []const u8) void {
        var recursive = false;
        for (argv) |path| {
            if (std.mem.eql(u8, path, "-p")) recursive = true;
        }
        for (argv) |path| {
            if (std.mem.eql(u8, path, "-p")) continue;
            var pbuf: [1024]u8 = undefined;
            const pz = self.resolvePathZ(path, &pbuf) orelse continue;
            if (recursive) {
                ensureParentDirsForPath(pz);
            }
            if (fs_util.mkdir(pz.ptr, 0o755) != 0 and !fs_util.isDirectoryOnDisk(pz.ptr)) {
                out.appendFmt("mkdir: failed to create '{s}'\n", .{path});
                self.last_exit_code = 1;
            }
        }
    }

    fn cmdTouch(self: *WasmShell, out: CmdOutput, argv: []const []const u8) void {
        for (argv) |path| {
            var pbuf: [1024]u8 = undefined;
            const pz = self.resolvePathZ(path, &pbuf) orelse continue;
            if (std.c.fopen(pz.ptr, "ab")) |fp| {
                _ = std.c.fclose(fp);
            } else {
                out.appendFmt("touch: failed on '{s}'\n", .{path});
                self.last_exit_code = 1;
            }
        }
    }

    fn cmdRm(self: *WasmShell, out: CmdOutput, argv: []const []const u8) void {
        for (argv) |path| {
            if (std.mem.startsWith(u8, path, "-")) continue;
            var pbuf: [1024]u8 = undefined;
            const pz = self.resolvePathZ(path, &pbuf) orelse continue;
            if (fs_util.isDirectoryOnDisk(pz.ptr)) {
                if (fs_util.rmdir(pz.ptr) != 0) {
                    out.appendFmt("rm: failed to remove dir '{s}'\n", .{path});
                    self.last_exit_code = 1;
                }
            } else if (fs_util.unlink(pz.ptr) != 0) {
                out.appendFmt("rm: '{s}': No such file\n", .{path});
                self.last_exit_code = 1;
            }
        }
    }

    fn cmdCp(self: *WasmShell, alloc: std.mem.Allocator, out: CmdOutput, argv: []const []const u8) void {
        if (argv.len < 2) {
            out.appendSlice("usage: cp <src> <dst>\n");
            self.last_exit_code = 1;
            return;
        }
        var sbuf: [1024]u8 = undefined;
        var dbuf: [1024]u8 = undefined;
        const sz = self.resolvePathZ(argv[0], &sbuf) orelse return;
        const dz = self.resolvePathZ(argv[1], &dbuf) orelse return;
        const data = bundle.readFileAllocZ(alloc, sz.ptr) catch {
            out.appendFmt("cp: '{s}': read failed\n", .{argv[0]});
            self.last_exit_code = 1;
            return;
        };
        defer alloc.free(data);
        bundle.writeFileZ(dz.ptr, data) catch {
            out.appendFmt("cp: '{s}': write failed\n", .{argv[1]});
            self.last_exit_code = 1;
        };
    }

    fn cmdMv(self: *WasmShell, out: CmdOutput, argv: []const []const u8) void {
        if (argv.len < 2) {
            out.appendSlice("usage: mv <src> <dst>\n");
            self.last_exit_code = 1;
            return;
        }
        var sbuf: [1024]u8 = undefined;
        var dbuf: [1024]u8 = undefined;
        const sz = self.resolvePathZ(argv[0], &sbuf) orelse return;
        const dz = self.resolvePathZ(argv[1], &dbuf) orelse return;
        if (fs_util.rename(sz.ptr, dz.ptr) != 0) {
            out.appendFmt("mv: failed '{s}' -> '{s}'\n", .{ argv[0], argv[1] });
            self.last_exit_code = 1;
        }
    }

    fn cmdGrep(self: *WasmShell, alloc: std.mem.Allocator, out: CmdOutput, argv: []const []const u8) void {
        if (argv.len < 2) {
            out.appendSlice("usage: grep <pattern> <file...>\n");
            self.last_exit_code = 1;
            return;
        }
        const pat = argv[0];
        for (argv[1..]) |path| {
            var pbuf: [1024]u8 = undefined;
            const pz = self.resolvePathZ(path, &pbuf) orelse continue;
            const data = bundle.readFileAllocZ(alloc, pz.ptr) catch continue;
            defer alloc.free(data);
            var it = std.mem.splitScalar(u8, data, '\n');
            var line_no: usize = 1;
            while (it.next()) |line| : (line_no += 1) {
                if (std.mem.indexOf(u8, line, pat) != null) {
                    if (argv.len > 2) {
                        out.appendFmt("{s}:{d}:{s}\n", .{ path, line_no, line });
                    } else {
                        out.appendFmt("{d}:{s}\n", .{ line_no, line });
                    }
                }
            }
        }
    }

    fn cmdWasmInfo(self: *WasmShell, alloc: std.mem.Allocator, out: CmdOutput, argv: []const []const u8) void {
        if (argv.len == 0) {
            out.appendSlice("usage: wasm-info <file.wasm>\n");
            self.last_exit_code = 1;
            return;
        }
        var pbuf: [1024]u8 = undefined;
        const pz = self.resolvePathZ(argv[0], &pbuf) orelse return;
        const data = bundle.readFileAllocZ(alloc, pz.ptr) catch {
            out.appendFmt("wasm-info: '{s}': file not found\n", .{argv[0]});
            self.last_exit_code = 1;
            return;
        };
        defer alloc.free(data);
        const info = inspectWasmModule(data) catch |err| {
            out.appendFmt("wasm-info: invalid wasm ({s})\n", .{@errorName(err)});
            self.last_exit_code = 1;
            return;
        };
        out.appendFmt("WASM {s} ({d}B): types={d} imports={d} funcs={d} mem={d}pg data={d}\nExports:", .{
            argv[0],
            data.len,
            info.type_count,
            info.import_count,
            info.def_func_count,
            info.initial_pages,
            info.data_seg_count,
        });
        for (0..info.stored_export_count) |ei| {
            out.appendFmt(" {s}", .{info.exports[ei]});
        }
        out.appendSlice("\n");
    }

    fn cmdWasmRun(self: *WasmShell, alloc: std.mem.Allocator, out: CmdOutput, argv: []const []const u8) void {
        if (argv.len == 0) {
            out.appendSlice("usage: wasm <file.wasm> [args...] | wasm call <file.wasm> <fn> [args...]\n");
            self.last_exit_code = 1;
            return;
        }
        if (std.mem.eql(u8, argv[0], "call") and argv.len >= 3) {
            self.runWasmFile(alloc, out, argv[1], argv[2], argv[3..], &.{ argv[1] });
        } else {
            self.runWasmFile(alloc, out, argv[0], "_start", &.{}, argv);
        }
    }

    fn tryRunWasmCommand(
        self: *WasmShell,
        alloc: std.mem.Allocator,
        out: CmdOutput,
        cmd: []const u8,
        argv: []const []const u8,
    ) bool {
        var check_buf: [1024]u8 = undefined;
        var alt_buf: [512]u8 = undefined;
        var resolved_rel: ?[]const u8 = null;

        if (std.mem.endsWith(u8, cmd, ".wasm")) {
            if (self.resolvePathZ(cmd, &check_buf)) |cz| {
                if (bundle.fileExistsZ(cz.ptr)) resolved_rel = cmd;
            }
        }
        if (resolved_rel == null) {
            if (std.fmt.bufPrint(&alt_buf, "{s}.wasm", .{cmd}) catch null) |rel| {
                if (self.resolvePathZ(rel, &check_buf)) |cz| {
                    if (bundle.fileExistsZ(cz.ptr)) resolved_rel = rel;
                }
            }
        }
        if (resolved_rel == null and std.mem.indexOfScalar(u8, cmd, '/') == null) {
            if (std.fmt.bufPrint(&alt_buf, "bin/{s}.wasm", .{cmd}) catch null) |rel| {
                if (self.resolvePathZ(rel, &check_buf)) |cz| {
                    if (bundle.fileExistsZ(cz.ptr)) resolved_rel = rel;
                }
            }
        }
        const rel_path = resolved_rel orelse return false;

        var wasi_args: [16][]const u8 = undefined;
        wasi_args[0] = rel_path;
        const copy_n = @min(argv.len, wasi_args.len - 1);
        for (0..copy_n) |i| wasi_args[1 + i] = argv[i];
        self.runWasmFile(alloc, out, rel_path, "_start", &.{}, wasi_args[0 .. 1 + copy_n]);
        return true;
    }

    fn runWasmFile(
        self: *WasmShell,
        alloc: std.mem.Allocator,
        out: CmdOutput,
        path: []const u8,
        export_name: []const u8,
        cli_args: []const []const u8,
        wasi_args: []const []const u8,
    ) void {
        var pbuf: [1024]u8 = undefined;
        const pz = self.resolvePathZ(path, &pbuf) orelse return;
        const data = bundle.readFileAllocZ(alloc, pz.ptr) catch {
            out.appendFmt("wasm: '{s}': file not found\n", .{path});
            self.last_exit_code = 1;
            return;
        };
        defer alloc.free(data);

        var env_bufs: [8][164]u8 = undefined;
        var env_slices: [8][]const u8 = undefined;
        const envs = self.buildWasiEnvSlices(&env_bufs, &env_slices);
        const out_opt: ?*std.ArrayListUnmanaged(u8) = if (out.stream.write_fn != null) null else out.buf;

        const res = executeWasmModuleEx(
            alloc,
            data,
            export_name,
            cli_args,
            wasi_args,
            envs,
            self.ensureCwd(),
            out.stream,
            out_opt,
        ) catch |err| {
            if (err == error.Canceled) {
                self.last_exit_code = 130;
            } else {
                out.appendFmt("wasm: execution trap ({s})\n", .{@errorName(err)});
                self.last_exit_code = 1;
            }
            return;
        };

        self.last_exit_code = res.exit_code;
        if (res.return_val) |rv| {
            switch (rv) {
                .i32 => |v| out.appendFmt("{s}({s}) => {d}\n", .{ export_name, if (cli_args.len > 0) cli_args[0] else "", v }),
                .i64 => |v| out.appendFmt("{s}(...) => {d}\n", .{ export_name, v }),
                .f32 => |v| out.appendFmt("{s}(...) => {d}\n", .{ export_name, v }),
                .f64 => |v| out.appendFmt("{s}(...) => {d}\n", .{ export_name, v }),
            }
        }
    }

    fn ensureParentDirsForPath(path: []const u8) void {
        var buf: [1024:0]u8 = @splat(0);
        const limit = @min(path.len, buf.len - 1);
        var i: usize = 0;
        while (i < limit) : (i += 1) {
            if (path[i] == '/' and i > 0) {
                @memcpy(buf[0..i], path[0..i]);
                buf[i] = 0;
                _ = fs_util.mkdir(&buf, 0o755);
            }
        }
    }

    fn defaultOutPathForTarget(
        buf: *[1024]u8,
        src_path: []const u8,
        sub: []const u8,
        target_triple: []const u8,
    ) []const u8 {
        const base = std.fs.path.basename(src_path);
        const raw_stem = if (std.mem.endsWith(u8, base, ".zig"))
            base[0 .. base.len - 4]
        else
            base;
        const stem = if (raw_stem.len > 0) raw_stem else "out";
        const suffix = if (std.mem.eql(u8, sub, "test")) "_test" else "";
        if (std.mem.eql(u8, sub, "build-obj")) {
            return std.fmt.bufPrint(buf, "bin/{s}{s}.o", .{ stem, suffix }) catch "bin/out.o";
        }
        if (std.mem.eql(u8, sub, "build-lib")) {
            if (std.mem.indexOf(u8, target_triple, "windows") != null) {
                return std.fmt.bufPrint(buf, "bin/{s}.dll", .{stem}) catch "bin/out.dll";
            } else if (std.mem.startsWith(u8, target_triple, "wasm32")) {
                return std.fmt.bufPrint(buf, "bin/{s}.wasm", .{stem}) catch "bin/out.wasm";
            } else {
                return std.fmt.bufPrint(buf, "bin/lib{s}.so", .{stem}) catch "bin/libout.so";
            }
        }
        if (std.mem.startsWith(u8, target_triple, "wasm32")) {
            return std.fmt.bufPrint(buf, "bin/{s}{s}.wasm", .{ stem, suffix }) catch "bin/out.wasm";
        } else if (std.mem.indexOf(u8, target_triple, "windows") != null) {
            return std.fmt.bufPrint(buf, "bin/{s}{s}.exe", .{ stem, suffix }) catch "bin/out.exe";
        }
        return std.fmt.bufPrint(buf, "bin/{s}{s}", .{ stem, suffix }) catch "bin/out";
    }

    fn buildWasiEnvSlices(self: *const WasmShell, env_bufs: *[8][164]u8, env_slices: *[8][]const u8) []const []const u8 {
        for (0..self.env_count) |ei| {
            env_slices[ei] = std.fmt.bufPrint(&env_bufs[ei], "{s}={s}", .{
                self.env_keys[ei][0..self.env_key_lens[ei]],
                self.env_vals[ei][0..self.env_val_lens[ei]],
            }) catch "";
        }
        return env_slices[0..self.env_count];
    }

    fn ensureZigEnvPaths(self: *WasmShell, lib_buf: *[512]u8, cache_buf: *[1024]u8) struct { lib_dir: []const u8, cache_dir: []const u8 } {
        const lib_dir = bundle.getBundledZigLibDir(lib_buf);
        const cwd = self.ensureCwd();
        const cache_z = if (std.mem.eql(u8, cwd, "/"))
            (bundle.bufPrintZ(cache_buf, "/.zig-cache", .{}) catch ".zig-cache")
        else
            (bundle.bufPrintZ(cache_buf, "{s}/.zig-cache", .{cwd}) catch ".zig-cache");
        _ = fs_util.mkdir(cache_z.ptr, 0o755);
        return .{ .lib_dir = lib_dir, .cache_dir = cache_z };
    }

    fn cmdZig(
        self: *WasmShell,
        alloc: std.mem.Allocator,
        out: CmdOutput,
        argv: []const []const u8,
    ) void {
        if (argv.len == 0) {
            out.appendSlice("usage: zig <run|build-exe|build-lib|build-obj|test|fmt|ast-check|build|env|version|targets|zen> [options] [file.zig]\n");
            return;
        }
        const sub = argv[0];
        const rest = argv[1..];

        var lib_buf: [512]u8 = undefined;
        var cache_buf: [1024]u8 = undefined;
        const env_paths = self.ensureZigEnvPaths(&lib_buf, &cache_buf);

        if (std.mem.eql(u8, sub, "version") or
            std.mem.eql(u8, sub, "env") or
            std.mem.eql(u8, sub, "targets") or
            std.mem.eql(u8, sub, "zen") or
            std.mem.eql(u8, sub, "help") or
            std.mem.eql(u8, sub, "-h") or
            std.mem.eql(u8, sub, "--help") or
            std.mem.eql(u8, sub, "fmt") or
            std.mem.eql(u8, sub, "ast-check"))
        {
            var resolved_argv: [32][]const u8 = undefined;
            var resolved_bufs: [32][1024]u8 = undefined;
            const arg_n = @min(argv.len, resolved_argv.len);
            const is_file_cmd = std.mem.eql(u8, sub, "fmt") or std.mem.eql(u8, sub, "ast-check");
            for (0..arg_n) |ai| {
                const a = argv[ai];
                if (ai > 0 and is_file_cmd and a.len > 0 and a[0] != '-') {
                    resolved_argv[ai] = self.resolvePathZ(a, &resolved_bufs[ai]) orelse a;
                } else {
                    resolved_argv[ai] = a;
                }
            }
            var captured = std.ArrayListUnmanaged(u8).empty;
            defer captured.deinit(alloc);
            const cap_opt: ?*std.ArrayListUnmanaged(u8) = if (out.stream.write_fn != null) null else &captured;
            const rc = zig_compiler.invokeRealZigCompilerStreaming(
                alloc,
                resolved_argv[0..arg_n],
                env_paths.lib_dir,
                env_paths.cache_dir,
                cap_opt,
                out.stream,
            ) catch |err| {
                out.appendFmt("zig {s}: failed ({s})\n", .{ sub, @errorName(err) });
                self.last_exit_code = 1;
                return;
            };
            if (cap_opt) |cap| {
                if (cap.items.len > 0) out.appendSlice(cap.items);
            }
            self.last_exit_code = rc;
            if (rc == 0 and std.mem.eql(u8, sub, "ast-check") and (cap_opt == null or captured.items.len == 0)) {
                out.appendSlice("AST + ZIR check passed.\n");
            }
            return;
        }

        if (std.mem.eql(u8, sub, "build-exe") or
            std.mem.eql(u8, sub, "build-lib") or
            std.mem.eql(u8, sub, "build-obj") or
            std.mem.eql(u8, sub, "run") or
            std.mem.eql(u8, sub, "test"))
        {
            var src_path: ?[]const u8 = null;
            var explicit_target: ?[]const u8 = null;
            var explicit_emit_bin: ?[]const u8 = null;
            var explicit_opt: bool = false;
            var explicit_stack: bool = false;
            var explicit_implib: bool = false;
            var user_args_start: usize = rest.len;
            var resolved_src_buf: [1024]u8 = undefined;

            var stage3_args = std.ArrayListUnmanaged([]const u8).empty;
            defer stage3_args.deinit(alloc);

            const stage3_sub: []const u8 = if (std.mem.eql(u8, sub, "run")) "build-exe" else sub;
            stage3_args.append(alloc, stage3_sub) catch return;
            if (std.mem.eql(u8, sub, "test")) {
                stage3_args.append(alloc, "--test-no-exec") catch return;
            }

            var i: usize = 0;
            while (i < rest.len) : (i += 1) {
                const a = rest[i];
                if (std.mem.eql(u8, a, "--")) {
                    user_args_start = i + 1;
                    break;
                } else if ((std.mem.eql(u8, a, "-target") or std.mem.eql(u8, a, "--target")) and i + 1 < rest.len) {
                    i += 1;
                    explicit_target = rest[i];
                    stage3_args.append(alloc, "-target") catch return;
                    stage3_args.append(alloc, rest[i]) catch return;
                } else if (std.mem.startsWith(u8, a, "-target=")) {
                    explicit_target = a["-target=".len..];
                    stage3_args.append(alloc, "-target") catch return;
                    stage3_args.append(alloc, explicit_target.?) catch return;
                } else if (std.mem.startsWith(u8, a, "-femit-bin=")) {
                    explicit_emit_bin = a["-femit-bin=".len..];
                } else if (std.mem.eql(u8, a, "-o") and i + 1 < rest.len) {
                    i += 1;
                    explicit_emit_bin = rest[i];
                } else if (std.mem.startsWith(u8, a, "-o") and a.len > 2 and !std.mem.startsWith(u8, a, "-ofmt")) {
                    explicit_emit_bin = a[2..];
                } else if (std.mem.eql(u8, a, "-O") and i + 1 < rest.len) {
                    explicit_opt = true;
                    stage3_args.append(alloc, a) catch return;
                    i += 1;
                    stage3_args.append(alloc, rest[i]) catch return;
                } else if (std.mem.startsWith(u8, a, "-O") and a.len > 2) {
                    explicit_opt = true;
                    stage3_args.append(alloc, a) catch return;
                } else if (std.mem.eql(u8, a, "--stack") and i + 1 < rest.len) {
                    explicit_stack = true;
                    stage3_args.append(alloc, a) catch return;
                    i += 1;
                    stage3_args.append(alloc, rest[i]) catch return;
                } else if (std.mem.eql(u8, a, "-femit-implib") or
                    std.mem.eql(u8, a, "-fno-emit-implib") or
                    std.mem.startsWith(u8, a, "-femit-implib="))
                {
                    explicit_implib = true;
                    stage3_args.append(alloc, a) catch return;
                } else if (a.len > 0 and a[0] != '-') {
                    if (src_path == null) {
                        src_path = a;
                        const resolved_src = self.resolvePathZ(a, &resolved_src_buf) orelse a;
                        stage3_args.append(alloc, resolved_src) catch return;
                    } else if (std.mem.eql(u8, sub, "run")) {
                        user_args_start = i;
                        break;
                    } else {
                        stage3_args.append(alloc, a) catch return;
                    }
                } else {
                    stage3_args.append(alloc, a) catch return;
                }
            }

            const src_file = src_path orelse {
                out.appendFmt("zig {s}: missing input <file.zig>\n", .{sub});
                self.last_exit_code = 1;
                return;
            };

            const eff_target = explicit_target orelse "wasm32-wasi";
            const is_wasi = std.mem.startsWith(u8, eff_target, "wasm32");
            const is_windows_target = std.mem.indexOf(u8, eff_target, "windows") != null;

            var obuf: [1024]u8 = undefined;
            const eff_out = explicit_emit_bin orelse defaultOutPathForTarget(&obuf, src_file, sub, eff_target);
            var resolved_out_buf: [1024]u8 = undefined;
            const resolved_out = self.resolvePathZ(eff_out, &resolved_out_buf) orelse eff_out;
            ensureParentDirsForPath(resolved_out);

            if (explicit_target == null) {
                stage3_args.append(alloc, "-target") catch return;
                stage3_args.append(alloc, eff_target) catch return;
            }
            if (is_wasi and !explicit_opt) {
                stage3_args.append(alloc, "-OReleaseSmall") catch return;
            }
            if (is_wasi and !explicit_stack) {
                stage3_args.append(alloc, "--stack") catch return;
                stage3_args.append(alloc, "65536") catch return;
            }
            if (is_windows_target and !explicit_implib and std.mem.eql(u8, stage3_sub, "build-exe")) {
                stage3_args.append(alloc, "-fno-emit-implib") catch return;
            }

            var emit_arg_buf: [1100]u8 = undefined;
            const emit_arg = std.fmt.bufPrint(&emit_arg_buf, "-femit-bin={s}", .{resolved_out}) catch resolved_out;
            stage3_args.append(alloc, emit_arg) catch return;

            var captured = std.ArrayListUnmanaged(u8).empty;
            defer captured.deinit(alloc);
            const cap_opt: ?*std.ArrayListUnmanaged(u8) = if (out.stream.write_fn != null) null else &captured;
            const rc = zig_compiler.invokeRealZigCompilerStreaming(
                alloc,
                stage3_args.items,
                env_paths.lib_dir,
                env_paths.cache_dir,
                cap_opt,
                out.stream,
            ) catch |err| {
                out.appendFmt("zig {s}: compiler failed ({s})\n", .{ sub, @errorName(err) });
                self.last_exit_code = 1;
                return;
            };
            if (cap_opt) |cap| {
                if (cap.items.len > 0) out.appendSlice(cap.items);
            }
            if (rc != 0) {
                self.last_exit_code = rc;
                return;
            }
            if (out.stream.isCanceled()) {
                self.last_exit_code = 130;
                return;
            }

            if (std.mem.eql(u8, sub, "run")) {
                if (!is_wasi) {
                    out.appendFmt("Compiled {s} -> {s} ({s}; non-WASI binary cannot be executed in-process)\n", .{
                        src_file, eff_out, eff_target,
                    });
                    return;
                }
                const extra_args = if (user_args_start < rest.len) rest[user_args_start..] else &[_][]const u8{};
                self.runWasmFile(alloc, out, eff_out, "_start", &.{}, extra_args);
                return;
            }

            if (std.mem.eql(u8, sub, "test")) {
                if (!is_wasi) {
                    out.appendFmt("Compiled test binary {s} -> {s} ({s})\n", .{ src_file, eff_out, eff_target });
                    return;
                }
                var outz_buf: [1024]u8 = undefined;
                const oz = self.resolvePathZ(eff_out, &outz_buf) orelse return;
                const wasm_bytes = bundle.readFileAllocZ(alloc, oz.ptr) catch {
                    out.appendFmt("zig test: failed to load '{s}'\n", .{eff_out});
                    self.last_exit_code = 1;
                    return;
                };
                defer alloc.free(wasm_bytes);

                var env_bufs: [8][164]u8 = undefined;
                var env_slices: [8][]const u8 = undefined;
                const envs = self.buildWasiEnvSlices(&env_bufs, &env_slices);
                const wasm_out_opt: ?*std.ArrayListUnmanaged(u8) = if (out.stream.write_fn != null) null else out.buf;
                const exec_res = executeWasmModuleEx(
                    alloc,
                    wasm_bytes,
                    "_start",
                    &.{},
                    &.{eff_out},
                    envs,
                    self.ensureCwd(),
                    out.stream,
                    wasm_out_opt,
                ) catch |err| {
                    if (err == error.Canceled) {
                        self.last_exit_code = 130;
                    } else {
                        out.appendFmt("zig test: trap ({s})\n", .{@errorName(err)});
                        self.last_exit_code = 1;
                    }
                    return;
                };
                self.last_exit_code = exec_res.exit_code;
                return;
            }

            var outz_buf: [1024]u8 = undefined;
            const oz = self.resolvePathZ(eff_out, &outz_buf) orelse return;
            const bin_bytes = bundle.readFileAllocZ(alloc, oz.ptr) catch {
                out.appendFmt("Compiled {s} -> {s} ({s})\n", .{ src_file, eff_out, eff_target });
                return;
            };
            defer alloc.free(bin_bytes);
            out.appendFmt("Compiled {s} -> {s} ({d} bytes, {s})\n", .{
                src_file,
                eff_out,
                bin_bytes.len,
                eff_target,
            });
            return;
        } else if (std.mem.eql(u8, sub, "build")) {
            var action: []const u8 = "";
            var opt_flag: ?[]const u8 = null;
            var ri: usize = 0;
            while (ri < rest.len) : (ri += 1) {
                const a = rest[ri];
                if (std.mem.eql(u8, a, "--summary") and ri + 1 < rest.len) {
                    ri += 1;
                } else if (std.mem.startsWith(u8, a, "--summary=") or
                    std.mem.startsWith(u8, a, "-j") or
                    std.mem.eql(u8, a, "--verbose"))
                {
                    // Ignore desktop-specific build runner flags
                } else if (std.mem.startsWith(u8, a, "-Doptimize=")) {
                    const mode = a["-Doptimize=".len..];
                    if (std.mem.eql(u8, mode, "Debug")) {
                        opt_flag = "-ODebug";
                    } else if (std.mem.eql(u8, mode, "ReleaseSafe")) {
                        opt_flag = "-OReleaseSafe";
                    } else if (std.mem.eql(u8, mode, "ReleaseFast")) {
                        opt_flag = "-OReleaseFast";
                    } else if (std.mem.eql(u8, mode, "ReleaseSmall")) {
                        opt_flag = "-OReleaseSmall";
                    }
                } else if (a.len > 0 and a[0] != '-' and action.len == 0) {
                    action = a;
                }
            }

            var hello_z_buf: [1024]u8 = undefined;
            var main_z_buf: [1024]u8 = undefined;
            var root_main_z_buf: [1024]u8 = undefined;
            const has_hello = if (self.resolvePathZ("src/hello.zig", &hello_z_buf)) |hz| bundle.fileExistsZ(hz.ptr) else false;
            const has_src_main = if (self.resolvePathZ("src/main.zig", &main_z_buf)) |mz| bundle.fileExistsZ(mz.ptr) else false;
            const has_root_main = if (self.resolvePathZ("main.zig", &root_main_z_buf)) |rz| bundle.fileExistsZ(rz.ptr) else false;

            const entry: []const u8 = if (has_hello)
                "src/hello.zig"
            else if (has_src_main)
                "src/main.zig"
            else if (has_root_main)
                "main.zig"
            else blk: {
                if (std.mem.eql(u8, action, "test")) {
                    var root_zig_buf: [1024]u8 = undefined;
                    var lib_zig_buf: [1024]u8 = undefined;
                    if (self.resolvePathZ("src/root.zig", &root_zig_buf)) |rz| {
                        if (bundle.fileExistsZ(rz.ptr)) break :blk "src/root.zig";
                    }
                    if (self.resolvePathZ("src/lib.zig", &lib_zig_buf)) |lz| {
                        if (bundle.fileExistsZ(lz.ptr)) break :blk "src/lib.zig";
                    }
                }
                out.appendSlice("zig build: no src/hello.zig, src/main.zig, or main.zig found\n");
                self.last_exit_code = 1;
                return;
            };

            if (std.mem.eql(u8, action, "test")) {
                if (opt_flag) |of| {
                    self.cmdZig(alloc, out, &.{ "test", entry, of });
                } else {
                    self.cmdZig(alloc, out, &.{ "test", entry });
                }
                return;
            }
            if (std.mem.eql(u8, action, "check")) {
                self.cmdZig(alloc, out, &.{ "ast-check", entry });
                return;
            }

            const bin_out = if (has_hello) "bin/hello.wasm" else "bin/main.wasm";
            const emit_flag = if (has_hello) "-femit-bin=bin/hello.wasm" else "-femit-bin=bin/main.wasm";
            if (opt_flag) |of| {
                self.cmdZig(alloc, out, &.{ "build-exe", entry, emit_flag, of });
            } else {
                self.cmdZig(alloc, out, &.{ "build-exe", entry, emit_flag });
            }
            if (self.last_exit_code != 0 or out.stream.isCanceled()) return;
            if (std.mem.eql(u8, action, "run")) {
                self.runWasmFile(alloc, out, bin_out, "_start", &.{}, &.{bin_out});
            }
            return;
        } else {
            out.appendFmt("zig: unsupported subcommand '{s}' (try 'zig version', 'zig build-exe', 'zig run', 'zig test', 'zig fmt', 'zig ast-check', 'zig env', 'zig targets')\n", .{sub});
            self.last_exit_code = 1;
        }
    }
};

fn getCwdSlice(buf: *[512]u8) []const u8 {
    if (fs_util.getcwd(buf, buf.len)) |p| {
        return std.mem.sliceTo(p, 0);
    }
    return ".";
}

pub const runCommandStreaming = WasmShell.runCommandStreaming;

threadlocal var tls_active_shell: ?*WasmShell = null;

fn shouldRoutePosixSh(line: []const u8) bool {
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (quote == '\'') {
            if (ch == '\'') quote = 0;
            continue;
        }
        if (ch == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (quote == '"') {
            if (ch == '"' ) {
                quote = 0;
            } else if (ch == '$' or ch == '`') {
                return true;
            }
            continue;
        }
        if (ch == '\'' or ch == '"') {
            quote = ch;
            continue;
        }
        if (ch == '|' or ch == '$' or ch == '`' or ch == '<' or ch == '#') return true;
        if (ch == '2' and i + 1 < line.len and line[i + 1] == '>') return true;
        if (ch == '&' and i + 1 < line.len and line[i + 1] == '>') return true;
    }

    // Also route lines invoking POSIX utilities unavailable in the legacy mini-dispatcher
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    if (it.next()) |first| {
        const base = std.fs.path.basename(first);
        const posix_cmds = [_][]const u8{
            "rg",     "grep",   "egrep", "fgrep", "find",    "sed",      "tail",     "nl",
            "sort",   "uniq",   "cut",   "tr",    "tee",     "xargs",    "tar",      "curl",
            "git",    "open",   "xdg-open", "sh", "bash",    "dash",     "zsh",      "chmod",
            "ln",     "stat",   "readlink", "realpath", "dirname", "basename", "which", "command",
            "test",   "[",      "printf", "date",  "sleep",   "seq",      "true",     "false",
            "id",     "rmdir",  "unset", "timeout", "nohup",
        };
        for (posix_cmds) |pc| {
            if (std.mem.eql(u8, base, pc)) return true;
        }
    }
    return false;
}

fn wasmShellFallbackFn(
    cwd: []const u8,
    raw_cmd: []const u8,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    err_out: *std.ArrayListUnmanaged(u8),
    stream: platform.StreamWriter,
) ?i32 {
    _ = stdin_bytes;
    _ = err_out;
    const cmd = std.fs.path.basename(raw_cmd);
    const is_ours = std.mem.eql(u8, cmd, "workspaces") or
        std.mem.eql(u8, cmd, "ws") or
        std.mem.eql(u8, cmd, "zig") or
        std.mem.eql(u8, cmd, "wasm") or
        std.mem.eql(u8, cmd, "wasm-info") or
        std.mem.eql(u8, cmd, "pkg") or
        std.mem.eql(u8, cmd, "codex") or
        std.mem.eql(u8, cmd, "agy") or
        std.mem.eql(u8, cmd, "antigravity") or
        std.mem.eql(u8, cmd, "linux-run") or
        std.mem.eql(u8, cmd, "history") or
        std.mem.eql(u8, cmd, "help") or
        std.mem.eql(u8, cmd, "clear");
    if (!is_ours) return null;

    const alloc = std.heap.c_allocator;
    var tmp_sh = WasmShell{};
    const sh: *WasmShell = tls_active_shell orelse &tmp_sh;
    if (tls_active_shell == null) sh.setCwd(cwd);
    sh.last_exit_code = 0;

    const out_w = CmdOutput{ .alloc = alloc, .buf = out, .stream = stream };
    if (std.mem.eql(u8, cmd, "clear")) {
        if (stream.write_fn != null) stream.write("\x1b[2J\x1b[H");
        return 0;
    } else if (std.mem.eql(u8, cmd, "help")) {
        out_w.appendSlice(
            "Built-ins: pwd, cd, ls [-la], cat, head, tail, wc, nl, sort, uniq, cut, tr, mkdir, touch, rm, cp, mv, echo\n" ++
            "Dev Tools: rg, grep, find, sed, git, curl, tar, xdg-open, | pipes, ||, $(...), $VAR\n" ++
            "Agents/VM: pkg [status|list|install|update|remove], codex [args...], agy [args...], linux-run <elf>\n" ++
            "Workspace: workspaces [list|new <name>|open <name>] (alias: ws)\n" ++
            "Zig Compiler: zig <run|build-exe|test|fmt|ast-check|build|env|version> [file.zig]\n" ++
            "WebAssembly: wasm <file.wasm> [args...], wasm call <file.wasm> <fn> [args...], wasm-info <file.wasm>\n" ++
            "Session: env, export K=V, history, clear, uname, whoami\n",
        );
    } else if (std.mem.eql(u8, cmd, "history")) {
        for (0..sh.history_count) |hi| {
            const hl = sh.history_lens[hi];
            out_w.appendFmt("{d:3}  {s}\n", .{ hi + 1, sh.history[hi][0..hl] });
        }
    } else if (std.mem.eql(u8, cmd, "workspaces") or std.mem.eql(u8, cmd, "ws")) {
        sh.cmdWorkspaces(out_w, argv);
    } else if (std.mem.eql(u8, cmd, "wasm-info")) {
        sh.cmdWasmInfo(alloc, out_w, argv);
    } else if (std.mem.eql(u8, cmd, "wasm")) {
        sh.cmdWasmRun(alloc, out_w, argv);
    } else if (std.mem.eql(u8, cmd, "zig")) {
        sh.cmdZig(alloc, out_w, argv);
    } else if (std.mem.eql(u8, cmd, "pkg")) {
        sh.cmdPkg(out_w, argv);
    } else if (std.mem.eql(u8, cmd, "codex")) {
        sh.cmdAgentCli(alloc, out_w, .codex, argv);
    } else if (std.mem.eql(u8, cmd, "agy") or std.mem.eql(u8, cmd, "antigravity")) {
        sh.cmdAgentCli(alloc, out_w, .agy, argv);
    } else if (std.mem.eql(u8, cmd, "linux-run")) {
        sh.cmdLinuxRun(alloc, out_w, argv);
    }
    return sh.last_exit_code;
}

fn isPathInside(child: []const u8, parent: []const u8) bool {
    if (parent.len == 0) return true;
    const cp = if (child.len > 1 and child[child.len - 1] == '/') child[0 .. child.len - 1] else child;
    const pp = if (parent.len > 1 and parent[parent.len - 1] == '/') parent[0 .. parent.len - 1] else parent;
    if (std.mem.eql(u8, cp, pp)) return true;
    if (std.mem.eql(u8, pp, "/")) return true;
    return cp.len > pp.len and std.mem.startsWith(u8, cp, pp) and cp[pp.len] == '/';
}

fn feedVtBytes(vt: anytype, bytes: []const u8) void {
    if (@TypeOf(vt) == @TypeOf(null) or @TypeOf(vt) == ?*anyopaque) {
        return;
    }
    vt.feedBytes(bytes);
}

fn feedNormalizedText(vt: anytype, text: []const u8) void {
    if (@TypeOf(vt) == @TypeOf(null) or @TypeOf(vt) == ?*anyopaque) {
        return;
    }
    var start: usize = 0;
    for (text, 0..) |ch, idx| {
        if (ch == '\n' and (idx == 0 or text[idx - 1] != '\r')) {
            if (idx > start) vt.feedBytes(text[start..idx]);
            vt.feedBytes("\r\n");
            start = idx + 1;
        }
    }
    if (start < text.len) vt.feedBytes(text[start..]);
}

// ============================================================================
// Unit Tests
// ============================================================================

test "wasm_shell: WASI _start execution on SAMPLE_HELLO_WASM" {
    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(std.testing.allocator);

    const res_default = try executeWasmModule(
        std.testing.allocator,
        SAMPLE_HELLO_WASM,
        "_start",
        &.{},
        &.{"hello.wasm"},
        &.{},
        &out,
    );
    try std.testing.expectEqual(@as(i32, 0), res_default.exit_code);
    try std.testing.expectEqualStrings("Hello, from WebAssembly (WASI) in Lightning!\n", out.items);

    out.clearRetainingCapacity();
    const res_arg = try executeWasmModule(
        std.testing.allocator,
        SAMPLE_HELLO_WASM,
        "_start",
        &.{},
        &.{ "bin/hello.wasm", "Lightning" },
        &.{},
        &out,
    );
    try std.testing.expectEqual(@as(i32, 0), res_arg.exit_code);
    try std.testing.expectEqualStrings("Hello, Lightning from WebAssembly (WASI) in Lightning!\n", out.items);
}

test "wasm_shell: exported function call and WASI _start on SAMPLE_FIB_WASM" {
    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(std.testing.allocator);

    const fib12 = try executeWasmModule(
        std.testing.allocator,
        SAMPLE_FIB_WASM,
        "fib",
        &.{"12"},
        &.{"fib.wasm"},
        &.{},
        &out,
    );
    try std.testing.expectEqual(@as(i32, 144), try fib12.return_val.?.asI32());

    const start_res = try executeWasmModule(
        std.testing.allocator,
        SAMPLE_FIB_WASM,
        "_start",
        &.{},
        &.{"fib.wasm"},
        &.{},
        &out,
    );
    try std.testing.expectEqual(@as(i32, 0), start_res.exit_code);
    try std.testing.expectEqualStrings("fib(10) = 55\n", out.items);
}

test "wasm_shell: interactive shell commands, redirection, workspaces, and wasm run" {
    const MockTerm = struct {
        buf: [4096]u8 = @splat(0),
        len: usize = 0,

        pub fn feedBytes(self: *@This(), data: []const u8) void {
            const avail = self.buf.len - self.len;
            const n = @min(data.len, avail);
            @memcpy(self.buf[self.len .. self.len + n], data[0..n]);
            self.len += n;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };

    var prev_cwd_buf: [512]u8 = undefined;
    const prev_cwd = getCwdSlice(&prev_cwd_buf);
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

    try bundle.writeFileZ("hello.wasm", SAMPLE_HELLO_WASM);

    var vt = MockTerm{};
    var sh = WasmShell{};
    sh.handleInput(&vt, "echo \"hello wasm\" > test.txt\r");
    sh.handleInput(&vt, "cat test.txt\r");
    sh.handleInput(&vt, "mkdir sub && ls\r");
    sh.handleInput(&vt, "workspaces\r");
    sh.handleInput(&vt, "wasm hello.wasm Mobile\r");

    const output = vt.slice();
    try std.testing.expect(std.mem.indexOf(u8, output, "hello wasm") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "sub") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "hello.wasm") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Workspaces root:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Hello, Mobile from WebAssembly (WASI) in Lightning!") != null);
}

test "wasm_shell: embedded zig version, build-exe, run, and test commands" {
    const MockTerm = struct {
        buf: [8192]u8 = @splat(0),
        len: usize = 0,

        pub fn feedBytes(self: *@This(), data: []const u8) void {
            const avail = self.buf.len - self.len;
            const n = @min(data.len, avail);
            @memcpy(self.buf[self.len .. self.len + n], data[0..n]);
            self.len += n;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };

    var prev_cwd_buf: [512]u8 = undefined;
    const prev_cwd = getCwdSlice(&prev_cwd_buf);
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

    const src =
        \\const std = @import("std");
        \\pub export fn triple(x: i32) i32 {
        \\    return x * 3;
        \\}
        \\pub fn main() void {
        \\    std.debug.print("Triple(7) = {d}\n", .{triple(7)});
        \\}
        \\test "triple" {
        \\    try std.testing.expectEqual(21, triple(7));
        \\}
    ;
    try bundle.writeFileZ("app.zig", src);

    var vt = MockTerm{};
    var sh = WasmShell{};
    sh.handleInput(&vt, "zig version\r");
    sh.handleInput(&vt, "zig build-exe app.zig -femit-bin=bin/app.wasm\r");
    sh.handleInput(&vt, "wasm bin/app.wasm\r");
    sh.handleInput(&vt, "zig run app.zig\r");
    sh.handleInput(&vt, "zig test app.zig\r");
    sh.handleInput(&vt, "zig build-exe app.zig -target x86_64-windows-gnu -femit-bin=bin/app.exe\r");

    const output = vt.slice();
    try std.testing.expect(std.mem.indexOf(u8, output, "0.17.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Compiled app.zig -> bin/app.wasm") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Triple(7) = 21") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "All 1 tests passed.") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Compiled app.zig -> bin/app.exe") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "x86_64-windows-gnu") != null);
    try std.testing.expect(bundle.fileExistsZ("bin/app.wasm"));
    try std.testing.expect(bundle.fileExistsZ("bin/app.exe"));
}

test "wasm_shell: async worker streams output, isolates cwd, and replays typeahead" {
    const MockTerm = struct {
        buf: [16384]u8 = @splat(0),
        len: usize = 0,

        pub fn feedBytes(self: *@This(), data: []const u8) void {
            const avail = self.buf.len - self.len;
            const n = @min(data.len, avail);
            @memcpy(self.buf[self.len .. self.len + n], data[0..n]);
            self.len += n;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };

    var host_cwd_buf: [512]u8 = undefined;
    const host_cwd_before = getCwdSlice(&host_cwd_buf);

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var abs_buf: [512]u8 = undefined;
    const abs_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &abs_buf);
    const tmp_path = abs_buf[0..abs_len];

    var sh = WasmShell{};
    defer sh.deinit();
    sh.enableAsync();
    sh.setCwd(tmp_path);

    var vt = MockTerm{};
    // Dispatch an async mkdir + cd + pwd command; handleInput must return immediately without blocking.
    sh.handleInput(&vt, "mkdir -p sub/nested && cd sub/nested && pwd\r");
    // While busy, send typeahead input to run next
    sh.handleInput(&vt, "echo queued_after\r");

    const ts = std.c.timespec{ .sec = 0, .nsec = 2_000_000 };
    var polls: usize = 0;
    while (polls < 500) : (polls += 1) {
        _ = sh.poll(&vt);
        if (!sh.isBusy() and sh.pending_input_len == 0) break;
        _ = std.c.nanosleep(&ts, null);
    }

    try std.testing.expect(!sh.isBusy());
    const output = vt.slice();
    try std.testing.expect(std.mem.indexOf(u8, output, "sub/nested") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "queued_after") != null);

    // Host process getcwd must remain unchanged despite per-shell cd inside the worker
    var host_cwd_after_buf: [512]u8 = undefined;
    const host_cwd_after = getCwdSlice(&host_cwd_after_buf);
    try std.testing.expectEqualStrings(host_cwd_before, host_cwd_after);
}

test "wasm_shell: Ctrl+C cancels long-running WASM loop without deadlock" {
    const MockTerm = struct {
        buf: [4096]u8 = @splat(0),
        len: usize = 0,

        pub fn feedBytes(self: *@This(), data: []const u8) void {
            const avail = self.buf.len - self.len;
            const n = @min(data.len, avail);
            @memcpy(self.buf[self.len .. self.len + n], data[0..n]);
            self.len += n;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };

    const inf_loop_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type 0: () -> ()
        0x03, 0x02, 0x01, 0x00, // func 0 -> type 0
        0x07, 0x0A, 0x01, 0x06, '_', 's', 't', 'a', 'r', 't', 0x00, 0x00, // export "_start"
        0x0A, 0x09, 0x01, 0x07, 0x00, 0x03, 0x40, 0x0C, 0x00, 0x0B, 0x0B, // loop { br 0 }
    };

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var abs_buf: [512]u8 = undefined;
    const abs_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &abs_buf);
    const tmp_path = abs_buf[0..abs_len];

    var loop_path_buf: [1024]u8 = undefined;
    const loop_path_z = try bundle.bufPrintZ(&loop_path_buf, "{s}/loop.wasm", .{tmp_path});
    try bundle.writeFileZ(loop_path_z.ptr, &inf_loop_wasm);

    var sh = WasmShell{};
    defer sh.deinit();
    sh.enableAsync();
    sh.setCwd(tmp_path);

    var vt = MockTerm{};
    sh.handleInput(&vt, "wasm loop.wasm\r");
    try std.testing.expect(sh.isBusy());

    const ts = std.c.timespec{ .sec = 0, .nsec = 5_000_000 };
    _ = std.c.nanosleep(&ts, null);

    // Send Ctrl+C while WASM loop is running
    sh.handleInput(&vt, "\x03");

    var polls: usize = 0;
    while (polls < 500) : (polls += 1) {
        _ = sh.poll(&vt);
        if (!sh.isBusy()) break;
        _ = std.c.nanosleep(&ts, null);
    }

    try std.testing.expect(!sh.isBusy());
    try std.testing.expectEqual(@as(i32, 130), sh.last_exit_code);
    try std.testing.expect(std.mem.indexOf(u8, vt.slice(), "^C") != null);
}

test "wasm_shell: pkg status, uninstalled codex hint, and posix_sh pipelines/git integration" {
    const MockTerm = struct {
        buf: [8192]u8 = @splat(0),
        len: usize = 0,

        pub fn feedBytes(self: *@This(), data: []const u8) void {
            const avail = self.buf.len - self.len;
            const n = @min(data.len, avail);
            @memcpy(self.buf[self.len .. self.len + n], data[0..n]);
            self.len += n;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var abs_buf: [512]u8 = undefined;
    const abs_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &abs_buf);
    const tmp_path = abs_buf[0..abs_len];

    var prev_docs_buf: [512]u8 = undefined;
    const prev_docs_s = bundle.getDocumentsRoot();
    const prev_docs_len = @min(prev_docs_s.len, prev_docs_buf.len);
    @memcpy(prev_docs_buf[0..prev_docs_len], prev_docs_s[0..prev_docs_len]);
    bundle.setDocumentsRoot(tmp_path);
    defer bundle.setDocumentsRoot(prev_docs_buf[0..prev_docs_len]);

    var vt = MockTerm{};
    var sh = WasmShell{};
    defer sh.deinit();
    sh.setCwd(tmp_path);

    sh.handleInput(&vt, "pkg status\r");
    sh.handleInput(&vt, "codex --version\r");
    sh.handleInput(&vt, "printf 'beta\\nalpha\\nbeta\\n' | sort | uniq -c\r");

    const output = vt.slice();
    try std.testing.expect(std.mem.indexOf(u8, output, "Linux rootfs:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "pkg install codex") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "2 beta") != null);

    // Verify runCommandStreaming routes git & pipeline fallback cleanly
    var stream_out = std.ArrayListUnmanaged(u8).empty;
    defer stream_out.deinit(std.testing.allocator);
    const S = struct {
        fn w(ctx: ?*anyopaque, data: []const u8) void {
            const list: *std.ArrayListUnmanaged(u8) = @ptrCast(@alignCast(ctx.?));
            list.appendSlice(std.testing.allocator, data) catch {};
        }
    };
    const rc = runCommandStreaming(".", "git rev-parse --is-inside-work-tree && workspaces | head -n 1", .{
        .ctx = &stream_out,
        .write_fn = &S.w,
    });
    try std.testing.expectEqual(@as(i32, 0), rc);
    try std.testing.expect(std.mem.indexOf(u8, stream_out.items, "true") != null);
}

test "wasm_shell: shouldInjectCodexNoDaemon standalone vs subcommands" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var abs_buf: [512]u8 = undefined;
    const abs_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &abs_buf);
    const root_abs = abs_buf[0..abs_len];

    var exe_buf: [512:0]u8 = @splat(0);
    const exe_z = fs_util.resolvePathInDirZ(root_abs, "bin/codex", &exe_buf).?;

    // Standalone installs (no codex-package.json) inject --no-daemon for TUI invocations
    try std.testing.expect(WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{}));
    try std.testing.expect(WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{"resume"}));
    try std.testing.expect(WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{"fork"}));
    try std.testing.expect(WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{ "-m", "o3", "explain main.zig" }));
    try std.testing.expect(WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{ "-m", "exec", "prompt matching subcommand name" }));
    try std.testing.expect(WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{ "--", "exec" }));

    // Explicit opt-outs, help/version, and non-TUI subcommands do not inject --no-daemon
    try std.testing.expect(!WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{"--no-daemon"}));
    try std.testing.expect(!WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{ "--remote", "ws://127.0.0.1:4500" }));
    try std.testing.expect(!WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{"--remote=ws://127.0.0.1:4500"}));
    try std.testing.expect(!WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{"--help"}));
    try std.testing.expect(!WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{"-V"}));
    try std.testing.expect(!WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{ "exec", "hi" }));
    try std.testing.expect(!WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{"login"}));
    try std.testing.expect(!WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{ "app-server", "--stdio" }));
    try std.testing.expect(!WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{ "mcp", "list" }));

    // Packaged distributions containing <pkg_root>/codex-package.json never inject --no-daemon
    var pkg_buf: [512:0]u8 = @splat(0);
    const pkg_z = fs_util.resolvePathInDirZ(root_abs, "codex-package.json", &pkg_buf).?;
    try std.testing.expect(fs_util.writeRawFileZ(pkg_z.ptr, "{}"));
    try std.testing.expect(!WasmShell.shouldInjectCodexNoDaemon(exe_z, &.{}));
}

test "wasm_shell: processByte readline Ctrl+B/F/K/W/D and shouldInjectAgyMobileSettings" {
    const MockVt = struct {
        out: [256]u8 = @splat(0),
        len: usize = 0,
        pub fn feedBytes(self: *@This(), bytes: []const u8) void {
            const avail = self.out.len - self.len;
            const n = @min(bytes.len, avail);
            if (n > 0) @memcpy(self.out[self.len .. self.len + n], bytes[0..n]);
            self.len += n;
        }
    };

    var sh = WasmShell{};
    var vt = MockVt{};

    for ("hello world") |ch| sh.processByte(&vt, ch);
    try std.testing.expectEqualStrings("hello world", sh.line_buf[0..sh.line_len]);
    try std.testing.expectEqual(@as(usize, 11), sh.line_cursor);

    // Ctrl+B moves back 1 char; Ctrl+F moves forward 1 char; move back 5 chars before "world"
    sh.processByte(&vt, 0x02);
    try std.testing.expectEqual(@as(usize, 10), sh.line_cursor);
    sh.processByte(&vt, 0x06);
    try std.testing.expectEqual(@as(usize, 11), sh.line_cursor);
    for (0..5) |_| sh.processByte(&vt, 0x02);
    try std.testing.expectEqual(@as(usize, 6), sh.line_cursor);

    // Ctrl+K kills from cursor to end of line ("world")
    sh.processByte(&vt, 0x0B);
    try std.testing.expectEqualStrings("hello ", sh.line_buf[0..sh.line_len]);
    try std.testing.expectEqual(@as(usize, 6), sh.line_cursor);

    // Ctrl+W deletes previous word ("hello ")
    sh.processByte(&vt, 0x17);
    try std.testing.expectEqual(@as(usize, 0), sh.line_len);
    try std.testing.expectEqual(@as(usize, 0), sh.line_cursor);

    // Ctrl+D on non-empty buffer deletes char under cursor; on empty buffer logs out/exits
    for ("abc") |ch| sh.processByte(&vt, ch);
    sh.processByte(&vt, 0x01); // Ctrl+A to index 0
    sh.processByte(&vt, 0x04); // Ctrl+D deletes 'a'
    try std.testing.expectEqualStrings("bc", sh.line_buf[0..sh.line_len]);

    try std.testing.expect(WasmShell.shouldInjectAgyMobileSettings(&.{}));
    try std.testing.expect(WasmShell.shouldInjectAgyMobileSettings(&.{ "-p", "hello" }));
    try std.testing.expect(!WasmShell.shouldInjectAgyMobileSettings(&.{"--help"}));
    try std.testing.expect(!WasmShell.shouldInjectAgyMobileSettings(&.{"--version"}));
    try std.testing.expect(!WasmShell.shouldInjectAgyMobileSettings(&.{ "--settings", "{}" }));
    try std.testing.expect(!WasmShell.shouldInjectAgyMobileSettings(&.{"--settings={}"}));
    try std.testing.expect(!WasmShell.shouldInjectAgyMobileSettings(&.{ "mcp", "list" }));
}
