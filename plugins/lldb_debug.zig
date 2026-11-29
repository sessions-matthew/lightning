//! Native Zig `.dylib` Editor Plugin: Unified Local LLDB & Embedded Hardware Debugger (`plugins/lldb_debug.zig`).
//!
//! Features:
//!   - `.vscode/launch.json` (JSONC) & `.vscode/tasks.json` loading with `${workspaceFolder}` expansion
//!     plus automatic workspace binary discovery (`zig-out/bin/*`, `target/debug/*`, `build/*`, `bin/*`).
//!   - Target Configuration Dropdown with Quick Launch Templates (Local LLDB, Attach PID,
//!     OpenOCD SWD, J-Link, Probe-RS, QEMU Bare-Metal, Remote gdbserver).
//!   - Non-blocking subprocess execution (`lldb`, `gdb`, `arm-none-eabi-gdb`, `riscv64-unknown-elf-gdb`,
//!     `gdb-multiarch`, `openocd`, `JLinkGDBServerCLExe`, `probe-rs`, `pyocd`, `st-util`, `qemu-system-*`)
//!     using workspace-rooted `chdir` on fork and `debug_protocol.LineRingReader`.
//!   - Rich Sidebar: Threads, Call Stack (24 frames), Variables (+W), Watch (Hex/Dec),
//!     Registers (All/Sys + decoded architectural flags), Peripherals (CMSIS-SVD tree + MMIO reads),
//!     and Breakpoints (On/Off + remove + clear).
//!   - Full-Width Bottom Panel (`Debug Console`): Minimal REPL & output stream (virtualized 128-line ring,
//!     32-entry command history, Tab completion, Readline editing shortcuts, and clear control), plus
//!     dedicated editor special buffers for Memory Hex, Disassembly, and SVD/RTOS views.

const std = @import("std");
const builtin = @import("builtin");
const sdk = @import("plugin_sdk");
const protocol = @import("debug_protocol.zig");
const svd = @import("debug_svd.zig");

const is_windows = (builtin.os.tag == .windows);
const is_wasm = builtin.cpu.arch.isWasm();

pub const MaxTasks: usize = 24;
pub const MaxWatches: usize = 8;
pub const MaxConsoleLines: usize = 128;
pub const MaxReplHistory: usize = 32;

const posix_ipc = struct {
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn fork() c_int;
    extern "c" fn setpgid(pid: c_int, pgid: c_int) c_int;
    extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
};

const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;
const O_NONBLOCK: c_int = if (builtin.os.tag == .linux) 0x0800 else 0x0004;
const WNOHANG: c_int = 1;

pub const DemoKind = enum(u8) {
    none = 0,
    local = 1,
    embedded = 2,
};

const OutputSection = enum(u8) {
    general = 0,
    threads = 1,
    backtrace = 2,
    args = 3,
    locals = 4,
    registers = 5,
    disasm = 6,
    memory = 7,
    svd_read = 8,
    globals = 9,
    watch = 10,
};

pub const TaskSpec = struct {
    label: protocol.FixedString(48) = .{},
    command: protocol.FixedString(128) = .{},
    group: protocol.FixedString(16) = .{},
};

pub const WatchFormat = enum(u8) {
    hex = 0,
    dec = 1,
    bin = 2,

    pub fn label(self: WatchFormat) []const u8 {
        return switch (self) {
            .hex => "hex",
            .dec => "dec",
            .bin => "bin",
        };
    }

    pub fn next(self: WatchFormat) WatchFormat {
        return switch (self) {
            .hex => .dec,
            .dec => .bin,
            .bin => .hex,
        };
    }
};

pub const WatchEntry = struct {
    expr: protocol.FixedString(48) = .{},
    value: protocol.FixedString(64) = .{},
    prev_value: protocol.FixedString(64) = .{},
    format: WatchFormat = .hex,
    changed: bool = false,
};

const PendingOpKind = enum(u8) {
    none = 0,
    run_command = 1,
    select_config = 2,
    apply_template = 3,
    open_launch_json = 4,
    reload_targets = 5,
    select_thread = 7,
    select_frame = 8,
    add_watch = 9,
    remove_watch = 10,
    toggle_watch_fmt = 11,
    toggle_reg_sys = 12,
    clear_console = 14,
    exec_repl = 15,
    mem_read = 16,
    mem_step = 17,
    toggle_svd_reg = 18,
    read_svd_reg = 19,
    refresh_svd_all = 20,
    load_svd_cycle = 21,
    toggle_bp_enabled = 22,
    remove_bp = 23,
    clear_bps = 24,
    jump_bp = 25,
    start_or_continue = 26,
    toggle_bottom_panel = 27,
    cycle_watch_fmt = 28,
    toggle_thread_picker = 29,
    set_disasm_reg_tab = 30,
    refresh_rtos = 31,
};

const DisasmRegTab = enum(u8) {
    changed = 0,
    gpr = 1,
    svd = 2,
};

const CoreState = struct {
    initialized: bool = false,
    has_store: bool = false,

    // Host toolchain availability
    lldb_installed: bool = false,
    gdb_installed: bool = false,
    arm_gdb_installed: bool = false,
    riscv_gdb_installed: bool = false,
    gdb_multiarch_installed: bool = false,
    openocd_installed: bool = false,
    jlink_installed: bool = false,
    probe_rs_installed: bool = false,
    pyocd_installed: bool = false,
    stlink_installed: bool = false,
    qemu_arm_installed: bool = false,
    qemu_riscv_installed: bool = false,

    // Session lifecycle
    session_active: bool = false,
    session_paused: bool = false,
    is_gdb_mode: bool = false,
    demo_mode: DemoKind = .none,
    active_session_config: u8 = 0,

    // Deferred UI state (guarantees Pass.input == Pass.paint layout determinism)
    dropdown_open: bool = false,
    next_dropdown_open: bool = false,
    pending_dropdown: bool = false,

    want_console_tab_frames: u8 = 0,
    bottom_panel_seen: bool = false,

    disasm_reg_tab: DisasmRegTab = .changed,
    pending_reg_tab: DisasmRegTab = .changed,
    reg_sys_only: bool = false,
    watch_hex_mode: bool = true,
    svd_preset_cursor: u8 = 0,

    // Collapsible sections (runtime-only sections auto-collapse when idle)
    sec_threads: bool = false,
    sec_call_stack: bool = false,
    sec_variables: bool = false,
    sec_watch: bool = true,
    sec_registers: bool = false,
    sec_peripherals: bool = false,
    sec_breakpoints: bool = true,
    prev_session_active: bool = false,
    prev_session_paused: bool = false,
    thread_picker_open: bool = false,
    auto_opened_multi_threads: bool = false,

    // Architecture & active location
    arch: protocol.ArchKind = .aarch64,
    status_flags_reg: u64 = 0,
    has_status_flags: bool = false,
    reg_pc: u64 = 0x0000_0001_0000_3A40,
    reg_sp: u64 = 0x0000_0001_6FDF_E8C0,
    reg_fp: u64 = 0x0000_0001_6FDF_E910,
    reg_lr: u64 = 0x0000_0001_0000_39F8,
    reg_x0: u64 = 0x0000_0000_0000_0001,

    selected_thread: u8 = 0,
    selected_frame: u8 = 0,
    step_counter: u32 = 0,
    current_line: u32 = 1,
    active_file: protocol.FixedString(160) = .{},
    stop_reason: protocol.FixedString(48) = .{},
    last_status: protocol.FixedString(128) = .{},

    // Non-blocking child debugger pipes
    stdin_fd: c_int = -1,
    stdout_fd: c_int = -1,
    child_pid: c_int = -1,
    pending_bp_resume: bool = false,
    last_bp_hash: u64 = 0,
    freertos_detected: enum(u8) { unknown = 0, yes = 1, no = 2 } = .unknown,

    // Workspace & config reload tracking
    workspace_root: protocol.FixedString(256) = .{},
    session_cwd: protocol.FixedString(192) = .{},
    workspace_hash: u64 = 0,
    launch_mtime: f64 = 0,
    tasks_mtime: f64 = 0,
    last_config_poll_ms: i64 = 0,

    // Interactive text buffers
    watch_input: protocol.FixedString(48) = .{},
    repl_input: protocol.FixedString(192) = .{},
    mem_addr_input: protocol.FixedString(48) = .{},

    watches: [MaxWatches]WatchEntry = @splat(.{}),
    watch_count: u8 = 0,

    // Deferred action queue for Pass.input -> Pass.paint safety
    pending_op: PendingOpKind = .none,
    pending_idx: usize = 0,
    pending_delta: i64 = 0,
    pending_bool: bool = false,
    pending_profile: protocol.TargetProfile = .local_lldb,
    pending_str: protocol.FixedString(192) = .{},

    // Heap fallback bundle ONLY used when host `platform_ctx == null` (legacy single-slot fallback tests)
    fallback_bundle: ?*FallbackBundle = null,

    pub fn isSubprocessRunning(self: *const CoreState) bool {
        if (comptime (is_windows or is_wasm)) return false;
        return self.stdin_fd >= 0 and self.stdout_fd >= 0 and self.child_pid > 0;
    }

    pub fn interruptSubprocess(self: *CoreState) void {
        if (comptime (is_windows or is_wasm)) return;
        if (self.child_pid > 0) {
            _ = std.c.kill(self.child_pid, std.posix.SIG.INT);
            _ = std.c.kill(-self.child_pid, std.posix.SIG.INT);
        }
    }

    pub fn sendDebuggerCommand(self: *CoreState, cmd: []const u8) void {
        if (comptime (is_windows or is_wasm)) return;
        if (self.stdin_fd < 0 or cmd.len == 0) return;
        _ = std.c.write(self.stdin_fd, cmd.ptr, cmd.len);
        if (cmd[cmd.len - 1] != '\n') {
            _ = std.c.write(self.stdin_fd, "\n", 1);
        }
    }

    pub fn stopSubprocess(self: *CoreState) void {
        if (comptime (is_windows or is_wasm)) {
            self.stdin_fd = -1;
            self.stdout_fd = -1;
            self.child_pid = -1;
            self.is_gdb_mode = false;
            return;
        }
        if (self.child_pid > 0 and self.is_gdb_mode) {
            _ = std.c.kill(self.child_pid, std.posix.SIG.INT);
            _ = std.c.kill(-self.child_pid, std.posix.SIG.INT);
        }
        if (self.stdin_fd >= 0) {
            if (self.is_gdb_mode) {
                _ = std.c.write(self.stdin_fd, "\nquit\n", 6);
            } else {
                _ = std.c.write(self.stdin_fd, "\nprocess kill\nquit\n", 19);
            }
            _ = std.c.close(self.stdin_fd);
            self.stdin_fd = -1;
        }
        if (self.stdout_fd >= 0) {
            _ = std.c.close(self.stdout_fd);
            self.stdout_fd = -1;
        }
        if (self.child_pid > 0) {
            _ = std.c.kill(-self.child_pid, std.posix.SIG.TERM);
            _ = std.c.kill(self.child_pid, std.posix.SIG.TERM);
            const rc = std.c.waitpid(self.child_pid, null, WNOHANG);
            if (rc == 0) {
                _ = std.c.kill(-self.child_pid, std.posix.SIG.KILL);
                _ = std.c.kill(self.child_pid, std.posix.SIG.KILL);
                _ = std.c.waitpid(self.child_pid, null, 0);
            }
            self.child_pid = -1;
        }
        self.is_gdb_mode = false;
    }

    fn spawnWithPipe(self: *CoreState, ws_dir: []const u8, use_shell: bool, cmd_or_bin: []const u8, extra_arg: ?[]const u8, is_gdb: bool) bool {
        self.stopSubprocess();
        if (comptime (is_windows or is_wasm)) return false;
        if (cmd_or_bin.len == 0 or cmd_or_bin.len >= 2047) return false;

        var cmd_z: [2048:0]u8 = @splat(0);
        @memcpy(cmd_z[0..cmd_or_bin.len], cmd_or_bin);
        cmd_z[cmd_or_bin.len] = 0;

        var arg_z: [512:0]u8 = @splat(0);
        var has_arg = false;
        if (extra_arg) |ea| {
            if (ea.len > 0 and ea.len < arg_z.len) {
                @memcpy(arg_z[0..ea.len], ea);
                arg_z[ea.len] = 0;
                has_arg = true;
            }
        }

        var dir_z: [512:0]u8 = @splat(0);
        var has_dir = false;
        const clean_dir = std.mem.trimEnd(u8, ws_dir, "/\\");
        if (clean_dir.len > 0 and !std.mem.eql(u8, clean_dir, ".") and clean_dir.len < dir_z.len) {
            @memcpy(dir_z[0..clean_dir.len], clean_dir);
            dir_z[clean_dir.len] = 0;
            has_dir = true;
        }

        var in_pipe: [2]c_int = .{ -1, -1 };
        var out_pipe: [2]c_int = .{ -1, -1 };
        if (posix_ipc.pipe(&in_pipe) != 0) return false;
        if (posix_ipc.pipe(&out_pipe) != 0) {
            _ = std.c.close(in_pipe[0]);
            _ = std.c.close(in_pipe[1]);
            return false;
        }

        const pid = posix_ipc.fork();
        if (pid < 0) {
            _ = std.c.close(in_pipe[0]);
            _ = std.c.close(in_pipe[1]);
            _ = std.c.close(out_pipe[0]);
            _ = std.c.close(out_pipe[1]);
            return false;
        }

        if (pid == 0) {
            _ = posix_ipc.setpgid(0, 0);
            if (has_dir) {
                _ = sdk.fs_util.chdir(&dir_z);
            }
            _ = std.c.close(in_pipe[1]);
            _ = std.c.close(out_pipe[0]);
            _ = posix_ipc.dup2(in_pipe[0], 0);
            _ = posix_ipc.dup2(out_pipe[1], 1);
            _ = posix_ipc.dup2(out_pipe[1], 2);
            _ = std.c.close(in_pipe[0]);
            _ = std.c.close(out_pipe[1]);

            if (use_shell) {
                const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", &cmd_z, null };
                _ = posix_ipc.execvp("/bin/sh", &argv);
            } else if (has_arg) {
                const argv = [_:null]?[*:0]const u8{ &cmd_z, "--no-lldbinit", &arg_z, null };
                _ = posix_ipc.execvp(&cmd_z, &argv);
            } else {
                const argv = [_:null]?[*:0]const u8{ &cmd_z, "--no-lldbinit", null };
                _ = posix_ipc.execvp(&cmd_z, &argv);
            }
            std.c._exit(127);
        }

        _ = std.c.close(in_pipe[0]);
        _ = std.c.close(out_pipe[1]);
        const fl = std.c.fcntl(out_pipe[0], F_GETFL, @as(c_int, 0));
        if (fl >= 0) {
            _ = std.c.fcntl(out_pipe[0], F_SETFL, fl | O_NONBLOCK);
        }

        self.stdin_fd = in_pipe[1];
        self.stdout_fd = out_pipe[0];
        self.child_pid = pid;
        self.is_gdb_mode = is_gdb;
        return true;
    }

    pub fn spawnShellDebuggerProcess(self: *CoreState, ws_dir: []const u8, shell_cmd: []const u8, is_gdb: bool) bool {
        return self.spawnWithPipe(ws_dir, true, shell_cmd, null, is_gdb);
    }

    pub fn spawnLldbProcess(self: *CoreState, ws_dir: []const u8, program_path: ?[]const u8) bool {
        if (!self.lldb_installed) return false;
        const ok = self.spawnWithPipe(ws_dir, false, "lldb", program_path, false);
        if (ok) {
            self.sendDebuggerCommand("settings set auto-confirm true");
        }
        return ok;
    }
};

const TargetsState = struct {
    catalog: protocol.LaunchCatalog = .{},
    tasks: [MaxTasks]TaskSpec = @splat(.{}),
    task_count: u8 = 0,

    pub fn findTaskCommand(self: *const TargetsState, task_label: []const u8) ?[]const u8 {
        if (task_label.len == 0) return null;
        for (self.tasks[0..@min(@as(usize, self.task_count), MaxTasks)]) |*t| {
            if (t.label.eql(task_label)) return t.command.slice();
        }
        return null;
    }
};

const MaxRtosTasks: usize = 24;

const RtosTaskItem = struct {
    name: protocol.FixedString(32) = .{},
    state: protocol.FixedString(16) = .{},
    priority: protocol.FixedString(12) = .{},
    tcb_addr: protocol.FixedString(20) = .{},
    stack_top: protocol.FixedString(20) = .{},
    stack_base: protocol.FixedString(20) = .{},
};

const RtosStats = struct {
    tick_count: protocol.FixedString(24) = .{},
    num_tasks: protocol.FixedString(16) = .{},
    scheduler_state: protocol.FixedString(24) = .{},
    yield_pended: protocol.FixedString(12) = .{},
    top_ready_prio: protocol.FixedString(16) = .{},
    free_heap: protocol.FixedString(24) = .{},
    min_free_heap: protocol.FixedString(24) = .{},
    heap_total: protocol.FixedString(24) = .{},
    current_task: protocol.FixedString(32) = .{},
    tasks: [MaxRtosTasks]RtosTaskItem = @splat(.{}),
    task_count: u8 = 0,

    pub fn clear(self: *RtosStats) void {
        self.tick_count.clear();
        self.num_tasks.clear();
        self.scheduler_state.clear();
        self.yield_pended.clear();
        self.top_ready_prio.clear();
        self.free_heap.clear();
        self.min_free_heap.clear();
        self.heap_total.clear();
        self.current_task.clear();
        self.task_count = 0;
    }
};

const SessionState = struct {
    threads: [protocol.MaxThreads]protocol.ThreadItem = @splat(.{}),
    thread_count: u8 = 0,

    frames: [protocol.MaxFrames]protocol.FrameItem = @splat(.{}),
    frame_count: u8 = 0,

    vars: [protocol.MaxVars]protocol.VarItem = @splat(.{}),
    var_count: u8 = 0,

    regs: [protocol.MaxRegs]protocol.RegItem = @splat(.{}),
    reg_count: u8 = 0,

    disasm: [protocol.MaxDisasm]protocol.DisasmItem = @splat(.{}),
    disasm_count: u8 = 0,

    memory: protocol.MemoryDump = .{},
    rtos: RtosStats = .{},

    // Staging snapshots across stop/inspection refreshes
    batch_reset_threads: bool = false,
    batch_reset_frames: bool = false,
    batch_reset_vars: bool = false,
    batch_reset_disasm: bool = false,

    // Multiline GDB `{ ... }` variable accumulation & non-blocking hover query state
    pending_var: protocol.VarItem = .{},
    pending_var_brace_depth: i32 = 0,
    pending_var_is_arg: bool = false,
    pending_var_is_global: bool = false,
    hover_expr: protocol.FixedString(64) = .{},
    hover_type: protocol.FixedString(64) = .{},
    hover_val: protocol.FixedString(160) = .{},

    pub fn clearAll(self: *SessionState) void {
        self.thread_count = 0;
        self.frame_count = 0;
        self.var_count = 0;
        self.reg_count = 0;
        self.disasm_count = 0;
        self.memory.clear();
        self.rtos.clear();
        self.batch_reset_threads = false;
        self.batch_reset_frames = false;
        self.batch_reset_vars = false;
        self.batch_reset_disasm = false;
        self.pending_var_brace_depth = 0;
        self.hover_expr.clear();
        self.hover_type.clear();
        self.hover_val.clear();
    }
};

const ConsoleState = struct {
    lines: [MaxConsoleLines]protocol.FixedString(160) = @splat(.{}),
    repeat_counts: [MaxConsoleLines]u16 = @splat(1),
    head: u16 = 0,
    count: u16 = 0,

    history: [MaxReplHistory]protocol.FixedString(192) = @splat(.{}),
    history_count: u8 = 0,
    history_browse: i16 = -1,
    history_draft: protocol.FixedString(192) = .{},

    line_ring: protocol.DefaultLineRingReader = .{},
    parse_section: OutputSection = .general,
    pending_inspect_refresh: bool = false,

    pub fn clearLines(self: *ConsoleState) void {
        self.head = 0;
        self.count = 0;
    }

    pub fn pushHistory(self: *ConsoleState, raw_cmd: []const u8) void {
        const cmd = std.mem.trim(u8, raw_cmd, " \t\r\n");
        if (cmd.len == 0) return;
        self.history_browse = -1;
        self.history_draft.clear();
        if (self.history_count > 0 and self.history[self.history_count - 1].eql(cmd)) return;

        if (self.history_count < MaxReplHistory) {
            self.history[self.history_count].set(cmd);
            self.history_count += 1;
        } else {
            for (0..MaxReplHistory - 1) |i| {
                self.history[i] = self.history[i + 1];
            }
            self.history[MaxReplHistory - 1].set(cmd);
        }
    }

    pub fn browseHistoryUp(self: *ConsoleState, input: *protocol.FixedString(192)) bool {
        if (self.history_count == 0) return false;
        if (self.history_browse < 0) {
            self.history_draft.set(input.slice());
            self.history_browse = 0;
        } else if (self.history_browse + 1 < @as(i16, @intCast(self.history_count))) {
            self.history_browse += 1;
        } else {
            return false;
        }
        const idx: usize = @as(usize, self.history_count) - 1 - @as(usize, @intCast(self.history_browse));
        input.set(self.history[idx].slice());
        return true;
    }

    pub fn browseHistoryDown(self: *ConsoleState, input: *protocol.FixedString(192)) bool {
        if (self.history_browse < 0) return false;
        if (self.history_browse == 0) {
            self.history_browse = -1;
            input.set(self.history_draft.slice());
            return true;
        }
        self.history_browse -= 1;
        const idx: usize = @as(usize, self.history_count) - 1 - @as(usize, @intCast(self.history_browse));
        input.set(self.history[idx].slice());
        return true;
    }

    pub fn pushLine(self: *ConsoleState, raw: []const u8) void {
        const trimmed = std.mem.trim(u8, raw, "\r\n");
        if (trimmed.len == 0) return;

        // Coalesce consecutive identical log/status lines into a single line with (×N)
        if (self.count > 0) {
            const last_idx: usize = (@as(usize, self.head) + @as(usize, self.count) - 1) % MaxConsoleLines;
            const cmp_len = @min(trimmed.len, 159);
            if (std.mem.eql(u8, self.lines[last_idx].slice(), trimmed[0..cmp_len])) {
                self.repeat_counts[last_idx] +|= 1;
                return;
            }
        }

        if (self.count < MaxConsoleLines) {
            const idx: usize = (@as(usize, self.head) + @as(usize, self.count)) % MaxConsoleLines;
            self.lines[idx].set(trimmed);
            self.repeat_counts[idx] = 1;
            self.count += 1;
        } else {
            self.lines[self.head].set(trimmed);
            self.repeat_counts[self.head] = 1;
            self.head = @intCast((@as(usize, self.head) + 1) % MaxConsoleLines);
        }
    }

    pub fn lineAt(self: *const ConsoleState, logical_idx: usize) []const u8 {
        if (logical_idx >= self.count) return "";
        const idx: usize = (@as(usize, self.head) + logical_idx) % MaxConsoleLines;
        return self.lines[idx].slice();
    }

    pub fn repeatAt(self: *const ConsoleState, logical_idx: usize) u16 {
        if (logical_idx >= self.count) return 1;
        const idx: usize = (@as(usize, self.head) + logical_idx) % MaxConsoleLines;
        return self.repeat_counts[idx];
    }
};

const SvdState = struct {
    catalog: svd.SvdCatalog = .{},
    loaded_preset: ?svd.SvdPreset = null,
    loaded_path: protocol.FixedString(128) = .{},
};

const FallbackBundle = struct {
    targets: TargetsState = .{},
    session: SessionState = .{},
    console: ConsoleState = .{},
    svd_st: SvdState = .{},
};

const StateBundle = struct {
    st: *CoreState,
    targets: *TargetsState,
    session: *SessionState,
    console: *ConsoleState,
    svd_st: *SvdState,
};

comptime {
    std.debug.assert(@sizeOf(CoreState) <= 8192);
}

fn acquireState(ctx: *sdk.PluginContext) StateBundle {
    const st = ctx.useState(CoreState, "state", .{});
    const has_store = if (st.initialized)
        st.has_store
    else blk: {
        const probe = ctx.useState(CoreState, "state_probe", .{});
        const hs = (@intFromPtr(st) != @intFromPtr(probe));
        st.has_store = hs;
        break :blk hs;
    };

    if (has_store) {
        return .{
            .st = st,
            .targets = ctx.useState(TargetsState, "targets", .{}),
            .session = ctx.useState(SessionState, "session", .{}),
            .console = ctx.useState(ConsoleState, "console", .{}),
            .svd_st = ctx.useState(SvdState, "svd", .{}),
        };
    }

    if (st.fallback_bundle == null) {
        const b = std.heap.c_allocator.create(FallbackBundle) catch @panic("OOM FallbackBundle");
        b.* = .{};
        st.fallback_bundle = b;
    }
    const fb = st.fallback_bundle.?;
    return .{
        .st = st,
        .targets = &fb.targets,
        .session = &fb.session,
        .console = &fb.console,
        .svd_st = &fb.svd_st,
    };
}

// ============================================================================
// Filesystem, Binary Probing, Tasks & Launch Template Helpers
// ============================================================================

fn probeBinary(name: []const u8) bool {
    return sdk.fs_util.hasExecutableInPath(name);
}

fn formatWorkspacePathZ(ws_root: []const u8, rel: []const u8, out_z: *[512:0]u8) ?[*:0]const u8 {
    if (rel.len == 0) return null;
    if (std.fs.path.isAbsolute(rel)) {
        if (rel.len >= out_z.len) return null;
        @memcpy(out_z[0..rel.len], rel);
        out_z[rel.len] = 0;
        return @ptrCast(out_z);
    }
    const clean_root = std.mem.trimEnd(u8, ws_root, "/\\");
    if (clean_root.len == 0 or std.mem.eql(u8, clean_root, ".")) {
        if (rel.len >= out_z.len) return null;
        @memcpy(out_z[0..rel.len], rel);
        out_z[rel.len] = 0;
        return @ptrCast(out_z);
    }
    const s = std.fmt.bufPrint(out_z[0 .. out_z.len - 1], "{s}/{s}", .{ clean_root, rel }) catch return null;
    out_z[s.len] = 0;
    return @ptrCast(out_z);
}

fn readFileIntoBuf(path_z: [*:0]const u8, out_buf: []u8) ?[]const u8 {
    const fp = std.c.fopen(path_z, "rb") orelse return null;
    defer _ = std.c.fclose(fp);
    var total: usize = 0;
    while (total < out_buf.len) {
        const n = std.c.fread(out_buf[total..].ptr, 1, out_buf.len - total, fp);
        if (n == 0) break;
        total += n;
    }
    return out_buf[0..total];
}

fn readFileAlloc(path_z: [*:0]const u8, max_bytes: usize) ?[]u8 {
    const fp = std.c.fopen(path_z, "rb") orelse return null;
    defer _ = std.c.fclose(fp);
    var list = std.ArrayListUnmanaged(u8).empty;
    var chunk: [4096]u8 = undefined;
    while (list.items.len < max_bytes) {
        const want = @min(chunk.len, max_bytes - list.items.len);
        const n = std.c.fread(&chunk, 1, want, fp);
        if (n == 0) break;
        list.appendSlice(std.heap.c_allocator, chunk[0..n]) catch {
            list.deinit(std.heap.c_allocator);
            return null;
        };
    }
    return list.toOwnedSlice(std.heap.c_allocator) catch {
        list.deinit(std.heap.c_allocator);
        return null;
    };
}

fn writeFileBytes(path_z: [*:0]const u8, data: []const u8) bool {
    const fp = std.c.fopen(path_z, "wb") orelse return false;
    defer _ = std.c.fclose(fp);
    const written = std.c.fwrite(data.ptr, 1, data.len, fp);
    return written == data.len;
}

fn parseTasksJson(targets: *TargetsState, raw_json: []const u8) void {
    // Lightweight JSONC object scan matching `.vscode/tasks.json`
    targets.task_count = 0;
    const tasks_pos = std.mem.indexOf(u8, raw_json, "\"tasks\"") orelse return;
    const arr_start = std.mem.indexOfScalarPos(u8, raw_json, tasks_pos + 7, '[') orelse return;
    var i = arr_start + 1;
    while (i < raw_json.len and targets.task_count < MaxTasks) {
        if (raw_json[i] == ']') break;
        if (raw_json[i] == '{') {
            const obj_start = i;
            var depth: usize = 0;
            var in_str = false;
            while (i < raw_json.len) : (i += 1) {
                const c = raw_json[i];
                if (in_str) {
                    if (c == '\\') {
                        i += 1;
                        continue;
                    }
                    if (c == '"') in_str = false;
                } else {
                    if (c == '"') {
                        in_str = true;
                    } else if (c == '{') {
                        depth += 1;
                    } else if (c == '}') {
                        depth -= 1;
                        if (depth == 0) {
                            const obj = raw_json[obj_start .. i + 1];
                            if (extractJsonString(obj, "label")) |lbl| {
                                var t = &targets.tasks[targets.task_count];
                                t.* = .{};
                                t.label.set(lbl);
                                t.command.set(extractJsonString(obj, "command") orelse lbl);
                                t.group.set(extractJsonString(obj, "group") orelse "build");
                                targets.task_count += 1;
                            }
                            i += 1;
                            break;
                        }
                    }
                }
            }
            continue;
        }
        i += 1;
    }
}

fn extractJsonString(obj: []const u8, key: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (pos < obj.len) {
        const q1 = std.mem.indexOfScalarPos(u8, obj, pos, '"') orelse return null;
        const q2 = std.mem.indexOfScalarPos(u8, obj, q1 + 1, '"') orelse return null;
        const k = obj[q1 + 1 .. q2];
        var p = q2 + 1;
        while (p < obj.len and (obj[p] == ' ' or obj[p] == '\t' or obj[p] == '\r' or obj[p] == '\n')) : (p += 1) {}
        if (p < obj.len and obj[p] == ':' and std.mem.eql(u8, k, key)) {
            p += 1;
            while (p < obj.len and (obj[p] == ' ' or obj[p] == '\t' or obj[p] == '\r' or obj[p] == '\n')) : (p += 1) {}
            if (p < obj.len and obj[p] == '"') {
                const vs = p + 1;
                var ve = vs;
                while (ve < obj.len) : (ve += 1) {
                    if (obj[ve] == '\\') {
                        ve += 1;
                        continue;
                    }
                    if (obj[ve] == '"') return obj[vs..ve];
                }
            }
            return null;
        }
        pos = q2 + 1;
    }
    return null;
}

fn extractFirstConfigObjectFromTemplate(tmpl_json: []const u8) ?[]const u8 {
    const cfg_pos = std.mem.indexOf(u8, tmpl_json, "\"configurations\"") orelse return null;
    const arr_pos = std.mem.indexOfScalarPos(u8, tmpl_json, cfg_pos, '[') orelse return null;
    const obj_start = std.mem.indexOfScalarPos(u8, tmpl_json, arr_pos, '{') orelse return null;
    var depth: usize = 0;
    var in_str = false;
    var i = obj_start;
    while (i < tmpl_json.len) : (i += 1) {
        const c = tmpl_json[i];
        if (in_str) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '"') in_str = false;
        } else {
            if (c == '"') {
                in_str = true;
            } else if (c == '{') {
                depth += 1;
            } else if (c == '}') {
                depth -= 1;
                if (depth == 0) return tmpl_json[obj_start .. i + 1];
            }
        }
    }
    return null;
}

fn findConfigurationsArrayClose(src: []const u8) ?struct { close_bracket: usize, has_existing_obj: bool } {
    const cfg_pos = std.mem.indexOf(u8, src, "\"configurations\"") orelse return null;
    const arr_open = std.mem.indexOfScalarPos(u8, src, cfg_pos, '[') orelse return null;
    var i = arr_open + 1;
    var depth: usize = 1;
    var in_str = false;
    var saw_obj = false;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (in_str) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '"') in_str = false;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            if (i + 1 < src.len) i += 1;
            continue;
        }
        if (c == '"') {
            in_str = true;
        } else if (c == '[') {
            depth += 1;
        } else if (c == ']') {
            depth -= 1;
            if (depth == 0) {
                return .{ .close_bracket = i, .has_existing_obj = saw_obj };
            }
        } else if (c == '{') {
            saw_obj = true;
        }
    }
    return null;
}

pub fn applyLaunchTemplate(
    ws_root: []const u8,
    profile: protocol.TargetProfile,
    catalog: *protocol.LaunchCatalog,
    write_disk: bool,
) bool {
    var tmpl_buf: [2048]u8 = undefined;
    const tmpl_json = protocol.generateLaunchTemplateJson(profile, &tmpl_buf);
    if (tmpl_json.len == 0) return false;

    var tmp_cat = protocol.LaunchCatalog{};
    protocol.parseLaunchJsonWithWorkspace(tmpl_json, ws_root, &tmp_cat);
    if (tmp_cat.count == 0) return false;
    const new_cfg = tmp_cat.configs[0];

    // Deduplicate by name or add in-memory
    var existing_idx: ?usize = null;
    for (catalog.slice(), 0..) |*c, idx| {
        if (c.name.eql(new_cfg.name.slice())) {
            existing_idx = idx;
            break;
        }
    }
    if (existing_idx) |idx| {
        catalog.configs[idx] = new_cfg;
        catalog.select(idx);
    } else if (catalog.add(new_cfg)) {
        catalog.select(catalog.count - 1);
    } else {
        catalog.configs[catalog.count - 1] = new_cfg;
        catalog.select(catalog.count - 1);
    }

    if (!write_disk) return false;

    var dir_z: [512:0]u8 = @splat(0);
    if (formatWorkspacePathZ(ws_root, ".vscode", &dir_z)) |dz| {
        _ = sdk.fs_util.mkdir(dz, 0o755);
    }
    var file_z: [512:0]u8 = @splat(0);
    const launch_z = formatWorkspacePathZ(ws_root, ".vscode/launch.json", &file_z) orelse return false;

    var existing_buf: [65536]u8 = undefined;
    if (readFileIntoBuf(launch_z, &existing_buf)) |existing| {
        if (extractFirstConfigObjectFromTemplate(tmpl_json)) |obj_slice| {
            if (findConfigurationsArrayClose(existing)) |loc| {
                var merged = std.ArrayListUnmanaged(u8).empty;
                defer merged.deinit(std.heap.c_allocator);
                const head = std.mem.trimEnd(u8, existing[0..loc.close_bracket], " \t\r\n");
                merged.appendSlice(std.heap.c_allocator, head) catch return false;
                if (loc.has_existing_obj and head.len > 0 and head[head.len - 1] != ',') {
                    merged.append(std.heap.c_allocator, ',') catch return false;
                }
                merged.append(std.heap.c_allocator, '\n') catch return false;
                merged.appendSlice(std.heap.c_allocator, "    ") catch return false;
                merged.appendSlice(std.heap.c_allocator, obj_slice) catch return false;
                merged.append(std.heap.c_allocator, '\n') catch return false;
                merged.appendSlice(std.heap.c_allocator, existing[loc.close_bracket..]) catch return false;
                return writeFileBytes(launch_z, merged.items);
            }
        }
    }

    return writeFileBytes(launch_z, tmpl_json);
}

fn loadSvdForConfig(ws_root: []const u8, cfg: *const protocol.LaunchConfig, svd_st: *SvdState) void {
    const svd_req = cfg.svd_file.slice();
    if (svd_req.len > 0) {
        if (!svd_st.loaded_path.eql(svd_req)) {
            var path_z: [512:0]u8 = @splat(0);
            if (formatWorkspacePathZ(ws_root, svd_req, &path_z)) |pz| {
                if (readFileAlloc(pz, 512 * 1024)) |bytes| {
                    defer std.heap.c_allocator.free(bytes);
                    svd.parseSvdXml(bytes, &svd_st.catalog);
                    if (svd_st.catalog.peripheral_count > 0) {
                        svd_st.loaded_path.set(svd_req);
                        svd_st.loaded_preset = null;
                        return;
                    }
                }
            }
        } else if (svd_st.catalog.peripheral_count > 0) {
            return;
        }
    }

    if (svd.selectPresetForDevice(cfg.device.slice(), svd_req)) |preset| {
        if (svd_st.loaded_preset != preset or svd_st.catalog.peripheral_count == 0) {
            svd.loadPreset(preset, &svd_st.catalog);
            svd_st.loaded_preset = preset;
            svd_st.loaded_path.clear();
        }
        return;
    }

    if (isEmbeddedProfile(cfg.profile)) {
        const default_preset: svd.SvdPreset = if (cfg.profile == .embedded_qemu and
            std.mem.indexOf(u8, cfg.gdb_path.slice(), "riscv") != null)
            .riscv_machine
        else
            .stm32f4_cortex_m;
        if (svd_st.loaded_preset != default_preset or svd_st.catalog.peripheral_count == 0) {
            svd.loadPreset(default_preset, &svd_st.catalog);
            svd_st.loaded_preset = default_preset;
            svd_st.loaded_path.clear();
        }
    }
}

fn reloadConfigsAndDiscover(ctx: *sdk.PluginContext, b: StateBundle, force: bool) void {
    const st = b.st;
    const targets = b.targets;

    const ws_raw = ctx.workspaceRoot();
    const ws_root = if (ws_raw.len > 0) ws_raw else ".";
    const ws_hash = std.hash.Fnv1a_64.hash(ws_root);
    const ws_changed = (ws_hash != st.workspace_hash);
    if (ws_changed) {
        st.workspace_hash = ws_hash;
        st.workspace_root.set(ws_root);
    }

    const now_ms: i64 = sdk.fs_util.monotonicMs();
    if (!force and !ws_changed and st.last_config_poll_ms != 0 and (now_ms - st.last_config_poll_ms) < 2000) {
        return;
    }
    st.last_config_poll_ms = now_ms;

    var launch_z_buf: [512:0]u8 = @splat(0);
    var tasks_z_buf: [512:0]u8 = @splat(0);
    const launch_z = formatWorkspacePathZ(ws_root, ".vscode/launch.json", &launch_z_buf) orelse ".vscode/launch.json";
    const tasks_z = formatWorkspacePathZ(ws_root, ".vscode/tasks.json", &tasks_z_buf) orelse ".vscode/tasks.json";

    const l_mtime = sdk.fs_util.fileMtimeSec(launch_z) orelse 0;
    if (force or ws_changed or l_mtime != st.launch_mtime) {
        st.launch_mtime = l_mtime;
        var prev_name: protocol.FixedString(80) = .{};
        if (targets.catalog.active()) |ac| prev_name = ac.name;

        targets.catalog.clear();
        var raw_buf: [65536]u8 = undefined;
        if (readFileIntoBuf(launch_z, &raw_buf)) |slice| {
            protocol.parseLaunchJsonWithWorkspace(slice, ws_root, &targets.catalog);
        } else if (std.mem.eql(u8, ws_root, ".")) {
            if (readFileIntoBuf("launch.json", &raw_buf)) |slice| {
                protocol.parseLaunchJsonWithWorkspace(slice, ws_root, &targets.catalog);
            }
        }
        protocol.discoverWorkspaceTargets(ws_root, &targets.catalog);

        if (!prev_name.isEmpty()) {
            for (targets.catalog.slice(), 0..) |*c, idx| {
                if (c.name.eql(prev_name.slice())) {
                    targets.catalog.select(idx);
                    break;
                }
            }
        }
        if (targets.catalog.active()) |cfg| {
            if (st.demo_mode == .none) {
                loadSvdForConfig(ws_root, cfg, b.svd_st);
            }
        }
    }

    const t_mtime = sdk.fs_util.fileMtimeSec(tasks_z) orelse 0;
    if (force or ws_changed or t_mtime != st.tasks_mtime) {
        st.tasks_mtime = t_mtime;
        var raw_buf: [65536]u8 = undefined;
        if (readFileIntoBuf(tasks_z, &raw_buf)) |slice| {
            parseTasksJson(targets, slice);
        } else {
            targets.task_count = 0;
        }
    }
}

fn ensureInitialized(ctx: *sdk.PluginContext, b: StateBundle) void {
    const st = b.st;
    if (st.initialized) return;
    st.initialized = true;

    st.lldb_installed = probeBinary("lldb");
    st.gdb_installed = probeBinary("gdb");
    st.arm_gdb_installed = probeBinary("arm-none-eabi-gdb");
    st.riscv_gdb_installed = probeBinary("riscv64-unknown-elf-gdb");
    st.gdb_multiarch_installed = probeBinary("gdb-multiarch");
    st.openocd_installed = probeBinary("openocd");
    st.jlink_installed = probeBinary("JLinkGDBServerCLExe");
    st.probe_rs_installed = probeBinary("probe-rs");
    st.pyocd_installed = probeBinary("pyocd");
    st.stlink_installed = probeBinary("st-util");
    st.qemu_arm_installed = probeBinary("qemu-system-arm");
    st.qemu_riscv_installed = probeBinary("qemu-system-riscv64") or probeBinary("qemu-system-riscv32");

    st.stop_reason.set("ready");
    st.mem_addr_input.set("$sp");

    reloadConfigsAndDiscover(ctx, b, true);
}

// ============================================================================
// Target Profile Metadata & Format Helpers
// ============================================================================

fn isEmbeddedProfile(prof: protocol.TargetProfile) bool {
    return switch (prof) {
        .embedded_openocd,
        .embedded_jlink,
        .embedded_probe_rs,
        .embedded_pyocd,
        .embedded_stlink,
        .embedded_qemu,
        .remote_gdb,
        => true,
        else => false,
    };
}

fn profileShortTag(cfg: *const protocol.LaunchConfig) []const u8 {
    return switch (cfg.profile) {
        .local_lldb => if (cfg.auto_discovered) "auto" else "lldb",
        .local_gdb => if (cfg.auto_discovered) "auto" else "gdb",
        .attach_pid => "attach",
        .remote_gdb => "remote",
        .embedded_openocd => "openocd",
        .embedded_jlink => "jlink",
        .embedded_probe_rs => "probe-rs",
        .embedded_pyocd => "pyocd",
        .embedded_stlink => "stlink",
        .embedded_qemu => "qemu",
    };
}

fn formatProfileBadge(ctx: *sdk.PluginContext, st: *const CoreState, cfg_opt: ?*const protocol.LaunchConfig) []const u8 {
    if (st.demo_mode == .embedded) {
        return "OPENOCD · SWD :3333";
    }
    const cfg = cfg_opt orelse return "LOCAL · LLDB";
    const auto_pfx = if (cfg.auto_discovered) "AUTO · " else "";
    return switch (cfg.profile) {
        .local_lldb => ctx.fmt("{s}LOCAL · LLDB", .{auto_pfx}),
        .local_gdb => ctx.fmt("{s}LOCAL · GDB", .{auto_pfx}),
        .attach_pid => if (!cfg.pid_or_name.isEmpty())
            ctx.fmt("ATTACH · {s}", .{cfg.pid_or_name.slice()})
        else
            "ATTACH · PID",
        .remote_gdb => if (!cfg.gdb_target.isEmpty())
            ctx.fmt("REMOTE · {s}", .{cfg.gdb_target.slice()})
        else
            "REMOTE · GDB",
        .embedded_openocd => blk: {
            const tgt = if (!cfg.gdb_target.isEmpty()) cfg.gdb_target.slice() else ":3333";
            const port = if (std.mem.indexOfScalar(u8, tgt, ':')) |ci| tgt[ci..] else tgt;
            break :blk ctx.fmt("OPENOCD · SWD {s}", .{port});
        },
        .embedded_jlink => ctx.fmt("J-LINK · SWD :2331", .{}),
        .embedded_probe_rs => if (!cfg.device.isEmpty())
            ctx.fmt("PROBE-RS · {s}", .{cfg.device.slice()})
        else
            "PROBE-RS · SWD",
        .embedded_pyocd => "PYOCD · SWD :3333",
        .embedded_stlink => "ST-LINK · :4242",
        .embedded_qemu => if (std.mem.indexOf(u8, cfg.gdb_path.slice(), "riscv") != null)
            "QEMU · RISCV64"
        else
            "QEMU · ARM",
    };
}

fn formatStatusBadge(ctx: *sdk.PluginContext, st: *const CoreState, cfg_opt: ?*const protocol.LaunchConfig) []const u8 {
    if (!st.session_active) {
        if (cfg_opt) |cfg| {
            const prog = std.fs.path.basename(cfg.program.slice());
            if (prog.len > 0) return ctx.fmt("Ready · {s}", .{prog});
        }
        return "Ready";
    }
    if (!st.session_paused) {
        return "Running";
    }
    const is_emb = (st.demo_mode == .embedded) or (cfg_opt != null and isEmbeddedProfile(cfg_opt.?.profile));
    if (is_emb or protocol.is32BitArch(st.arch)) {
        return ctx.fmt("Halted @ 0x{X:0>8}", .{st.reg_pc});
    }
    return ctx.fmt("Paused · Line {d}", .{st.current_line});
}

// ============================================================================
// Subprocess Inspection & Asynchronous Pipe Parsing (`LineRingReader`)
// ============================================================================

fn sendFreeRtosTaskQueries(st: *CoreState) void {
    // Kernel & heap stats (missing symbols safely print "No symbol..." and are ignored)
    const sys_queries = [_]struct { key: []const u8, expr: []const u8 }{
        .{ .key = "tick", .expr = "xTickCount" },
        .{ .key = "tasks", .expr = "uxCurrentNumberOfTasks" },
        .{ .key = "sched", .expr = "xSchedulerRunning" },
        .{ .key = "yield", .expr = "xYieldPending" },
        .{ .key = "top_prio", .expr = "uxTopReadyPriority" },
        .{ .key = "heap", .expr = "xFreeBytesRemaining" },
        .{ .key = "min_heap", .expr = "xMinimumEverFreeBytesRemaining" },
        .{ .key = "heap_total", .expr = "sizeof(ucHeap)" },
    };
    var sq_buf: [160]u8 = undefined;
    for (sys_queries) |sq| {
        if (std.fmt.bufPrint(&sq_buf, "printf \"__DBG_FT_SYS={s}|\"", .{sq.key})) |c1| st.sendDebuggerCommand(c1) else |_| {}
        if (std.fmt.bufPrint(&sq_buf, "output {s}", .{sq.expr})) |c2| st.sendDebuggerCommand(c2) else |_| {}
        st.sendDebuggerCommand("printf \"\\n\"");
    }

    st.sendDebuggerCommand("printf \"__DBG_FT_TASK=running|\"");
    st.sendDebuggerCommand("output pxCurrentTCB->uxPriority");
    st.sendDebuggerCommand("printf \"|\"");
    st.sendDebuggerCommand("output pxCurrentTCB->pcTaskName");
    st.sendDebuggerCommand("printf \"|\"");
    st.sendDebuggerCommand("output pxCurrentTCB");
    st.sendDebuggerCommand("printf \"|\"");
    st.sendDebuggerCommand("output pxCurrentTCB->pxTopOfStack");
    st.sendDebuggerCommand("printf \"|\"");
    st.sendDebuggerCommand("output pxCurrentTCB->pxStack");
    st.sendDebuggerCommand("printf \"\\n\"");

    // Probe ready lists 0..5, delayed list, and suspended list
    const list_exprs = [_]struct { state: []const u8, expr: []const u8 }{
        .{ .state = "ready", .expr = "((TCB_t *)pxReadyTasksLists[0].xListEnd.pxNext->pvOwner)" },
        .{ .state = "ready", .expr = "((TCB_t *)pxReadyTasksLists[1].xListEnd.pxNext->pvOwner)" },
        .{ .state = "ready", .expr = "((TCB_t *)pxReadyTasksLists[2].xListEnd.pxNext->pvOwner)" },
        .{ .state = "ready", .expr = "((TCB_t *)pxReadyTasksLists[3].xListEnd.pxNext->pvOwner)" },
        .{ .state = "ready", .expr = "((TCB_t *)pxReadyTasksLists[4].xListEnd.pxNext->pvOwner)" },
        .{ .state = "ready", .expr = "((TCB_t *)pxReadyTasksLists[5].xListEnd.pxNext->pvOwner)" },
        .{ .state = "delayed", .expr = "((TCB_t *)xDelayedTaskList1.xListEnd.pxNext->pvOwner)" },
        .{ .state = "delayed", .expr = "((TCB_t *)xDelayedTaskList1.xListEnd.pxNext->pxNext->pvOwner)" },
        .{ .state = "suspended", .expr = "((TCB_t *)xSuspendedTaskList.xListEnd.pxNext->pvOwner)" },
    };
    var qbuf: [192]u8 = undefined;
    for (list_exprs) |le| {
        if (std.fmt.bufPrint(&qbuf, "printf \"__DBG_FT_TASK={s}|\"", .{le.state})) |c1| st.sendDebuggerCommand(c1) else |_| {}
        if (std.fmt.bufPrint(&qbuf, "output {s}->uxPriority", .{le.expr})) |c2| st.sendDebuggerCommand(c2) else |_| {}
        st.sendDebuggerCommand("printf \"|\"");
        if (std.fmt.bufPrint(&qbuf, "output {s}->pcTaskName", .{le.expr})) |c3| st.sendDebuggerCommand(c3) else |_| {}
        st.sendDebuggerCommand("printf \"|\"");
        if (std.fmt.bufPrint(&qbuf, "output {s}", .{le.expr})) |c4| st.sendDebuggerCommand(c4) else |_| {}
        st.sendDebuggerCommand("printf \"|\"");
        if (std.fmt.bufPrint(&qbuf, "output {s}->pxTopOfStack", .{le.expr})) |c5| st.sendDebuggerCommand(c5) else |_| {}
        st.sendDebuggerCommand("printf \"|\"");
        if (std.fmt.bufPrint(&qbuf, "output {s}->pxStack", .{le.expr})) |c6| st.sendDebuggerCommand(c6) else |_| {}
        st.sendDebuggerCommand("printf \"\\n\"");
    }
}

fn cleanTaskName(raw: []const u8) []const u8 {
    // Strip quotes and trailing `\000` escapes from GDB `char[16]` output
    var s = std.mem.trim(u8, raw, " \t\r\n\"'");
    if (std.mem.indexOf(u8, s, "\\000")) |z| s = s[0..z];
    if (std.mem.indexOfScalar(u8, s, '"')) |q| s = s[0..q];
    if (std.mem.indexOfScalar(u8, s, '\'')) |sq| s = s[0..sq];
    s = std.mem.trim(u8, s, " \t'");
    if (s.len == 0 or std.mem.eql(u8, s, "\\000")) return "";
    return s;
}

fn upsertRtosTaskThread(session: *SessionState, state_str: []const u8, prio_str: []const u8, task_name: []const u8) void {
    if (task_name.len == 0) return;
    const is_running = std.mem.eql(u8, state_str, "running");
    // If thread 0 is a bare hardware thread (e.g. `main`), replace its name with the running FreeRTOS task
    if (is_running and session.thread_count > 0) {
        session.threads[0].name.set(task_name);
        var pbuf: [24]u8 = undefined;
        session.threads[0].location.set(std.fmt.bufPrint(&pbuf, "prio {s}", .{prio_str}) catch prio_str);
        session.threads[0].state_desc.set("running");
        session.threads[0].selected = true;
        return;
    }
    for (session.threads[0..session.thread_count]) |*th| {
        if (th.name.eql(task_name)) {
            if (!is_running) th.state_desc.set(state_str);
            return;
        }
    }
    if (session.thread_count < protocol.MaxThreads) {
        var th = protocol.ThreadItem{};
        th.id = @intCast(session.thread_count + 1);
        th.name.set(task_name);
        th.state_desc.set(state_str);
        var pbuf: [24]u8 = undefined;
        th.location.set(std.fmt.bufPrint(&pbuf, "prio {s}", .{prio_str}) catch prio_str);
        th.selected = is_running;
        session.threads[session.thread_count] = th;
        session.thread_count += 1;
    }
}

fn trimHexPtrToken(raw: []const u8) []const u8 {
    // Extract `0x...` address from GDB typed pointer output like `(StackType_t *) 0x80012340`
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOf(u8, s, "0x")) |hx| {
        var end = hx + 2;
        while (end < s.len and std.ascii.isHex(s[end])) : (end += 1) {}
        if (end > hx + 2) return s[hx..end];
    }
    return s;
}

fn upsertRtosTaskStat(
    rtos: *RtosStats,
    state_str: []const u8,
    prio_str: []const u8,
    task_name: []const u8,
    tcb_str: []const u8,
    top_str: []const u8,
    base_str: []const u8,
) void {
    if (task_name.len == 0) return;
    if (std.mem.eql(u8, state_str, "running")) {
        rtos.current_task.set(task_name);
    }
    const clean_tcb = trimHexPtrToken(tcb_str);
    const clean_top = trimHexPtrToken(top_str);
    const clean_base = trimHexPtrToken(base_str);

    for (rtos.tasks[0..rtos.task_count]) |*t| {
        if (t.name.eql(task_name)) {
            t.state.set(state_str);
            if (prio_str.len > 0) t.priority.set(prio_str);
            if (clean_tcb.len > 0) t.tcb_addr.set(clean_tcb);
            if (clean_top.len > 0) t.stack_top.set(clean_top);
            if (clean_base.len > 0) t.stack_base.set(clean_base);
            return;
        }
    }
    if (rtos.task_count < MaxRtosTasks) {
        var item = RtosTaskItem{};
        item.name.set(task_name);
        item.state.set(state_str);
        item.priority.set(prio_str);
        item.tcb_addr.set(clean_tcb);
        item.stack_top.set(clean_top);
        item.stack_base.set(clean_base);
        rtos.tasks[rtos.task_count] = item;
        rtos.task_count += 1;
    }
}

fn collectActiveFileGlobalCandidates(text: []const u8, out: *[12]protocol.FixedString(40)) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        if (count >= out.len) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r \t");
        if (line.len < 3) continue;
        // Top-level declarations only (no leading whitespace)
        if (line[0] == ' ' or line[0] == '\t' or line[0] == '/' or line[0] == '#' or line[0] == '*' or line[0] == '{' or line[0] == '}') continue;

        var candidate: []const u8 = "";
        // Zig top-level `var name` / `pub var name`
        if (std.mem.startsWith(u8, line, "pub var ") or std.mem.startsWith(u8, line, "var ")) {
            const rest = if (std.mem.startsWith(u8, line, "pub var ")) line["pub var ".len..] else line["var ".len..];
            var end: usize = 0;
            while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) : (end += 1) {}
            if (end > 0) candidate = rest[0..end];
        } else if (std.mem.indexOfScalar(u8, line, ';') != null) {
            // C/C++ top-level variable declaration: e.g. `volatile uint32_t g_tick = 0;` or `int flag;`
            const semi = std.mem.indexOfScalar(u8, line, ';').?;
            const decl = std.mem.trim(u8, line[0..semi], " \t");
            if (std.mem.startsWith(u8, decl, "typedef ") or std.mem.startsWith(u8, decl, "extern ")) continue;
            const lhs = if (std.mem.indexOfScalar(u8, decl, '=')) |eq| std.mem.trimEnd(u8, decl[0..eq], " \t") else decl;
            // Skip function prototypes/calls
            if (std.mem.indexOfScalar(u8, lhs, '(') != null) continue;
            // Strip array suffix `[...]`
            const no_arr = if (std.mem.indexOfScalar(u8, lhs, '[')) |br| std.mem.trimEnd(u8, lhs[0..br], " \t") else lhs;
            var i: usize = no_arr.len;
            while (i > 0 and (std.ascii.isAlphanumeric(no_arr[i - 1]) or no_arr[i - 1] == '_')) : (i -= 1) {}
            if (i < no_arr.len and !std.ascii.isDigit(no_arr[i])) {
                candidate = no_arr[i..];
            }
        }

        if (candidate.len == 0 or candidate.len >= 40) continue;
        var dup = false;
        for (out[0..count]) |*ex| {
            if (ex.eql(candidate)) {
                dup = true;
                break;
            }
        }
        if (!dup) {
            out[count].set(candidate);
            count += 1;
        }
    }
    return count;
}

fn requestSubprocessInspection(ctx: *sdk.PluginContext, st: *CoreState, session: *SessionState, console: *ConsoleState, svd_st: *SvdState) void {
    if (!st.isSubprocessRunning()) return;
    session.batch_reset_threads = true;
    session.batch_reset_frames = true;
    session.batch_reset_vars = true;
    session.batch_reset_disasm = true;
    session.memory.snapshotPrev();
    console.pending_inspect_refresh = false;

    const mem_expr = if (!st.mem_addr_input.isEmpty()) st.mem_addr_input.slice() else "$sp";

    if (st.is_gdb_mode) {
        st.sendDebuggerCommand("printf \"__DBG_SEC_THREADS__\\n\"");
        st.sendDebuggerCommand("info threads");
        st.sendDebuggerCommand("printf \"__DBG_SEC_BT__\\n\"");
        st.sendDebuggerCommand("bt 24");
        st.sendDebuggerCommand("printf \"__DBG_SEC_ARGS__\\n\"");
        st.sendDebuggerCommand("info args");
        st.sendDebuggerCommand("printf \"__DBG_SEC_LOCALS__\\n\"");
        st.sendDebuggerCommand("info locals");

        // Query top-level globals from the active source buffer
        if (ctx.activeBuffer()) |abuf| {
            var globals: [12]protocol.FixedString(40) = @splat(.{});
            const g_count = collectActiveFileGlobalCandidates(abuf.text, &globals);
            if (g_count > 0) {
                st.sendDebuggerCommand("printf \"__DBG_SEC_GLOBALS__\\n\"");
                for (globals[0..g_count]) |*g| {
                    st.sendDebuggerCommand(ctx.fmt("printf \"__DBG_GV_{s}=\"", .{g.slice()}));
                    st.sendDebuggerCommand(ctx.fmt("output {s}", .{g.slice()}));
                    st.sendDebuggerCommand("printf \"\\n\"");
                }
            }
        }

        // Evaluate live watch expressions in GDB
        if (st.watch_count > 0) {
            st.sendDebuggerCommand("printf \"__DBG_SEC_WATCH__\\n\"");
            for (st.watches[0..st.watch_count], 0..) |*w, wi| {
                if (w.expr.isEmpty()) continue;
                st.sendDebuggerCommand(ctx.fmt("printf \"__DBG_WV_{d}=\"", .{wi}));
                st.sendDebuggerCommand(ctx.fmt("output {s}", .{w.expr.slice()}));
                st.sendDebuggerCommand("printf \"\\n\"");
            }
        }

        if (st.freertos_detected == .unknown) {
            st.sendDebuggerCommand("printf \"__DBG_FT_PROBE=\"");
            st.sendDebuggerCommand("output pxCurrentTCB->pcTaskName");
            st.sendDebuggerCommand("printf \"\\n\"");
        } else if (st.freertos_detected == .yes) {
            sendFreeRtosTaskQueries(st);
        }

        st.sendDebuggerCommand("printf \"__DBG_SEC_REGS__\\n\"");
        st.sendDebuggerCommand("info registers");
        st.sendDebuggerCommand("printf \"__DBG_SEC_DISASM__\\n\"");
        st.sendDebuggerCommand("disassemble /r $pc,+48");
        st.sendDebuggerCommand("printf \"__DBG_SEC_MEM__\\n\"");
        var cmd_buf: [96]u8 = undefined;
        const mem_cmd = std.fmt.bufPrint(&cmd_buf, "x/128xb {s}", .{mem_expr}) catch "x/128xb $sp";
        st.sendDebuggerCommand(mem_cmd);

        if (svd_st.catalog.peripheral_count > 0) {
            st.sendDebuggerCommand("printf \"__DBG_SEC_SVD__\\n\"");
            sendExpandedSvdReads(st, &svd_st.catalog);
        }
        st.sendDebuggerCommand("printf \"__DBG_SEC_END__\\n\"");
    } else {
        st.sendDebuggerCommand("thread list");
        st.sendDebuggerCommand("thread backtrace");
        st.sendDebuggerCommand("frame variable");
        st.sendDebuggerCommand("target variable");
        st.sendDebuggerCommand("register read");
        st.sendDebuggerCommand("disassemble --pc --count 12");
        var cmd_buf: [96]u8 = undefined;
        const mem_cmd = std.fmt.bufPrint(&cmd_buf, "memory read --size 1 --format x --count 128 {s}", .{mem_expr}) catch
            "memory read --size 1 --format x --count 128 $sp";
        st.sendDebuggerCommand(mem_cmd);
    }
}

fn sendExpandedSvdReads(st: *CoreState, cat: *const svd.SvdCatalog) void {
    var sent: usize = 0;
    for (cat.peripheralSlice(), 0..) |*p, p_idx| {
        if (!p.expanded) continue;
        var ri: u16 = 0;
        while (ri < p.reg_count and sent < 12) : (ri += 1) {
            const abs_idx: usize = p.reg_start + ri;
            const addr = cat.registerAbsAddr(abs_idx);
            var buf: [64]u8 = undefined;
            const cmd = if (st.is_gdb_mode)
                std.fmt.bufPrint(&buf, "x/1wx 0x{X:0>8}", .{addr})
            else
                std.fmt.bufPrint(&buf, "memory read -s 4 -f x -c 1 0x{X:0>8}", .{addr});
            if (cmd) |c| {
                st.sendDebuggerCommand(c);
                sent += 1;
            } else |_| {}
        }
        _ = p_idx;
    }
}

fn upsertThread(session: *SessionState, item: protocol.ThreadItem) void {
    if (session.batch_reset_threads) {
        session.thread_count = 0;
        session.batch_reset_threads = false;
    }
    for (session.threads[0..session.thread_count]) |*existing| {
        if (existing.id == item.id) {
            existing.* = item;
            return;
        }
    }
    if (session.thread_count < protocol.MaxThreads) {
        session.threads[session.thread_count] = item;
        session.thread_count += 1;
    }
}

fn upsertFrame(session: *SessionState, fr: protocol.FrameItem) void {
    if (session.batch_reset_frames) {
        session.frame_count = 0;
        session.batch_reset_frames = false;
    }
    const idx: usize = fr.index;
    if (idx < protocol.MaxFrames) {
        // Fill sequentially or at frame index
        for (session.frames[0..session.frame_count]) |*existing| {
            if (existing.index == fr.index) {
                existing.* = fr;
                return;
            }
        }
        if (session.frame_count < protocol.MaxFrames) {
            session.frames[session.frame_count] = fr;
            session.frame_count += 1;
        }
    }
}

fn upsertVar(session: *SessionState, item: protocol.VarItem, is_arg: bool, is_global: bool) void {
    if (session.batch_reset_vars) {
        session.var_count = 0;
        session.batch_reset_vars = false;
    }
    var v = item;
    v.is_arg = is_arg;
    v.is_global = is_global;
    for (session.vars[0..session.var_count]) |*existing| {
        if (existing.name.eql(v.name.slice())) {
            v.changed = !existing.value.eql(v.value.slice());
            existing.* = v;
            return;
        }
    }
    if (session.var_count < protocol.MaxVars) {
        session.vars[session.var_count] = v;
        session.var_count += 1;
    }
}

fn upsertReg(st: *CoreState, session: *SessionState, reg: protocol.RegItem) void {
    if (st.arch == .unknown or st.arch == .aarch64) {
        if (protocol.detectArchFromRegName(reg.name.slice())) |detected| {
            st.arch = detected;
        }
    }
    var lower_buf: [16]u8 = undefined;
    const rn = reg.name.slice();
    const nlen = @min(rn.len, lower_buf.len);
    for (rn[0..nlen], 0..) |ch, i| lower_buf[i] = std.ascii.toLower(ch);
    const lreg = lower_buf[0..nlen];

    if (std.mem.eql(u8, lreg, "pc") or std.mem.eql(u8, lreg, "rip") or std.mem.eql(u8, lreg, "eip")) {
        st.reg_pc = reg.numeric;
    } else if (std.mem.eql(u8, lreg, "sp") or std.mem.eql(u8, lreg, "rsp") or std.mem.eql(u8, lreg, "esp")) {
        st.reg_sp = reg.numeric;
    } else if (std.mem.eql(u8, lreg, "fp") or std.mem.eql(u8, lreg, "x29") or std.mem.eql(u8, lreg, "rbp")) {
        st.reg_fp = reg.numeric;
    } else if (std.mem.eql(u8, lreg, "lr") or std.mem.eql(u8, lreg, "x30") or std.mem.eql(u8, lreg, "ra")) {
        st.reg_lr = reg.numeric;
    } else if (std.mem.eql(u8, lreg, "x0") or std.mem.eql(u8, lreg, "r0") or std.mem.eql(u8, lreg, "rax") or std.mem.eql(u8, lreg, "a0")) {
        st.reg_x0 = reg.numeric;
    } else if (std.mem.eql(u8, lreg, "cpsr") or std.mem.eql(u8, lreg, "xpsr") or std.mem.eql(u8, lreg, "nzcv") or
        std.mem.eql(u8, lreg, "rflags") or std.mem.eql(u8, lreg, "eflags") or std.mem.eql(u8, lreg, "mstatus"))
    {
        st.status_flags_reg = reg.numeric;
        st.has_status_flags = true;
    }

    for (session.regs[0..session.reg_count]) |*existing| {
        if (existing.name.eql(reg.name.slice())) {
            var updated = reg;
            updated.prev_numeric = existing.numeric;
            updated.changed = (reg.numeric != existing.numeric);
            existing.* = updated;
            return;
        }
    }
    if (session.reg_count < protocol.MaxRegs) {
        session.regs[session.reg_count] = reg;
        session.reg_count += 1;
    }
}

fn upsertDisasm(session: *SessionState, item: protocol.DisasmItem) void {
    if (session.batch_reset_disasm) {
        session.disasm_count = 0;
        session.batch_reset_disasm = false;
    }
    if (session.disasm_count < protocol.MaxDisasm) {
        session.disasm[session.disasm_count] = item;
        session.disasm_count += 1;
    }
}

const ProcessLineResult = struct {
    location_changed: bool = false,
    jump_to_line: bool = false,
    hover_ready: bool = false,
};

fn flushPendingMultilineVar(session: *SessionState) void {
    if (session.pending_var_brace_depth > 0 and !session.pending_var.name.isEmpty()) {
        upsertVar(session, session.pending_var, session.pending_var_is_arg, session.pending_var_is_global);
    }
    session.pending_var_brace_depth = 0;
}

fn netBraceDelta(s: []const u8) i32 {
    var delta: i32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (ch == '"' or ch == '\'') {
            i += 1;
            while (i < s.len) {
                if (s[i] == '\\' and i + 1 < s.len) {
                    i += 2;
                    continue;
                }
                if (s[i] == ch) {
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if (ch == '{') delta += 1 else if (ch == '}') delta -= 1;
        i += 1;
    }
    return delta;
}

fn appendPendingVarSegment(session: *SessionState, segment: []const u8) void {
    var comb_buf: [192]u8 = undefined;
    const cur = session.pending_var.value.slice();
    const joined = if (cur.len > 0)
        std.fmt.bufPrint(&comb_buf, "{s} {s}", .{ cur, segment }) catch cur
    else
        segment;
    session.pending_var.value.set(joined);
}

fn normalizeJoinPath(base: []const u8, rel: []const u8, out_buf: *[256]u8) ?[]const u8 {
    var segs: [32][]const u8 = undefined;
    var seg_count: usize = 0;
    const is_abs = (base.len > 0 and base[0] == '/');

    var it1 = std.mem.splitScalar(u8, base, '/');
    while (it1.next()) |s| {
        if (s.len == 0 or std.mem.eql(u8, s, ".")) continue;
        if (std.mem.eql(u8, s, "..")) {
            if (seg_count > 0) seg_count -= 1;
        } else if (seg_count < segs.len) {
            segs[seg_count] = s;
            seg_count += 1;
        }
    }
    var it2 = std.mem.splitScalar(u8, rel, '/');
    while (it2.next()) |s| {
        if (s.len == 0 or std.mem.eql(u8, s, ".")) continue;
        if (std.mem.eql(u8, s, "..")) {
            if (seg_count > 0) seg_count -= 1;
        } else if (seg_count < segs.len) {
            segs[seg_count] = s;
            seg_count += 1;
        }
    }

    var w: usize = 0;
    if (is_abs) {
        if (w >= out_buf.len) return null;
        out_buf[w] = '/';
        w += 1;
    }
    for (segs[0..seg_count], 0..) |s, i| {
        if (i > 0) {
            if (w >= out_buf.len) return null;
            out_buf[w] = '/';
            w += 1;
        }
        if (w + s.len >= out_buf.len) return null;
        @memcpy(out_buf[w .. w + s.len], s);
        w += s.len;
    }
    return out_buf[0..w];
}

fn pathExistsBuf(p: []const u8) bool {
    var z: [260:0]u8 = @splat(0);
    if (p.len == 0 or p.len >= z.len) return false;
    @memcpy(z[0..p.len], p);
    return sdk.fs_util.pathExistsOnDisk(z[0..p.len :0]);
}

fn resolveDebugSourcePath(st: *const CoreState, raw_file: []const u8, out_buf: *[256]u8) []const u8 {
    if (raw_file.len == 0) return raw_file;
    if (raw_file[0] == '/') {
        if (std.mem.indexOf(u8, raw_file, "/../") != null) {
            if (normalizeJoinPath("", raw_file, out_buf)) |norm| {
                return norm;
            }
        }
        return raw_file;
    }

    const base = if (!st.session_cwd.isEmpty()) st.session_cwd.slice() else st.workspace_root.slice();
    if (base.len > 0) {
        // 1. Direct relative to project cwd (e.g. `src/main.zig` or `main.c`)
        if (normalizeJoinPath(base, raw_file, out_buf)) |p1| {
            if (pathExistsBuf(p1)) return p1;
        }
        // 2. Relative to `<project_cwd>/Debug/` (common for CCS/Makefile `../main.c` DWARF paths)
        var dbg_base: [256]u8 = undefined;
        if (normalizeJoinPath(base, "Debug", &dbg_base)) |db| {
            if (normalizeJoinPath(db, raw_file, out_buf)) |p2| {
                if (pathExistsBuf(p2)) return p2;
            }
        }
        // 3. Fallback to workspace root if different from project cwd
        const ws = st.workspace_root.slice();
        if (ws.len > 0 and !std.mem.eql(u8, ws, base)) {
            if (normalizeJoinPath(ws, raw_file, out_buf)) |p3| {
                if (pathExistsBuf(p3)) return p3;
            }
        }
    }
    return raw_file;
}

fn cleanGdbValue(raw: []const u8, out_buf: []u8) []const u8 {
    var w: usize = 0;
    var i: usize = 0;
    while (i < raw.len and w < out_buf.len) {
        if (std.mem.startsWith(u8, raw[i..], "(gdb)")) {
            i += "(gdb)".len;
            continue;
        }
        if (std.mem.startsWith(u8, raw[i..], "(lldb)")) {
            i += "(lldb)".len;
            continue;
        }
        out_buf[w] = raw[i];
        w += 1;
        i += 1;
    }
    return std.mem.trim(u8, out_buf[0..w], " \t\r\n");
}

pub fn processDebuggerOutputLine(
    b: StateBundle,
    raw_line: []const u8,
) ProcessLineResult {
    const st = b.st;
    const session = b.session;
    const console = b.console;
    const svd_st = b.svd_st;
    var res = ProcessLineResult{};

    const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
    if (trimmed.len == 0) return res;

    // Strip one or more prompt prefixes BEFORE checking section delimiters (GDB pipe mode prepends `(gdb) `)
    var line = trimmed;
    while (true) {
        if (std.mem.startsWith(u8, line, "(lldb)")) {
            line = std.mem.trimStart(u8, line["(lldb)".len..], " ");
        } else if (std.mem.startsWith(u8, line, "(gdb)")) {
            line = std.mem.trimStart(u8, line["(gdb)".len..], " ");
        } else {
            break;
        }
        if (line.len == 0) return res;
    }

    // Handle internal GDB section delimiters silently (never spam Console)
    if (std.mem.startsWith(u8, line, "__DBG_SEC_")) {
        flushPendingMultilineVar(session);
    }
    if (std.mem.eql(u8, line, "__DBG_SEC_THREADS__")) {
        console.parse_section = .threads;
        session.batch_reset_threads = true;
        return res;
    } else if (std.mem.eql(u8, line, "__DBG_SEC_BT__")) {
        console.parse_section = .backtrace;
        session.batch_reset_frames = true;
        return res;
    } else if (std.mem.eql(u8, line, "__DBG_SEC_ARGS__")) {
        console.parse_section = .args;
        session.batch_reset_vars = true;
        return res;
    } else if (std.mem.eql(u8, line, "__DBG_SEC_LOCALS__")) {
        console.parse_section = .locals;
        return res;
    } else if (std.mem.eql(u8, line, "__DBG_SEC_GLOBALS__")) {
        console.parse_section = .globals;
        return res;
    } else if (std.mem.eql(u8, line, "__DBG_SEC_WATCH__")) {
        console.parse_section = .watch;
        return res;
    } else if (std.mem.eql(u8, line, "__DBG_SEC_REGS__")) {
        console.parse_section = .registers;
        return res;
    } else if (std.mem.eql(u8, line, "__DBG_SEC_DISASM__")) {
        console.parse_section = .disasm;
        session.batch_reset_disasm = true;
        return res;
    } else if (std.mem.eql(u8, line, "__DBG_SEC_MEM__")) {
        console.parse_section = .memory;
        session.memory.snapshotPrev();
        return res;
    } else if (std.mem.eql(u8, line, "__DBG_SEC_SVD__")) {
        console.parse_section = .svd_read;
        return res;
    } else if (std.mem.eql(u8, line, "__DBG_SEC_END__")) {
        console.parse_section = .general;
        return res;
    }

    if (std.mem.eql(u8, line, "General Purpose Registers:")) {
        console.parse_section = .registers;
        console.pushLine(line);
        return res;
    }

    // Handle structured global & watch output lines silently
    if (std.mem.startsWith(u8, line, "__DBG_GV_")) {
        const rest = line["__DBG_GV_".len..];
        if (std.mem.indexOfScalar(u8, rest, '=')) |eq| {
            const gname = rest[0..eq];
            var vbuf: [128]u8 = undefined;
            var gval = cleanGdbValue(rest[eq + 1 ..], &vbuf);
            if (gname.len > 0 and gval.len > 0 and
                std.mem.indexOf(u8, gval, "no debug info") == null and
                std.mem.indexOf(u8, gval, "No symbol") == null)
            {
                var vi = protocol.VarItem{};
                vi.name.set(gname);
                // Extract leading `(Type) value` if present
                if (gval[0] == '(') {
                    if (std.mem.indexOfScalar(u8, gval, ')')) |cp| {
                        const ty = std.mem.trim(u8, gval[1..cp], " \t");
                        const tail = std.mem.trimStart(u8, gval[cp + 1 ..], " \t");
                        if (ty.len > 0 and tail.len > 0) {
                            vi.type_name.set(ty);
                            gval = tail;
                        }
                    }
                }
                vi.value.set(gval);
                upsertVar(session, vi, false, true);
                if (st.isSubprocessRunning() and st.is_gdb_mode and
                    (std.mem.eql(u8, vi.type_name.slice(), "SemaphoreHandle_t") or
                        std.mem.eql(u8, vi.type_name.slice(), "QueueHandle_t")) and
                    !std.mem.eql(u8, gval, "0x0") and !std.mem.eql(u8, gval, "0x00000000"))
                {
                    var qbuf: [160]u8 = undefined;
                    if (std.fmt.bufPrint(&qbuf, "printf \"__DBG_SEM_{s}=\"", .{gname})) |c1| st.sendDebuggerCommand(c1) else |_| {}
                    if (std.fmt.bufPrint(&qbuf, "output ((struct QueueDefinition *){s})->uxMessagesWaiting", .{gname})) |c2| st.sendDebuggerCommand(c2) else |_| {}
                    st.sendDebuggerCommand("printf \"/\"");
                    if (std.fmt.bufPrint(&qbuf, "output ((struct QueueDefinition *){s})->uxLength", .{gname})) |c3| st.sendDebuggerCommand(c3) else |_| {}
                    st.sendDebuggerCommand("printf \"\\n\"");
                }
            }
        }
        return res;
    }
    if (std.mem.startsWith(u8, line, "__DBG_FT_PROBE=")) {
        var vbuf: [128]u8 = undefined;
        const pval = cleanGdbValue(line["__DBG_FT_PROBE=".len..], &vbuf);
        if (pval.len > 0 and std.mem.indexOf(u8, pval, "No symbol") == null and std.mem.indexOf(u8, pval, "Cannot access") == null) {
            st.freertos_detected = .yes;
            const tname = cleanTaskName(pval);
            if (tname.len > 0) {
                session.rtos.current_task.set(tname);
                upsertRtosTaskThread(session, "running", "?", tname);
                upsertRtosTaskStat(&session.rtos, "running", "?", tname, "", "", "");
            }
            if (st.isSubprocessRunning()) sendFreeRtosTaskQueries(st);
        } else {
            st.freertos_detected = .no;
        }
        return res;
    }
    if (std.mem.startsWith(u8, line, "__DBG_FT_SYS=")) {
        var vbuf: [128]u8 = undefined;
        const sval = cleanGdbValue(line["__DBG_FT_SYS=".len..], &vbuf);
        if (std.mem.indexOf(u8, sval, "No symbol") == null and std.mem.indexOf(u8, sval, "Cannot access") == null) {
            var it = std.mem.splitScalar(u8, sval, '|');
            const key_s = std.mem.trim(u8, it.next() orelse "", " \t");
            const val_s = std.mem.trim(u8, it.next() orelse "", " \t");
            if (val_s.len > 0) {
                if (std.mem.eql(u8, key_s, "tick")) session.rtos.tick_count.set(val_s)
                else if (std.mem.eql(u8, key_s, "tasks")) session.rtos.num_tasks.set(val_s)
                else if (std.mem.eql(u8, key_s, "sched")) session.rtos.scheduler_state.set(val_s)
                else if (std.mem.eql(u8, key_s, "yield")) session.rtos.yield_pended.set(val_s)
                else if (std.mem.eql(u8, key_s, "top_prio")) session.rtos.top_ready_prio.set(val_s)
                else if (std.mem.eql(u8, key_s, "heap")) session.rtos.free_heap.set(val_s)
                else if (std.mem.eql(u8, key_s, "min_heap")) session.rtos.min_free_heap.set(val_s)
                else if (std.mem.eql(u8, key_s, "heap_total")) session.rtos.heap_total.set(val_s);
            }
        }
        return res;
    }
    if (std.mem.startsWith(u8, line, "__DBG_FT_TASK=")) {
        var vbuf: [256]u8 = undefined;
        const tval = cleanGdbValue(line["__DBG_FT_TASK=".len..], &vbuf);
        if (std.mem.indexOf(u8, tval, "Cannot access") == null and std.mem.indexOf(u8, tval, "No symbol") == null) {
            var it = std.mem.splitScalar(u8, tval, '|');
            const st_s = std.mem.trim(u8, it.next() orelse "", " \t");
            const pr_s = std.mem.trim(u8, it.next() orelse "", " \t");
            const nm_s = cleanTaskName(it.next() orelse "");
            const tcb_s = std.mem.trim(u8, it.next() orelse "", " \t");
            const top_s = std.mem.trim(u8, it.next() orelse "", " \t");
            const base_s = std.mem.trim(u8, it.next() orelse "", " \t");
            const clean_tcb = trimHexPtrToken(tcb_s);
            const is_null_tcb = std.mem.eql(u8, clean_tcb, "0x0") or std.mem.eql(u8, clean_tcb, "0x00000000") or std.mem.eql(u8, clean_tcb, "0");
            if (nm_s.len > 0 and !is_null_tcb and std.mem.indexOf(u8, pr_s, "Cannot") == null) {
                upsertRtosTaskThread(session, st_s, pr_s, nm_s);
                upsertRtosTaskStat(&session.rtos, st_s, pr_s, nm_s, tcb_s, top_s, base_s);
            }
        }
        return res;
    }
    if (std.mem.startsWith(u8, line, "__DBG_SEM_")) {
        const rest = line["__DBG_SEM_".len..];
        if (std.mem.indexOfScalar(u8, rest, '=')) |eq| {
            const sname = rest[0..eq];
            var vbuf: [128]u8 = undefined;
            const sval = cleanGdbValue(rest[eq + 1 ..], &vbuf);
            if (sname.len > 0 and sval.len > 0 and
                std.mem.indexOf(u8, sval, "No ") == null and
                std.mem.indexOf(u8, sval, "no ") == null)
            {
                if (std.mem.indexOfScalar(u8, sval, '/')) |slash| {
                    const cur_s = std.mem.trim(u8, sval[0..slash], " \t");
                    const max_s = std.mem.trim(u8, sval[slash + 1 ..], " \t");
                    var disp_buf: [64]u8 = undefined;
                    const disp = std.fmt.bufPrint(&disp_buf, "count={s}/{s}", .{ cur_s, max_s }) catch sval;
                    for (session.vars[0..session.var_count]) |*existing| {
                        if (existing.name.eql(sname)) {
                            existing.value.set(disp);
                            break;
                        }
                    }
                    for (st.watches[0..st.watch_count]) |*w| {
                        if (w.expr.eql(sname)) {
                            w.prev_value.set(w.value.slice());
                            w.value.set(disp);
                            w.changed = !w.prev_value.isEmpty() and !w.prev_value.eql(w.value.slice());
                        }
                    }
                }
            }
        }
        return res;
    }
    if (std.mem.startsWith(u8, line, "__DBG_WV_")) {
        const rest = line["__DBG_WV_".len..];
        if (std.mem.indexOfScalar(u8, rest, '=')) |eq| {
            const idx_s = rest[0..eq];
            var vbuf: [128]u8 = undefined;
            const wval = cleanGdbValue(rest[eq + 1 ..], &vbuf);
            if (std.fmt.parseInt(usize, idx_s, 10)) |wi| {
                if (wi < st.watch_count and wval.len > 0 and std.mem.indexOf(u8, wval, "No symbol") == null) {
                    const w = &st.watches[wi];
                    w.prev_value.set(w.value.slice());
                    if (std.fmt.parseInt(u64, wval, 0)) |num| {
                        var fbuf: [72]u8 = undefined;
                        w.value.set(formatWatchNumeric(num, w.format, &fbuf));
                    } else |_| {
                        w.value.set(wval);
                    }
                    w.changed = !w.prev_value.isEmpty() and !w.prev_value.eql(w.value.slice());
                }
            } else |_| {}
        }
        return res;
    }

    if (std.mem.startsWith(u8, line, "__DBG_HV_TYPE=")) {
        var tbuf: [128]u8 = undefined;
        var tval = cleanGdbValue(line["__DBG_HV_TYPE=".len..], &tbuf);
        if (std.mem.startsWith(u8, tval, "type = ")) {
            tval = std.mem.trim(u8, tval["type = ".len..], " \t");
        }
        if (std.mem.indexOf(u8, tval, "No symbol") == null and
            std.mem.indexOf(u8, tval, "syntax error") == null and
            tval.len > 0)
        {
            session.hover_type.set(tval);
        }
        return res;
    }
    if (std.mem.startsWith(u8, line, "__DBG_HV_VAL=")) {
        var vbuf: [192]u8 = undefined;
        const hval = cleanGdbValue(line["__DBG_HV_VAL=".len..], &vbuf);
        if (hval.len > 0 and
            std.mem.indexOf(u8, hval, "No symbol") == null and
            std.mem.indexOf(u8, hval, "syntax error") == null and
            std.mem.indexOf(u8, hval, "Attempt to") == null and
            std.mem.indexOf(u8, hval, "Cannot access") == null)
        {
            session.hover_val.set(hval);
            res.hover_ready = true;
        }
        return res;
    }

    // Suppress noisy repetitive table headers from console while still keeping useful messages
    console.pushLine(line);

    // 1. Stop / Resume / Exit events (only outside inspection batch sections)
    if (console.parse_section == .general) {
        if (protocol.parseStopLine(line)) |ev| {
            switch (ev.kind) {
                .running => {
                    st.session_paused = false;
                    st.stop_reason.set("running");
                    res.location_changed = true;
                },
                .exited => {
                    st.session_active = false;
                    st.session_paused = false;
                    st.stop_reason.set(ev.reason.slice());
                    res.location_changed = true;
                },
                else => {
                    st.session_active = true;
                    st.session_paused = true;
                    st.stop_reason.set(ev.reason.slice());
                    if (!ev.file.isEmpty()) {
                        var rbuf: [256]u8 = undefined;
                        st.active_file.set(resolveDebugSourcePath(st, ev.file.slice(), &rbuf));
                    }
                    if (ev.line > 0) st.current_line = ev.line;
                    if (ev.pc) |pc| st.reg_pc = pc;
                    console.pending_inspect_refresh = true;
                    console.parse_section = .general;
                    res.location_changed = true;
                    res.jump_to_line = (st.current_line > 0);
                },
            }
        }
    }

    // 2. Threads
    if (protocol.parseThreadLine(line)) |th| {
        upsertThread(session, th);
        if (th.selected) {
            st.selected_thread = @intCast(@min(session.thread_count -| 1, protocol.MaxThreads - 1));
        }
        return res;
    }

    // 3. Backtrace frames
    if (protocol.parseBacktraceLine(line)) |fr| {
        var r_fr = fr;
        if (!r_fr.file.isEmpty()) {
            var rbuf: [256]u8 = undefined;
            r_fr.file.set(resolveDebugSourcePath(st, r_fr.file.slice(), &rbuf));
        }
        upsertFrame(session, r_fr);
        if (r_fr.index == 0) {
            if (r_fr.pc != 0) st.reg_pc = r_fr.pc;
            if (!r_fr.file.isEmpty()) st.active_file.set(r_fr.file.slice());
            if (r_fr.line > 0) st.current_line = r_fr.line;
            res.location_changed = true;
            res.jump_to_line = (r_fr.line > 0);
        }
        return res;
    }

    // 4. Respect active section markers (`__DBG_SEC_*__`) before ambiguous heuristics
    switch (console.parse_section) {
        .threads => {
            if (protocol.parseThreadLine(line)) |th| {
                upsertThread(session, th);
                if (th.selected) {
                    st.selected_thread = @intCast(@min(session.thread_count -| 1, protocol.MaxThreads - 1));
                }
                return res;
            }
        },
        .backtrace => {
            if (protocol.parseBacktraceLine(line)) |fr| {
                var r_fr = fr;
                if (!r_fr.file.isEmpty()) {
                    var rbuf: [256]u8 = undefined;
                    r_fr.file.set(resolveDebugSourcePath(st, r_fr.file.slice(), &rbuf));
                }
                upsertFrame(session, r_fr);
                if (r_fr.index == 0) {
                    if (r_fr.pc != 0) st.reg_pc = r_fr.pc;
                    if (!r_fr.file.isEmpty()) st.active_file.set(r_fr.file.slice());
                    if (r_fr.line > 0) st.current_line = r_fr.line;
                    res.location_changed = true;
                    res.jump_to_line = (r_fr.line > 0);
                }
                return res;
            }
        },
        .disasm => {
            if (protocol.parseDisasmLine(line)) |di| {
                upsertDisasm(session, di);
                if (di.is_pc and di.addr != 0) {
                    st.reg_pc = di.addr;
                }
                return res;
            }
        },
        .svd_read => {
            if (protocol.parseSingleWordRead(line)) |wr| {
                if (wr.addr) |addr| {
                    _ = svd.updateRegisterValue(&svd_st.catalog, @truncate(addr), wr.value);
                }
                return res;
            }
        },
        .memory => {
            if (protocol.parseMemoryReadLine(line, &session.memory) > 0) {
                return res;
            }
        },
        .registers => {
            if (protocol.parseRegisterLineWithArch(st.arch, line)) |reg| {
                upsertReg(st, session, reg);
                return res;
            }
            if (line[0] == '(') {
                console.parse_section = .locals;
            }
        },
        .args, .locals, .globals => {
            if (session.pending_var_brace_depth > 0) {
                appendPendingVarSegment(session, line);
                session.pending_var_brace_depth += netBraceDelta(line);
                if (session.pending_var_brace_depth <= 0) {
                    session.pending_var_brace_depth = 0;
                    upsertVar(session, session.pending_var, session.pending_var_is_arg, session.pending_var_is_global);
                }
                return res;
            }
            if (protocol.parseVarLine(line)) |v| {
                const is_arg = (console.parse_section == .args);
                const is_global = (console.parse_section == .globals);
                const depth = netBraceDelta(v.value.slice());
                if (depth > 0) {
                    session.pending_var = v;
                    session.pending_var_brace_depth = depth;
                    session.pending_var_is_arg = is_arg;
                    session.pending_var_is_global = is_global;
                } else {
                    upsertVar(session, v, is_arg, is_global);
                }
                return res;
            }
        },
        .watch => {},
        .general => {},
    }

    // 5. Fallback heuristic parsing (e.g. interactive LLDB REPL output without delimiters)
    if (protocol.parseSingleWordRead(line)) |wr| {
        if (wr.addr) |addr| {
            _ = svd.updateRegisterValue(&svd_st.catalog, @truncate(addr), wr.value);
        }
        return res;
    }

    if (protocol.parseDisasmLine(line)) |di| {
        // Guard against misclassifying pure-hex memory dump lines in `.general` mode
        const has_alpha_mnemonic = for (di.inst.slice()) |ch| {
            if (std.ascii.isAlphabetic(ch) and !std.ascii.isHex(ch)) break true;
        } else false;
        if (has_alpha_mnemonic) {
            upsertDisasm(session, di);
            if (di.is_pc and di.addr != 0) {
                st.reg_pc = di.addr;
            }
            return res;
        }
    }

    if (protocol.parseMemoryReadLine(line, &session.memory) > 0) {
        return res;
    }

    if (console.parse_section == .general) {
        if (protocol.parseRegisterLineWithArch(st.arch, line)) |reg| {
            if (protocol.detectArchFromRegName(reg.name.slice()) != null or std.mem.indexOfScalar(u8, line, '=') == null) {
                upsertReg(st, session, reg);
                return res;
            }
        }
        if (protocol.parseVarLine(line)) |v| {
            upsertVar(session, v, false, false);
            return res;
        }
    }

    return res;
}

fn pollSubprocessOutput(ctx: *sdk.PluginContext, b: StateBundle) bool {
    const st = b.st;
    const console = b.console;
    if (comptime is_windows) return false;
    if (st.stdout_fd < 0) return false;

    var buf: [1024]u8 = undefined;
    var line_buf: [1024]u8 = undefined;
    var any_read = false;
    var loc_changed = false;
    var should_jump = false;
    var hover_ready = false;

    while (true) {
        const n = std.c.read(st.stdout_fd, &buf, buf.len);
        if (n <= 0) break;
        any_read = true;
        console.line_ring.pushBytes(buf[0..@intCast(n)]);
        while (console.line_ring.nextLine(&line_buf)) |line| {
            const r = processDebuggerOutputLine(b, line);
            if (r.location_changed) loc_changed = true;
            if (r.jump_to_line) should_jump = true;
            if (r.hover_ready) hover_ready = true;
        }
    }

    if (hover_ready and st.session_active and st.session_paused and !b.session.hover_expr.isEmpty()) {
        ctx.setDebugHoverResult(b.session.hover_expr.slice(), b.session.hover_val.slice(), b.session.hover_type.slice());
    }

    // Check if an unterminated prompt `(lldb) ` / `(gdb) ` arrived and trigger pending inspection
    if (console.line_ring.bufferedLen() > 0) {
        // Peek only if EOF or prompt; `flushPartial` only if buffer clearly ends with prompt
        if (console.line_ring.bufferedLen() <= 16) {
            if (console.line_ring.flushPartial(&line_buf)) |partial| {
                if (std.mem.indexOf(u8, partial, "(lldb)") != null or std.mem.indexOf(u8, partial, "(gdb)") != null) {
                    // Prompt reached — wait no extra bytes
                } else {
                    // Re-push partial bytes so split lines across read() boundaries are never chopped!
                    console.line_ring.pushBytes(partial);
                }
            }
        }
    }

    if (st.pending_bp_resume and st.session_paused and st.isSubprocessRunning()) {
        st.pending_bp_resume = false;
        syncBreakpointsToSubprocess(ctx, st);
        st.session_paused = false;
        st.stop_reason.set("running");
        st.sendDebuggerCommand(if (st.is_gdb_mode) "continue" else "process continue");
        loc_changed = false;
        should_jump = false;
    }

    if (st.isSubprocessRunning()) {
        const cur_bp_hash = computeBreakpointsHash(ctx);
        if (cur_bp_hash != st.last_bp_hash) {
            syncBreakpointsToSubprocess(ctx, st);
        }
    }

    if (console.pending_inspect_refresh and st.session_paused and st.isSubprocessRunning()) {
        requestSubprocessInspection(ctx, st, b.session, console, b.svd_st);
    }

    if (st.child_pid > 0) {
        var status: c_int = 0;
        const wres = std.c.waitpid(st.child_pid, &status, WNOHANG);
        if (wres == st.child_pid) {
            if (console.line_ring.flushPartial(&line_buf)) |rem| {
                _ = processDebuggerOutputLine(b, rem);
            }
            st.child_pid = -1;
            st.stopSubprocess();
            if (st.session_active) {
                st.session_active = false;
                st.session_paused = false;
                st.stop_reason.set("exited");
                b.session.clearAll();
                console.pushLine("Debugger subprocess terminated.");
                loc_changed = true;
            }
        }
    }

    if (loc_changed) {
        ctx.setDebugLocation(
            st.session_active,
            st.session_paused,
            st.active_file.slice(),
            if (st.session_paused) st.current_line else 0,
            should_jump,
        );
        syncDebugVirtualTexts(ctx, st, b.session);
        syncDebugVars(ctx, st, b.session);
    } else if (any_read and st.session_active and st.session_paused) {
        syncDebugVirtualTexts(ctx, st, b.session);
        syncDebugVars(ctx, st, b.session);
    }

    return any_read or loc_changed;
}

// ============================================================================
// Offline Symbolic Stepping Fallback (Explicitly Labeled, Used Only Without Subprocess)
// ============================================================================

fn isCommentOrBlankLine(raw_line: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw_line, " \t\r");
    if (trimmed.len == 0) return true;
    if (std.mem.startsWith(u8, trimmed, "//") or
        std.mem.startsWith(u8, trimmed, "#") or
        std.mem.startsWith(u8, trimmed, "--") or
        std.mem.startsWith(u8, trimmed, "/*") or
        std.mem.startsWith(u8, trimmed, "*"))
    {
        return true;
    }
    return std.mem.eql(u8, trimmed, "{") or std.mem.eql(u8, trimmed, "}") or std.mem.eql(u8, trimmed, "};");
}

fn extractFunctionNameFromLine(trimmed: []const u8) ?[]const u8 {
    const prefixes = [_][]const u8{ "pub fn ", "fn ", "func ", "def " };
    for (prefixes) |pref| {
        if (std.mem.indexOfPos(u8, trimmed, 0, pref)) |pos| {
            const after = std.mem.trimStart(u8, trimmed[pos + pref.len ..], " ");
            const paren = std.mem.indexOfScalar(u8, after, '(') orelse continue;
            const candidate = std.mem.trim(u8, after[0..paren], " ");
            if (candidate.len > 0 and candidate.len <= 28) return candidate;
        }
    }
    if (std.mem.indexOfScalar(u8, trimmed, '(')) |paren| {
        if (paren > 2 and (std.mem.endsWith(u8, trimmed, "{") or std.mem.endsWith(u8, trimmed, ")"))) {
            const before = std.mem.trim(u8, trimmed[0..paren], " ");
            if (std.mem.lastIndexOfScalar(u8, before, ' ')) |sp| {
                const fn_name = std.mem.trimStart(u8, before[sp + 1 ..], "*&");
                if (fn_name.len > 0 and !std.mem.eql(u8, fn_name, "if") and !std.mem.eql(u8, fn_name, "while") and !std.mem.eql(u8, fn_name, "for") and !std.mem.eql(u8, fn_name, "switch")) {
                    return fn_name;
                }
            }
        }
    }
    return null;
}

fn findFunctionLineInText(text: []const u8, target_fn: []const u8) ?u32 {
    if (target_fn.len == 0) return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var ln: u32 = 1;
    while (lines.next()) |raw| : (ln += 1) {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (extractFunctionNameFromLine(trimmed)) |fn_name| {
            if (std.mem.eql(u8, fn_name, target_fn)) return ln;
        }
    }
    return null;
}

fn findNextExecutableLine(text: []const u8, from_line_1based: u32, total_lines: u32) u32 {
    if (total_lines <= 1) return 1;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var ln: u32 = 1;
    var first_exec: u32 = 0;
    while (lines.next()) |raw| : (ln += 1) {
        if (!isCommentOrBlankLine(raw)) {
            if (first_exec == 0) first_exec = ln;
            if (ln > from_line_1based) return ln;
        }
    }
    return if (first_exec > 0) first_exec else @min(from_line_1based + 1, total_lines);
}

fn findBreakpointStrictlyAfter(bps: []const sdk.Breakpoint, file_path: []const u8, after_line: u32) ?u32 {
    const base_a = std.fs.path.basename(file_path);
    var best_after: ?u32 = null;
    for (bps) |bp| {
        if (!bp.enabled) continue;
        const bp_file = bp.file_path.toZig();
        if (!std.mem.eql(u8, bp_file, file_path) and !std.mem.eql(u8, std.fs.path.basename(bp_file), base_a)) continue;
        if (bp.line > after_line and (best_after == null or bp.line < best_after.?)) {
            best_after = bp.line;
        }
    }
    return best_after;
}

fn formatWatchNumeric(val: u64, fmt_kind: WatchFormat, buf: []u8) []const u8 {
    return switch (fmt_kind) {
        .hex => std.fmt.bufPrint(buf, "0x{X}", .{val}) catch "0x0",
        .dec => std.fmt.bufPrint(buf, "{d}", .{val}) catch "0",
        .bin => std.fmt.bufPrint(buf, "0b{b}", .{val}) catch "0b0",
    };
}

fn evaluateWatches(st: *CoreState, session: *const SessionState) void {
    var fmt_buf: [72]u8 = undefined;
    for (st.watches[0..st.watch_count]) |*w| {
        const expr = std.mem.trim(u8, w.expr.slice(), " \t");
        if (expr.len == 0) continue;
        w.prev_value.set(w.value.slice());

        var matched = false;
        for (session.vars[0..session.var_count]) |*v| {
            if (v.name.eql(expr)) {
                const raw = v.value.slice();
                if (std.fmt.parseInt(u64, raw, 0)) |num| {
                    w.value.set(formatWatchNumeric(num, w.format, &fmt_buf));
                } else |_| {
                    w.value.set(raw);
                }
                matched = true;
                break;
            }
        }
        if (matched) {
            w.changed = !w.prev_value.isEmpty() and !w.prev_value.eql(w.value.slice());
            continue;
        }

        const clean_expr = if (expr[0] == '$') expr[1..] else expr;
        for (session.regs[0..session.reg_count]) |*r| {
            if (std.ascii.eqlIgnoreCase(r.name.slice(), clean_expr)) {
                const s = if (w.format == .hex and r.numeric == 0 and !r.value_str.isEmpty())
                    r.value_str.slice()
                else
                    formatWatchNumeric(r.numeric, w.format, &fmt_buf);
                w.value.set(s);
                matched = true;
                break;
            }
        }
        if (matched) {
            w.changed = !w.prev_value.isEmpty() and !w.prev_value.eql(w.value.slice());
            continue;
        }

        if (std.mem.eql(u8, expr, "*sp")) {
            const val: u32 = @truncate(st.reg_sp +% st.step_counter * 4);
            w.value.set(formatWatchNumeric(val, w.format, &fmt_buf));
        } else {
            const val = st.reg_x0 +% @as(u64, st.step_counter);
            w.value.set(formatWatchNumeric(val, w.format, &fmt_buf));
        }
        w.changed = !w.prev_value.isEmpty() and !w.prev_value.eql(w.value.slice());
    }
}

fn populateOfflineSimState(b: StateBundle, file_path: []const u8, text: []const u8, target_line: u32) void {
    const st = b.st;
    const session = b.session;
    var cur_fn: []const u8 = "main";
    var fn_start: u32 = 1;
    session.var_count = 0;

    var lines = std.mem.splitScalar(u8, text, '\n');
    var ln: u32 = 1;
    while (lines.next()) |raw| : (ln += 1) {
        if (ln > target_line) break;
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (extractFunctionNameFromLine(trimmed)) |fn_name| {
            cur_fn = fn_name;
            fn_start = ln;
            session.var_count = 0;
            continue;
        }
        if (ln >= fn_start and !isCommentOrBlankLine(trimmed)) {
            if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq_idx| {
                if (eq_idx > 0 and eq_idx + 1 < trimmed.len and
                    trimmed[eq_idx - 1] != '!' and trimmed[eq_idx - 1] != '<' and
                    trimmed[eq_idx - 1] != '>' and trimmed[eq_idx + 1] != '=')
                {
                    var lhs = std.mem.trim(u8, trimmed[0..eq_idx], " \t:");
                    for ([_][]const u8{ "const ", "var ", "let mut ", "let ", "int ", "uint32_t ", "uint64_t ", "size_t ", "auto " }) |kw| {
                        if (std.mem.startsWith(u8, lhs, kw)) {
                            lhs = std.mem.trim(u8, lhs[kw.len..], " \t");
                            break;
                        }
                    }
                    var ty_str: []const u8 = "auto";
                    if (std.mem.indexOfScalar(u8, lhs, ':')) |colon_pos| {
                        ty_str = std.mem.trim(u8, lhs[colon_pos + 1 ..], " \t");
                        lhs = std.mem.trim(u8, lhs[0..colon_pos], " \t");
                    }
                    const rhs = std.mem.trim(u8, trimmed[eq_idx + 1 ..], " \t;,");
                    if (lhs.len > 0 and lhs.len <= 32 and rhs.len > 0) {
                        var v = protocol.VarItem{};
                        v.name.set(lhs);
                        v.value.set(rhs);
                        v.type_name.set(ty_str);
                        upsertVar(session, v, false, false);
                    }
                }
            }
        }
    }

    if (session.thread_count == 0) {
        session.threads[0] = .{ .id = 1, .selected = true };
        session.threads[0].name.set("main (offline sim)");
        session.threads[0].state_desc.set("paused");
        session.thread_count = 1;
    }

    const base_file = if (file_path.len > 0) std.fs.path.basename(file_path) else "main.zig";
    session.frames[0] = .{ .index = 0, .pc = st.reg_pc, .line = target_line };
    session.frames[0].func.set(cur_fn);
    session.frames[0].file.set(base_file);
    session.frames[1] = .{ .index = 1, .pc = 0x0000_0001_0000_1000, .line = 1 };
    session.frames[1].func.set("_start");
    session.frames[1].file.set("crt0");
    session.frame_count = 2;

    if (session.reg_count == 0) {
        seedBasicRegs(st, session);
    }
    evaluateWatches(st, session);
}

fn seedBasicRegs(st: *CoreState, session: *SessionState) void {
    const entries = [_]struct { n: []const u8, v: u64, sys: bool }{
        .{ .n = "pc", .v = st.reg_pc, .sys = false },
        .{ .n = "sp", .v = st.reg_sp, .sys = false },
        .{ .n = "fp", .v = st.reg_fp, .sys = false },
        .{ .n = "lr", .v = st.reg_lr, .sys = false },
        .{ .n = "x0", .v = st.reg_x0, .sys = false },
        .{ .n = "cpsr", .v = 0x6000_0000, .sys = true },
    };
    session.reg_count = 0;
    var buf: [22]u8 = undefined;
    for (entries) |e| {
        var r = protocol.RegItem{
            .numeric = e.v,
            .prev_numeric = e.v,
            .is_system = e.sys,
        };
        r.name.set(e.n);
        r.value_str.set(std.fmt.bufPrint(&buf, "0x{X:0>12}", .{e.v}) catch "0x0");
        session.regs[session.reg_count] = r;
        session.reg_count += 1;
    }
    st.arch = .aarch64;
    st.status_flags_reg = 0x6000_0000;
    st.has_status_flags = true;
}

// ============================================================================
// Breakpoint Synchronization & Subprocess Launch Orchestrator
// ============================================================================

fn computeBreakpointsHash(ctx: *sdk.PluginContext) u64 {
    var bp_buf: [32]sdk.Breakpoint = undefined;
    const bps = ctx.getBreakpoints(&bp_buf);
    var h: u64 = 14695981039346656037;
    for (bps) |bp| {
        for (bp.file_path.toZig()) |ch| {
            h = (h ^ ch) *% 1099511628211;
        }
        h = (h ^ @as(u64, bp.line)) *% 1099511628211;
        h = (h ^ @intFromBool(bp.enabled)) *% 1099511628211;
    }
    return h;
}

fn syncBreakpointsToSubprocess(ctx: *sdk.PluginContext, st: *CoreState) void {
    if (!st.isSubprocessRunning()) return;
    st.last_bp_hash = computeBreakpointsHash(ctx);

    if (!st.session_paused and !st.pending_bp_resume) {
        // Target is actively running: interrupt briefly so GDB/LLDB accepts breakpoint changes, then auto-resume.
        st.pending_bp_resume = true;
        st.interruptSubprocess();
        if (!st.is_gdb_mode) st.sendDebuggerCommand("process interrupt");
        return;
    }

    var bp_buf: [32]sdk.Breakpoint = undefined;
    const bps = ctx.getBreakpoints(&bp_buf);
    var abs_buf: [256]u8 = undefined;
    const ws = st.workspace_root.slice();

    if (st.is_gdb_mode) {
        st.sendDebuggerCommand("delete breakpoints");
        for (bps) |bp| {
            if (!bp.enabled) continue;
            const raw_p = bp.file_path.toZig();
            const eff_p = if (raw_p.len > 0 and raw_p[0] != '/' and ws.len > 0)
                (normalizeJoinPath(ws, raw_p, &abs_buf) orelse raw_p)
            else
                raw_p;
            st.sendDebuggerCommand(ctx.fmt("break \"{s}:{d}\"", .{ eff_p, bp.line }));
        }
    } else {
        st.sendDebuggerCommand("breakpoint delete -f");
        for (bps) |bp| {
            if (!bp.enabled) continue;
            const raw_p = bp.file_path.toZig();
            const eff_p = if (raw_p.len > 0 and raw_p[0] != '/' and ws.len > 0)
                (normalizeJoinPath(ws, raw_p, &abs_buf) orelse raw_p)
            else
                raw_p;
            st.sendDebuggerCommand(ctx.fmt("breakpoint set -f \"{s}\" -l {d}", .{ eff_p, bp.line }));
        }
    }
}

fn resolveProgramOnDisk(ws_root: []const u8, raw_prog: []const u8, out_z: *[512:0]u8) ?[]const u8 {
    if (raw_prog.len == 0) return null;
    var tmp: [512]u8 = undefined;
    const expanded = protocol.substituteWorkspaceFolder(raw_prog, ws_root, &tmp);
    const pz = formatWorkspacePathZ(ws_root, expanded, out_z) orelse return null;
    if (sdk.fs_util.pathExistsOnDisk(pz)) {
        return std.mem.sliceTo(pz, 0);
    }
    return null;
}

fn resolveSerialProbeDevice(requested: []const u8, out_buf: *[128]u8) ?[]const u8 {
    var req_z: [129:0]u8 = @splat(0);
    if (requested.len > 0 and requested.len < req_z.len) {
        @memcpy(req_z[0..requested.len], requested);
        if (sdk.fs_util.pathExistsOnDisk(req_z[0..requested.len :0])) {
            @memcpy(out_buf[0..requested.len], requested);
            return out_buf[0..requested.len];
        }
    }

    if (comptime is_windows) return null;
    const io = std.Options.debug_io;
    var dev_dir = std.Io.Dir.openDirAbsolute(io, "/dev", .{ .iterate = true }) catch return null;
    defer dev_dir.close(io);

    var best_modem: [64]u8 = undefined;
    var best_modem_len: usize = 0;
    var best_serial: [64]u8 = undefined;
    var best_serial_len: usize = 0;

    var it = dev_dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, "cu.usbmodem") and entry.name.len <= best_modem.len) {
            if (best_modem_len == 0 or std.mem.order(u8, entry.name, best_modem[0..best_modem_len]) == .lt) {
                @memcpy(best_modem[0..entry.name.len], entry.name);
                best_modem_len = entry.name.len;
            }
        } else if (std.mem.startsWith(u8, entry.name, "cu.usbserial") and entry.name.len <= best_serial.len) {
            if (best_serial_len == 0 or std.mem.order(u8, entry.name, best_serial[0..best_serial_len]) == .lt) {
                @memcpy(best_serial[0..entry.name.len], entry.name);
                best_serial_len = entry.name.len;
            }
        }
    }

    if (best_modem_len > 0) {
        return std.fmt.bufPrint(out_buf, "/dev/{s}", .{best_modem[0..best_modem_len]}) catch null;
    }
    if (best_serial_len > 0) {
        return std.fmt.bufPrint(out_buf, "/dev/{s}", .{best_serial[0..best_serial_len]}) catch null;
    }
    return null;
}

fn chooseGdbBinary(st: *const CoreState, cfg: *const protocol.LaunchConfig) ?[]const u8 {
    if (!cfg.gdb_path.isEmpty()) {
        const gp = cfg.gdb_path.slice();
        if (probeBinary(gp)) return gp;
        var gz: [512:0]u8 = @splat(0);
        if (formatWorkspacePathZ(st.workspace_root.slice(), gp, &gz)) |p| {
            if (sdk.fs_util.pathExistsOnDisk(p)) return gp;
        }
    }
    if (cfg.profile == .embedded_qemu and st.riscv_gdb_installed) return "riscv64-unknown-elf-gdb";
    if (isEmbeddedProfile(cfg.profile)) {
        if (st.arm_gdb_installed) return "arm-none-eabi-gdb";
        if (st.riscv_gdb_installed) return "riscv64-unknown-elf-gdb";
        if (st.gdb_multiarch_installed) return "gdb-multiarch";
    }
    if (st.gdb_installed) return "gdb";
    if (st.gdb_multiarch_installed) return "gdb-multiarch";
    return null;
}

fn launchRealSubprocessForConfig(ctx: *sdk.PluginContext, b: StateBundle, cfg: *const protocol.LaunchConfig) bool {
    const st = b.st;
    const targets = b.targets;
    const console = b.console;
    const ws_root = st.workspace_root.slice();

    // Never spawn real Cocoa/GUI sub-targets from legacy fallback unit tests (`has_store == false`).
    if (!st.has_store) return false;

    const pre_task = cfg.pre_launch_task.slice();
    const task_cmd = if (pre_task.len > 0) (targets.findTaskCommand(pre_task) orelse pre_task) else "";
    const prefix_task = if (task_cmd.len > 0)
        ctx.fmt("{{ {s}; }} </dev/null && ", .{task_cmd})
    else
        "";

    var prog_z: [512:0]u8 = @splat(0);
    const prog_on_disk = resolveProgramOnDisk(ws_root, cfg.program.slice(), &prog_z);
    var prog_sub_buf: [512]u8 = undefined;
    const prog_sub = protocol.substituteWorkspaceFolder(cfg.program.slice(), ws_root, &prog_sub_buf);

    var cwd_sub_buf: [512]u8 = undefined;
    const project_cwd: []const u8 = if (!cfg.cwd.isEmpty())
        protocol.substituteWorkspaceFolder(cfg.cwd.slice(), ws_root, &cwd_sub_buf)
    else if (prog_sub.len > 0)
        (std.fs.path.dirname(prog_sub) orelse ws_root)
    else
        ws_root;
    st.session_cwd.set(project_cwd);

    switch (cfg.profile) {
        .local_lldb => {
            if (!st.lldb_installed) {
                console.pushLine("[LLDB] `lldb` not found in PATH — falling back to offline simulation.");
                return false;
            }
            if (cfg.request == .attach) {
                return launchAttachProcess(ctx, b, cfg);
            }
            if (task_cmd.len > 0 and prog_sub.len > 0) {
                const full = ctx.fmt("{s}exec lldb --no-lldbinit \"{s}\"", .{ prefix_task, prog_sub });
                if (st.spawnShellDebuggerProcess(ws_root, full, false)) {
                    st.sendDebuggerCommand("settings set auto-confirm true");
                    syncBreakpointsToSubprocess(ctx, st);
                    st.sendDebuggerCommand(if (!cfg.args.isEmpty())
                        ctx.fmt("process launch --stop-at-entry -- {s}", .{cfg.args.slice()})
                    else
                        "process launch --stop-at-entry");
                    requestSubprocessInspection(ctx, st, b.session, console, b.svd_st);
                    return true;
                }
            } else if (prog_on_disk) |p_disk| {
                if (st.spawnLldbProcess(ws_root, p_disk)) {
                    syncBreakpointsToSubprocess(ctx, st);
                    st.sendDebuggerCommand(if (!cfg.args.isEmpty())
                        ctx.fmt("process launch --stop-at-entry -- {s}", .{cfg.args.slice()})
                    else
                        "process launch --stop-at-entry");
                    requestSubprocessInspection(ctx, st, b.session, console, b.svd_st);
                    return true;
                }
            } else {
                console.pushLine(ctx.fmt("[Offline Sim] Target binary not found on disk: {s}", .{
                    if (prog_sub.len > 0) prog_sub else "(none)",
                }));
            }
            return false;
        },
        .attach_pid => {
            return launchAttachProcess(ctx, b, cfg);
        },
        .local_gdb => {
            const gdb_bin = chooseGdbBinary(st, cfg) orelse {
                console.pushLine("[Offline Sim] `gdb` not found in PATH.");
                return false;
            };
            if (prog_on_disk == null and task_cmd.len == 0) {
                console.pushLine(ctx.fmt("[Offline Sim] Binary not found on disk: {s}", .{prog_sub}));
                return false;
            }
            const full = ctx.fmt(
                "{s}exec {s} -q \"{s}\" -ex \"set pagination off\" -ex \"set confirm off\" -ex \"set width 0\" -ex \"set print pretty off\" -ex \"set print elements 64\"",
                .{ prefix_task, gdb_bin, prog_sub },
            );
            if (st.spawnShellDebuggerProcess(ws_root, full, true)) {
                syncBreakpointsToSubprocess(ctx, st);
                if (!cfg.args.isEmpty()) {
                    st.sendDebuggerCommand(ctx.fmt("set args {s}", .{cfg.args.slice()}));
                }
                st.sendDebuggerCommand(if (cfg.stop_on_entry) "starti" else "start");
                requestSubprocessInspection(ctx, st, b.session, console, b.svd_st);
                return true;
            }
            return false;
        },
        .remote_gdb,
        .embedded_openocd,
        .embedded_jlink,
        .embedded_probe_rs,
        .embedded_pyocd,
        .embedded_stlink,
        .embedded_qemu,
        => {
            if (cfg.adapter_type.eql("ccs-debug")) {
                console.pushLine(ctx.fmt("[CCS Debug] '{s}' uses TI XDS100v2 (ccs-debug). Select a 'CH32:' GDB configuration in the target dropdown to debug BeagleBone via arm-none-eabi-gdb.", .{cfg.name.slice()}));
                return false;
            }

            const gdb_bin = chooseGdbBinary(st, cfg) orelse {
                console.pushLine("[Embedded] No GDB client (`arm-none-eabi-gdb` / `riscv64-unknown-elf-gdb` / `gdb-multiarch`) found in PATH.");
                return false;
            };

            if (!cfg.program.isEmpty() and prog_on_disk == null and task_cmd.len == 0) {
                console.pushLine(ctx.fmt("[GDB] Executable not found on disk: {s}", .{prog_sub}));
                return false;
            }

            const default_tgt = switch (cfg.profile) {
                .embedded_jlink => "localhost:2331",
                .embedded_probe_rs => "localhost:1337",
                .embedded_stlink => "localhost:4242",
                .embedded_qemu => "localhost:1234",
                else => "localhost:3333",
            };
            var gdb_target = if (!cfg.gdb_target.isEmpty()) cfg.gdb_target.slice() else default_tgt;
            if (std.mem.indexOf(u8, gdb_target, "${input:") != null) {
                console.pushLine(ctx.fmt("[GDB] Unresolved input variable in gdbTarget: {s}", .{gdb_target}));
                return false;
            }

            var resolved_dev_buf: [128]u8 = undefined;
            const is_serial_target = std.mem.startsWith(u8, gdb_target, "/dev/cu.") or std.mem.startsWith(u8, gdb_target, "/dev/tty.");
            if (is_serial_target) {
                if (resolveSerialProbeDevice(gdb_target, &resolved_dev_buf)) |dev_path| {
                    if (!std.mem.eql(u8, dev_path, gdb_target)) {
                        console.pushLine(ctx.fmt("[GDB] Auto-detected probe port: {s} (config had {s})", .{ dev_path, gdb_target }));
                    }
                    gdb_target = dev_path;
                } else {
                    console.pushLine(ctx.fmt("[GDB] Probe serial device not found: {s}. Plug in the debug probe or update gdbTarget.", .{gdb_target}));
                    return false;
                }
            }

            const entry_pt = if (!cfg.entry_point.isEmpty()) cfg.entry_point.slice() else "";

            var srv_prefix: [512]u8 = undefined;
            var srv_cmd: []const u8 = "";
            switch (cfg.profile) {
                .embedded_openocd => if (st.openocd_installed) {
                    const cfgs = if (!cfg.config_files.isEmpty())
                        cfg.config_files.slice()
                    else
                        "-f interface/stlink.cfg -f target/stm32f4x.cfg";
                    srv_cmd = std.fmt.bufPrint(&srv_prefix, "(pgrep -x openocd >/dev/null || openocd {s} {s} </dev/null >/tmp/openocd_debug.log 2>&1 &) && sleep 0.4 && ", .{ cfgs, cfg.server_args.slice() }) catch "";
                },
                .embedded_jlink => if (st.jlink_installed) {
                    const iface = if (!cfg.interface.isEmpty()) cfg.interface.slice() else "swd";
                    const dev = if (!cfg.device.isEmpty()) cfg.device.slice() else "Cortex-M4";
                    srv_cmd = std.fmt.bufPrint(&srv_prefix, "(pgrep -x JLinkGDBServerCLExe >/dev/null || JLinkGDBServerCLExe -if {s} -device {s} -port 2331 {s} </dev/null >/tmp/jlink_debug.log 2>&1 &) && sleep 0.4 && ", .{ iface, dev, cfg.server_args.slice() }) catch "";
                },
                .embedded_probe_rs => if (st.probe_rs_installed) {
                    const chip = if (!cfg.device.isEmpty()) cfg.device.slice() else "RP2040";
                    srv_cmd = std.fmt.bufPrint(&srv_prefix, "(pgrep -x probe-rs >/dev/null || probe-rs gdb --chip {s} {s} </dev/null >/tmp/probers_debug.log 2>&1 &) && sleep 0.4 && ", .{ chip, cfg.server_args.slice() }) catch "";
                },
                .embedded_pyocd => if (st.pyocd_installed) {
                    const dev = if (!cfg.device.isEmpty()) cfg.device.slice() else "cortex_m";
                    srv_cmd = std.fmt.bufPrint(&srv_prefix, "(pgrep -x pyocd >/dev/null || pyocd gdbserver -t {s} {s} </dev/null >/tmp/pyocd_debug.log 2>&1 &) && sleep 0.4 && ", .{ dev, cfg.server_args.slice() }) catch "";
                },
                .embedded_stlink => if (st.stlink_installed) {
                    srv_cmd = std.fmt.bufPrint(&srv_prefix, "(pgrep -x st-util >/dev/null || st-util -p 4242 {s} </dev/null >/tmp/stutil_debug.log 2>&1 &) && sleep 0.4 && ", .{cfg.server_args.slice()}) catch "";
                },
                .embedded_qemu => {
                    const is_rv = std.mem.indexOf(u8, gdb_bin, "riscv") != null or std.mem.indexOf(u8, cfg.device.slice(), "rv") != null;
                    const qbin: ?[]const u8 = if (is_rv and st.qemu_riscv_installed)
                        "qemu-system-riscv64"
                    else if (st.qemu_arm_installed)
                        "qemu-system-arm"
                    else
                        null;
                    if (qbin) |qb| {
                        srv_cmd = std.fmt.bufPrint(&srv_prefix, "({s} -M virt -nographic -s -S -kernel \"{s}\" {s} </dev/null >/tmp/qemu_debug.log 2>&1 &) && sleep 0.3 && ", .{ qb, prog_sub, cfg.server_args.slice() }) catch "";
                    }
                },
                else => {},
            }

            const dbg_args = if (!cfg.debugger_args.isEmpty())
                cfg.debugger_args.slice()
            else if (is_serial_target)
                "--nx -iex \"set remotetimeout 30\" -iex \"set serial baud 115200\""
            else
                "";

            const target_cmd = if (is_serial_target)
                ctx.fmt("-ex \"target remote {s}\"", .{gdb_target})
            else
                ctx.fmt("-ex \"target extended-remote {s}\"", .{gdb_target});

            const ex_cmds = if (cfg.request == .attach)
                (if (!cfg.attach_cmds.isEmpty()) cfg.attach_cmds.slice() else if (!cfg.launch_cmds.isEmpty()) cfg.launch_cmds.slice() else "-ex \"monitor halt\"")
            else if (!cfg.launch_cmds.isEmpty())
                cfg.launch_cmds.slice()
            else if (cfg.load_firmware)
                "-ex \"monitor reset halt\" -ex \"load\""
            else
                "";

            const run_cmds = if (cfg.request == .launch and entry_pt.len > 0)
                ctx.fmt("-ex \"thbreak {s}\" -ex \"continue\"", .{entry_pt})
            else if (cfg.request == .launch and !cfg.stop_on_entry and !cfg.launch_cmds.isEmpty())
                "-ex \"continue\""
            else
                "";

            const prog_arg = if (prog_sub.len > 0) ctx.fmt("\"{s}\"", .{prog_sub}) else "";
            const full = ctx.fmt(
                "{s}{s}exec {s} -q {s} {s} -ex \"set pagination off\" -ex \"set confirm off\" -ex \"set width 0\" -ex \"set print pretty off\" -ex \"set print elements 64\" {s} {s} {s}",
                .{ prefix_task, srv_cmd, gdb_bin, dbg_args, prog_arg, target_cmd, ex_cmds, run_cmds },
            );
            console.pushLine(ctx.fmt("[GDB] Connecting to {s} (cwd: {s})...", .{ gdb_target, project_cwd }));
            if (st.spawnShellDebuggerProcess(project_cwd, full, true)) {
                syncBreakpointsToSubprocess(ctx, st);
                requestSubprocessInspection(ctx, st, b.session, console, b.svd_st);
                return true;
            }
            console.pushLine("[GDB] Failed to spawn debugger subprocess.");
            return false;
        },
    }
}

fn launchAttachProcess(ctx: *sdk.PluginContext, b: StateBundle, cfg: *const protocol.LaunchConfig) bool {
    const st = b.st;
    const pid_or_name = std.mem.trim(u8, cfg.pid_or_name.slice(), " \t");
    if (pid_or_name.len == 0 or std.mem.startsWith(u8, pid_or_name, "${")) {
        b.console.pushLine("[Attach] Set a numeric PID or process name in .vscode/launch.json (⚙) first.");
        ctx.setStatusNotice("Attach: Set PID or process name in .vscode/launch.json");
        return false;
    }

    var all_digits = true;
    for (pid_or_name) |c| {
        if (!std.ascii.isDigit(c)) {
            all_digits = false;
            break;
        }
    }

    const ws_root = st.workspace_root.slice();
    if (st.lldb_installed) {
        if (st.spawnLldbProcess(ws_root, null)) {
            if (all_digits) {
                st.sendDebuggerCommand(ctx.fmt("process attach --pid {s}", .{pid_or_name}));
            } else {
                st.sendDebuggerCommand(ctx.fmt("process attach --name \"{s}\"", .{pid_or_name}));
            }
            syncBreakpointsToSubprocess(ctx, st);
            requestSubprocessInspection(ctx, st, b.session, b.console, b.svd_st);
            return true;
        }
    } else if (st.gdb_installed and all_digits) {
        const full = ctx.fmt("exec gdb -q -p {s} -ex \"set pagination off\" -ex \"set confirm off\" -ex \"set width 0\" -ex \"set print pretty off\" -ex \"set print elements 64\"", .{pid_or_name});
        if (st.spawnShellDebuggerProcess(ws_root, full, true)) {
            syncBreakpointsToSubprocess(ctx, st);
            requestSubprocessInspection(ctx, st, b.session, b.console, b.svd_st);
            return true;
        }
    }
    return false;
}

// ============================================================================
// Demo Showcases (`demo_local` & `demo_embedded`)
// ============================================================================

fn applyDemoLocal(ctx: *sdk.PluginContext, b: StateBundle) void {
    const st = b.st;
    const targets = b.targets;
    const session = b.session;
    const console = b.console;

    st.stopSubprocess();
    session.clearAll();
    console.clearLines();
    b.svd_st.catalog.clear();

    // Ensure a local LLDB target is active
    var local_idx: ?usize = null;
    for (targets.catalog.slice(), 0..) |*c, i| {
        if (c.profile == .local_lldb or c.profile == .local_gdb) {
            local_idx = i;
            break;
        }
    }
    if (local_idx) |idx| {
        targets.catalog.select(idx);
        st.active_session_config = @intCast(idx);
    } else {
        _ = applyLaunchTemplate(st.workspace_root.slice(), .local_lldb, &targets.catalog, false);
        st.active_session_config = targets.catalog.selected;
    }

    st.demo_mode = .local;
    st.session_active = true;
    st.session_paused = true;
    st.is_gdb_mode = false;
    st.arch = .aarch64;
    st.reg_sys_only = false;
    st.sec_threads = true;
    st.sec_call_stack = true;
    st.sec_variables = true;
    st.sec_watch = true;
    st.sec_registers = false;
    st.sec_peripherals = false;
    st.sec_breakpoints = true;

    const demo_file = "src/app/state.zig";
    st.active_file.set(demo_file);
    st.current_line = 42;
    st.stop_reason.set("breakpoint 1.1");
    st.reg_pc = 0x0000_0001_0000_3A40;
    st.reg_sp = 0x0000_0001_6FDF_E8C0;
    st.reg_fp = 0x0000_0001_6FDF_E910;
    st.reg_lr = 0x0000_0001_0000_39F8;
    st.reg_x0 = 0x0000_6000_0180_4000;
    st.status_flags_reg = 0x6000_0000;
    st.has_status_flags = true;
    st.selected_thread = 0;
    st.selected_frame = 0;

    // 2 enabled + 1 disabled breakpoint visible near line 42
    ctx.clearBreakpoints();
    _ = ctx.toggleBreakpoint(demo_file, 42);
    _ = ctx.toggleBreakpoint(demo_file, 45);
    _ = ctx.toggleBreakpoint(demo_file, 49);
    ctx.setBreakpointEnabled(2, false);
    ctx.setDebugLocation(true, true, demo_file, 42, true);

    // 3 Threads
    const th_specs = [_]struct { id: u32, name: []const u8, state: []const u8, loc: []const u8, sel: bool }{
        .{ .id = 1, .name = "main", .state = "breakpoint 1.1", .loc = "0x100003A40", .sel = true },
        .{ .id = 2, .name = "io_poller", .state = "suspended", .loc = "0x100018C20", .sel = false },
        .{ .id = 3, .name = "metal_render", .state = "suspended", .loc = "0x100024F10", .sel = false },
    };
    for (th_specs, 0..) |ts, i| {
        session.threads[i] = .{ .id = ts.id, .selected = ts.sel };
        session.threads[i].name.set(ts.name);
        session.threads[i].state_desc.set(ts.state);
        session.threads[i].location.set(ts.loc);
    }
    session.thread_count = th_specs.len;

    // 5 Call Stack Frames
    const fr_specs = [_]struct { pc: u64, func: []const u8, file: []const u8, ln: u32 }{
        .{ .pc = 0x0000_0001_0000_3A40, .func = "EditorState.openFile", .file = "src/app/state.zig", .ln = 42 },
        .{ .pc = 0x0000_0001_0004_1290, .func = "buildWorkbench", .file = "src/app/main.zig", .ln = 86 },
        .{ .pc = 0x0000_0001_0005_81C0, .func = "runTwoPhaseFrame", .file = "src/ui/app_runner.zig", .ln = 184 },
        .{ .pc = 0x0000_0001_0008_B410, .func = "dispatchTick", .file = "src/platform/macos_host.zig", .ln = 312 },
        .{ .pc = 0x0000_0001_0000_1080, .func = "main", .file = "src/window_main.zig", .ln = 95 },
    };
    for (fr_specs, 0..) |fs, i| {
        session.frames[i] = .{ .index = @intCast(i), .pc = fs.pc, .line = fs.ln, .is_32bit = false };
        session.frames[i].func.set(fs.func);
        session.frames[i].file.set(fs.file);
    }
    session.frame_count = fr_specs.len;

    // Locals & Args
    const var_specs = [_]struct { n: []const u8, v: []const u8, t: []const u8, arg: bool, chg: bool }{
        .{ .n = "self", .v = "0x600001804000", .t = "*EditorState", .arg = true, .chg = false },
        .{ .n = "file_idx", .v = "7", .t = "usize", .arg = true, .chg = false },
        .{ .n = "pane_count", .v = "2", .t = "usize", .arg = false, .chg = true },
        .{ .n = "max_agents", .v = "8", .t = "u16", .arg = false, .chg = false },
        .{ .n = "show_sidebar", .v = "true", .t = "bool", .arg = false, .chg = false },
        .{ .n = "active_path", .v = "\"src/app/state.zig\"", .t = "[]const u8", .arg = false, .chg = false },
    };
    for (var_specs, 0..) |vs, i| {
        session.vars[i] = .{ .is_arg = vs.arg, .changed = vs.chg };
        session.vars[i].name.set(vs.n);
        session.vars[i].value.set(vs.v);
        session.vars[i].type_name.set(vs.t);
    }
    session.var_count = var_specs.len;

    // Watches
    st.watches[0].expr.set("*sp");
    st.watches[0].value.set("0x6FDFE8C0");
    st.watches[1].expr.set("pane_count");
    st.watches[1].value.set("2");
    st.watch_count = 2;

    // AArch64 Registers + NZCV
    const reg_specs = [_]struct { n: []const u8, v: u64, sys: bool, chg: bool }{
        .{ .n = "pc", .v = 0x0000_0001_0000_3A40, .sys = false, .chg = true },
        .{ .n = "sp", .v = 0x0000_0001_6FDF_E8C0, .sys = false, .chg = false },
        .{ .n = "fp", .v = 0x0000_0001_6FDF_E910, .sys = false, .chg = false },
        .{ .n = "lr", .v = 0x0000_0001_0000_39F8, .sys = false, .chg = false },
        .{ .n = "x0", .v = 0x0000_6000_0180_4000, .sys = false, .chg = true },
        .{ .n = "x1", .v = 0x0000_0000_0000_0007, .sys = false, .chg = false },
        .{ .n = "x2", .v = 0x0000_0000_0000_0002, .sys = false, .chg = true },
        .{ .n = "x3", .v = 0x0000_0001_6FDF_E9A8, .sys = false, .chg = false },
        .{ .n = "x4", .v = 0x0000_0000_0000_0008, .sys = false, .chg = false },
        .{ .n = "x5", .v = 0x0000_0000_0000_0001, .sys = false, .chg = false },
        .{ .n = "x8", .v = 0x0000_0001_000A_4000, .sys = false, .chg = false },
        .{ .n = "cpsr", .v = 0x6000_0000, .sys = true, .chg = false },
        .{ .n = "tpidr_el0", .v = 0x0000_0001_F8A2_1000, .sys = true, .chg = false },
    };
    var rbuf: [22]u8 = undefined;
    for (reg_specs, 0..) |rs, i| {
        session.regs[i] = .{ .numeric = rs.v, .prev_numeric = rs.v, .is_system = rs.sys, .changed = rs.chg };
        session.regs[i].name.set(rs.n);
        session.regs[i].value_str.set(std.fmt.bufPrint(&rbuf, "0x{X:0>12}", .{rs.v}) catch "0x0");
    }
    session.reg_count = reg_specs.len;

    // 8 PC Disassembly rows
    const dis_specs = [_]struct { addr: u64, bytes: []const u8, inst: []const u8, is_pc: bool }{
        .{ .addr = 0x1_0000_3A34, .bytes = "fd 7b bf a9", .inst = "stp   x29, x30, [sp, #-16]!", .is_pc = false },
        .{ .addr = 0x1_0000_3A38, .bytes = "fd 03 00 91", .inst = "mov   x29, sp", .is_pc = false },
        .{ .addr = 0x1_0000_3A3C, .bytes = "e0 07 00 f9", .inst = "str   x0, [sp, #8]", .is_pc = false },
        .{ .addr = 0x1_0000_3A40, .bytes = "e8 0b 40 f9", .inst = "ldr   x8, [sp, #16]   ; pane_count", .is_pc = true },
        .{ .addr = 0x1_0000_3A44, .bytes = "08 05 00 91", .inst = "add   x8, x8, #1", .is_pc = false },
        .{ .addr = 0x1_0000_3A48, .bytes = "e8 0b 00 f9", .inst = "str   x8, [sp, #16]", .is_pc = false },
        .{ .addr = 0x1_0000_3A4C, .bytes = "1e ff ff 97", .inst = "bl    EditorState.syncCursorTelemetry", .is_pc = false },
        .{ .addr = 0x1_0000_3A50, .bytes = "fd 7b c1 a8", .inst = "ldp   x29, x30, [sp], #16", .is_pc = false },
    };
    for (dis_specs, 0..) |ds, i| {
        session.disasm[i] = .{ .addr = ds.addr, .is_32bit = false, .is_pc = ds.is_pc };
        session.disasm[i].bytes_hex.set(ds.bytes);
        session.disasm[i].inst.set(ds.inst);
    }
    session.disasm_count = dis_specs.len;

    // 128B stack memory dump
    session.memory.base_addr = 0x0000_0001_6FDF_E8C0;
    session.memory.is_32bit = false;
    session.memory.expr.set("$sp");
    session.memory.valid_len = 128;
    for (0..128) |idx| {
        session.memory.bytes[idx] = @truncate((idx * 13 + 0x20) ^ 0x5A);
    }
    const tag = "EditorState::openFile";
    @memcpy(session.memory.bytes[16 .. 16 + tag.len], tag);

    // Informative REPL Console lines
    console.pushLine("(lldb) target create \"zig-out/bin/lightning\" --arch arm64");
    console.pushLine("Breakpoint 1: where = lightning`EditorState.openFile + 12 at src/app/state.zig:42");
    console.pushLine("* thread #1, queue = 'com.apple.main-thread', stop reason = breakpoint 1.1");
    console.pushLine("  frame #0: 0x0000000100003a40 lightning`EditorState.openFile(self=0x600001804000, file_idx=7)");

    const msg = "Demo Local LLDB paused @ src/app/state.zig:42 (NZCV: Z C)";
    st.last_status.set(msg);
    ctx.setStatusNotice(msg);
    st.want_console_tab_frames = 2;
    st.bottom_panel_seen = false;
    ctx.requestContinuousRedraw();
}

fn applyDemoEmbedded(ctx: *sdk.PluginContext, b: StateBundle) void {
    const st = b.st;
    const targets = b.targets;
    const session = b.session;
    const console = b.console;
    const svd_st = b.svd_st;

    st.stopSubprocess();
    session.clearAll();
    console.clearLines();

    // Upsert/select STM32F407VG OpenOCD SWD target
    var cfg = protocol.LaunchConfig{};
    cfg.name.set("STM32F407VG (OpenOCD SWD)");
    cfg.adapter_type.set("cortex-debug");
    cfg.profile = .embedded_openocd;
    cfg.request = .launch;
    cfg.program.set("build/firmware.elf");
    cfg.server_type.set("openocd");
    cfg.config_files.set("-f interface/stlink.cfg -f target/stm32f4x.cfg");
    cfg.device.set("STM32F407VG");
    cfg.interface.set("swd");
    cfg.gdb_path.set("arm-none-eabi-gdb");
    cfg.gdb_target.set("localhost:3333");
    cfg.entry_point.set("main");
    cfg.load_firmware = true;

    var found_idx: ?usize = null;
    for (targets.catalog.slice(), 0..) |*c, i| {
        if (c.name.eql(cfg.name.slice())) {
            found_idx = i;
            break;
        }
    }
    if (found_idx) |idx| {
        targets.catalog.configs[idx] = cfg;
        targets.catalog.select(idx);
    } else if (targets.catalog.add(cfg)) {
        targets.catalog.select(targets.catalog.count - 1);
    } else {
        targets.catalog.configs[targets.catalog.count - 1] = cfg;
        targets.catalog.select(targets.catalog.count - 1);
    }
    st.active_session_config = targets.catalog.selected;

    st.demo_mode = .embedded;
    st.session_active = true;
    st.session_paused = true;
    st.is_gdb_mode = true;
    st.mem_addr_input.set("0x20000000");
    st.arch = .arm_cortex_m;
    st.reg_sys_only = true; // Compact Sys registers in sidebar so SVD bitfields stay crisp & unclipped
    st.sec_threads = false;
    st.sec_call_stack = true;
    st.sec_variables = false;
    st.sec_watch = false;
    st.sec_registers = true;
    st.sec_peripherals = true;
    st.sec_breakpoints = true;

    const demo_file = "src/app/main.zig";
    st.active_file.set(demo_file);
    st.current_line = 62;
    st.stop_reason.set("hardware breakpoint");
    st.reg_pc = 0x0800_02B4;
    st.reg_sp = 0x2001_FF80;
    st.reg_fp = 0x2001_FFC0;
    st.reg_lr = 0x0800_02D1;
    st.reg_x0 = 0x4001_1000;
    st.status_flags_reg = 0x6100_0000;
    st.has_status_flags = true;
    st.selected_thread = 0;
    st.selected_frame = 0;

    // 2 enabled + 1 disabled hardware breakpoints visible near line 62
    ctx.clearBreakpoints();
    _ = ctx.toggleBreakpoint(demo_file, 62);
    _ = ctx.toggleBreakpoint(demo_file, 65);
    _ = ctx.toggleBreakpoint(demo_file, 69);
    ctx.setBreakpointEnabled(2, false);
    ctx.setDebugLocation(true, true, demo_file, 62, true);

    // Load STM32F4 SVD preset + live MMIO register updates + expand USART1 & GPIOD
    svd.loadPreset(.stm32f4_cortex_m, &svd_st.catalog);
    svd_st.loaded_preset = .stm32f4_cortex_m;
    svd_st.loaded_path.clear();

    _ = svd.updateRegisterValue(&svd_st.catalog, 0x4001_1000, 0x0000_00C0);
    _ = svd.updateRegisterValue(&svd_st.catalog, 0x4001_1000, 0x0000_00E0); // USART1->SR dirty (TXE=1, TC=1, RXNE=1)
    _ = svd.updateRegisterValue(&svd_st.catalog, 0x4001_100C, 0x0000_200C); // USART1->CR1 (UE=1, TE=1, RE=1)
    _ = svd.updateRegisterValue(&svd_st.catalog, 0x4002_0C00, 0x5500_0000); // GPIOD->MODER (PD12..15 outputs)
    _ = svd.updateRegisterValue(&svd_st.catalog, 0x4002_0C14, 0x0000_5000);
    _ = svd.updateRegisterValue(&svd_st.catalog, 0x4002_0C14, 0x0000_F000); // GPIOD->ODR dirty
    _ = svd.updateRegisterValue(&svd_st.catalog, 0xE000_ED28, 0x0000_0000); // SCB->CFSR

    if (svd_st.catalog.findPeripheral("USART1")) |u_idx| {
        svd_st.catalog.peripherals[u_idx].expanded = true;
        if (svd_st.catalog.findRegister(u_idx, "SR")) |sr_idx| {
            svd_st.catalog.registers[sr_idx].expanded = true;
        }
    }
    if (svd_st.catalog.findPeripheral("GPIOD")) |g_idx| {
        svd_st.catalog.peripherals[g_idx].expanded = true;
        if (svd_st.catalog.findRegister(g_idx, "ODR")) |odr_idx| {
            svd_st.catalog.registers[odr_idx].expanded = true;
        }
    }

    // 2 Embedded Threads
    session.threads[0] = .{ .id = 1, .selected = true };
    session.threads[0].name.set("Remote target (Cortex-M4)");
    session.threads[0].state_desc.set("halted (SWD)");
    session.threads[0].location.set("0x080002B4");
    session.threads[1] = .{ .id = 2, .selected = false };
    session.threads[1].name.set("SysTick_Handler");
    session.threads[1].state_desc.set("idle");
    session.threads[1].location.set("0x08000410");
    session.thread_count = 2;

    // 2 Call Stack Frames
    session.frames[0] = .{ .index = 0, .pc = 0x0800_02B4, .line = 62, .is_32bit = true };
    session.frames[0].func.set("uart_poll");
    session.frames[0].file.set("src/app/main.zig");
    session.frames[1] = .{ .index = 1, .pc = 0x0800_0188, .line = 24, .is_32bit = true };
    session.frames[1].func.set("Reset_Handler");
    session.frames[1].file.set("startup_stm32f4.s");
    session.frame_count = 2;

    // Locals
    session.vars[0] = .{ .is_arg = true };
    session.vars[0].name.set("usart_base");
    session.vars[0].value.set("0x40011000");
    session.vars[0].type_name.set("*USART_TypeDef");
    session.vars[1] = .{ .changed = true };
    session.vars[1].name.set("sr_flags");
    session.vars[1].value.set("0x000000E0");
    session.vars[1].type_name.set("u32");
    session.vars[2] = .{};
    session.vars[2].name.set("led_mask");
    session.vars[2].value.set("0xF000");
    session.vars[2].type_name.set("u16");
    session.var_count = 3;

    // Cortex-M4 Registers (`r0..r12`, `sp`, `lr`, `pc`, `xpsr`, `msp`, `psp`, `primask`, `control`)
    const cm_regs = [_]struct { n: []const u8, v: u64, sys: bool, chg: bool }{
        .{ .n = "r0", .v = 0x4001_1000, .sys = false, .chg = false },
        .{ .n = "r1", .v = 0x0000_00E0, .sys = false, .chg = true },
        .{ .n = "r2", .v = 0x0000_F000, .sys = false, .chg = true },
        .{ .n = "r3", .v = 0x2000_0020, .sys = false, .chg = false },
        .{ .n = "r4", .v = 0x0800_1200, .sys = false, .chg = false },
        .{ .n = "r5", .v = 0x0000_0001, .sys = false, .chg = false },
        .{ .n = "r6", .v = 0x0000_0000, .sys = false, .chg = false },
        .{ .n = "r7", .v = 0x2001_FF80, .sys = false, .chg = false },
        .{ .n = "r8", .v = 0x0000_0000, .sys = false, .chg = false },
        .{ .n = "r9", .v = 0x0000_0000, .sys = false, .chg = false },
        .{ .n = "r10", .v = 0x0000_0000, .sys = false, .chg = false },
        .{ .n = "r11", .v = 0x0000_0000, .sys = false, .chg = false },
        .{ .n = "r12", .v = 0x0001_C200, .sys = false, .chg = false },
        .{ .n = "sp", .v = 0x2001_FF80, .sys = false, .chg = false },
        .{ .n = "lr", .v = 0x0800_02D1, .sys = false, .chg = false },
        .{ .n = "pc", .v = 0x0800_02B4, .sys = false, .chg = true },
        .{ .n = "xpsr", .v = 0x6100_0000, .sys = true, .chg = false },
        .{ .n = "msp", .v = 0x2001_FF80, .sys = true, .chg = false },
        .{ .n = "psp", .v = 0x0000_0000, .sys = true, .chg = false },
        .{ .n = "primask", .v = 0x0000_0000, .sys = true, .chg = false },
        .{ .n = "control", .v = 0x0000_0000, .sys = true, .chg = false },
    };
    var rbuf: [22]u8 = undefined;
    for (cm_regs, 0..) |rs, i| {
        session.regs[i] = .{ .numeric = rs.v, .prev_numeric = rs.v, .is_system = rs.sys, .changed = rs.chg };
        session.regs[i].name.set(rs.n);
        session.regs[i].value_str.set(std.fmt.bufPrint(&rbuf, "0x{X:0>8}", .{rs.v}) catch "0x0");
    }
    session.reg_count = cm_regs.len;

    // Thumb-2 Disassembly around 0x080002B4
    const dis_specs = [_]struct { addr: u64, bytes: []const u8, inst: []const u8, is_pc: bool }{
        .{ .addr = 0x0800_02AC, .bytes = "4b 48", .inst = "ldr   r0, [pc, #300]  ; USART1_BASE", .is_pc = false },
        .{ .addr = 0x0800_02AE, .bytes = "01 68", .inst = "ldr   r1, [r0, #0]    ; USART1->SR", .is_pc = false },
        .{ .addr = 0x0800_02B0, .bytes = "11 f0 20 0f", .inst = "tst.w r1, #0x20       ; RXNE", .is_pc = false },
        .{ .addr = 0x0800_02B4, .bytes = "f000 f82a", .inst = "bl    uart_poll", .is_pc = true },
        .{ .addr = 0x0800_02B8, .bytes = "49 4a", .inst = "ldr   r2, [pc, #292]  ; GPIOD->ODR", .is_pc = false },
        .{ .addr = 0x0800_02BA, .bytes = "13 60", .inst = "str   r3, [r2, #0]", .is_pc = false },
        .{ .addr = 0x0800_02BC, .bytes = "e7 fe", .inst = "b.n   0x080002bc", .is_pc = false },
    };
    for (dis_specs, 0..) |ds, i| {
        session.disasm[i] = .{ .addr = ds.addr, .is_32bit = true, .is_pc = ds.is_pc };
        session.disasm[i].bytes_hex.set(ds.bytes);
        session.disasm[i].inst.set(ds.inst);
    }
    session.disasm_count = dis_specs.len;

    // SRAM 0x20000000 128-byte Memory Hex Dump (with prev_bytes for diff marker)
    session.memory.base_addr = 0x2000_0000;
    session.memory.is_32bit = true;
    session.memory.expr.set("0x20000000");
    session.memory.valid_len = 128;
    const sram_banner = "STM32F407VG-SWD\x00UART1=115200\x00\x00\x00";
    for (0..128) |idx| {
        const bval: u8 = @truncate(if (idx < 16) (idx * 17) else (idx ^ 0xA5));
        session.memory.bytes[idx] = bval;
        session.memory.prev_bytes[idx] = bval;
    }
    // Initial MSP & Reset vector lookalike + ASCII banner at 0x20000010
    const hdr_bytes = [_]u8{ 0x80, 0xFF, 0x01, 0x20, 0x81, 0x02, 0x00, 0x08, 0xE0, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x00, 0x00 };
    @memcpy(session.memory.bytes[0..16], &hdr_bytes);
    @memcpy(session.memory.prev_bytes[0..16], &hdr_bytes);
    session.memory.bytes[8] = 0xE0;
    session.memory.prev_bytes[8] = 0xC0; // Show changed byte in row 0
    @memcpy(session.memory.bytes[16 .. 16 + sram_banner.len], sram_banner);
    @memcpy(session.memory.prev_bytes[16 .. 16 + sram_banner.len], sram_banner);
    session.memory.has_prev = true;

    // OpenOCD / GDB Probe Console Log
    console.pushLine("[OpenOCD] Info : stm32f4x.cpu: Cortex-M4 r0p1 processor detected (SWD 4000 kHz)");
    console.pushLine("[OpenOCD] Info : stm32f4x.cpu: target has 6 breakpoints, 4 watchpoints");
    console.pushLine("(gdb) target extended-remote localhost:3333 && monitor reset halt && load");
    console.pushLine("Breakpoint 1, uart_poll (usart_base=0x40011000) at src/app/main.zig:62");

    const msg = "Demo Embedded OpenOCD SWD halted @ 0x080002B4 (STM32F407VG)";
    st.last_status.set(msg);
    ctx.setStatusNotice(msg);
    st.want_console_tab_frames = 2;
    st.bottom_panel_seen = false;
    ctx.requestContinuousRedraw();
}

// ============================================================================
// Command & REPL Execution
// ============================================================================

fn completeReplInput(input: *protocol.FixedString(192), session: *const SessionState, is_gdb: bool) bool {
    const slice = input.slice();
    if (slice.len == 0) return false;

    var token_start: usize = slice.len;
    while (token_start > 0) {
        const ch = slice[token_start - 1];
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$') {
            token_start -= 1;
        } else {
            break;
        }
    }
    const prefix = slice[token_start..];
    if (prefix.len == 0) return false;

    const is_first_token = (std.mem.trimStart(u8, slice[0..token_start], " \t").len == 0);

    var lcp_buf: [64]u8 = undefined;
    var lcp_len: usize = 0;
    var match_count: usize = 0;

    const considerCandidate = struct {
        fn consider(cand: []const u8, pfx: []const u8, buf: *[64]u8, cur_lcp_len: *usize, count: *usize) void {
            if (!std.mem.startsWith(u8, cand, pfx)) return;
            const n = @min(cand.len, buf.len);
            if (count.* == 0) {
                @memcpy(buf[0..n], cand[0..n]);
                cur_lcp_len.* = n;
            } else {
                const limit = @min(cur_lcp_len.*, n);
                var k: usize = 0;
                while (k < limit and buf[k] == cand[k]) : (k += 1) {}
                cur_lcp_len.* = k;
            }
            count.* += 1;
        }
    }.consider;

    if (prefix[0] == '$') {
        const reg_pfx = prefix[1..];
        var reg_cand_buf: [48]u8 = undefined;
        for (session.regs[0..session.reg_count]) |*r| {
            const rname = r.name.slice();
            if (rname.len == 0 or rname.len + 1 > reg_cand_buf.len) continue;
            if (!std.mem.startsWith(u8, rname, reg_pfx)) continue;
            reg_cand_buf[0] = '$';
            @memcpy(reg_cand_buf[1 .. 1 + rname.len], rname);
            considerCandidate(reg_cand_buf[0 .. 1 + rname.len], prefix, &lcp_buf, &lcp_len, &match_count);
        }
        if (session.reg_count == 0) {
            const std_regs = [_][]const u8{ "$pc", "$sp", "$fp", "$lr" };
            for (std_regs) |sr| {
                considerCandidate(sr, prefix, &lcp_buf, &lcp_len, &match_count);
            }
        }
    } else {
        for (session.vars[0..session.var_count]) |*v| {
            considerCandidate(v.name.slice(), prefix, &lcp_buf, &lcp_len, &match_count);
        }
        if (is_first_token) {
            const common_cmds = [_][]const u8{
                "backtrace", "break", "bt", "clear", "continue", "disassemble",
                "finish", "frame", "help", "next", "print", "quit", "step",
                "stepi", "thread", "watch",
            };
            for (common_cmds) |c| {
                considerCandidate(c, prefix, &lcp_buf, &lcp_len, &match_count);
            }
            if (is_gdb) {
                const gdb_cmds = [_][]const u8{ "info", "monitor" };
                for (gdb_cmds) |c| considerCandidate(c, prefix, &lcp_buf, &lcp_len, &match_count);
            } else {
                const lldb_cmds = [_][]const u8{ "expr", "memory", "process", "register" };
                for (lldb_cmds) |c| considerCandidate(c, prefix, &lcp_buf, &lcp_len, &match_count);
            }
        }
    }

    if (match_count == 0 or lcp_len <= prefix.len) return false;
    if (token_start + lcp_len > input.buf.len) return false;
    @memcpy(input.buf[token_start .. token_start + lcp_len], lcp_buf[0..lcp_len]);
    input.len = token_start + lcp_len;
    return true;
}

fn isKnownDebuggerVerb(verb: []const u8) bool {
    const verbs = [_][]const u8{
        "p",          "print",     "po",       "expr",       "expression", "call",
        "x",          "bt",        "backtrace","where",      "frame",      "f",
        "up",         "down",      "thread",   "threads",    "info",       "reg",
        "register",   "registers", "disas",    "disassemble","memory",     "mem",
        "break",      "b",         "br",       "breakpoint", "tbreak",     "delete",
        "del",        "watch",     "rwatch",   "awatch",     "monitor",    "mon",
        "target",     "process",   "run",      "r",          "attach",     "detach",
        "load",       "set",       "show",     "list",       "l",          "source",
        "settings",   "platform",  "plugin",   "script",     "apropos",    "help",
        "h",          "?",         "version",  "image",      "type",
    };
    if (std.mem.startsWith(u8, verb, "x/")) return true;
    for (verbs) |v| {
        if (std.ascii.eqlIgnoreCase(verb, v)) return true;
    }
    return false;
}

fn shouldAutoPrintExpression(cmd: []const u8, session: *const SessionState) bool {
    if (cmd.len == 0) return false;
    var end: usize = 0;
    while (end < cmd.len and cmd[end] != ' ' and cmd[end] != '\t') : (end += 1) {}
    const first_tok = cmd[0..end];
    if (isKnownDebuggerVerb(first_tok)) return false;

    if (cmd[0] == '*' or cmd[0] == '&' or cmd[0] == '(' or cmd[0] == '$') return true;
    if (std.mem.indexOf(u8, first_tok, "->") != null or
        std.mem.indexOfScalar(u8, first_tok, '.') != null or
        std.mem.indexOfScalar(u8, first_tok, '[') != null)
    {
        return true;
    }

    for (session.vars[0..session.var_count]) |*v| {
        if (v.name.eql(first_tok)) return true;
    }
    return false;
}

fn formatOfflineVarOrReg(ctx: *sdk.PluginContext, st: *const CoreState, session: *const SessionState, expr: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, expr, " \t");
    if (trimmed.len > 1 and trimmed[0] == '$') {
        const rname = trimmed[1..];
        for (session.regs[0..session.reg_count]) |*r| {
            if (std.ascii.eqlIgnoreCase(r.name.slice(), rname)) {
                return r.value_str.slice();
            }
        }
        if (std.ascii.eqlIgnoreCase(rname, "pc")) return ctx.fmt("0x{X:0>8}", .{st.reg_pc});
        if (std.ascii.eqlIgnoreCase(rname, "sp")) return ctx.fmt("0x{X:0>8}", .{st.reg_sp});
        if (std.ascii.eqlIgnoreCase(rname, "fp")) return ctx.fmt("0x{X:0>8}", .{st.reg_fp});
        if (std.ascii.eqlIgnoreCase(rname, "lr")) return ctx.fmt("0x{X:0>8}", .{st.reg_lr});
        if (std.ascii.eqlIgnoreCase(rname, "x0")) return ctx.fmt("0x{X:0>8}", .{st.reg_x0});
    }
    for (session.vars[0..session.var_count]) |*v| {
        if (v.name.eql(trimmed)) {
            return v.value.slice();
        }
    }
    for (st.watches[0..st.watch_count]) |*w| {
        if (w.expr.eql(trimmed) and !w.value.isEmpty()) {
            return w.value.slice();
        }
    }
    return "<unavailable>";
}

fn executeReplCommand(ctx: *sdk.PluginContext, b: StateBundle, raw_cmd: []const u8) void {
    const st = b.st;
    const session = b.session;
    const console = b.console;
    const cmd = std.mem.trim(u8, raw_cmd, " \t\r\n");
    if (cmd.len == 0) return;

    // Handle local console clear before any subprocess send so `clear` never deletes GDB breakpoints.
    if (std.mem.eql(u8, cmd, "clear") or std.mem.eql(u8, cmd, "cls")) {
        console.clearLines();
        return;
    }

    console.pushLine(ctx.fmt("> {s}", .{cmd}));

    // Execution and lifecycle aliases delegate once to `onCommand` (avoids double-stepping live subprocesses).
    if (std.mem.eql(u8, cmd, "n") or std.mem.eql(u8, cmd, "next")) {
        onCommand(ctx, "lldb_debug.step_over");
        return;
    } else if (std.mem.eql(u8, cmd, "s") or std.mem.eql(u8, cmd, "step")) {
        onCommand(ctx, "lldb_debug.step_into");
        return;
    } else if (std.mem.eql(u8, cmd, "finish")) {
        onCommand(ctx, "lldb_debug.step_out");
        return;
    } else if (std.mem.eql(u8, cmd, "si") or std.mem.eql(u8, cmd, "stepi")) {
        onCommand(ctx, "lldb_debug.step_instr");
        return;
    } else if (std.mem.eql(u8, cmd, "c") or std.mem.eql(u8, cmd, "continue")) {
        onCommand(ctx, "lldb_debug.continue");
        return;
    } else if (std.mem.eql(u8, cmd, "halt") or std.mem.eql(u8, cmd, "monitor reset halt")) {
        onCommand(ctx, "lldb_debug.reset_halt");
        return;
    } else if (std.mem.eql(u8, cmd, "q") or std.mem.eql(u8, cmd, "quit")) {
        onCommand(ctx, "lldb_debug.stop");
        return;
    }

    if (st.isSubprocessRunning()) {
        if (shouldAutoPrintExpression(cmd, session)) {
            st.sendDebuggerCommand(ctx.fmt("print {s}", .{cmd}));
        } else {
            st.sendDebuggerCommand(cmd);
        }
        return;
    }

    if (std.mem.eql(u8, cmd, "bt") or std.mem.eql(u8, cmd, "backtrace")) {
        if (session.frame_count == 0) {
            console.pushLine("No stack frames available.");
        } else {
            for (session.frames[0..session.frame_count]) |*fr| {
                console.pushLine(ctx.fmt("#{d} 0x{X:0>8} {s}() at {s}:{d}", .{
                    fr.index, fr.pc, fr.func.slice(), fr.file.slice(), fr.line,
                }));
            }
        }
    } else if (std.mem.startsWith(u8, cmd, "reg") or std.mem.eql(u8, cmd, "info reg")) {
        console.pushLine(ctx.fmt("pc=0x{X:0>8} sp=0x{X:0>8} fp=0x{X:0>8} lr=0x{X:0>8}", .{
            st.reg_pc, st.reg_sp, st.reg_fp, st.reg_lr,
        }));
    } else if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "?")) {
        console.pushLine("Commands: bt, reg/info reg, p <expr>, n, s, finish, si, c, halt, quit, clear");
    } else if (std.mem.startsWith(u8, cmd, "p ") or std.mem.startsWith(u8, cmd, "print ")) {
        const sp_idx = std.mem.indexOfScalar(u8, cmd, ' ') orelse 0;
        const expr = std.mem.trim(u8, cmd[sp_idx + 1 ..], " \t");
        if (expr.len > 0) {
            const val_s = formatOfflineVarOrReg(ctx, st, session, expr);
            console.pushLine(ctx.fmt("$0 = {s} ({s})", .{ val_s, expr }));
        }
    } else if (shouldAutoPrintExpression(cmd, session)) {
        const val_s = formatOfflineVarOrReg(ctx, st, session, cmd);
        console.pushLine(ctx.fmt("$0 = {s} ({s})", .{ val_s, cmd }));
    } else {
        console.pushLine("No active debugger session. Press F5 to launch.");
    }
}

fn openAndEnsureConfigFile(ctx: *sdk.PluginContext, b: StateBundle, is_tasks: bool) void {
    const st = b.st;
    const ws_root = st.workspace_root.slice();
    var dir_z: [512:0]u8 = @splat(0);
    var file_z: [512:0]u8 = @splat(0);
    const rel = if (is_tasks) ".vscode/tasks.json" else ".vscode/launch.json";
    const path_z = formatWorkspacePathZ(ws_root, rel, &file_z) orelse return;
    if (!sdk.fs_util.pathExistsOnDisk(path_z)) {
        if (formatWorkspacePathZ(ws_root, ".vscode", &dir_z)) |dz| {
            _ = sdk.fs_util.mkdir(dz, 0o755);
        }
        if (is_tasks) {
            const def_tasks =
                \\{
                \\  "version": "2.0.0",
                \\  "tasks": [
                \\    { "label": "zig build", "type": "shell", "command": "zig build", "group": "build" },
                \\    { "label": "zig build test", "type": "shell", "command": "zig build test", "group": "test" }
                \\  ]
                \\}
                \\
            ;
            _ = writeFileBytes(path_z, def_tasks);
        } else {
            var tmpl_buf: [2048]u8 = undefined;
            const prof = if (b.targets.catalog.active()) |c| c.profile else protocol.TargetProfile.local_lldb;
            const tmpl = protocol.generateLaunchTemplateJson(prof, &tmpl_buf);
            _ = writeFileBytes(path_z, tmpl);
        }
    }
    reloadConfigsAndDiscover(ctx, b, true);
    _ = ctx.openFilePath(rel);
    ctx.setStatusNotice(ctx.fmt("Opened {s}", .{rel}));
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn lineContainsIdent(line_txt: []const u8, ident: []const u8) bool {
    if (ident.len == 0 or line_txt.len < ident.len) return false;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, line_txt, pos, ident)) |idx| {
        const before_ok = (idx == 0) or !isIdentChar(line_txt[idx - 1]);
        const after_idx = idx + ident.len;
        const after_ok = (after_idx >= line_txt.len) or !isIdentChar(line_txt[after_idx]);
        if (before_ok and after_ok) return true;
        pos = idx + 1;
    }
    return false;
}

fn codeOnlyPrefix(line_txt: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, line_txt, " \t");
    if (trimmed.len == 0 or trimmed[0] == '#' or trimmed[0] == '*') return "";
    if (std.mem.startsWith(u8, trimmed, "//") or std.mem.startsWith(u8, trimmed, "/*")) return "";
    var i: usize = 0;
    var in_quote: u8 = 0;
    while (i < line_txt.len) {
        const ch = line_txt[i];
        if (in_quote != 0) {
            if (ch == '\\' and i + 1 < line_txt.len) {
                i += 2;
                continue;
            }
            if (ch == in_quote) in_quote = 0;
            i += 1;
            continue;
        }
        if (ch == '"' or ch == '\'') {
            in_quote = ch;
            i += 1;
            continue;
        }
        if (ch == '/' and i + 1 < line_txt.len and (line_txt[i + 1] == '/' or line_txt[i + 1] == '*')) {
            return line_txt[0..i];
        }
        i += 1;
    }
    return line_txt;
}

fn formatLineDebugVirtualText(
    code_line: []const u8,
    st: *const CoreState,
    session: *const SessionState,
    globals_only: bool,
    out_buf: *[80]u8,
) ?[]const u8 {
    if (code_line.len == 0) return null;
    var w: usize = 0;
    var matched_any = false;

    for (session.vars[0..session.var_count]) |*v| {
        if (globals_only and !v.is_global) continue;
        const vname = v.name.slice();
        if (lineContainsIdent(code_line, vname)) {
            const part = std.fmt.bufPrint(out_buf[w..], "{s}{s} = {s}", .{
                if (matched_any) ", " else "",
                vname,
                v.value.slice(),
            }) catch break;
            w += part.len;
            matched_any = true;
            if (w >= 68) break;
        }
    }
    if (!globals_only and w < 68) {
        for (st.watches[0..st.watch_count]) |*watch| {
            const wexpr = watch.expr.slice();
            if (wexpr.len == 0 or watch.value.isEmpty() or std.mem.eql(u8, watch.value.slice(), "—")) continue;
            // Only inline-match plain identifiers (not already shown from `session.vars`)
            const is_simple_ident = for (wexpr) |ch| {
                if (!isIdentChar(ch)) break false;
            } else true;
            if (!is_simple_ident) continue;
            var already = false;
            for (session.vars[0..session.var_count]) |*v| {
                if (v.name.eql(wexpr)) {
                    already = true;
                    break;
                }
            }
            if (already) continue;
            if (lineContainsIdent(code_line, wexpr)) {
                const part = std.fmt.bufPrint(out_buf[w..], "{s}{s} = {s}", .{
                    if (matched_any) ", " else "",
                    wexpr,
                    watch.value.slice(),
                }) catch break;
                w += part.len;
                matched_any = true;
            }
        }
    }
    return if (matched_any and w > 0) out_buf[0..w] else null;
}

fn syncDebugVars(ctx: *sdk.PluginContext, st: *const CoreState, session: *const SessionState) void {
    if (!st.session_active or !st.session_paused) {
        ctx.setDebugVars(&.{});
        return;
    }
    var out: [64]sdk.DebugVar = undefined;
    var count: usize = 0;

    for (session.vars[0..session.var_count]) |*v| {
        if (count >= out.len) break;
        out[count] = .{
            .name = sdk.abi.AbiSlice.fromZig(v.name.slice()),
            .value = sdk.abi.AbiSlice.fromZig(v.value.slice()),
            .type_name = sdk.abi.AbiSlice.fromZig(v.type_name.slice()),
            .is_arg = v.is_arg,
            .is_global = v.is_global,
            .changed = v.changed,
        };
        count += 1;
    }
    for (st.watches[0..st.watch_count]) |*watch| {
        if (count >= out.len) break;
        const wexpr = watch.expr.slice();
        if (wexpr.len == 0 or watch.value.isEmpty() or std.mem.eql(u8, watch.value.slice(), "—")) continue;
        var dup = false;
        for (session.vars[0..session.var_count]) |*v| {
            if (v.name.eql(wexpr)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        out[count] = .{
            .name = sdk.abi.AbiSlice.fromZig(wexpr),
            .value = sdk.abi.AbiSlice.fromZig(watch.value.slice()),
            .changed = watch.changed,
        };
        count += 1;
    }
    ctx.setDebugVars(out[0..count]);
}

fn syncDebugVirtualTexts(ctx: *sdk.PluginContext, st: *const CoreState, session: *const SessionState) void {
    if (!st.session_active or !st.session_paused or st.current_line == 0) {
        ctx.setDebugVirtualTexts("", &.{});
        return;
    }
    const buf = ctx.activeBuffer() orelse {
        ctx.setDebugVirtualTexts("", &.{});
        return;
    };
    if (buf.line_count == 0) {
        ctx.setDebugVirtualTexts("", &.{});
        return;
    }

    const active_base = std.fs.path.basename(st.active_file.slice());
    const buf_base = std.fs.path.basename(buf.file_path);
    const is_same_file = st.active_file.isEmpty() or std.mem.eql(u8, active_base, buf_base);

    var items: [32]sdk.DebugVirtualText = undefined;
    var count: usize = 0;

    // 1. Active stop window around `st.current_line` when viewing the stopped file
    const min_ln: u32 = if (st.current_line > 25) st.current_line - 25 else 1;
    const max_ln: u32 = @min(buf.line_count, st.current_line + 15);
    if (is_same_file) {
        var ln: u32 = min_ln;
        while (ln <= max_ln and count < items.len) : (ln += 1) {
            const lr = ctx.lineRange(buf.buffer_id, ln - 1);
            const line_txt = if (lr.end <= buf.text.len and lr.start <= lr.end) buf.text[lr.start..lr.end] else "";
            var matched_buf: [80]u8 = undefined;
            if (formatLineDebugVirtualText(codeOnlyPrefix(line_txt), st, session, false, &matched_buf)) |formatted| {
                items[count] = .{
                    .line_1based = ln,
                    .text = sdk.abi.AbiSlice.fromZig(ctx.fmt("{s}", .{formatted})),
                };
                count += 1;
            }
        }
    }

    // 2. Top-of-file global variable declarations (`1..min(30, line_count)`)
    const global_scan_end: u32 = @min(buf.line_count, 30);
    var gln: u32 = 1;
    while (gln <= global_scan_end and count < items.len) : (gln += 1) {
        if (is_same_file and gln >= min_ln and gln <= max_ln) continue;
        const lr = ctx.lineRange(buf.buffer_id, gln - 1);
        const line_txt = if (lr.end <= buf.text.len and lr.start <= lr.end) buf.text[lr.start..lr.end] else "";
        var matched_buf: [80]u8 = undefined;
        if (formatLineDebugVirtualText(codeOnlyPrefix(line_txt), st, session, true, &matched_buf)) |formatted| {
            items[count] = .{
                .line_1based = gln,
                .text = sdk.abi.AbiSlice.fromZig(ctx.fmt("{s}", .{formatted})),
            };
            count += 1;
        }
    }

    ctx.setDebugVirtualTexts(buf.file_path, items[0..count]);
}

fn registerCommands(ctx: *sdk.PluginContext) void {
    ctx.registerCommand("lldb_debug.toggle_breakpoint", "Debug: Toggle Breakpoint on Current Line", "Debugger (LLDB)", "F9");
    ctx.registerCommand("lldb_debug.start_or_continue", "Debug: Start / Continue Selected Launch Configuration", "Debugger (LLDB)", "F5");
    ctx.registerCommand("lldb_debug.step_over", "Debug: Step Over Instruction / Line (next)", "Debugger (LLDB)", "F10");
    ctx.registerCommand("lldb_debug.step_into", "Debug: Step Into Call (step)", "Debugger (LLDB)", "F11");
    ctx.registerCommand("lldb_debug.open_disassembly", "Debug: Open *disassembly* Buffer", "Debugger (LLDB)", "");
    ctx.registerCommand("lldb_debug.open_memory_hex", "Debug: Open *memory-hex* Buffer", "Debugger (LLDB)", "");
    ctx.registerCommand("lldb_debug.open_svd", "Debug: Open *svd* Buffer", "Debugger (LLDB)", "");
    ctx.registerCommand("lldb_debug.open_freertos", "Debug: Open *freertos* Buffer", "Debugger (LLDB)", "");
    ctx.registerCommand("lldb_debug.open_launch_json", "Debug: Open .vscode/launch.json Configuration", "Debugger (LLDB)", "");
    ctx.registerCommand("lldb_debug.open_tasks_json", "Debug: Open .vscode/tasks.json Build Tasks", "Debugger (LLDB)", "");
}

fn onInit(ctx: *sdk.PluginContext) void {
    registerCommands(ctx);
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
}

fn onReload(ctx: *sdk.PluginContext) void {
    registerCommands(ctx);
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
    reloadConfigsAndDiscover(ctx, b, true);
}

fn onDeinit(ctx: *sdk.PluginContext) void {
    const b = acquireState(ctx);
    b.st.stopSubprocess();
    if (b.st.fallback_bundle) |fb| {
        std.heap.c_allocator.destroy(fb);
        b.st.fallback_bundle = null;
    }
}

fn isSafeDebugExpr(expr: []const u8) bool {
    if (expr.len == 0 or expr.len > 60) return false;
    for (expr) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or
            ch == '_' or ch == '.' or ch == '-' or ch == '>' or ch == ':' or ch == '*' or ch == '&' or ch == '[' or ch == ']';
        if (!ok) return false;
    }
    return true;
}

fn handlePendingDebugHover(ctx: *sdk.PluginContext, b: StateBundle) void {
    const st = b.st;
    const session = b.session;
    const req = ctx.pendingDebugHoverExpr();
    if (req.len == 0 or !st.session_active or !st.session_paused) return;

    for (session.vars[0..session.var_count]) |*v| {
        if (v.name.eql(req)) {
            ctx.setDebugHoverResult(req, v.value.slice(), v.type_name.slice());
            return;
        }
    }
    for (st.watches[0..st.watch_count]) |*w| {
        if (w.expr.eql(req) and !w.value.isEmpty()) {
            ctx.setDebugHoverResult(req, w.value.slice(), "");
            return;
        }
    }
    const reg_name = if (req[0] == '$') req[1..] else req;
    for (session.regs[0..session.reg_count]) |*r| {
        if (r.name.eql(reg_name)) {
            ctx.setDebugHoverResult(req, r.value_str.slice(), "reg");
            return;
        }
    }

    if (st.isSubprocessRunning() and st.is_gdb_mode and isSafeDebugExpr(req)) {
        session.hover_expr.set(req);
        session.hover_type.clear();
        session.hover_val.clear();
        st.sendDebuggerCommand("printf \"__DBG_HV_TYPE=\"");
        st.sendDebuggerCommand(ctx.fmt("whatis {s}", .{req}));
        st.sendDebuggerCommand("printf \"__DBG_HV_VAL=\"");
        st.sendDebuggerCommand(ctx.fmt("output {s}", .{req}));
        st.sendDebuggerCommand("printf \"\\n\"");
        ctx.requestContinuousRedraw();
    }
}

fn onPollIo(ctx: *sdk.PluginContext) void {
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
    reloadConfigsAndDiscover(ctx, b, false);
    applyPendingUiActions(ctx, b);
    if (b.st.want_console_tab_frames > 0) {
        if (!b.st.bottom_panel_seen) {
            b.st.want_console_tab_frames -= 1;
            ctx.toggleBottomPanel();
            ctx.requestContinuousRedraw();
        } else {
            b.st.want_console_tab_frames = 0;
        }
    }
    if (pollSubprocessOutput(ctx, b)) {
        ctx.requestContinuousRedraw();
    }
    handlePendingDebugHover(ctx, b);
}

fn onBufferOpen(ctx: *sdk.PluginContext, _: sdk.BufferInfo) void {
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
    if (b.st.session_active and b.st.session_paused) {
        syncDebugVirtualTexts(ctx, b.st, b.session);
        syncDebugVars(ctx, b.st, b.session);
    }
}

fn onBufferSave(ctx: *sdk.PluginContext, buf: sdk.BufferInfo) void {
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
    if (std.mem.endsWith(u8, buf.file_path, "launch.json")) {
        protocol.parseLaunchJsonWithWorkspace(buf.text, b.st.workspace_root.slice(), &b.targets.catalog);
        protocol.discoverWorkspaceTargets(b.st.workspace_root.slice(), &b.targets.catalog);
        ctx.setStatusNotice(ctx.fmt("Reloaded launch.json ({d} debug targets)", .{b.targets.catalog.count}));
    } else if (std.mem.endsWith(u8, buf.file_path, "tasks.json")) {
        parseTasksJson(b.targets, buf.text);
        ctx.setStatusNotice(ctx.fmt("Reloaded tasks.json ({d} tasks)", .{b.targets.task_count}));
    }
}

fn onCommand(ctx: *sdk.PluginContext, cmd_id: []const u8) void {
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
    const st = b.st;
    const targets = b.targets;
    const session = b.session;
    const console = b.console;

    if (std.mem.eql(u8, cmd_id, "lldb_debug.toggle_breakpoint")) {
        const buf_opt = ctx.activeBuffer();
        const file_path = if (buf_opt) |buf| buf.file_path else "*scratch*";
        const line_1based: u32 = if (buf_opt) |buf| @intCast(buf.cursor_line + 1) else 1;
        const added = ctx.toggleBreakpoint(file_path, line_1based);
        var bp_buf: [32]sdk.Breakpoint = undefined;
        const bps = ctx.getBreakpoints(&bp_buf);
        syncBreakpointsToSubprocess(ctx, st);
        const msg = ctx.fmt("{s} breakpoint at {s}:{d} ({d} total)", .{
            if (added) "Set" else "Cleared",
            std.fs.path.basename(file_path),
            line_1based,
            bps.len,
        });
        st.last_status.set(msg);
        console.pushLine(msg);
        ctx.setStatusNotice(msg);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.start_or_continue") or std.mem.eql(u8, cmd_id, "lldb_debug.launch")) {
        if (!st.session_active) {
            st.demo_mode = .none;
            st.session_active = true;
            st.session_paused = true;
            st.active_session_config = targets.catalog.selected;
            st.step_counter +%= 1;

            const buf_opt = ctx.activeBuffer();
            const file_path = if (buf_opt) |buf| buf.file_path else "*scratch*";
            const text = if (buf_opt) |buf| buf.text else "";
            st.active_file.set(file_path);

            var bp_buf: [32]sdk.Breakpoint = undefined;
            const bps = ctx.getBreakpoints(&bp_buf);
            const first_bp = findBreakpointStrictlyAfter(bps, file_path, 0);
            const main_ln = findFunctionLineInText(text, "main");
            st.current_line = first_bp orelse (main_ln orelse (if (buf_opt) |buf| @intCast(buf.cursor_line + 1) else 1));
            st.stop_reason.set(if (first_bp != null) "breakpoint" else "entry point");

            var spawned_real = false;
            if (targets.catalog.active()) |cfg| {
                loadSvdForConfig(st.workspace_root.slice(), cfg, b.svd_st);
                spawned_real = launchRealSubprocessForConfig(ctx, b, cfg);
            }

            if (spawned_real) {
                const cfg_name = if (targets.catalog.active()) |cfg| cfg.name.slice() else "Target";
                const msg = ctx.fmt("Launched debugger for '{s}'", .{cfg_name});
                st.last_status.set(msg);
                console.pushLine(msg);
                ctx.setStatusNotice(msg);
                ctx.setDebugLocation(true, true, st.active_file.slice(), st.current_line, false);
            } else if (!st.has_store) {
                st.is_gdb_mode = false;
                populateOfflineSimState(b, file_path, text, st.current_line);
                ctx.setDebugLocation(true, true, file_path, st.current_line, true);
                const msg = ctx.fmt("[Offline Sim] Paused @ {s}:{d}", .{ std.fs.path.basename(file_path), st.current_line });
                st.last_status.set(msg);
                console.pushLine(msg);
                ctx.setStatusNotice(msg);
            } else {
                st.session_active = false;
                st.session_paused = false;
                st.is_gdb_mode = false;
                session.clearAll();
                ctx.setDebugLocation(false, false, "", 0, false);
                const msg = "Debug launch failed — see Debug Console";
                st.stop_reason.set("failed");
                st.last_status.set(msg);
                ctx.setStatusNotice(msg);
                st.want_console_tab_frames = 2;
            }
        } else if (st.session_paused) {
            onCommand(ctx, "lldb_debug.continue");
        } else {
            onCommand(ctx, "lldb_debug.pause");
        }
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.continue")) {
        if (!st.session_active) {
            onCommand(ctx, "lldb_debug.start_or_continue");
            return;
        }
        if (st.isSubprocessRunning()) {
            st.session_paused = false;
            st.stop_reason.set("running");
            st.sendDebuggerCommand(if (st.is_gdb_mode) "continue" else "process continue");
            ctx.setDebugLocation(true, false, st.active_file.slice(), 0, false);
            const msg = "Continuing target execution...";
            st.last_status.set(msg);
            ctx.setStatusNotice(msg);
            return;
        }

        // Offline simulation / Demo stepping
        st.step_counter +%= 1;
        const buf_opt = ctx.activeBuffer();
        const file_path = if (buf_opt) |buf| buf.file_path else st.active_file.slice();
        const text = if (buf_opt) |buf| buf.text else "";
        var bp_buf: [32]sdk.Breakpoint = undefined;
        const bps = ctx.getBreakpoints(&bp_buf);

        if (findBreakpointStrictlyAfter(bps, file_path, st.current_line)) |next_bp| {
            st.current_line = next_bp;
            st.session_paused = true;
            st.stop_reason.set("breakpoint hit");
            st.reg_pc +%= 4;
            populateOfflineSimState(b, file_path, text, st.current_line);
            ctx.setDebugLocation(true, true, file_path, st.current_line, true);
            const msg = ctx.fmt("[Offline Sim] Breakpoint hit @ {s}:{d}", .{ std.fs.path.basename(file_path), st.current_line });
            st.last_status.set(msg);
            console.pushLine(msg);
            ctx.setStatusNotice(msg);
        } else {
            st.session_paused = false;
            st.stop_reason.set("running");
            ctx.setDebugLocation(true, false, file_path, 0, false);
            const msg = "[Offline Sim] Target running (click || to pause)";
            st.last_status.set(msg);
            console.pushLine(msg);
            ctx.setStatusNotice(msg);
        }
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.pause")) {
        if (!st.session_active or st.session_paused) return;
        if (st.isSubprocessRunning()) {
            st.interruptSubprocess();
            if (!st.is_gdb_mode) st.sendDebuggerCommand("process interrupt");
            st.session_paused = true;
            st.stop_reason.set("interrupted");
            requestSubprocessInspection(ctx, st, session, console, b.svd_st);
            ctx.setDebugLocation(true, true, st.active_file.slice(), st.current_line, false);
            return;
        }

        st.session_paused = true;
        st.stop_reason.set("paused");
        const buf_opt = ctx.activeBuffer();
        const file_path = if (buf_opt) |buf| buf.file_path else st.active_file.slice();
        const text = if (buf_opt) |buf| buf.text else "";
        const total_lines: u32 = if (buf_opt) |buf| @max(1, buf.line_count) else 1;
        st.current_line = findNextExecutableLine(text, st.current_line, total_lines);
        populateOfflineSimState(b, file_path, text, st.current_line);
        ctx.setDebugLocation(true, true, file_path, st.current_line, true);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.step_over")) {
        if (!st.session_active) {
            onCommand(ctx, "lldb_debug.start_or_continue");
            return;
        }
        if (st.isSubprocessRunning()) {
            if (!st.session_paused) st.interruptSubprocess();
            st.sendDebuggerCommand(if (st.is_gdb_mode) "next" else "thread step-over");
            requestSubprocessInspection(ctx, st, session, console, b.svd_st);
            return;
        }
        st.session_paused = true;
        st.step_counter +%= 1;
        st.reg_pc +%= 4;
        st.stop_reason.set("step over");
        const buf_opt = ctx.activeBuffer();
        const file_path = if (buf_opt) |buf| buf.file_path else st.active_file.slice();
        const text = if (buf_opt) |buf| buf.text else "";
        const total_lines: u32 = if (buf_opt) |buf| @max(1, buf.line_count) else 1;
        st.current_line = findNextExecutableLine(text, st.current_line, total_lines);
        populateOfflineSimState(b, file_path, text, st.current_line);
        ctx.setDebugLocation(true, true, file_path, st.current_line, true);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.step_into")) {
        if (!st.session_active) {
            onCommand(ctx, "lldb_debug.start_or_continue");
            return;
        }
        if (st.isSubprocessRunning()) {
            if (!st.session_paused) st.interruptSubprocess();
            st.sendDebuggerCommand(if (st.is_gdb_mode) "step" else "thread step-in");
            requestSubprocessInspection(ctx, st, session, console, b.svd_st);
            return;
        }
        st.session_paused = true;
        st.step_counter +%= 1;
        st.reg_sp -%= 16;
        st.reg_pc +%= 8;
        st.stop_reason.set("step into");
        const buf_opt = ctx.activeBuffer();
        const file_path = if (buf_opt) |buf| buf.file_path else st.active_file.slice();
        const text = if (buf_opt) |buf| buf.text else "";
        const total_lines: u32 = if (buf_opt) |buf| @max(1, buf.line_count) else 1;
        st.current_line = findNextExecutableLine(text, st.current_line, total_lines);
        populateOfflineSimState(b, file_path, text, st.current_line);
        ctx.setDebugLocation(true, true, file_path, st.current_line, true);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.step_out")) {
        if (!st.session_active) return;
        if (st.isSubprocessRunning()) {
            if (!st.session_paused) st.interruptSubprocess();
            st.sendDebuggerCommand(if (st.is_gdb_mode) "finish" else "thread step-out");
            requestSubprocessInspection(ctx, st, session, console, b.svd_st);
            return;
        }
        st.session_paused = true;
        st.step_counter +%= 1;
        st.reg_sp +%= 16;
        st.reg_pc +%= 12;
        st.stop_reason.set("step out");
        const buf_opt = ctx.activeBuffer();
        const file_path = if (buf_opt) |buf| buf.file_path else st.active_file.slice();
        const text = if (buf_opt) |buf| buf.text else "";
        const total_lines: u32 = if (buf_opt) |buf| @max(1, buf.line_count) else 1;
        st.current_line = findNextExecutableLine(text, st.current_line, total_lines);
        populateOfflineSimState(b, file_path, text, st.current_line);
        ctx.setDebugLocation(true, true, file_path, st.current_line, true);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.step_instr")) {
        if (!st.session_active) return;
        if (st.isSubprocessRunning()) {
            if (!st.session_paused) st.interruptSubprocess();
            st.sendDebuggerCommand(if (st.is_gdb_mode) "stepi" else "thread step-inst");
            requestSubprocessInspection(ctx, st, session, console, b.svd_st);
            return;
        }
        st.reg_pc +%= if (protocol.is32BitArch(st.arch)) @as(u64, 2) else @as(u64, 4);
        st.stop_reason.set("step instruction");
        for (session.disasm[0..session.disasm_count]) |*d| {
            d.is_pc = (d.addr == st.reg_pc);
        }
        const msg = ctx.fmt("Step Instruction -> PC=0x{X:0>8}", .{st.reg_pc});
        st.last_status.set(msg);
        console.pushLine(msg);
        ctx.setStatusNotice(msg);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.reset_halt")) {
        if (st.isSubprocessRunning() and st.is_gdb_mode) {
            st.interruptSubprocess();
            st.sendDebuggerCommand("monitor reset halt");
            requestSubprocessInspection(ctx, st, session, console, b.svd_st);
            ctx.setStatusNotice("Sent `monitor reset halt` to hardware probe");
        } else {
            st.session_active = true;
            st.session_paused = true;
            st.stop_reason.set("reset halt");
            if (st.demo_mode == .embedded) {
                st.reg_pc = 0x0800_0180;
            }
            console.pushLine("[Probe] Target reset and halted.");
            ctx.setStatusNotice("Target reset & halted");
        }
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.flash")) {
        if (st.isSubprocessRunning() and st.is_gdb_mode) {
            st.interruptSubprocess();
            st.sendDebuggerCommand("monitor reset halt");
            st.sendDebuggerCommand("load");
            requestSubprocessInspection(ctx, st, session, console, b.svd_st);
            ctx.setStatusNotice("Flashing firmware ELF via GDB `load`...");
        } else {
            const prog = if (targets.catalog.active()) |c| std.fs.path.basename(c.program.slice()) else "firmware.elf";
            console.pushLine(ctx.fmt("[Flash] Verified & programmed {s} (SWD)", .{prog}));
            ctx.setStatusNotice(ctx.fmt("Flashed {s}", .{prog}));
        }
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.restart")) {
        st.stopSubprocess();
        st.session_active = false;
        st.session_paused = false;
        onCommand(ctx, "lldb_debug.start_or_continue");
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.stop")) {
        st.stopSubprocess();
        st.session_active = false;
        st.session_paused = false;
        st.demo_mode = .none;
        st.freertos_detected = .unknown;
        session.clearAll();
        ctx.setDebugLocation(false, false, "", 0, false);
        st.stop_reason.set("stopped");
        st.last_status.set("Debug session stopped");
        console.pushLine("Debug session terminated.");
        ctx.setStatusNotice("Debug session stopped");
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.demo_local")) {
        applyDemoLocal(ctx, b);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.demo_embedded")) {
        applyDemoEmbedded(ctx, b);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.open_disassembly")) {
        ctx.openSpecialBuffer(.disassembly, true);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.open_memory_hex")) {
        ctx.openSpecialBuffer(.memory_hex, true);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.open_svd")) {
        ctx.openSpecialBuffer(.svd, true);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.open_freertos")) {
        ctx.openSpecialBuffer(.freertos, true);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.open_launch_json")) {
        openAndEnsureConfigFile(ctx, b, false);
    } else if (std.mem.eql(u8, cmd_id, "lldb_debug.open_tasks_json")) {
        openAndEnsureConfigFile(ctx, b, true);
    }
    syncDebugVirtualTexts(ctx, st, session);
    syncDebugVars(ctx, st, session);
}

// ============================================================================
// Deferred UI Action Execution (Executed ONLY at Start of `Pass.input`)
// ============================================================================

fn applyPendingUiActions(ctx: *sdk.PluginContext, b: StateBundle) void {
    const st = b.st;
    const targets = b.targets;
    const session = b.session;
    const console = b.console;
    const svd_st = b.svd_st;

    var did_apply = false;
    if (st.pending_dropdown) {
        st.dropdown_open = st.next_dropdown_open;
        st.pending_dropdown = false;
        did_apply = true;
    }

    const op = st.pending_op;
    if (op == .none) {
        if (did_apply) ctx.requestContinuousRedraw();
        return;
    }
    st.pending_op = .none;
    ctx.requestContinuousRedraw();

    switch (op) {
        .none => {},
        .run_command => onCommand(ctx, st.pending_str.slice()),
        .select_config => {
            targets.catalog.select(st.pending_idx);
            if (targets.catalog.active()) |cfg| {
                if (st.demo_mode == .none) {
                    loadSvdForConfig(st.workspace_root.slice(), cfg, svd_st);
                }
                ctx.setStatusNotice(ctx.fmt("Selected debug target: {s}", .{cfg.name.slice()}));
            }
        },
        .apply_template => {
            const wrote = applyLaunchTemplate(st.workspace_root.slice(), st.pending_profile, &targets.catalog, true);
            if (targets.catalog.active()) |cfg| {
                loadSvdForConfig(st.workspace_root.slice(), cfg, svd_st);
                ctx.setStatusNotice(if (wrote)
                    ctx.fmt("Added '{s}' to .vscode/launch.json", .{cfg.name.slice()})
                else
                    ctx.fmt("Configured in-memory target: {s}", .{cfg.name.slice()}));
            }
        },
        .open_launch_json => openAndEnsureConfigFile(ctx, b, false),
        .reload_targets => {
            reloadConfigsAndDiscover(ctx, b, true);
            ctx.setStatusNotice(ctx.fmt("Reloaded {d} debug targets", .{targets.catalog.count}));
        },
        .select_thread => {
            if (st.pending_idx < session.thread_count) {
                st.selected_thread = @intCast(st.pending_idx);
                for (session.threads[0..session.thread_count], 0..) |*t, i| {
                    t.selected = (i == st.pending_idx);
                }
                if (st.isSubprocessRunning()) {
                    const tid = session.threads[st.pending_idx].id;
                    st.sendDebuggerCommand(if (st.is_gdb_mode) ctx.fmt("thread {d}", .{tid}) else ctx.fmt("thread select {d}", .{tid}));
                    requestSubprocessInspection(ctx, st, session, console, svd_st);
                }
            }
        },
        .select_frame => {
            if (st.pending_idx < session.frame_count) {
                st.selected_frame = @intCast(st.pending_idx);
                const fr = &session.frames[st.pending_idx];
                if (!fr.file.isEmpty()) {
                var rbuf: [256]u8 = undefined;
                const resolved = resolveDebugSourcePath(st, fr.file.slice(), &rbuf);
                fr.file.set(resolved);
                st.active_file.set(resolved);
            }
                if (fr.line > 0) st.current_line = fr.line;
                if (fr.pc != 0) st.reg_pc = fr.pc;
                if (st.isSubprocessRunning()) {
                    st.sendDebuggerCommand(if (st.is_gdb_mode) ctx.fmt("frame {d}", .{fr.index}) else ctx.fmt("frame select {d}", .{fr.index}));
                    requestSubprocessInspection(ctx, st, session, console, svd_st);
                }
                if (fr.line > 0) {
                    ctx.setDebugLocation(st.session_active, st.session_paused, fr.file.slice(), fr.line, true);
                }
            }
        },
        .add_watch => {
            var expr = std.mem.trim(u8, st.pending_str.slice(), " \t");
            var fmt_kind: WatchFormat = if (st.watch_hex_mode) .hex else .dec;
            if (expr.len >= 3 and expr[expr.len - 2] == ',') {
                const sfx = expr[expr.len - 1];
                if (sfx == 'x' or sfx == 'X') {
                    fmt_kind = .hex;
                    expr = std.mem.trim(u8, expr[0 .. expr.len - 2], " \t");
                } else if (sfx == 'd' or sfx == 'D') {
                    fmt_kind = .dec;
                    expr = std.mem.trim(u8, expr[0 .. expr.len - 2], " \t");
                } else if (sfx == 'b' or sfx == 'B') {
                    fmt_kind = .bin;
                    expr = std.mem.trim(u8, expr[0 .. expr.len - 2], " \t");
                }
            }
            if (expr.len > 0 and st.watch_count < MaxWatches) {
                st.watches[st.watch_count] = .{ .format = fmt_kind };
                st.watches[st.watch_count].expr.set(expr);
                st.watch_count += 1;
                if (st.isSubprocessRunning() and st.session_paused) {
                    requestSubprocessInspection(ctx, st, session, console, svd_st);
                } else {
                    evaluateWatches(st, session);
                }
            }
        },
        .remove_watch => {
            if (st.pending_idx < st.watch_count) {
                var j = st.pending_idx;
                while (j + 1 < st.watch_count) : (j += 1) {
                    st.watches[j] = st.watches[j + 1];
                }
                st.watch_count -= 1;
            }
        },
        .toggle_watch_fmt => {
            st.watch_hex_mode = !st.watch_hex_mode;
            const target_fmt: WatchFormat = if (st.watch_hex_mode) .hex else .dec;
            for (st.watches[0..st.watch_count]) |*w| {
                w.format = target_fmt;
            }
            evaluateWatches(st, session);
        },
        .cycle_watch_fmt => {
            if (st.pending_idx < st.watch_count) {
                st.watches[st.pending_idx].format = st.watches[st.pending_idx].format.next();
                evaluateWatches(st, session);
            }
        },
        .toggle_thread_picker => {
            st.thread_picker_open = !st.thread_picker_open;
        },
        .refresh_rtos => {
            if (st.isSubprocessRunning() and st.is_gdb_mode) {
                if (st.freertos_detected == .yes) {
                    sendFreeRtosTaskQueries(st);
                } else {
                    st.freertos_detected = .unknown;
                    st.sendDebuggerCommand("printf \"__DBG_FT_PROBE=\"");
                    st.sendDebuggerCommand("output pxCurrentTCB->pcTaskName");
                    st.sendDebuggerCommand("printf \"\\n\"");
                }
            }
        },
        .set_disasm_reg_tab => {
            st.disasm_reg_tab = st.pending_reg_tab;
        },
        .toggle_reg_sys => st.reg_sys_only = st.pending_bool,
        .clear_console => console.clearLines(),
        .exec_repl => executeReplCommand(ctx, b, st.pending_str.slice()),
        .mem_read => {
            if (st.isSubprocessRunning()) {
                requestSubprocessInspection(ctx, st, session, console, svd_st);
            } else {
                const parsed = parseUserMemoryAddress(st.mem_addr_input.slice(), st);
                session.memory.snapshotPrev();
                session.memory.base_addr = parsed;
                session.memory.expr.set(st.mem_addr_input.slice());
                session.memory.valid_len = 128;
                for (0..128) |idx| {
                    session.memory.bytes[idx] = @truncate((parsed +% idx * 3) & 0xFF);
                }
            }
        },
        .mem_step => {
            const cur_base = if (session.memory.valid_len > 0) session.memory.base_addr else st.reg_sp;
            const next_base: u64 = if (st.pending_delta < 0)
                cur_base -| @as(u64, @intCast(-st.pending_delta))
            else
                cur_base +% @as(u64, @intCast(st.pending_delta));
            var buf: [32]u8 = undefined;
            const addr_s = std.fmt.bufPrint(&buf, "0x{X}", .{next_base}) catch "0x0";
            st.mem_addr_input.set(addr_s);
            if (st.isSubprocessRunning()) {
                requestSubprocessInspection(ctx, st, session, console, svd_st);
            } else {
                session.memory.snapshotPrev();
                session.memory.base_addr = next_base;
                session.memory.expr.set(addr_s);
                session.memory.valid_len = 128;
                for (0..128) |idx| {
                    session.memory.bytes[idx] = @truncate((next_base +% idx) & 0xFF);
                }
            }
        },
        .toggle_svd_reg => {
            if (st.pending_idx < svd_st.catalog.register_count) {
                svd_st.catalog.registers[st.pending_idx].expanded = !svd_st.catalog.registers[st.pending_idx].expanded;
            }
        },
        .read_svd_reg => {
            if (st.pending_idx < svd_st.catalog.register_count) {
                const abs_addr = svd_st.catalog.registerAbsAddr(st.pending_idx);
                if (st.isSubprocessRunning()) {
                    st.sendDebuggerCommand(if (st.is_gdb_mode)
                        ctx.fmt("x/1wx 0x{X:0>8}", .{abs_addr})
                    else
                        ctx.fmt("memory read -s 4 -f x -c 1 0x{X:0>8}", .{abs_addr}));
                } else {
                    const r = &svd_st.catalog.registers[st.pending_idx];
                    const next_v = r.current_val ^ 0x0000_0020;
                    _ = svd.updateRegisterValue(&svd_st.catalog, abs_addr, next_v);
                    ctx.setStatusNotice(ctx.fmt("Read {s} @ 0x{X:0>8} = 0x{X:0>8}", .{ r.name.slice(), abs_addr, next_v }));
                }
            }
        },
        .refresh_svd_all => {
            if (st.isSubprocessRunning()) {
                sendExpandedSvdReads(st, &svd_st.catalog);
                ctx.setStatusNotice("Polled expanded SVD MMIO registers");
            } else {
                svd_st.catalog.clearDirty();
                ctx.setStatusNotice("Refreshed SVD peripheral register view");
            }
        },
        .load_svd_cycle => {
            const presets = [_]svd.SvdPreset{ .stm32f4_cortex_m, .rp2040_cortex_m0p, .riscv_machine };
            st.svd_preset_cursor = (st.svd_preset_cursor + 1) % @as(u8, presets.len);
            const pr = presets[st.svd_preset_cursor];
            svd.loadPreset(pr, &svd_st.catalog);
            svd_st.loaded_preset = pr;
            st.sec_peripherals = true;
            ctx.setStatusNotice(ctx.fmt("Loaded SVD preset: {s}", .{@tagName(pr)}));
        },
        .toggle_bp_enabled => {
            ctx.setBreakpointEnabled(st.pending_idx, st.pending_bool);
            syncBreakpointsToSubprocess(ctx, st);
        },
        .remove_bp => {
            ctx.removeBreakpointAt(st.pending_idx);
            syncBreakpointsToSubprocess(ctx, st);
        },
        .clear_bps => {
            ctx.clearBreakpoints();
            syncBreakpointsToSubprocess(ctx, st);
            ctx.setStatusNotice("Cleared all breakpoints");
        },
        .jump_bp => {
            ctx.setDebugLocation(st.session_active, st.session_paused, st.pending_str.slice(), @intCast(st.pending_idx), true);
        },
        .start_or_continue => onCommand(ctx, "lldb_debug.start_or_continue"),
        .toggle_bottom_panel => ctx.toggleBottomPanel(),
    }
}

fn queueOp(ctx: *sdk.PluginContext, st: *CoreState, kind: PendingOpKind, idx: usize, str_arg: []const u8) void {
    st.pending_op = kind;
    st.pending_idx = idx;
    st.pending_str.set(str_arg);
    ctx.requestContinuousRedraw();
}

fn parseUserMemoryAddress(raw: []const u8, st: *const CoreState) u64 {
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len == 0 or std.ascii.eqlIgnoreCase(s, "$sp") or std.ascii.eqlIgnoreCase(s, "sp")) return st.reg_sp;
    if (std.ascii.eqlIgnoreCase(s, "$pc") or std.ascii.eqlIgnoreCase(s, "pc")) return st.reg_pc;
    if (std.ascii.eqlIgnoreCase(s, "$lr") or std.ascii.eqlIgnoreCase(s, "lr")) return st.reg_lr;
    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) {
        return std.fmt.parseInt(u64, s[2..], 16) catch st.reg_sp;
    }
    return std.fmt.parseInt(u64, s, 10) catch st.reg_sp;
}

// ============================================================================
// UI Rendering: Status Bar, Sidebar & Bottom Panel (Strict 2-Phase Determinism)
// ============================================================================

fn renderStatusBar(ctx: *sdk.PluginContext) void {
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
    const st = b.st;
    const cfg_opt = b.targets.catalog.active();
    const target_name = if (cfg_opt) |cfg| cfg.name.slice() else "No Target";
    const label = if (st.session_active and st.session_paused)
        ctx.fmt("⏸ {s} · L{d}##lldb_chip", .{ target_name, st.current_line })
    else if (st.session_active)
        ctx.fmt("● {s} (RUNNING)##lldb_chip", .{target_name})
    else
        ctx.fmt("▷ {s}##lldb_chip", .{target_name});
    if (ctx.ui.chip(label, st.session_active)) {
        queueOp(ctx, st, .start_or_continue, 0, "");
    }
}

fn renderSidebar(ctx: *sdk.PluginContext) void {
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
    const st = b.st;
    const targets = b.targets;
    const session = b.session;

    // Idle vs. Paused state gating: auto-collapse runtime sections when idle, auto-expand on pause.
    if (ctx.ui.isInputPass()) {
        if (!st.session_active) {
            if (st.prev_session_active) {
                st.sec_variables = false;
                st.sec_call_stack = false;
                st.thread_picker_open = false;
            }
        } else if (st.session_paused and !st.prev_session_paused) {
            st.sec_variables = true;
            st.sec_call_stack = true;
        }
        if (st.session_active and st.session_paused and session.thread_count > 1 and !st.auto_opened_multi_threads) {
            st.thread_picker_open = true;
            st.auto_opened_multi_threads = true;
        } else if (!st.session_active) {
            st.auto_opened_multi_threads = false;
        }
        st.prev_session_active = st.session_active;
        st.prev_session_paused = st.session_paused;
    }

    const cfg_opt = targets.catalog.active();
    const current_label = if (cfg_opt) |cfg| cfg.name.slice() else "Select or Create Target...";
    const is_embedded = (st.demo_mode == .embedded) or (cfg_opt != null and isEmbeddedProfile(cfg_opt.?.profile));

    // 1. Header Label
    ctx.ui.mutedLabel("RUN AND DEBUG");

    // 2. Target Configuration Dropdown Row (full-width selector)
    if (ctx.ui.dropdownSelect("##lldb_cfg_dropdown", current_label, 0, 24, st.dropdown_open)) {
        st.next_dropdown_open = !st.dropdown_open;
        st.pending_dropdown = true;
        ctx.requestContinuousRedraw();
    }

    if (st.dropdown_open) {
        const tmpl_count: usize = 8; // 7 templates + Edit .vscode/launch.json
        const cfg_rows: usize = if (targets.catalog.count == 0) 1 else targets.catalog.count;
        const cfg_h: f32 = if (targets.catalog.count == 0) 24.0 else @as(f32, @floatFromInt(cfg_rows)) * 27.0;
        const menu_h: f32 = 16.0 + cfg_h + 9.0 + 24.0 + @as(f32, @floatFromInt(tmpl_count)) * 27.0;
        if (ctx.ui.reserveDropdownOverlay(menu_h)) {
            st.next_dropdown_open = false;
            st.pending_dropdown = true;
            ctx.requestContinuousRedraw();
        }
    }

    // 3. Primary Execution Toolbar (9 crisp icons fit inside 220px inner sidebar width)
    ctx.ui.beginRow(0, 24, 0, 2);
    if (ctx.ui.toolbarIconBtn("##lldb_play_btn", .play, 22, 22, !st.session_active or st.session_paused)) {
        st.next_dropdown_open = false;
        st.pending_dropdown = true;
        if (st.session_active and targets.catalog.selected != st.active_session_config) {
            queueOp(ctx, st, .run_command, 0, "lldb_debug.restart");
        } else {
            queueOp(ctx, st, .run_command, 0, "lldb_debug.start_or_continue");
        }
    }
    if (ctx.ui.toolbarIconBtn("##lldb_pause_btn", .pause, 22, 22, st.session_active and !st.session_paused)) {
        queueOp(ctx, st, .run_command, 0, "lldb_debug.pause");
    }
    if (ctx.ui.toolbarIconBtn("##lldb_step_over_btn", .step_over, 22, 22, st.session_active)) {
        queueOp(ctx, st, .run_command, 0, "lldb_debug.step_over");
    }
    if (ctx.ui.toolbarIconBtn("##lldb_step_into_btn", .step_into, 22, 22, st.session_active)) {
        queueOp(ctx, st, .run_command, 0, "lldb_debug.step_into");
    }
    if (ctx.ui.toolbarIconBtn("##lldb_step_out_btn", .step_out, 22, 22, st.session_active)) {
        queueOp(ctx, st, .run_command, 0, "lldb_debug.step_out");
    }
    if (ctx.ui.toolbarIconBtn("##lldb_restart_btn", .restart, 22, 22, st.session_active)) {
        queueOp(ctx, st, .run_command, 0, "lldb_debug.restart");
    }
    if (ctx.ui.toolbarIconBtn("##lldb_stop_btn", .stop, 22, 22, st.session_active)) {
        queueOp(ctx, st, .run_command, 0, "lldb_debug.stop");
    }
    if (ctx.ui.toolbarIconBtn("##lldb_console_btn", .debug_console, 22, 22, true)) {
        queueOp(ctx, st, .toggle_bottom_panel, 0, "");
    }
    if (ctx.ui.toolbarIconBtn("##lldb_gear_btn", .gear, 22, 22, true)) {
        queueOp(ctx, st, .open_launch_json, 0, "");
    }
    ctx.ui.endBox();

    // 4. Embedded Hardware Transport Strip (when embedded/remote profile active)
    if (is_embedded) {
        ctx.ui.beginRow(0, 22, 0, 4);
        if (ctx.ui.toolbarIconBtn("##emb_reset_halt", .refresh, 22, 20, true)) {
            queueOp(ctx, st, .run_command, 0, "lldb_debug.reset_halt");
        }
        if (ctx.ui.toolbarIconBtn("##emb_flash", .bolt, 22, 20, true)) {
            queueOp(ctx, st, .run_command, 0, "lldb_debug.flash");
        }
        if (ctx.ui.toolbarIconBtn("##emb_step_instr", .cpu, 22, 20, st.session_active)) {
            queueOp(ctx, st, .run_command, 0, "lldb_debug.step_instr");
        }
        if (ctx.ui.toolbarIconBtn("##emb_svd_btn", .board, 22, 20, true)) {
            queueOp(ctx, st, .load_svd_cycle, 0, "");
        }
        ctx.ui.mutedLabel("HW: SWD · SVD");
        ctx.ui.endBox();
    }

    // 5. WATCH Section (full-width input + per-watch hex/dec/bin toggle)
    const watch_badge = if (st.watch_count > 0) ctx.fmt("{d}", .{st.watch_count}) else "";
    if (ctx.ui.collapsibleSection("WATCH##lldb_sec_watch", &st.sec_watch, watch_badge)) {
        const wtf = ctx.ui.textFieldInline("##lldb_watch_input", &st.watch_input, "Add watch (Enter)...");
        if (wtf.submitted and !st.watch_input.isEmpty()) {
            queueOp(ctx, st, .add_watch, 0, st.watch_input.slice());
            st.watch_input.clear();
        }

        for (st.watches[0..st.watch_count], 0..) |*w, i| {
            const res = ctx.ui.listItemEx(.{
                .label = ctx.fmt("{s} = {s}##w_{d}", .{ w.expr.slice(), w.value.slice(), i }),
                .accent = if (w.changed) .modified_amber else .default,
                .secondary_action_label = w.format.label(),
                .action_label = "×",
            });
            if (res.secondary_action_clicked) {
                queueOp(ctx, st, .cycle_watch_fmt, i, "");
            } else if (res.action_clicked) {
                queueOp(ctx, st, .remove_watch, i, "");
            }
        }
    }

    // 7. VARIABLES Section
    const var_badge = if (st.session_active and st.session_paused and session.var_count > 0)
        ctx.fmt("{d}", .{session.var_count})
    else
        "";
    if (ctx.ui.collapsibleSection("VARIABLES##lldb_sec_vars", &st.sec_variables, var_badge)) {
        if (st.session_active and st.session_paused and session.var_count > 0) {
            for (session.vars[0..session.var_count], 0..) |*v, i| {
                const meta = if (v.is_arg and !v.type_name.isEmpty())
                    ctx.fmt("arg · {s}", .{v.type_name.slice()})
                else if (v.is_arg)
                    "arg"
                else if (v.is_global and !v.type_name.isEmpty())
                    ctx.fmt("global · {s}", .{v.type_name.slice()})
                else if (v.is_global)
                    "global"
                else
                    v.type_name.slice();
                const res = ctx.ui.listItemEx(.{
                    .label = ctx.fmt("{s} = {s}##var_{d}", .{ v.name.slice(), v.value.slice(), i }),
                    .meta = meta,
                    .accent = if (v.changed) .modified_amber else if (v.is_arg) .info_cyan else .default,
                    .action_label = "+W",
                });
                if (res.action_clicked or res.clicked) {
                    queueOp(ctx, st, .add_watch, 0, v.name.slice());
                }
            }
        } else if (st.session_active and st.session_paused) {
            ctx.ui.mutedLabel("No locals in scope");
        }
    }

    // 8. THREADS Section (separate collapsible dropdown; auto-expands when >1 thread/core)
    const thread_badge = if (st.session_active and st.session_paused and session.thread_count > 0)
        ctx.fmt("{d}", .{session.thread_count})
    else
        "";
    const threads_hdr = ctx.ui.collapsibleSectionWithAction(
        "THREADS##lldb_sec_threads",
        &st.thread_picker_open,
        thread_badge,
        "",
    );
    if (threads_hdr.expanded) {
        if (st.session_active and st.session_paused and session.thread_count > 0) {
            for (session.threads[0..session.thread_count], 0..) |*th, i| {
                const meta = if (!th.state_desc.isEmpty()) th.state_desc.slice() else th.location.slice();
                const res = ctx.ui.listItemEx(.{
                    .label = ctx.fmt("#{d} {s}##th_{d}", .{ th.id, th.name.slice(), i }),
                    .meta = meta,
                    .icon_text = if (th.selected or st.selected_thread == i) "●" else "○",
                    .accent = if (th.selected or st.selected_thread == i) .staged_green else .default,
                    .selected = th.selected or (st.selected_thread == i),
                });
                if (res.clicked) {
                    queueOp(ctx, st, .select_thread, i, "");
                }
            }
        } else if (st.session_active and st.session_paused) {
            ctx.ui.mutedLabel("No threads");
        }
    }

    // 9. CALL STACK Section
    const stack_badge = if (st.session_active and st.session_paused and session.frame_count > 0)
        ctx.fmt("{d}", .{session.frame_count})
    else
        "";
    const stack_hdr = ctx.ui.collapsibleSectionWithAction(
        "CALL STACK##lldb_sec_stack",
        &st.sec_call_stack,
        stack_badge,
        "",
    );
    if (stack_hdr.expanded) {
        if (st.session_active and st.session_paused and session.frame_count > 0) {
            for (session.frames[0..session.frame_count], 0..) |*fr, i| {
                const base_f = if (!fr.file.isEmpty()) std.fs.path.basename(fr.file.slice()) else "";
                const meta = if (base_f.len > 0)
                    ctx.fmt("{s}:{d}", .{ base_f, fr.line })
                else
                    ctx.fmt("0x{X}", .{fr.pc});
                if (ctx.ui.listItem(ctx.fmt("#{d} {s}##fr_{d}", .{ fr.index, fr.func.slice(), i }), meta, st.selected_frame == i)) {
                    queueOp(ctx, st, .select_frame, i, "");
                }
            }
        } else if (st.session_active and st.session_paused) {
            ctx.ui.mutedLabel("No call stack");
        }
    }

    // 9. BREAKPOINTS Section (+ icon in header, aligned [✓]/[ ] <file>:<line> rows)
    var bp_buf: [32]sdk.Breakpoint = undefined;
    const bps = ctx.getBreakpoints(&bp_buf);
    const bp_badge = if (bps.len > 0) ctx.fmt("{d}", .{bps.len}) else "";
    const bp_hdr = ctx.ui.collapsibleSectionWithAction(
        "BREAKPOINTS##lldb_sec_bps",
        &st.sec_breakpoints,
        bp_badge,
        "+",
    );
    if (bp_hdr.action_clicked) {
        queueOp(ctx, st, .run_command, 0, "lldb_debug.toggle_breakpoint");
    }
    if (bp_hdr.expanded) {
        for (bps, 0..) |bp, i| {
            const bp_path = bp.file_path.toZig();
            const bp_base = std.fs.path.basename(bp_path);
            const res = ctx.ui.listItemEx(.{
                .label = ctx.fmt("{s}:{d}##bp_item_{d}", .{ bp_base, bp.line, i }),
                .icon_text = if (bp.enabled) "[✓]" else "[ ]",
                .accent = if (bp.enabled) .staged_green else .default,
                .secondary_action_label = if (bp.enabled) "on" else "off",
                .action_label = "×",
            });
            if (res.secondary_action_clicked) {
                st.pending_bool = !bp.enabled;
                queueOp(ctx, st, .toggle_bp_enabled, i, "");
            } else if (res.action_clicked) {
                queueOp(ctx, st, .remove_bp, i, "");
            } else if (res.clicked) {
                queueOp(ctx, st, .jump_bp, bp.line, bp_path);
            }
        }
    }

    // 14. Floating Target Dropdown & Quick Launch Templates Overlay
    if (st.dropdown_open) {
        ctx.ui.beginDropdownOverlay();
        defer ctx.ui.endDropdownOverlay();

        if (targets.catalog.count == 0) {
            ctx.ui.mutedLabel("No targets in launch.json or build dirs");
        } else {
            for (targets.catalog.slice(), 0..) |*cfg, i| {
                const is_sel = (targets.catalog.selected == i);
                const item_lbl = if (is_sel)
                    ctx.fmt("✓ {s}##cfg_opt_{d}", .{ cfg.name.slice(), i })
                else
                    ctx.fmt("  {s}##cfg_opt_{d}", .{ cfg.name.slice(), i });
                if (ctx.ui.listItem(item_lbl, profileShortTag(cfg), is_sel)) {
                    st.next_dropdown_open = false;
                    st.pending_dropdown = true;
                    queueOp(ctx, st, .select_config, i, "");
                }
            }
        }

        ctx.ui.divider();
        ctx.ui.mutedLabel("QUICK LAUNCH TEMPLATES");

        const templates = [_]struct { label: []const u8, meta: []const u8, prof: protocol.TargetProfile }{
            .{ .label = "+ Local Native (LLDB)##tmpl_lldb", .meta = "lldb", .prof = .local_lldb },
            .{ .label = "+ Attach PID##tmpl_attach", .meta = "attach", .prof = .attach_pid },
            .{ .label = "+ OpenOCD (SWD)##tmpl_ocd", .meta = "ocd", .prof = .embedded_openocd },
            .{ .label = "+ J-Link (SWD)##tmpl_jlink", .meta = "jlink", .prof = .embedded_jlink },
            .{ .label = "+ Probe-RS (SWD)##tmpl_probers", .meta = "probe", .prof = .embedded_probe_rs },
            .{ .label = "+ QEMU Bare-Metal##tmpl_qemu", .meta = "qemu", .prof = .embedded_qemu },
            .{ .label = "+ Remote gdbserver##tmpl_rem", .meta = "gdb", .prof = .remote_gdb },
        };
        for (templates) |tmpl| {
            if (ctx.ui.listItem(tmpl.label, tmpl.meta, false)) {
                st.next_dropdown_open = false;
                st.pending_dropdown = true;
                st.pending_profile = tmpl.prof;
                queueOp(ctx, st, .apply_template, 0, "");
            }
        }

        if (ctx.ui.listItem("Edit .vscode/launch.json...##edit_launch", "", false)) {
            st.next_dropdown_open = false;
            st.pending_dropdown = true;
            queueOp(ctx, st, .open_launch_json, 0, "");
        }
    }
}

fn renderBottomPanelHeader(ctx: *sdk.PluginContext) void {
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
    const st = b.st;
    const console = b.console;

    ctx.ui.spacer(-64.0, 0);
    if (ctx.ui.toolbarIconBtn("##dbg_hdr_clear", .trash, 20, 20, console.count > 0)) {
        queueOp(ctx, st, .clear_console, 0, "");
    }
}

fn isStopOrTrapLine(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "Paused @") != null or
        std.mem.indexOf(u8, line, "Breakpoint hit") != null or
        std.mem.indexOf(u8, line, "hardware breakpoint") != null or
        std.mem.indexOf(u8, line, "Stop reason") != null;
}

fn isErrorLine(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "error:") != null or
        std.mem.indexOf(u8, line, "Error:") != null or
        std.mem.indexOf(u8, line, "not found") != null or
        std.mem.indexOf(u8, line, "failed") != null or
        std.mem.indexOf(u8, line, "SIGSEGV") != null or
        std.mem.indexOf(u8, line, "EXC_BAD_ACCESS") != null;
}

fn isDimmedNoticeLine(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "[Offline Sim]") or
        std.mem.startsWith(u8, line, "[info]");
}

fn renderBottomPanel(ctx: *sdk.PluginContext) void {
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
    const st = b.st;
    const console = b.console;

    if (ctx.ui.isInputPass()) {
        st.bottom_panel_seen = true;
        st.want_console_tab_frames = 0;
    }

    // 1. Scrollback log area (leaves 1px divider + 36px footer input row)
    ctx.ui.beginScrollPanel("##lldb_console_scroll", 0, -37.0, 12, 2);
    const line_count = console.count;
    if (line_count == 0) {
        ctx.ui.mutedLabel("No debug output yet.");
    } else {
        const vr = ctx.ui.computeVirtualRange(line_count, 20.0, 2);
        if (vr.top_spacer_h > 0) ctx.ui.spacer(0, vr.top_spacer_h);
        var idx = vr.first;
        while (idx < vr.end) : (idx += 1) {
            const line_txt = console.lineAt(idx);
            const rep = console.repeatAt(idx);
            const disp = if (rep > 1)
                ctx.fmt("{s}  (×{d})", .{ line_txt, rep })
            else
                line_txt;

            if (std.mem.startsWith(u8, line_txt, "> ")) {
                ctx.ui.monoAccentLabel(disp);
            } else if (isErrorLine(line_txt)) {
                ctx.ui.monoErrorLabel(disp);
            } else if (isStopOrTrapLine(line_txt)) {
                ctx.ui.monoWarnLabel(disp);
            } else if (isDimmedNoticeLine(line_txt)) {
                ctx.ui.monoMutedLabel(disp);
            } else {
                ctx.ui.monoLabel(disp);
            }
        }
        if (vr.bottom_spacer_h > 0) ctx.ui.spacer(0, vr.bottom_spacer_h);
    }
    ctx.ui.endScrollPanel();

    // 2. 1px hairline divider + 36px framed prompt bar (`4px` inset around `28px` field)
    ctx.ui.divider();
    ctx.ui.beginRow(0, 36, 4, 6);
    const rtf = ctx.ui.textFieldInline(
        "##prompt_lldb_repl_input",
        &st.repl_input,
        "Evaluate expression or enter debugger command...",
    );
    if (rtf.changed) {
        console.history_browse = -1;
    }
    if (rtf.arrow_up) {
        _ = console.browseHistoryUp(&st.repl_input);
    } else if (rtf.arrow_down) {
        _ = console.browseHistoryDown(&st.repl_input);
    } else if (rtf.tab_pressed) {
        _ = completeReplInput(&st.repl_input, b.session, st.is_gdb_mode);
        console.history_browse = -1;
    } else if (rtf.escaped and !st.repl_input.isEmpty()) {
        st.repl_input.clear();
        console.history_browse = -1;
        console.history_draft.clear();
    }
    if (rtf.submitted) {
        const trimmed = std.mem.trim(u8, st.repl_input.slice(), " \t\r\n");
        if (trimmed.len > 0) {
            console.pushHistory(trimmed);
            queueOp(ctx, st, .exec_repl, 0, trimmed);
        }
        st.repl_input.clear();
    }
    ctx.ui.endBox();
}

fn getSpecialBufferModeInfo(ctx: *sdk.PluginContext, kind: sdk.SpecialBufferKind) []const u8 {
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
    const st = b.st;
    const svd_st = b.svd_st;
    const arch_str: []const u8 = switch (st.arch) {
        .aarch64 => "ARM64",
        .arm_cortex_m => "Cortex-M",
        .x86_64 => "x86_64",
        .riscv32 => "RV32",
        .riscv64 => "RV64",
        .unknown => "Target",
    };
    const backend: []const u8 = if (st.is_gdb_mode) "GDB" else "LLDB";
    return switch (kind) {
        .disassembly => ctx.fmt("{s} · {s}", .{ arch_str, backend }),
        .memory_hex => if (!st.mem_addr_input.isEmpty())
            ctx.fmt("{s} · {s}", .{ st.mem_addr_input.slice(), backend })
        else
            ctx.fmt("{s} · {s}", .{ arch_str, backend }),
        .svd => if (svd_st.loaded_preset) |pr|
            ctx.fmt("{s} · {s}", .{ @tagName(pr), backend })
        else
            ctx.fmt("{s} · {s}", .{ arch_str, backend }),
        .freertos => blk: {
            const session = b.session;
            if (session.rtos.task_count > 0 and !session.rtos.tick_count.isEmpty()) {
                break :blk ctx.fmt("{d} tasks · tick {s}", .{ session.rtos.task_count, session.rtos.tick_count.slice() });
            } else if (session.rtos.task_count > 0) {
                break :blk ctx.fmt("{d} tasks", .{session.rtos.task_count});
            }
            break :blk ctx.fmt("{s} · {s}", .{ arch_str, backend });
        },
    };
}

fn isDegreeOfInterestReg(r: *const protocol.RegItem) bool {
    if (r.changed or r.is_system) return true;
    const n = r.name.slice();
    return std.ascii.eqlIgnoreCase(n, "pc") or
        std.ascii.eqlIgnoreCase(n, "sp") or
        std.ascii.eqlIgnoreCase(n, "fp") or
        std.ascii.eqlIgnoreCase(n, "lr") or
        std.ascii.eqlIgnoreCase(n, "x0") or
        std.ascii.eqlIgnoreCase(n, "x1") or
        std.ascii.eqlIgnoreCase(n, "r0") or
        std.ascii.eqlIgnoreCase(n, "r1") or
        std.ascii.eqlIgnoreCase(n, "rax") or
        std.ascii.eqlIgnoreCase(n, "rdi") or
        std.ascii.eqlIgnoreCase(n, "a0") or
        std.ascii.eqlIgnoreCase(n, "ra");
}

fn renderDisasmRegisterHeader(ctx: *sdk.PluginContext, st: *CoreState, session: *const SessionState, svd_st: *const SvdState) void {
    ctx.ui.beginRow(0, 26, 8, 6);
    if (ctx.ui.chip("Changed##dis_reg_chg", st.disasm_reg_tab == .changed)) {
        st.pending_reg_tab = .changed;
        queueOp(ctx, st, .set_disasm_reg_tab, 0, "");
    }
    if (ctx.ui.chip("GPR##dis_reg_gpr", st.disasm_reg_tab == .gpr)) {
        st.pending_reg_tab = .gpr;
        queueOp(ctx, st, .set_disasm_reg_tab, 0, "");
    }
    if (ctx.ui.chip("SVD##dis_reg_svd", st.disasm_reg_tab == .svd)) {
        st.pending_reg_tab = .svd;
        queueOp(ctx, st, .set_disasm_reg_tab, 0, "");
    }
    if (st.has_status_flags) {
        var fbuf: [64]u8 = undefined;
        const flags_s = protocol.formatStatusFlags(st.arch, st.status_flags_reg, &fbuf);
        if (flags_s.len > 0) {
            ctx.ui.monoMutedLabel(ctx.fmt("Flags: {s}", .{flags_s}));
        }
    }
    ctx.ui.endBox();

    if (st.disasm_reg_tab == .svd) {
        if (svd_st.catalog.peripheral_count == 0) {
            ctx.ui.monoMutedLabel("  No SVD loaded. Open *svd* or select an embedded target.");
        } else {
            var shown: usize = 0;
            for (svd_st.catalog.peripheralSlice()) |*p| {
                var ri: u16 = 0;
                while (ri < p.reg_count and shown < 10) : (ri += 1) {
                    const r_abs_idx: usize = p.reg_start + ri;
                    if (r_abs_idx >= svd_st.catalog.register_count) break;
                    const reg = &svd_st.catalog.registers[r_abs_idx];
                    if (!reg.dirty and !p.expanded) continue;
                    const abs_addr = svd_st.catalog.registerAbsAddr(r_abs_idx);
                    const txt = ctx.fmt("  {s}.{s:<8} @ 0x{X:0>8} = 0x{X:0>8}{s}", .{
                        p.name.slice(),
                        reg.name.slice(),
                        abs_addr,
                        reg.current_val,
                        if (reg.dirty) "  [Δ]" else "",
                    });
                    if (reg.dirty) ctx.ui.monoWarnLabel(txt) else ctx.ui.monoLabel(txt);
                    shown += 1;
                }
            }
            if (shown == 0) {
                ctx.ui.monoMutedLabel("  No dirty SVD registers on last step.");
            }
        }
        return;
    }

    var vis_indices: [protocol.MaxRegs]usize = undefined;
    var vis_count: usize = 0;
    for (session.regs[0..session.reg_count], 0..) |*r, i| {
        if (st.disasm_reg_tab == .changed) {
            if (!isDegreeOfInterestReg(r)) continue;
        }
        vis_indices[vis_count] = i;
        vis_count += 1;
    }

    if (vis_count == 0) {
        ctx.ui.monoMutedLabel("  Pause target to inspect architectural registers.");
        return;
    }

    // Compact 2-column register summary table
    var gi: usize = 0;
    while (gi < vis_count) : (gi += 2) {
        ctx.ui.beginRow(0, 20, 8, 12);
        var col: usize = 0;
        while (col < 2 and gi + col < vis_count) : (col += 1) {
            const r = &session.regs[vis_indices[gi + col]];
            const delta_tag = if (r.changed) " Δ" else "";
            const cell = ctx.fmt("{s:<6} = {s:<18}{s}", .{ r.name.slice(), r.value_str.slice(), delta_tag });
            if (r.changed) {
                ctx.ui.monoWarnLabel(cell);
            } else if (r.is_system) {
                ctx.ui.monoAccentLabel(cell);
            } else {
                ctx.ui.monoLabel(cell);
            }
        }
        ctx.ui.endBox();
    }
}

fn formatCommaU64(val: u64, buf: []u8) []const u8 {
    var raw_buf: [32]u8 = undefined;
    const raw = std.fmt.bufPrint(&raw_buf, "{d}", .{val}) catch return "0";
    const commas = (raw.len - 1) / 3;
    const total = raw.len + commas;
    if (total > buf.len) return raw;
    var w: usize = total;
    var r: usize = raw.len;
    var grp: usize = 0;
    while (r > 0) {
        r -= 1;
        w -= 1;
        buf[w] = raw[r];
        grp += 1;
        if (grp == 3 and r > 0) {
            w -= 1;
            buf[w] = ',';
            grp = 0;
        }
    }
    return buf[0..total];
}

fn formatCommaNumericStr(raw_in: []const u8, buf: []u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw_in, " \t\r\n");
    if (trimmed.len == 0) return "-";
    const num = std.fmt.parseInt(u64, trimmed, 10) catch return trimmed;
    return formatCommaU64(num, buf);
}

fn formatThinBar(fill_units: usize, total_units: usize, buf: []u8) []const u8 {
    // Renders a subtle, low-noise 12-char bar like `━━━━━━━━────`
    const width: usize = 12;
    const clamped_fill = if (total_units > 0) @min(width, (fill_units * width + total_units / 2) / total_units) else 0;
    var pos: usize = 0;
    for (0..width) |idx| {
        const seg = if (idx < clamped_fill) "━" else "─";
        if (pos + seg.len <= buf.len) {
            @memcpy(buf[pos .. pos + seg.len], seg);
            pos += seg.len;
        }
    }
    return buf[0..pos];
}

fn renderSpecialBuffer(ctx: *sdk.PluginContext, kind: sdk.SpecialBufferKind, height: f32) void {
    const b = acquireState(ctx);
    ensureInitialized(ctx, b);
    const st = b.st;
    const session = b.session;
    const svd_st = b.svd_st;
    _ = height;

    switch (kind) {
        .disassembly => {
            // 1. Degree-of-Interest Register Header (Changed | GPR | SVD)
            renderDisasmRegisterHeader(ctx, st, session, svd_st);
            ctx.ui.divider();

            // 2. Disassembly Toolbar
            ctx.ui.beginRow(0, 28, 8, 6);
            if (ctx.ui.button("Step Instr##buf_dis_stepi", 84, 24)) {
                queueOp(ctx, st, .run_command, 0, "lldb_debug.step_instr");
            }
            if (ctx.ui.button("Refresh##buf_dis_ref", 68, 24)) {
                queueOp(ctx, st, .mem_read, 0, "");
            }
            ctx.ui.monoAccentLabel(if (protocol.is32BitArch(st.arch))
                ctx.fmt("PC = 0x{X:0>8}", .{st.reg_pc})
            else
                ctx.fmt("PC = 0x{X:0>12}", .{st.reg_pc}));
            ctx.ui.endBox();
            ctx.ui.divider();

            // 3. Scrollable Disassembly Lines with Breakpoint Gutter + Active PC Highlight
            ctx.ui.beginScrollPanel("##buf_disasm_scroll", 0, 0, 8, 2);
            if (session.disasm_count == 0) {
                ctx.ui.monoMutedLabel("No disassembly captured yet. Start or pause a debug session.");
            } else {
                for (session.disasm[0..session.disasm_count]) |*d| {
                    const is_pc = d.is_pc or (d.addr == st.reg_pc);
                    const gutter = if (is_pc) "=>" else "  ";
                    const row_s = if (d.is_32bit)
                        ctx.fmt("{s} 0x{X:0>8}  {s:<14}  {s}", .{ gutter, d.addr, d.bytes_hex.slice(), d.inst.slice() })
                    else
                        ctx.fmt("{s} 0x{X:0>12}  {s:<14}  {s}", .{ gutter, d.addr, d.bytes_hex.slice(), d.inst.slice() });
                    if (is_pc) {
                        ctx.ui.monoWarnLabel(row_s);
                    } else {
                        ctx.ui.monoLabel(row_s);
                    }
                }
            }
            ctx.ui.endScrollPanel();
        },
        .memory_hex => {
            ctx.ui.beginRow(0, 30, 8, 6);
            if (ctx.ui.button("-64B##buf_mem_prev", 58, 24)) {
                st.pending_delta = -64;
                queueOp(ctx, st, .mem_step, 0, "");
            }
            if (ctx.ui.button("+64B##buf_mem_next", 58, 24)) {
                st.pending_delta = 64;
                queueOp(ctx, st, .mem_step, 0, "");
            }
            if (ctx.ui.button("Read##buf_mem_read", 56, 24)) {
                queueOp(ctx, st, .mem_read, 0, "");
            }
            const mtf = ctx.ui.textFieldInline("##buf_mem_addr_input", &st.mem_addr_input, "Address or symbol ($sp, $pc, 0x20000000)...");
            if (mtf.submitted) {
                queueOp(ctx, st, .mem_read, 0, "");
            }
            ctx.ui.endBox();
            ctx.ui.divider();

            ctx.ui.beginScrollPanel("##buf_mem_scroll", 0, 0, 8, 2);
            if (session.memory.valid_len == 0) {
                ctx.ui.monoMutedLabel("No memory loaded. Click Read or start a session.");
            } else {
                const row_count: usize = (@as(usize, session.memory.valid_len) + 15) / 16;
                const vr = ctx.ui.computeVirtualRange(row_count, 20.0, 2);
                if (vr.top_spacer_h > 0) ctx.ui.spacer(0, vr.top_spacer_h);
                var r_idx = vr.first;
                while (r_idx < vr.end) : (r_idx += 1) {
                    const row_off = r_idx * 16;
                    const row_addr = session.memory.base_addr +% row_off;
                    var hex_part: [52]u8 = @splat(' ');
                    var ascii_part: [16]u8 = @splat(' ');
                    var changed = false;

                    var col: usize = 0;
                    while (col < 16) : (col += 1) {
                        const b_idx = row_off + col;
                        const hp_off = col * 3 + (if (col >= 8) @as(usize, 1) else @as(usize, 0));
                        if (b_idx < session.memory.valid_len) {
                            const byte = session.memory.bytes[b_idx];
                            if (session.memory.has_prev and byte != session.memory.prev_bytes[b_idx]) {
                                changed = true;
                            }
                            const digits = "0123456789ABCDEF";
                            hex_part[hp_off] = digits[(byte >> 4) & 0xF];
                            hex_part[hp_off + 1] = digits[byte & 0xF];
                            ascii_part[col] = if (byte >= 0x20 and byte <= 0x7E) byte else '.';
                        } else {
                            ascii_part[col] = ' ';
                        }
                    }

                    const delta_s = if (changed) "  *" else "";
                    const line_txt = if (session.memory.is_32bit)
                        ctx.fmt("0x{X:0>8}: {s} |{s}|{s}", .{ row_addr, hex_part[0..49], ascii_part[0..16], delta_s })
                    else
                        ctx.fmt("0x{X:0>12}: {s} |{s}|{s}", .{ row_addr, hex_part[0..49], ascii_part[0..16], delta_s });
                    if (changed) ctx.ui.monoWarnLabel(line_txt) else ctx.ui.monoLabel(line_txt);
                }
                if (vr.bottom_spacer_h > 0) ctx.ui.spacer(0, vr.bottom_spacer_h);
            }
            ctx.ui.endScrollPanel();
        },
        .svd => {
            ctx.ui.beginRow(0, 28, 8, 6);
            if (ctx.ui.button("Refresh All##buf_svd_ref", 92, 24)) {
                queueOp(ctx, st, .refresh_svd_all, 0, "");
            }
            if (ctx.ui.button("Cycle Preset##buf_svd_preset", 96, 24)) {
                queueOp(ctx, st, .load_svd_cycle, 0, "");
            }
            if (svd_st.loaded_preset) |pr| {
                ctx.ui.monoAccentLabel(@tagName(pr));
            }
            ctx.ui.endBox();
            ctx.ui.divider();

            ctx.ui.beginScrollPanel("##buf_svd_scroll", 0, 0, 8, 2);
            if (svd_st.catalog.peripheral_count == 0) {
                ctx.ui.monoMutedLabel("No SVD loaded. Click Cycle Preset above or configure svdFile in launch.json.");
            } else {
                for (svd_st.catalog.peripheralSlice(), 0..) |*p, p_idx| {
                    var p_exp = p.expanded;
                    const p_lbl = ctx.fmt("{s}##buf_svd_p_{d}", .{ p.name.slice(), p_idx });
                    const p_meta = ctx.fmt("0x{X:0>8}", .{p.base_addr});
                    const open = ctx.ui.treeFolderNode(p_lbl, 0, &p_exp, p_meta);
                    svd_st.catalog.peripherals[p_idx].expanded = p_exp;
                    if (open) {
                        var ri: u16 = 0;
                        while (ri < p.reg_count) : (ri += 1) {
                            const r_abs_idx: usize = p.reg_start + ri;
                            if (r_abs_idx >= svd_st.catalog.register_count) break;
                            const reg = &svd_st.catalog.registers[r_abs_idx];
                            const abs_addr = svd_st.catalog.registerAbsAddr(r_abs_idx);

                            const r_res = ctx.ui.listItemEx(.{
                                .label = ctx.fmt("{s} @ 0x{X:0>8}##buf_svd_r_{d}", .{ reg.name.slice(), abs_addr, r_abs_idx }),
                                .meta = ctx.fmt("0x{X:0>8}", .{reg.current_val}),
                                .icon_text = if (reg.expanded) "▾" else "▸",
                                .action_label = "R",
                                .indent_level = 1,
                                .selected = reg.expanded,
                                .accent = if (reg.dirty) .modified_amber else .default,
                            });
                            if (r_res.action_clicked) {
                                queueOp(ctx, st, .read_svd_reg, r_abs_idx, "");
                            } else if (r_res.clicked) {
                                queueOp(ctx, st, .toggle_svd_reg, r_abs_idx, "");
                            }

                            if (reg.expanded) {
                                const fields = svd_st.catalog.registerFields(r_abs_idx);
                                var f_buf: [32]u8 = undefined;
                                for (fields, 0..) |f, fi| {
                                    const msb = f.lsb + f.width -| 1;
                                    const f_val_s = svd.formatFieldValue(f, reg.current_val, &f_buf);
                                    const f_num = svd.extractField(reg.current_val, f.lsb, f.width);
                                    _ = ctx.ui.listItemEx(.{
                                        .label = ctx.fmt("[{d}:{d}] {s}##buf_svd_f_{d}_{d}", .{ msb, f.lsb, f.name.slice(), r_abs_idx, fi }),
                                        .meta = f_val_s,
                                        .indent_level = 2,
                                        .accent = if (f_num != 0) .info_cyan else .default,
                                    });
                                }
                            }
                        }
                    }
                }
            }
            ctx.ui.endScrollPanel();
        },
        .freertos => {
            // Minimal, borderless header (no heavy Refresh button; subtle gear icon on right)
            ctx.ui.beginRow(0, 24, 10, 8);
            if (st.freertos_detected == .yes) {
                ctx.ui.monoAccentLabel("● FreeRTOS Active");
            } else if (st.freertos_detected == .no) {
                ctx.ui.monoMutedLabel("○ FreeRTOS symbols not found (pxCurrentTCB)");
            } else {
                ctx.ui.monoMutedLabel("○ Pause target in GDB to probe FreeRTOS");
            }
            ctx.ui.spacer(-32, 0);
            if (ctx.ui.toolbarIconBtn("##buf_rtos_gear", .gear, 20, 20, true)) {
                queueOp(ctx, st, .refresh_rtos, 0, "");
            }
            ctx.ui.endBox();

            ctx.ui.beginScrollPanel("##buf_rtos_scroll", 0, 0, 10, 6);
            const rtos = &session.rtos;

            // KERNEL, HEAP & ACTIVITY GAUGES (Borderless grid + compact Skia ring gauges)
            ctx.ui.mutedLabel("KERNEL & HEAP");
            const cur_task = if (!rtos.current_task.isEmpty()) rtos.current_task.slice() else "-";
            const sched_raw = rtos.scheduler_state.slice();
            const sched_s: []const u8 = if (std.mem.eql(u8, sched_raw, "1"))
                "Active"
            else if (std.mem.eql(u8, sched_raw, "0"))
                "Not Started"
            else if (std.mem.eql(u8, sched_raw, "2"))
                "Suspended"
            else if (sched_raw.len > 0)
                sched_raw
            else if (st.freertos_detected == .yes)
                "Active"
            else
                "-";
            const yield_raw = rtos.yield_pended.slice();
            const yield_s: []const u8 = if (std.mem.eql(u8, yield_raw, "1")) "Yes" else "No";

            const tick_s = if (!rtos.tick_count.isEmpty()) rtos.tick_count.slice() else "-";
            const num_tasks_s = if (!rtos.num_tasks.isEmpty()) rtos.num_tasks.slice() else ctx.fmt("{d}", .{rtos.task_count});
            const top_prio_s = if (!rtos.top_ready_prio.isEmpty()) rtos.top_ready_prio.slice() else "-";

            var hbuf: [32]u8 = undefined;
            var mhbuf: [32]u8 = undefined;
            const heap_s = formatCommaNumericStr(rtos.free_heap.slice(), &hbuf);
            const min_heap_s = formatCommaNumericStr(rtos.min_free_heap.slice(), &mhbuf);
            const heap_val = std.fmt.parseInt(u64, std.mem.trim(u8, rtos.free_heap.slice(), " \t"), 10) catch 0;
            const total_heap_val = std.fmt.parseInt(u64, std.mem.trim(u8, rtos.heap_total.slice(), " \t"), 10) catch 0;
            const heap_ratio: f32 = if (total_heap_val > 0 and heap_val <= total_heap_val)
                @as(f32, @floatFromInt(heap_val)) / @as(f32, @floatFromInt(total_heap_val))
            else if (heap_val > 0)
                1.0
            else
                0.0;
            const heap_pct_str = if (total_heap_val > 0 and heap_val <= total_heap_val)
                ctx.fmt("{d}%", .{@divTrunc(heap_val * 100, total_heap_val)})
            else if (heap_val > 0)
                "OK"
            else
                "--";

            var active_tasks: usize = 0;
            for (rtos.tasks[0..rtos.task_count]) |*t| {
                const ts = t.state.slice();
                if (std.mem.eql(u8, ts, "running") or std.mem.eql(u8, ts, "ready")) {
                    if (!std.mem.eql(u8, t.name.slice(), "IDLE")) active_tasks += 1;
                }
            }
            const active_ratio: f32 = if (rtos.task_count > 0)
                @as(f32, @floatFromInt(active_tasks)) / @as(f32, @floatFromInt(rtos.task_count))
            else
                0.0;
            const active_pct_str = if (rtos.task_count > 0)
                ctx.fmt("{d}/{d}", .{ active_tasks, rtos.task_count })
            else
                "--";

            ctx.ui.beginRow(0, 68, 0, 20);
            ctx.ui.beginColumn(0, 0, 0, 2);
            ctx.ui.beginRow(0, 20, 0, 14);
            ctx.ui.monoAccentLabel(ctx.fmt("  Current Task: {s}", .{cur_task}));
            ctx.ui.monoLabel(ctx.fmt("Scheduler: {s}", .{sched_s}));
            ctx.ui.monoMutedLabel(ctx.fmt("Yield Pended: {s}", .{yield_s}));
            ctx.ui.endBox();

            ctx.ui.beginRow(0, 20, 0, 20);
            ctx.ui.monoLabel(ctx.fmt("  Tick Count: {s}", .{tick_s}));
            ctx.ui.monoLabel(ctx.fmt("Tasks: {s}  |  Top Prio: {s}", .{ num_tasks_s, top_prio_s }));
            ctx.ui.endBox();

            ctx.ui.beginRow(0, 20, 0, 16);
            ctx.ui.monoLabel(ctx.fmt("  Heap Free: {s} B", .{heap_s}));
            ctx.ui.monoMutedLabel(ctx.fmt("Min Ever Free: {s} B", .{min_heap_s}));
            ctx.ui.endBox();
            ctx.ui.endBox();

            ctx.ui.ringGauge("HEAP", heap_pct_str, heap_ratio, .green, 46.0);
            ctx.ui.ringGauge("ACTIVE", active_pct_str, active_ratio, .amber, 46.0);
            ctx.ui.endBox();

            ctx.ui.spacer(0, 6);
            ctx.ui.divider();

            // TASKS (Clean, dim headers + subtle colored state text + thin Skia stack bar)
            ctx.ui.mutedLabel(ctx.fmt("TASKS ({d})", .{rtos.task_count}));
            if (rtos.task_count == 0) {
                ctx.ui.monoMutedLabel("  No FreeRTOS tasks captured yet. Pause target to inspect.");
            } else {
                ctx.ui.monoMutedLabel("  TASK                STATE       PRIO  TCB         STACK RANGE              MARGIN     BAR");
                for (rtos.tasks[0..rtos.task_count]) |*t| {
                    const tcb_s = if (!t.tcb_addr.isEmpty()) t.tcb_addr.slice() else "-";
                    const top_s = if (!t.stack_top.isEmpty()) t.stack_top.slice() else "-";
                    const base_s = if (!t.stack_base.isEmpty()) t.stack_base.slice() else "-";
                    var range_buf: [48]u8 = undefined;
                    const range_s = if (!std.mem.eql(u8, base_s, "-") and !std.mem.eql(u8, top_s, "-"))
                        std.fmt.bufPrint(&range_buf, "{s} - {s}", .{ base_s, top_s }) catch "-"
                    else
                        "-";

                    var margin_num_buf: [32]u8 = undefined;
                    var margin_buf: [48]u8 = undefined;
                    var margin_s: []const u8 = "-";
                    var stack_ratio: f32 = 0.0;
                    if (std.mem.startsWith(u8, top_s, "0x") and std.mem.startsWith(u8, base_s, "0x")) {
                        const top_v = std.fmt.parseInt(u64, top_s[2..], 16) catch 0;
                        const base_v = std.fmt.parseInt(u64, base_s[2..], 16) catch 0;
                        if (top_v >= base_v and top_v > 0 and base_v > 0) {
                            const rem = top_v - base_v;
                            const rem_fmt = formatCommaU64(rem, &margin_num_buf);
                            margin_s = std.fmt.bufPrint(&margin_buf, "{s}B", .{rem_fmt}) catch "-";
                            stack_ratio = std.math.clamp(@as(f32, @floatFromInt(rem)) / 16384.0, 0.08, 1.0);
                        }
                    }

                    const st_s = t.state.slice();
                    const row = ctx.fmt("  {s:<18}  {s:<10}  {s:<4}  {s:<10}  {s:<23}  {s:<9}", .{
                        t.name.slice(),
                        st_s,
                        t.priority.slice(),
                        tcb_s,
                        range_s,
                        margin_s,
                    });
                    const bar_accent: sdk.UiBuilder.GaugeAccent = if (std.mem.eql(u8, st_s, "running"))
                        .green
                    else if (std.mem.eql(u8, st_s, "delayed"))
                        .amber
                    else if (std.mem.eql(u8, st_s, "suspended"))
                        .blue
                    else
                        .default;

                    ctx.ui.beginRow(0, 20, 0, 8);
                    if (std.mem.eql(u8, st_s, "running")) {
                        ctx.ui.monoAccentLabel(row);
                    } else if (std.mem.eql(u8, st_s, "delayed")) {
                        ctx.ui.monoWarnLabel(row);
                    } else if (std.mem.eql(u8, st_s, "blocked")) {
                        ctx.ui.monoMutedLabel(row);
                    } else {
                        ctx.ui.monoLabel(row);
                    }
                    ctx.ui.thinProgressBar(stack_ratio, bar_accent, 56.0, 4.0);
                    ctx.ui.endBox();
                }
            }

            // SEMAPHORES & QUEUES (Condensed, flat linear list)
            var sem_count: usize = 0;
            for (session.vars[0..session.var_count]) |*v| {
                if (std.mem.startsWith(u8, v.value.slice(), "count=")) sem_count += 1;
            }
            ctx.ui.spacer(0, 6);
            ctx.ui.divider();
            ctx.ui.mutedLabel(ctx.fmt("SEMAPHORES & QUEUES ({d})", .{sem_count}));
            if (sem_count == 0) {
                ctx.ui.monoMutedLabel("  No SemaphoreHandle_t / QueueHandle_t globals in active file.");
            } else {
                for (session.vars[0..session.var_count]) |*v| {
                    const val_s = v.value.slice();
                    if (!std.mem.startsWith(u8, val_s, "count=")) continue;
                    const counts = val_s["count=".len..];
                    var kind_lbl: []const u8 = "Semaphore";
                    if (std.mem.indexOfScalar(u8, counts, '/')) |slash| {
                        const max_s = std.mem.trim(u8, counts[slash + 1 ..], " \t");
                        const max_v = std.fmt.parseInt(u64, max_s, 10) catch 0;
                        kind_lbl = if (max_v <= 1) "Binary Semaphore" else "Counting Semaphore";
                    }
                    ctx.ui.monoLabel(ctx.fmt("  {s:<22}  Count: {s:<8}  {s}", .{
                        v.name.slice(),
                        counts,
                        kind_lbl,
                    }));
                }
            }

            // Quiet bottom diagnostics log line
            ctx.ui.spacer(0, 8);
            ctx.ui.divider();
            if (st.freertos_detected == .yes and !rtos.current_task.isEmpty()) {
                ctx.ui.monoMutedLabel(ctx.fmt("  INFO: System operating normally. '{s}' active.", .{rtos.current_task.slice()}));
            } else if (st.session_active) {
                ctx.ui.monoMutedLabel("  INFO: Waiting for FreeRTOS scheduler inspection.");
            } else {
                ctx.ui.monoMutedLabel("  INFO: Start or attach a debug session to inspect FreeRTOS state.");
            }

            ctx.ui.endScrollPanel();
        },
    }
}

comptime {
    sdk.exportEditorPlugin(.{
        .id = "builtin.lldb_debug",
        .display_name = "Native LLDB & Embedded Debugger",
        .version = "2.0.0",
        .sidebar_title = "RUN AND DEBUG",
        .bottom_tab_title = "DEBUG CONSOLE",
        .sidebar_icon = .debug,
        .debug_extensions = ".zig,.c,.cc,.cpp,.cxx,.h,.hh,.hpp,.hxx,.rs,.m,.mm,.s,.S,.asm",
        .init = onInit,
        .on_reload = onReload,
        .deinit = onDeinit,
        .on_poll_io = onPollIo,
        .on_command = onCommand,
        .on_buffer_open = onBufferOpen,
        .on_buffer_save = onBufferSave,
        .render_status_bar = renderStatusBar,
        .render_sidebar = renderSidebar,
        .render_bottom_panel = renderBottomPanel,
        .render_bottom_panel_header = renderBottomPanelHeader,
        .render_special_buffer = renderSpecialBuffer,
        .get_special_buffer_mode_info = getSpecialBufferModeInfo,
    });
}

// ============================================================================
// Unit Tests (`zig build test`)
// ============================================================================

test "LineRingReader and processDebuggerOutputLine handle chunked LLDB, GDB, memory, and SVD MMIO reads" {
    var st = CoreState{};
    var targets = TargetsState{};
    var session = SessionState{};
    var console = ConsoleState{};
    var svd_st = SvdState{};
    svd.loadPreset(.stm32f4_cortex_m, &svd_st.catalog);

    const b = StateBundle{
        .st = &st,
        .targets = &targets,
        .session = &session,
        .console = &console,
        .svd_st = &svd_st,
    };

    // Simulate non-blocking pipe chunks splitting mid-line
    const chunks = [_][]const u8{
        "__DBG_SEC_BT__\n#0  0x080002b4 in uart",
        "_poll () at src/main.c:42\n__DBG_SEC_REGS__\n",
        "r0             0x40011000          1073811456\n",
        "xpsr           0x61000000          1627389952\n",
        "__DBG_SEC_MEM__\n0x20000000: 80 ff 01 20  81 02 00 08\n",
        "__DBG_SEC_SVD__\n0x40011000: 0x000000e0\n__DBG_SEC_END__\n",
    };
    var line_buf: [1024]u8 = undefined;
    for (chunks) |ch| {
        console.line_ring.pushBytes(ch);
        while (console.line_ring.nextLine(&line_buf)) |ln| {
            _ = processDebuggerOutputLine(b, ln);
        }
    }

    try std.testing.expectEqual(@as(u8, 1), session.frame_count);
    try std.testing.expectEqual(@as(u64, 0x0800_02b4), session.frames[0].pc);
    try std.testing.expectEqual(@as(u32, 42), session.frames[0].line);
    try std.testing.expectEqual(protocol.ArchKind.arm_cortex_m, st.arch);
    try std.testing.expectEqual(@as(u8, 2), session.reg_count);
    try std.testing.expect(st.has_status_flags);
    try std.testing.expectEqual(@as(u16, 8), session.memory.valid_len);
    try std.testing.expectEqual(@as(u8, 0x80), session.memory.bytes[0]);

    // Verify SVD MMIO read updated USART1->SR (0x40011000)
    const usart_idx = svd_st.catalog.findPeripheral("USART1").?;
    const sr_idx = svd_st.catalog.findRegister(usart_idx, "SR").?;
    try std.testing.expectEqual(@as(u32, 0x0000_00E0), svd_st.catalog.registers[sr_idx].current_val);
}

test "applyLaunchTemplate creates and appends .vscode/launch.json cleanly" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.testing.io;

    var tmp_abs_buf: [512]u8 = undefined;
    const len = try std.Io.Dir.realPathFile(tmp_dir.dir, io, ".", &tmp_abs_buf);
    const ws_root = tmp_abs_buf[0..len];

    var cat = protocol.LaunchCatalog{};
    try std.testing.expect(applyLaunchTemplate(ws_root, .local_lldb, &cat, true));
    try std.testing.expectEqual(@as(u8, 1), cat.count);

    try std.testing.expect(applyLaunchTemplate(ws_root, .embedded_openocd, &cat, true));
    try std.testing.expectEqual(@as(u8, 2), cat.count);

    // Re-read from disk and verify both configurations parse back cleanly
    var launch_z: [512:0]u8 = @splat(0);
    const lz = formatWorkspacePathZ(ws_root, ".vscode/launch.json", &launch_z).?;
    var buf: [8192]u8 = undefined;
    const disk_bytes = readFileIntoBuf(lz, &buf).?;

    var reloaded = protocol.LaunchCatalog{};
    protocol.parseLaunchJsonWithWorkspace(disk_bytes, ws_root, &reloaded);
    try std.testing.expectEqual(@as(u8, 2), reloaded.count);
    try std.testing.expectEqual(protocol.TargetProfile.local_lldb, reloaded.configs[0].profile);
    try std.testing.expectEqual(protocol.TargetProfile.embedded_openocd, reloaded.configs[1].profile);
}

test "ConsoleState coalesces consecutive identical lines with repeat_counts" {
    var console = ConsoleState{};
    console.pushLine("[Offline Sim] Target running (click || to pause)");
    console.pushLine("[Offline Sim] Target running (click || to pause)");
    console.pushLine("[Offline Sim] Target running (click || to pause)");
    console.pushLine("[Offline Sim] Paused @ vterm.zig:401");

    try std.testing.expectEqual(@as(u16, 2), console.count);
    try std.testing.expectEqual(@as(u16, 3), console.repeatAt(0));
    try std.testing.expectEqual(@as(u16, 1), console.repeatAt(1));
}

test "processDebuggerOutputLine parses GDB args and locals even when prefixed by (gdb) prompt" {
    var st = CoreState{};
    var targets = TargetsState{};
    var session = SessionState{};
    var console = ConsoleState{};
    var svd_st = SvdState{};
    const b = StateBundle{ .st = &st, .targets = &targets, .session = &session, .console = &console, .svd_st = &svd_st };

    _ = processDebuggerOutputLine(b, "(gdb) __DBG_SEC_ARGS__");
    _ = processDebuggerOutputLine(b, "(gdb) argc = 1");
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_SEC_LOCALS__");
    _ = processDebuggerOutputLine(b, "(gdb) led_pin = 21");
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_SEC_END__");

    try std.testing.expectEqual(@as(u8, 2), session.var_count);
    try std.testing.expectEqualStrings("argc", session.vars[0].name.slice());
    try std.testing.expectEqualStrings("1", session.vars[0].value.slice());
    try std.testing.expect(session.vars[0].is_arg);
    try std.testing.expectEqualStrings("led_pin", session.vars[1].name.slice());
    try std.testing.expectEqualStrings("21", session.vars[1].value.slice());
    try std.testing.expect(!session.vars[1].is_arg);
}

test "collectActiveFileGlobalCandidates and structured GDB global/watch lines" {
    const src =
        \\#include <stdint.h>
        \\volatile uint32_t g_tick = 0;
        \\static int s_state;
        \\void main(void) {
        \\    int local_only = 1;
        \\}
    ;
    var cands: [12]protocol.FixedString(40) = @splat(.{});
    const n = collectActiveFileGlobalCandidates(src, &cands);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("g_tick", cands[0].slice());
    try std.testing.expectEqualStrings("s_state", cands[1].slice());

    var st = CoreState{};
    st.watch_count = 1;
    st.watches[0].expr.set("g_tick");
    var targets = TargetsState{};
    var session = SessionState{};
    var console = ConsoleState{};
    var svd_st = SvdState{};
    const b = StateBundle{ .st = &st, .targets = &targets, .session = &session, .console = &console, .svd_st = &svd_st };

    _ = processDebuggerOutputLine(b, "(gdb) __DBG_GV_g_tick=(gdb) 128(gdb)");
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_GV_xBtn=(gdb) (SemaphoreHandle_t) 0x8001f000(gdb)");
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_SEM_xBtn=(gdb) 1(gdb)/(gdb) 1(gdb)");
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_WV_0=(gdb) 128(gdb)");
    try std.testing.expectEqual(@as(u8, 2), session.var_count);
    try std.testing.expect(session.vars[0].is_global);
    try std.testing.expectEqualStrings("128", session.vars[0].value.slice());
    try std.testing.expectEqualStrings("count=1/1", session.vars[1].value.slice());
    try std.testing.expectEqualStrings("SemaphoreHandle_t", session.vars[1].type_name.slice());
    try std.testing.expectEqualStrings("0x80", st.watches[0].value.slice());
}

test "FreeRTOS __DBG_FT_PROBE and __DBG_FT_TASK populate threads list" {
    var st = CoreState{};
    var targets = TargetsState{};
    var session = SessionState{};
    var console = ConsoleState{};
    var svd_st = SvdState{};
    const b = StateBundle{ .st = &st, .targets = &targets, .session = &session, .console = &console, .svd_st = &svd_st };

    _ = processDebuggerOutputLine(b, "(gdb) __DBG_FT_PROBE=(gdb) \"LEDTask\\000\\000\"(gdb)");
    try std.testing.expect(st.freertos_detected == .yes);
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_FT_SYS=tick|(gdb) 4210(gdb)");
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_FT_SYS=heap|(gdb) 16384(gdb)");
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_FT_TASK=delayed|(gdb) 2(gdb)|(gdb) \"TimerTask\\000\"(gdb)|(gdb) (TCB_t *) 0x80010000|(gdb) (StackType_t *) 0x80010400|(gdb) (StackType_t *) 0x80010100");
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_FT_TASK=ready|(gdb) 0(gdb)|(gdb) \"IDLE\\000\"(gdb)");

    try std.testing.expectEqual(@as(u8, 3), session.thread_count);
    try std.testing.expectEqualStrings("LEDTask", session.threads[0].name.slice());
    try std.testing.expectEqualStrings("TimerTask", session.threads[1].name.slice());
    try std.testing.expectEqualStrings("delayed", session.threads[1].state_desc.slice());
    try std.testing.expectEqualStrings("IDLE", session.threads[2].name.slice());
    try std.testing.expectEqualStrings("4210", session.rtos.tick_count.slice());
    try std.testing.expectEqualStrings("16384", session.rtos.free_heap.slice());
    try std.testing.expectEqual(@as(u8, 3), session.rtos.task_count);
    try std.testing.expectEqualStrings("0x80010000", session.rtos.tasks[1].tcb_addr.slice());
    try std.testing.expectEqualStrings("0x80010400", session.rtos.tasks[1].stack_top.slice());
    try std.testing.expectEqualStrings("0x80010100", session.rtos.tasks[1].stack_base.slice());
}

test "parseThreadLine parses multi-core GDB info threads formats" {
    const t1 = protocol.parseThreadLine("* 1    Core 0 (Cortex-A8)   0x80001234 in main () at main.c:42").?;
    try std.testing.expectEqual(@as(u32, 1), t1.id);
    try std.testing.expect(t1.selected);

    const t2 = protocol.parseThreadLine("  2    PRU0                 0x00000100 in _start ()").?;
    try std.testing.expectEqual(@as(u32, 2), t2.id);
    try std.testing.expect(!t2.selected);
}

test "GDB multiline struct locals, initial stop refresh, info threads filtering, comment-safe virtual text, and live hover markers" {
    var st = CoreState{};
    st.session_paused = true; // Simulate pre-paused launch state before async breakpoint hit arrives
    var targets = TargetsState{};
    var session = SessionState{};
    var console = ConsoleState{};
    var svd_st = SvdState{};
    const b = StateBundle{ .st = &st, .targets = &targets, .session = &session, .console = &console, .svd_st = &svd_st };

    // 1. Real stop event while already `session_paused == true` still requests inspection refresh
    const stop_res = processDebuggerOutputLine(b, "(gdb) Temporary breakpoint 1, main () at src/app.c:12");
    try std.testing.expect(stop_res.location_changed);
    try std.testing.expect(console.pending_inspect_refresh);
    try std.testing.expectEqual(@as(u32, 12), st.current_line);

    // Clear refresh flag and verify `info threads` lines do NOT trigger false step stops
    console.pending_inspect_refresh = false;
    const th_res = processDebuggerOutputLine(b, "* 1    Thread 0x100 in main () at src/app.c:12");
    try std.testing.expect(!th_res.location_changed);
    try std.testing.expect(!console.pending_inspect_refresh);

    // 2. Multiline GDB `{ ... }` struct local accumulates cleanly into one VarItem
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_SEC_LOCALS__");
    _ = processDebuggerOutputLine(b, "cfg = {");
    _ = processDebuggerOutputLine(b, "  baud = 115200,");
    _ = processDebuggerOutputLine(b, "  parity = 0");
    _ = processDebuggerOutputLine(b, "}");
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_SEC_END__");
    try std.testing.expectEqual(@as(u8, 1), session.var_count);
    try std.testing.expectEqualStrings("cfg", session.vars[0].name.slice());
    try std.testing.expect(std.mem.indexOf(u8, session.vars[0].value.slice(), "baud = 115200") != null);
    try std.testing.expect(std.mem.indexOf(u8, session.vars[0].value.slice(), "parity = 0") != null);

    // 3. `codeOnlyPrefix` prevents matching variables inside `//` or `/* */` comments
    var vt_buf: [80]u8 = undefined;
    try std.testing.expect(formatLineDebugVirtualText(codeOnlyPrefix("    // cfg is described here"), &st, &session, false, &vt_buf) == null);
    const hit = formatLineDebugVirtualText(codeOnlyPrefix("    uart_init(&cfg); // configure UART"), &st, &session, false, &vt_buf).?;
    try std.testing.expect(std.mem.startsWith(u8, hit, "cfg = "));

    // 4. Live hover `__DBG_HV_TYPE=` / `__DBG_HV_VAL=` populates SessionState without spamming ConsoleState
    const lines_before = console.count;
    _ = processDebuggerOutputLine(b, "(gdb) __DBG_HV_TYPE=type = int *");
    const hv_res = processDebuggerOutputLine(b, "(gdb) __DBG_HV_VAL=0x20001000");
    try std.testing.expect(hv_res.hover_ready);
    try std.testing.expectEqualStrings("int *", session.hover_type.slice());
    try std.testing.expectEqualStrings("0x20001000", session.hover_val.slice());
    try std.testing.expectEqual(lines_before, console.count);
}

test "ConsoleState REPL history, draft preservation, Tab completion, and executeReplCommand" {
    // 1. History deduplication + Up/Down draft preservation
    var console = ConsoleState{};
    var input = protocol.FixedString(192){};

    console.pushHistory("bt");
    console.pushHistory("bt"); // consecutive duplicate suppressed
    console.pushHistory("p count");
    try std.testing.expectEqual(@as(u8, 2), console.history_count);

    input.set("reg");
    try std.testing.expect(console.browseHistoryUp(&input));
    try std.testing.expectEqualStrings("p count", input.slice());
    try std.testing.expect(console.browseHistoryUp(&input));
    try std.testing.expectEqualStrings("bt", input.slice());
    try std.testing.expect(!console.browseHistoryUp(&input));

    try std.testing.expect(console.browseHistoryDown(&input));
    try std.testing.expectEqualStrings("p count", input.slice());
    try std.testing.expect(console.browseHistoryDown(&input));
    try std.testing.expectEqualStrings("reg", input.slice());
    try std.testing.expect(!console.browseHistoryDown(&input));

    // 2. Tab completion for commands, variables, and `$reg` names
    var session = SessionState{};
    session.vars[0].name.set("counter");
    session.vars[0].value.set("42");
    session.var_count = 1;
    session.regs[0].name.set("pc");
    session.regs[0].value_str.set("0x08000100");
    session.reg_count = 1;

    input.set("backt");
    try std.testing.expect(completeReplInput(&input, &session, false));
    try std.testing.expectEqualStrings("backtrace", input.slice());

    input.set("p cou");
    try std.testing.expect(completeReplInput(&input, &session, false));
    try std.testing.expectEqualStrings("p counter", input.slice());

    input.set("p $p");
    try std.testing.expect(completeReplInput(&input, &session, false));
    try std.testing.expectEqualStrings("p $pc", input.slice());

    // 3. `shouldAutoPrintExpression` distinguishes verbs vs expressions
    try std.testing.expect(shouldAutoPrintExpression("counter", &session));
    try std.testing.expect(shouldAutoPrintExpression("*ptr", &session));
    try std.testing.expect(shouldAutoPrintExpression("$pc", &session));
    try std.testing.expect(shouldAutoPrintExpression("cfg.baud", &session));
    try std.testing.expect(!shouldAutoPrintExpression("bt", &session));
    try std.testing.expect(!shouldAutoPrintExpression("info registers", &session));

    // 4. `executeReplCommand`: `> ` echo, offline evaluation without polluting `st.watches`, and `clear`
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const TestHost = struct {
        arena: *std.heap.ArenaAllocator,
        fn frameAlloc(h: *anyopaque, size: usize, align_log2: u8) callconv(.c) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(h));
            const a: std.mem.Alignment = @enumFromInt(@min(align_log2, 4));
            return self.arena.allocator().rawAlloc(size, a, @returnAddress());
        }
        fn noopUseState(_: *anyopaque, _: sdk.abi.AbiSlice, _: usize, _: u8, _: u64, inited: *bool) callconv(.c) [*]u8 {
            inited.* = false;
            return @constCast(&[_]u8{0});
        }
        fn noopGetBuf(_: *anyopaque, _: *sdk.abi.BufferInfoV1) callconv(.c) bool {
            return false;
        }
        fn noopLineRange(_: *anyopaque, _: u32, _: u32) callconv(.c) sdk.abi.LineRangeV1 {
            return .{};
        }
        fn noopOffsetToLc(_: *anyopaque, _: u32, _: usize, _: *u32, _: *u32) callconv(.c) void {}
        fn noopReplace(_: *anyopaque, _: u32, _: usize, _: usize, _: sdk.abi.AbiSlice) callconv(.c) bool {
            return false;
        }
        fn noopCursor(_: *anyopaque, _: u32, _: usize, _: usize) callconv(.c) void {}
        fn noopRegCmd(_: *anyopaque, _: sdk.abi.AbiSlice, _: sdk.abi.AbiSlice, _: sdk.abi.AbiSlice, _: sdk.abi.AbiSlice) callconv(.c) bool {
            return true;
        }
        fn noopComp(_: *anyopaque, _: u32, _: usize, _: ?[*]const sdk.abi.CompletionItemV1, _: usize) callconv(.c) void {}
        fn noopWave(_: *anyopaque, _: sdk.abi.AbiSlice, _: bool) callconv(.c) void {}
        fn noopPdf(_: *anyopaque, _: sdk.abi.AbiSlice, _: sdk.abi.AbiSlice, _: bool) callconv(.c) void {}
        fn noopDiff(_: *anyopaque, _: sdk.abi.AbiSlice, _: sdk.abi.AbiSlice, _: bool, _: bool) callconv(.c) void {}
        fn noopOpen(_: *anyopaque, _: sdk.abi.AbiSlice) callconv(.c) bool {
            return false;
        }
        fn noopWsRoot(_: *anyopaque) callconv(.c) sdk.abi.AbiSlice {
            return sdk.abi.AbiSlice.fromZig(".");
        }
        fn noopSyncGit(_: *anyopaque, _: bool, _: bool) callconv(.c) void {}
        fn noopGetGit(_: *anyopaque, _: *sdk.abi.GitStatusSnapshotV1) callconv(.c) bool {
            return false;
        }
        fn noopGitAct(_: *anyopaque, _: sdk.abi.GitActionV1, _: sdk.abi.AbiSlice) callconv(.c) bool {
            return false;
        }
        fn noopTerm(_: *anyopaque, _: sdk.abi.AbiSlice) callconv(.c) void {}
        fn noopVoid(_: *anyopaque) callconv(.c) void {}
        fn noopMsg(_: *anyopaque, _: sdk.abi.AbiSlice) callconv(.c) void {}
        fn noopBpToggle(_: *anyopaque, _: sdk.abi.AbiSlice, _: u32) callconv(.c) bool {
            return false;
        }
        fn noopGetBps(_: *anyopaque, _: ?[*]sdk.abi.BreakpointV1, _: usize) callconv(.c) usize {
            return 0;
        }
        fn noopBpEn(_: *anyopaque, _: usize, _: bool) callconv(.c) void {}
        fn noopBpRm(_: *anyopaque, _: usize) callconv(.c) void {}
        fn noopDbgLoc(_: *anyopaque, _: bool, _: bool, _: sdk.abi.AbiSlice, _: u32, _: bool) callconv(.c) void {}
        fn noopOpenSpecial(_: *anyopaque, _: u8, _: bool) callconv(.c) void {}
        fn noopDbgVt(_: *anyopaque, _: sdk.abi.AbiSlice, _: ?[*]const sdk.abi.DebugVirtualTextV1, _: usize) callconv(.c) void {}
        fn noopDbgVars(_: *anyopaque, _: ?[*]const sdk.abi.DebugVarV1, _: usize) callconv(.c) void {}
        fn noopHoverGet(_: *anyopaque) callconv(.c) sdk.abi.AbiSlice {
            return .{};
        }
        fn noopHoverSet(_: *anyopaque, _: sdk.abi.AbiSlice, _: sdk.abi.AbiSlice, _: sdk.abi.AbiSlice) callconv(.c) void {}
    };
    const ui_vt = sdk.abi.PluginUiApiV1{
        .get_pass = undefined,
        .begin_column = undefined,
        .begin_row = undefined,
        .end_box = undefined,
        .begin_scroll_panel = undefined,
        .end_scroll_panel = undefined,
        .spacer = undefined,
        .divider = undefined,
        .push_id = undefined,
        .pop_id = undefined,
        .label = undefined,
        .button = undefined,
        .toolbar_icon_btn = undefined,
        .dropdown_select = undefined,
        .reserve_dropdown_overlay = undefined,
        .begin_dropdown_overlay = undefined,
        .end_dropdown_overlay = undefined,
        .collapsible_section = undefined,
        .collapsible_section_with_action = undefined,
        .tree_folder_node = undefined,
        .chip = undefined,
        .list_item = undefined,
        .list_item_ex = undefined,
        .text_field = undefined,
        .text_area = undefined,
        .markdown = undefined,
        .waveform_view = undefined,
        .pdf_view = undefined,
        .compute_virtual_range = undefined,
        .ring_gauge = undefined,
        .progress_bar = undefined,
    };
    const host_vt = sdk.abi.EditorHostApiV1{
        .frame_alloc = TestHost.frameAlloc,
        .use_state_raw = TestHost.noopUseState,
        .get_active_buffer = TestHost.noopGetBuf,
        .get_line_range = TestHost.noopLineRange,
        .offset_to_line_col = TestHost.noopOffsetToLc,
        .replace_buffer_range = TestHost.noopReplace,
        .set_cursor_and_scroll = TestHost.noopCursor,
        .register_command = TestHost.noopRegCmd,
        .set_completions = TestHost.noopComp,
        .open_waveform_preview = TestHost.noopWave,
        .open_pdf_preview = TestHost.noopPdf,
        .open_git_diff = TestHost.noopDiff,
        .open_file_path = TestHost.noopOpen,
        .get_workspace_root = TestHost.noopWsRoot,
        .sync_workspace_git = TestHost.noopSyncGit,
        .get_git_status = TestHost.noopGetGit,
        .git_action = TestHost.noopGitAct,
        .run_terminal_command = TestHost.noopTerm,
        .toggle_bottom_panel = TestHost.noopVoid,
        .set_status_notice = TestHost.noopMsg,
        .request_continuous_redraw = TestHost.noopVoid,
        .toggle_breakpoint = TestHost.noopBpToggle,
        .clear_breakpoints = TestHost.noopVoid,
        .get_breakpoints = TestHost.noopGetBps,
        .set_breakpoint_enabled = TestHost.noopBpEn,
        .remove_breakpoint_at = TestHost.noopBpRm,
        .set_debug_location = TestHost.noopDbgLoc,
        .open_special_buffer = TestHost.noopOpenSpecial,
        .set_debug_virtual_texts = TestHost.noopDbgVt,
        .ui = &ui_vt,
        .set_debug_vars = TestHost.noopDbgVars,
        .get_debug_hover_expr = TestHost.noopHoverGet,
        .set_debug_hover_result = TestHost.noopHoverSet,
    };
    var th = TestHost{ .arena = &arena };
    var pctx = sdk.PluginContext.init(&th, &host_vt);

    var st = CoreState{};
    var targets = TargetsState{};
    var svd_st = SvdState{};
    const b = StateBundle{ .st = &st, .targets = &targets, .session = &session, .console = &console, .svd_st = &svd_st };

    executeReplCommand(&pctx, b, "p counter");
    try std.testing.expectEqual(@as(u8, 0), st.watch_count);
    try std.testing.expectEqual(@as(u16, 2), console.count);
    try std.testing.expectEqualStrings("> p counter", console.lineAt(0));
    try std.testing.expectEqualStrings("$0 = 42 (counter)", console.lineAt(1));

    executeReplCommand(&pctx, b, "$pc");
    try std.testing.expectEqual(@as(u16, 4), console.count);
    try std.testing.expectEqualStrings("> $pc", console.lineAt(2));
    try std.testing.expectEqualStrings("$0 = 0x08000100 ($pc)", console.lineAt(3));

    executeReplCommand(&pctx, b, "clear");
    try std.testing.expectEqual(@as(u16, 0), console.count);
}
