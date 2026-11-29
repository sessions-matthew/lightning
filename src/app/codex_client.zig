//! OpenAI Codex App-Server JSON-RPC 2.0 Client (`src/app/codex_client.zig`).
//!
//! Communicates with `codex app-server --stdio` over non-blocking POSIX pipes (`O_NONBLOCK`)
//! using newline-delimited JSON-RPC 2.0:
//!   - Performs the `initialize` -> `initialized` handshake.
//!   - Queries `model/list` to populate available Codex models and supported reasoning efforts.
//!   - Lists and resumes threads via `thread/list`, `thread/resume`, and `thread/turns/list`
//!     (with offline fallback to `~/.codex/session_index.jsonl`).
//!   - Starts threads (`thread/start`) and turns (`turn/start`) mapping editor modes
//!     (`Plan` / `Fast` / `Auto`) to `approvalPolicy` + `sandboxPolicy`, and supports `localImage` inputs.
//!   - Streams live `item/reasoning/*`, `item/commandExecution/outputDelta`, `item/agentMessage/delta`,
//!     `item/completed`, `thread/tokenUsage/updated`, `turn/completed`, and interactive server requests
//!     (`item/tool/requestUserInput`, `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`).

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const ui = @import("ui");
const agy_client = @import("agy_client.zig");

const is_windows = (builtin.os.tag == .windows);
const is_ios = (builtin.os.tag == .ios);
const is_android = (builtin.os.tag == .linux) and (builtin.abi == .android or builtin.abi == .androideabi);
const is_wasm = builtin.cpu.arch.isWasm();
const is_posix_desktop = !is_windows and !is_ios and !is_android and !is_wasm;
const has_pipe_runtime = is_posix_desktop or is_ios;

const posix_c = if (has_pipe_runtime) struct {
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
} else struct {};

const desktop_fork_c = if (is_posix_desktop) struct {
    extern "c" fn fork() c_int;
    extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
    extern "c" fn chdir(path: [*:0]const u8) c_int;
    extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
    extern "c" fn kill(pid: c_int, sig: c_int) c_int;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
} else struct {};

const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;
const F_SETNOSIGPIPE: c_int = 73;
const O_NONBLOCK: c_int = if (builtin.os.tag == .linux) 0x0800 else 0x0004;
const O_WRONLY: c_int = 1;
const X_OK: c_int = 1;
const WNOHANG: c_int = 1;
const SIGTERM: c_int = 15;
const EINTR: c_int = 4;
const EAGAIN: c_int = if (builtin.os.tag == .linux) 11 else 35;

pub const ServerRequestKind = enum(u8) {
    none = 0,
    user_input = 1,
    command_approval = 2,
    file_approval = 3,
};

pub const CodexRuntime = struct {
    child_pid: c_int = -1,
    ios_vm_proc: ?*platform.linux_arm64_vm.GuestProcessHandle = null,
    stdin_fd: c_int = -1,
    stdout_fd: c_int = -1,
    mock_connected: bool = false,

    initialized: bool = false,
    init_sent: bool = false,
    thread_loaded: bool = false,
    local_user_prompt_pending: bool = false,

    want_models: bool = false,
    want_threads: bool = false,
    want_turn_start: bool = false,
    pending_resume_start_turn: bool = false,
    pending_load_conv_buf: [64]u8 = @splat(0),
    pending_load_conv_len: u8 = 0,

    next_rpc_id: u32 = 1,
    init_req_id: u32 = 0,
    models_req_id: u32 = 0,
    threads_req_id: u32 = 0,
    thread_start_req_id: u32 = 0,
    thread_resume_req_id: u32 = 0,
    turns_list_req_id: u32 = 0,
    turn_start_req_id: u32 = 0,
    interrupt_req_id: u32 = 0,

    active_turn_id_buf: [64]u8 = @splat(0),
    active_turn_id_len: u8 = 0,
    active_msg_item_id_buf: [64]u8 = @splat(0),
    active_msg_item_id_len: u8 = 0,
    active_msg_entry_idx: u16 = std.math.maxInt(u16),

    active_reasoning_item_id_buf: [64]u8 = @splat(0),
    active_reasoning_item_id_len: u8 = 0,
    active_reasoning_entry_idx: u16 = std.math.maxInt(u16),
    active_reasoning_start_ms: i64 = 0,
    last_reasoning_summary_idx: i64 = -1,

    active_cmd_item_id_buf: [64]u8 = @splat(0),
    active_cmd_item_id_len: u8 = 0,
    active_cmd_entry_idx: u16 = std.math.maxInt(u16),

    pending_server_req_kind: ServerRequestKind = .none,
    pending_server_req_id_buf: [64]u8 = @splat(0),
    pending_server_req_id_len: u8 = 0,
    pending_question_ids: [agy_client.MaxQuestionsPerStep][64]u8 = @splat(@splat(0)),
    pending_question_id_lens: [agy_client.MaxQuestionsPerStep]u8 = @splat(0),
    pending_option_labels: [agy_client.MaxQuestionsPerStep][agy_client.MaxOptionsPerQuestion][64]u8 = @splat(@splat(@splat(0))),
    pending_option_label_lens: [agy_client.MaxQuestionsPerStep][agy_client.MaxOptionsPerQuestion]u8 = @splat(@splat(0)),

    tx_buf: std.ArrayList(u8) = .empty,
    tx_sent: usize = 0,
    rx_buf: std.ArrayList(u8) = .empty,

    pub fn isAlive(self: *const CodexRuntime) bool {
        if (self.mock_connected) return true;
        if (comptime is_ios) {
            if (self.ios_vm_proc) |vp| {
                if (!vp.isAlive()) return false;
            }
        }
        return has_pipe_runtime and self.stdin_fd >= 0 and self.stdout_fd >= 0;
    }

    pub fn hasPendingWork(self: *const CodexRuntime) bool {
        if (!self.mock_connected and self.tx_sent < self.tx_buf.items.len) return true;
        return self.init_req_id != 0 or
            self.models_req_id != 0 or
            self.threads_req_id != 0 or
            self.thread_start_req_id != 0 or
            self.thread_resume_req_id != 0 or
            self.turns_list_req_id != 0 or
            self.turn_start_req_id != 0 or
            self.interrupt_req_id != 0;
    }

    pub fn resetRuntimeHandles(self: *CodexRuntime) void {
        if (comptime has_pipe_runtime) {
            if (self.stdin_fd >= 0) {
                _ = posix_c.close(self.stdin_fd);
                self.stdin_fd = -1;
            }
            if (self.stdout_fd >= 0) {
                _ = posix_c.close(self.stdout_fd);
                self.stdout_fd = -1;
            }
        } else {
            self.stdin_fd = -1;
            self.stdout_fd = -1;
        }
        if (comptime is_posix_desktop) {
            if (self.child_pid > 0) {
                _ = desktop_fork_c.kill(self.child_pid, SIGTERM);
                var status: c_int = 0;
                _ = desktop_fork_c.waitpid(self.child_pid, &status, WNOHANG);
                self.child_pid = -1;
            }
        } else {
            self.child_pid = -1;
        }
        if (self.ios_vm_proc) |vp| {
            vp.terminate();
            self.ios_vm_proc = null;
        }
        self.initialized = false;
        self.init_sent = false;
        self.thread_loaded = false;
        self.local_user_prompt_pending = false;
        self.want_models = false;
        self.want_threads = false;
        self.want_turn_start = false;
        self.pending_resume_start_turn = false;
        self.pending_load_conv_len = 0;
        self.init_req_id = 0;
        self.models_req_id = 0;
        self.threads_req_id = 0;
        self.thread_start_req_id = 0;
        self.thread_resume_req_id = 0;
        self.turns_list_req_id = 0;
        self.turn_start_req_id = 0;
        self.interrupt_req_id = 0;
        self.clearActiveTurnTracking();
        self.tx_buf = .empty;
        self.tx_sent = 0;
        self.rx_buf = .empty;
    }

    pub fn shutdown(self: *CodexRuntime) void {
        self.tx_buf.deinit(std.heap.c_allocator);
        self.rx_buf.deinit(std.heap.c_allocator);
        self.resetRuntimeHandles();
    }

    pub fn deinit(self: *CodexRuntime) void {
        self.shutdown();
    }

    pub fn clearActiveTurnTracking(self: *CodexRuntime) void {
        self.active_turn_id_len = 0;
        self.active_msg_item_id_len = 0;
        self.active_msg_entry_idx = std.math.maxInt(u16);
        self.active_reasoning_item_id_len = 0;
        self.active_reasoning_entry_idx = std.math.maxInt(u16);
        self.active_reasoning_start_ms = 0;
        self.last_reasoning_summary_idx = -1;
        self.active_cmd_item_id_len = 0;
        self.active_cmd_entry_idx = std.math.maxInt(u16);
        self.pending_server_req_kind = .none;
        self.pending_server_req_id_len = 0;
        self.local_user_prompt_pending = false;
    }

    pub fn attachTestPipes(self: *CodexRuntime, stdin_write_fd: c_int, stdout_read_fd: c_int) void {
        self.shutdown();
        self.stdin_fd = stdin_write_fd;
        self.stdout_fd = stdout_read_fd;
        if (comptime has_pipe_runtime) {
            if (stdin_write_fd >= 0) setNonBlocking(stdin_write_fd);
            if (stdout_read_fd >= 0) setNonBlocking(stdout_read_fd);
        }
    }

    pub fn ensureConnected(self: *CodexRuntime, session: *agy_client.AgySession) bool {
        if (self.isAlive()) {
            if (!self.init_sent) {
                self.init_req_id = self.enqueueInitializeRequest();
                self.init_sent = (self.init_req_id != 0);
            }
            return self.init_sent;
        }
        if (comptime (!has_pipe_runtime or builtin.is_test)) {
            return false;
        }

        const now_ms: i64 = @intCast(platform.profiler.nowNs() / std.time.ns_per_ms);
        if (session.last_connect_attempt_ms != 0 and (now_ms - session.last_connect_attempt_ms) < 4000) {
            return false;
        }
        session.last_connect_attempt_ms = now_ms;

        if (!self.spawnServer(session.syncedWorkspaceRoot())) {
            session.setStatus(if (comptime is_ios) "Codex CLI not installed" else "Codex CLI not found");
            return false;
        }

        session.setStatus("Starting Codex...");
        self.init_req_id = self.enqueueInitializeRequest();
        self.init_sent = (self.init_req_id != 0);
        return self.init_sent;
    }

    pub fn ensureModelsLoaded(self: *CodexRuntime, session: *agy_client.AgySession) void {
        if (session.models_fetched or session.models_attempted) return;
        if (!self.ensureConnected(session)) return;
        session.models_attempted = true;
        if (self.initialized) {
            self.models_req_id = self.enqueueRequest("model/list", "{}");
        } else {
            self.want_models = true;
        }
    }

    pub fn ensureConversationsLoaded(self: *CodexRuntime, session: *agy_client.AgySession) void {
        if (session.conversations_fetched or session.conversations_attempted) return;
        session.conversations_attempted = true;
        if (!self.ensureConnected(session)) {
            _ = loadCodexOfflineConversations(session);
            return;
        }
        if (self.initialized) {
            self.threads_req_id = self.enqueueRequest("thread/list", "{\"limit\":48}");
        } else {
            self.want_threads = true;
        }
    }

    pub fn refreshConversations(self: *CodexRuntime, session: *agy_client.AgySession) void {
        session.conversations_fetched = false;
        session.conversations_attempted = false;
        session.conversation_count = 0;
        session.last_connect_attempt_ms = 0;
        session.conversations_attempted = true;
        if (!self.ensureConnected(session)) {
            _ = loadCodexOfflineConversations(session);
            return;
        }
        if (self.initialized) {
            self.threads_req_id = self.enqueueRequest("thread/list", "{\"limit\":48}");
        } else {
            self.want_threads = true;
        }
    }

    pub fn resetConversation(self: *CodexRuntime, session: *agy_client.AgySession) void {
        self.thread_loaded = false;
        self.want_turn_start = false;
        self.pending_resume_start_turn = false;
        self.pending_load_conv_len = 0;
        self.thread_start_req_id = 0;
        self.thread_resume_req_id = 0;
        self.turns_list_req_id = 0;
        self.turn_start_req_id = 0;
        self.clearActiveTurnTracking();
        session.setStatus(if (self.initialized) "Connected · Codex" else "Idle · Codex");
    }

    pub fn interruptTurn(self: *CodexRuntime, session: *agy_client.AgySession) void {
        if (self.initialized and session.conv_id_len > 0 and self.active_turn_id_len > 0) {
            var buf: [256]u8 = undefined;
            const turn_id = self.active_turn_id_buf[0..@min(@as(usize, self.active_turn_id_len), self.active_turn_id_buf.len)];
            if (std.fmt.bufPrint(&buf, "{{\"threadId\":\"{s}\",\"turnId\":\"{s}\"}}", .{ session.conversationId(), turn_id })) |params| {
                self.interrupt_req_id = self.enqueueRequest("turn/interrupt", params);
            } else |_| {}
        }
        self.want_turn_start = false;
        self.pending_resume_start_turn = false;
        self.clearActiveTurnTracking();
    }

    pub fn loadConversation(self: *CodexRuntime, session: *agy_client.AgySession, thread_id: []const u8) bool {
        self.thread_loaded = false;
        self.want_turn_start = false;
        self.pending_resume_start_turn = false;
        self.clearActiveTurnTracking();

        if (!self.ensureConnected(session)) {
            return false;
        }
        if (!self.initialized) {
            const n = @min(thread_id.len, self.pending_load_conv_buf.len);
            @memcpy(self.pending_load_conv_buf[0..n], thread_id[0..n]);
            self.pending_load_conv_len = @intCast(n);
            return true;
        }
        return self.sendLoadThreadRpcs(thread_id);
    }

    fn sendLoadThreadRpcs(self: *CodexRuntime, thread_id: []const u8) bool {
        var resume_buf: [192]u8 = undefined;
        const resume_params = std.fmt.bufPrint(
            &resume_buf,
            "{{\"threadId\":\"{s}\",\"excludeTurns\":true}}",
            .{thread_id},
        ) catch return false;
        self.pending_resume_start_turn = false;
        self.thread_resume_req_id = self.enqueueRequest("thread/resume", resume_params);

        var turns_buf: [256]u8 = undefined;
        const turns_params = std.fmt.bufPrint(
            &turns_buf,
            "{{\"threadId\":\"{s}\",\"limit\":100,\"sortDirection\":\"desc\",\"itemsView\":\"full\"}}",
            .{thread_id},
        ) catch return false;
        self.turns_list_req_id = self.enqueueRequest("thread/turns/list", turns_params);
        return self.turns_list_req_id != 0;
    }

    pub fn sendUserPrompt(self: *CodexRuntime, session: *agy_client.AgySession, content: []const u8) bool {
        const trimmed = std.mem.trim(u8, content, " \t\r\n");
        const att_count = @min(@as(usize, session.pending_attachment_count), session.pending_attachments.len);
        if (trimmed.len == 0 and att_count == 0) return false;
        if (trimmed.len > 0) {
            session.recordPromptHistory(trimmed);
        }

        if (!self.ensureConnected(session)) {
            session.pushChatEntry(.error_banner, "Could not start Codex app-server (`codex` CLI not found in PATH).", "");
            session.scroll_to_bottom_frames = 2;
            session.ui_generation +%= 1;
            return false;
        }

        const q_text = if (trimmed.len > 0) trimmed else " ";
        const q_len = @min(q_text.len, session.queued_prompt_buf.len);
        @memcpy(session.queued_prompt_buf[0..q_len], q_text[0..q_len]);
        session.queued_prompt_len = q_len;

        session.queued_attachment_count = @intCast(att_count);
        var media_pos: usize = 0;
        for (session.pending_attachments[0..att_count], 0..) |att, i| {
            session.queued_attachments[i] = att;
            const p = att.path();
            if (p.len > 0) {
                if (media_pos > 0) agy_client.appendFixedSlice(&session.last_sent_media_buf, &media_pos, "\n");
                agy_client.appendFixedSlice(&session.last_sent_media_buf, &media_pos, p);
            }
        }
        session.last_sent_media_len = @intCast(media_pos);
        session.pending_attachment_count = 0;

        session.is_running_turn = true;
        session.seen_running_status = false;
        session.last_trajectory_hash = 0;
        session.unchanged_polls = 0;
        session.ui_generation +%= 1;
        session.scroll_to_bottom_frames = 3;
        session.active_tool_len = 0;
        session.active_poll_frames = 180;
        session.setStatus("Thinking...");
        self.local_user_prompt_pending = true;

        if (session.conv_id_len == 0) {
            session.transcript_len = 0;
            session.entry_count = 0;
            session.thinking_toggle = @splat(0);
        }
        session.pushChatEntry(.user_prompt, trimmed, session.last_sent_media_buf[0..media_pos]);

        if (!self.initialized) {
            self.want_turn_start = true;
            return true;
        }
        if (session.conv_id_len == 0) {
            return self.sendThreadStartRpc(session);
        }
        if (!self.thread_loaded) {
            return self.sendThreadResumeForTurnRpc(session.conversationId());
        }
        return self.sendTurnStartRpc(session);
    }

    pub fn submitQuestionResponse(self: *CodexRuntime, session: *agy_client.AgySession, skip_all: bool) bool {
        if (!session.pending_question.active or self.pending_server_req_kind == .none or self.pending_server_req_id_len == 0) {
            return false;
        }
        if (!self.ensureConnected(session)) return false;

        if (skip_all) {
            for (session.pending_question.questionSliceMut()) |*q| {
                q.selected_mask = 0;
                q.use_write_in = false;
                q.write_in.clear();
                q.skipped = true;
            }
        }

        const alloc = std.heap.c_allocator;
        var out = std.ArrayList(u8).empty;
        defer out.deinit(alloc);

        const req_id_raw = self.pending_server_req_id_buf[0..self.pending_server_req_id_len];
        switch (self.pending_server_req_kind) {
            .user_input => self.buildUserInputJsonRpcResponse(session, req_id_raw, skip_all, &out, alloc) catch return false,
            .command_approval, .file_approval => self.buildApprovalJsonRpcResponse(session, req_id_raw, skip_all, &out, alloc) catch return false,
            .none => return false,
        }

        self.enqueueRawJsonLine(out.items) catch return false;

        session.pending_question.active = false;
        session.pending_question.submitted = true;
        session.is_running_turn = true;
        session.ui_generation +%= 1;
        session.scroll_to_bottom_frames = 3;
        session.active_tool_len = 0;
        session.active_poll_frames = 180;
        session.setStatus("Thinking...");
        self.pending_server_req_kind = .none;
        self.pending_server_req_id_len = 0;
        return true;
    }

    pub fn poll(self: *CodexRuntime, session: *agy_client.AgySession, now_ms: i64) bool {
        var any_changed = false;

        // 1. Flush pending outbound JSONL bytes when connected to real pipes
        if (comptime has_pipe_runtime) {
            if (self.stdin_fd >= 0 and self.tx_sent < self.tx_buf.items.len) {
                while (self.tx_sent < self.tx_buf.items.len) {
                    const rem = self.tx_buf.items[self.tx_sent..];
                    const n = posix_c.write(self.stdin_fd, rem.ptr, rem.len);
                    if (n > 0) {
                        self.tx_sent += @intCast(n);
                    } else if (n < 0) {
                        const err = std.c._errno().*;
                        if (err == EINTR) continue;
                        if (err == EAGAIN) break;
                        self.handleDisconnect(session);
                        return true;
                    } else {
                        break;
                    }
                }
                if (self.tx_sent >= self.tx_buf.items.len) {
                    self.tx_buf.clearRetainingCapacity();
                    self.tx_sent = 0;
                }
            }

            // 2. Drain non-blocking stdout JSONL bytes
            if (self.stdout_fd >= 0) {
                var temp: [16384]u8 = undefined;
                var loops: usize = 0;
                while (loops < 64) : (loops += 1) {
                    const n = posix_c.read(self.stdout_fd, &temp, temp.len);
                    if (n > 0) {
                        const un: usize = @intCast(n);
                        self.rx_buf.appendSlice(std.heap.c_allocator, temp[0..un]) catch break;
                    } else if (n == 0) {
                        if (self.processCompleteLines(session, now_ms)) {
                            any_changed = true;
                        }
                        self.handleDisconnect(session);
                        return true;
                    } else {
                        const err = std.c._errno().*;
                        if (err == EINTR) continue;
                        if (err == EAGAIN) break;
                        self.handleDisconnect(session);
                        return true;
                    }
                }
            }
        }

        if (self.processCompleteLines(session, now_ms)) {
            any_changed = true;
        }
        return any_changed;
    }

    /// Feeds raw stdout JSONL bytes directly (used by unit tests for partial-line chunk streaming).
    pub fn feedStdoutBytes(self: *CodexRuntime, session: *agy_client.AgySession, data: []const u8, now_ms: i64) bool {
        if (data.len == 0) return false;
        self.rx_buf.appendSlice(std.heap.c_allocator, data) catch return false;
        return self.processCompleteLines(session, now_ms);
    }

    fn handleDisconnect(self: *CodexRuntime, session: *agy_client.AgySession) void {
        const was_running = session.is_running_turn;
        self.shutdown();
        session.is_running_turn = false;
        session.loading_conversation = false;
        session.active_tool_len = 0;
        if (was_running) {
            session.pushChatEntry(.error_banner, "Codex app-server disconnected unexpectedly.", "");
        }
        session.setStatus("Codex disconnected");
        session.ui_generation +%= 1;
    }

    fn processCompleteLines(self: *CodexRuntime, session: *agy_client.AgySession, now_ms: i64) bool {
        var any_changed = false;
        var consumed: usize = 0;
        while (consumed < self.rx_buf.items.len) {
            const nl_rel = std.mem.indexOfScalarPos(u8, self.rx_buf.items, consumed, '\n') orelse break;
            const raw_line = std.mem.trim(u8, self.rx_buf.items[consumed..nl_rel], " \t\r");
            consumed = nl_rel + 1;
            if (raw_line.len == 0) continue;
            if (self.handleIncomingJsonLine(session, raw_line, now_ms)) {
                any_changed = true;
            }
        }
        if (consumed > 0) {
            const rem = self.rx_buf.items.len - consumed;
            if (rem > 0) {
                std.mem.copyForwards(u8, self.rx_buf.items[0..rem], self.rx_buf.items[consumed..]);
            }
            self.rx_buf.items.len = rem;
        }
        return any_changed;
    }

    // ========================================================================
    // Outbound JSON-RPC 2.0 Builders
    // ========================================================================

    fn allocReqId(self: *CodexRuntime) u32 {
        const id = self.next_rpc_id;
        self.next_rpc_id +%= 1;
        if (self.next_rpc_id == 0) self.next_rpc_id = 1;
        return id;
    }

    fn enqueueRawJsonLine(self: *CodexRuntime, line: []const u8) !void {
        const alloc = std.heap.c_allocator;
        try self.tx_buf.appendSlice(alloc, line);
        if (line.len == 0 or line[line.len - 1] != '\n') {
            try self.tx_buf.append(alloc, '\n');
        }
    }

    fn enqueueRequest(self: *CodexRuntime, method: []const u8, params_json: []const u8) u32 {
        const id = self.allocReqId();
        const alloc = std.heap.c_allocator;
        var msg = std.ArrayList(u8).empty;
        defer msg.deinit(alloc);

        var hdr_buf: [160]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":", .{ id, method }) catch return 0;
        msg.appendSlice(alloc, hdr) catch return 0;
        msg.appendSlice(alloc, params_json) catch return 0;
        msg.appendSlice(alloc, "}\n") catch return 0;

        self.tx_buf.appendSlice(alloc, msg.items) catch return 0;
        return id;
    }

    fn enqueueNotification(self: *CodexRuntime, method: []const u8) void {
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\"}}\n", .{method}) catch return;
        self.tx_buf.appendSlice(std.heap.c_allocator, msg) catch {};
    }

    fn enqueueInitializeRequest(self: *CodexRuntime) u32 {
        return self.enqueueRequest(
            "initialize",
            "{\"clientInfo\":{\"name\":\"lightning-editor\",\"title\":\"Lightning Editor\",\"version\":\"0.1.0\"},\"capabilities\":{\"experimentalApi\":true,\"requestAttestation\":false}}",
        );
    }

    fn modeToApprovalPolicy(mode: agy_client.AgyMode) []const u8 {
        return switch (mode) {
            .plan => "on-request",
            .accept_edits, .auto => "never",
        };
    }

    fn modeToSandboxMode(mode: agy_client.AgyMode) []const u8 {
        return switch (mode) {
            .plan => "read-only",
            .accept_edits => "workspace-write",
            .auto => "danger-full-access",
        };
    }

    fn sendThreadStartRpc(self: *CodexRuntime, session: *const agy_client.AgySession) bool {
        const alloc = std.heap.c_allocator;
        var params = std.ArrayList(u8).empty;
        defer params.deinit(alloc);

        params.appendSlice(alloc, "{\"model\":\"") catch return false;
        agy_client.appendJsonEscaped(&params, alloc, session.activeModelEnum()) catch return false;
        params.appendSlice(alloc, "\",\"approvalPolicy\":\"") catch return false;
        params.appendSlice(alloc, modeToApprovalPolicy(session.mode)) catch return false;
        params.appendSlice(alloc, "\",\"sandbox\":\"") catch return false;
        params.appendSlice(alloc, modeToSandboxMode(session.mode)) catch return false;
        params.append(alloc, '"') catch return false;

        const cwd = effectiveWorkspaceCwd(session);
        if (cwd.len > 0) {
            params.appendSlice(alloc, ",\"cwd\":\"") catch return false;
            agy_client.appendJsonEscaped(&params, alloc, cwd) catch return false;
            params.append(alloc, '"') catch return false;
        }
        params.append(alloc, '}') catch return false;

        self.thread_start_req_id = self.enqueueRequest("thread/start", params.items);
        return self.thread_start_req_id != 0;
    }

    fn sendThreadResumeForTurnRpc(self: *CodexRuntime, thread_id: []const u8) bool {
        var buf: [192]u8 = undefined;
        const params = std.fmt.bufPrint(&buf, "{{\"threadId\":\"{s}\",\"excludeTurns\":true}}", .{thread_id}) catch return false;
        self.pending_resume_start_turn = true;
        self.thread_resume_req_id = self.enqueueRequest("thread/resume", params);
        return self.thread_resume_req_id != 0;
    }

    pub fn buildTurnStartParamsPayload(
        session: *const agy_client.AgySession,
        msg: []const u8,
        attachments: []const agy_client.ImageAttachment,
        out: *std.ArrayList(u8),
        alloc: std.mem.Allocator,
    ) !void {
        try out.appendSlice(alloc, "{\"threadId\":\"");
        try agy_client.appendJsonEscaped(out, alloc, session.conversationId());
        try out.appendSlice(alloc, "\",\"input\":[");

        var wrote_input = false;
        const trimmed = std.mem.trim(u8, msg, " \t\r\n");
        if (trimmed.len > 0 or attachments.len == 0) {
            try out.appendSlice(alloc, "{\"type\":\"text\",\"text\":\"");
            try agy_client.appendJsonEscaped(out, alloc, msg);
            try out.appendSlice(alloc, "\",\"text_elements\":[]}");
            wrote_input = true;
        }

        for (attachments) |*att| {
            const p = att.path();
            if (p.len == 0) continue;
            if (wrote_input) try out.append(alloc, ',');
            try out.appendSlice(alloc, "{\"type\":\"localImage\",\"path\":\"");
            try agy_client.appendJsonEscaped(out, alloc, p);
            try out.appendSlice(alloc, "\"}");
            wrote_input = true;
        }

        try out.appendSlice(alloc, "],\"model\":\"");
        try agy_client.appendJsonEscaped(out, alloc, session.activeModelEnum());
        try out.appendSlice(alloc, "\",\"effort\":\"");
        try out.appendSlice(alloc, session.effort.label());
        try out.appendSlice(alloc, "\",\"approvalPolicy\":\"");
        try out.appendSlice(alloc, modeToApprovalPolicy(session.mode));
        try out.append(alloc, '"');

        const cwd = effectiveWorkspaceCwd(session);
        if (cwd.len > 0) {
            try out.appendSlice(alloc, ",\"cwd\":\"");
            try agy_client.appendJsonEscaped(out, alloc, cwd);
            try out.append(alloc, '"');
        }

        switch (session.mode) {
            .plan => {
                try out.appendSlice(alloc, ",\"sandboxPolicy\":{\"type\":\"readOnly\",\"networkAccess\":true}");
            },
            .accept_edits => {
                try out.appendSlice(alloc, ",\"sandboxPolicy\":{\"type\":\"workspaceWrite\",\"writableRoots\":[");
                if (cwd.len > 0) {
                    try out.append(alloc, '"');
                    try agy_client.appendJsonEscaped(out, alloc, cwd);
                    try out.append(alloc, '"');
                }
                try out.appendSlice(alloc, "],\"networkAccess\":true,\"excludeTmpdirEnvVar\":false,\"excludeSlashTmp\":false}");
            },
            .auto => {
                try out.appendSlice(alloc, ",\"sandboxPolicy\":{\"type\":\"dangerFullAccess\"}");
            },
        }
        try out.append(alloc, '}');
    }

    fn sendTurnStartRpc(self: *CodexRuntime, session: *agy_client.AgySession) bool {
        const q_att_count = @min(@as(usize, session.queued_attachment_count), session.queued_attachments.len);
        if ((session.queued_prompt_len == 0 and q_att_count == 0) or session.conv_id_len == 0) return false;
        const msg = session.queued_prompt_buf[0..session.queued_prompt_len];

        const alloc = std.heap.c_allocator;
        var params = std.ArrayList(u8).empty;
        defer params.deinit(alloc);
        buildTurnStartParamsPayload(
            session,
            msg,
            session.queued_attachments[0..q_att_count],
            &params,
            alloc,
        ) catch return false;

        session.queued_prompt_len = 0;
        session.queued_attachment_count = 0;
        self.turn_start_req_id = self.enqueueRequest("turn/start", params.items);
        return self.turn_start_req_id != 0;
    }

    pub fn buildUserInputJsonRpcResponse(
        self: *const CodexRuntime,
        session: *const agy_client.AgySession,
        req_id_raw: []const u8,
        skip_all: bool,
        out: *std.ArrayList(u8),
        alloc: std.mem.Allocator,
    ) !void {
        try out.appendSlice(alloc, "{\"jsonrpc\":\"2.0\",\"id\":");
        try out.appendSlice(alloc, req_id_raw);
        try out.appendSlice(alloc, ",\"result\":{\"answers\":{");

        const q_slice = session.pending_question.questionSlice();
        for (q_slice, 0..) |*q, q_idx| {
            if (q_idx > 0) try out.append(alloc, ',');
            const qid_len = @min(@as(usize, self.pending_question_id_lens[q_idx]), self.pending_question_ids[q_idx].len);
            const qid = if (qid_len > 0) self.pending_question_ids[q_idx][0..qid_len] else q.question();
            try out.append(alloc, '"');
            try agy_client.appendJsonEscaped(out, alloc, qid);
            try out.appendSlice(alloc, "\":{\"answers\":[");

            var wrote_ans = false;
            if (!skip_all and !q.skipped) {
                const write_in_trimmed = q.write_in.trim(" \t\r\n");
                const prefer_write_in = (!q.is_multi_select and q.use_write_in and write_in_trimmed.len > 0);
                if (!prefer_write_in) {
                    for (q.optionSlice(), 0..) |*opt, opt_i| {
                        if (q.isOptionSelected(opt_i)) {
                            const lbl_len = @min(@as(usize, self.pending_option_label_lens[q_idx][opt_i]), self.pending_option_labels[q_idx][opt_i].len);
                            const ans_txt = if (lbl_len > 0)
                                self.pending_option_labels[q_idx][opt_i][0..lbl_len]
                            else
                                opt.text();
                            if (wrote_ans) try out.append(alloc, ',');
                            try out.append(alloc, '"');
                            try agy_client.appendJsonEscaped(out, alloc, ans_txt);
                            try out.append(alloc, '"');
                            wrote_ans = true;
                        }
                    }
                }
                if (write_in_trimmed.len > 0 and (q.use_write_in or q.is_multi_select or !wrote_ans)) {
                    if (wrote_ans) try out.append(alloc, ',');
                    try out.append(alloc, '"');
                    try agy_client.appendJsonEscaped(out, alloc, write_in_trimmed);
                    try out.append(alloc, '"');
                    wrote_ans = true;
                }
            }
            try out.appendSlice(alloc, "]}");
        }
        try out.appendSlice(alloc, "}}}\n");
    }

    fn buildApprovalJsonRpcResponse(
        self: *const CodexRuntime,
        session: *const agy_client.AgySession,
        req_id_raw: []const u8,
        skip_all: bool,
        out: *std.ArrayList(u8),
        alloc: std.mem.Allocator,
    ) !void {
        _ = self;
        var decision: []const u8 = "decline";
        if (!skip_all and session.pending_question.question_count > 0) {
            const q0 = &session.pending_question.questions[0];
            if (q0.isOptionSelected(0)) {
                decision = "accept";
            } else if (q0.isOptionSelected(1)) {
                decision = "acceptForSession";
            } else if (q0.isOptionSelected(2)) {
                decision = "decline";
            } else {
                const wi = q0.write_in.trim(" \t\r\n");
                if (wi.len > 0 and (wi[0] == 'y' or wi[0] == 'Y' or wi[0] == 'a' or wi[0] == 'A')) {
                    decision = "accept";
                }
            }
        }
        try out.appendSlice(alloc, "{\"jsonrpc\":\"2.0\",\"id\":");
        try out.appendSlice(alloc, req_id_raw);
        try out.appendSlice(alloc, ",\"result\":{\"decision\":\"");
        try out.appendSlice(alloc, decision);
        try out.appendSlice(alloc, "\"}}\n");
    }

    // ========================================================================
    // Inbound JSON-RPC 2.0 Message Dispatch
    // ========================================================================

    fn handleIncomingJsonLine(self: *CodexRuntime, session: *agy_client.AgySession, line: []const u8, now_ms: i64) bool {
        var parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, line, .{}) catch return false;
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const root = parsed.value.object;

        const method_opt = agy_client.getJsonString(root, "method");
        const id_val_opt = root.get("id");

        // 1. Server-initiated JSON-RPC request (`method` + `id`)
        if (method_opt) |method| {
            if (id_val_opt) |id_val| {
                const params_obj = getJsonObject(root, "params");
                return self.handleServerRequest(session, method, id_val, params_obj);
            }
            // 2. Server notification (`method` without `id`)
            const params_obj = getJsonObject(root, "params") orelse return false;
            return self.handleNotification(session, method, params_obj, now_ms);
        }

        // 3. Response to a client request (`id` + `result`/`error`)
        if (id_val_opt) |id_val| {
            const req_id: u32 = switch (id_val) {
                .integer => |n| if (n > 0 and n <= std.math.maxInt(u32)) @intCast(n) else 0,
                else => 0,
            };
            if (req_id == 0) return false;
            return self.handleRpcResponse(session, req_id, root);
        }

        return false;
    }

    fn handleRpcResponse(
        self: *CodexRuntime,
        session: *agy_client.AgySession,
        req_id: u32,
        root: std.json.ObjectMap,
    ) bool {
        if (root.get("error")) |err_val| {
            var err_msg: []const u8 = "Codex RPC error";
            if (err_val == .object) {
                if (agy_client.getJsonString(err_val.object, "message")) |m| {
                    err_msg = m;
                }
            }
            self.clearMatchingReqId(req_id);
            if (req_id == self.turn_start_req_id or req_id == self.thread_start_req_id or req_id == self.turns_list_req_id) {
                session.is_running_turn = false;
                session.loading_conversation = false;
                session.pushChatEntry(.error_banner, err_msg, "");
                session.setStatus(err_msg);
            } else if (req_id == self.models_req_id) {
                session.models_attempted = false;
            } else if (req_id == self.threads_req_id) {
                session.conversations_attempted = false;
            }
            session.ui_generation +%= 1;
            return true;
        }

        const result_obj = getJsonObject(root, "result") orelse {
            self.clearMatchingReqId(req_id);
            return false;
        };

        if (req_id == self.init_req_id) {
            self.init_req_id = 0;
            self.initialized = true;
            self.enqueueNotification("initialized");
            if (!session.is_running_turn) {
                session.setStatus("Connected · Codex");
            }

            if (self.want_models) {
                self.want_models = false;
                self.models_req_id = self.enqueueRequest("model/list", "{}");
            }
            if (self.want_threads) {
                self.want_threads = false;
                self.threads_req_id = self.enqueueRequest("thread/list", "{\"limit\":48}");
            }
            if (self.pending_load_conv_len > 0) {
                const cid = self.pending_load_conv_buf[0..self.pending_load_conv_len];
                _ = self.sendLoadThreadRpcs(cid);
                self.pending_load_conv_len = 0;
            }
            if (self.want_turn_start) {
                self.want_turn_start = false;
                if (session.conv_id_len == 0) {
                    _ = self.sendThreadStartRpc(session);
                } else if (!self.thread_loaded) {
                    _ = self.sendThreadResumeForTurnRpc(session.conversationId());
                } else {
                    _ = self.sendTurnStartRpc(session);
                }
            }
            session.ui_generation +%= 1;
            return true;
        }

        if (req_id == self.models_req_id) {
            self.models_req_id = 0;
            parseModelListResult(session, result_obj);
            if (!session.conversations_fetched and !session.conversations_attempted) {
                session.conversations_attempted = true;
                self.threads_req_id = self.enqueueRequest("thread/list", "{\"limit\":48}");
            }
            session.ui_generation +%= 1;
            return true;
        }

        if (req_id == self.threads_req_id) {
            self.threads_req_id = 0;
            _ = parseThreadListResult(session, result_obj);
            session.ui_generation +%= 1;
            return true;
        }

        if (req_id == self.thread_start_req_id) {
            self.thread_start_req_id = 0;
            if (getJsonObject(result_obj, "thread")) |t_obj| {
                if (agy_client.getJsonString(t_obj, "id")) |tid| {
                    if (tid.len > 0 and tid.len < session.conv_id_buf.len) {
                        @memcpy(session.conv_id_buf[0..tid.len], tid);
                        session.conv_id_buf[tid.len] = 0;
                        session.conv_id_len = @intCast(tid.len);
                        self.thread_loaded = true;
                        session.conversations_fetched = false;
                        if (session.queued_prompt_len > 0 or session.queued_attachment_count > 0) {
                            _ = self.sendTurnStartRpc(session);
                        }
                        session.ui_generation +%= 1;
                        return true;
                    }
                }
            }
            session.is_running_turn = false;
            session.setStatus("Failed to start Codex thread");
            session.ui_generation +%= 1;
            return true;
        }

        if (req_id == self.thread_resume_req_id) {
            self.thread_resume_req_id = 0;
            self.thread_loaded = true;
            if (getJsonObject(result_obj, "thread")) |t_obj| {
                if (agy_client.getJsonString(t_obj, "name")) |t_name| {
                    if (t_name.len > 0) session.setActiveTitle(t_name);
                } else if (agy_client.getJsonString(t_obj, "preview")) |prev| {
                    if (session.active_title_len == 0 and prev.len > 0) {
                        session.setActiveTitle(firstLineTrimmed(prev));
                    }
                }
            }
            if (self.pending_resume_start_turn) {
                self.pending_resume_start_turn = false;
                _ = self.sendTurnStartRpc(session);
            }
            session.ui_generation +%= 1;
            return true;
        }

        if (req_id == self.turns_list_req_id) {
            self.turns_list_req_id = 0;
            self.hydrateTurnsListResult(session, result_obj);
            return true;
        }

        if (req_id == self.turn_start_req_id) {
            self.turn_start_req_id = 0;
            if (getJsonObject(result_obj, "turn")) |turn_obj| {
                if (agy_client.getJsonString(turn_obj, "id")) |turn_id| {
                    self.setActiveTurnId(turn_id);
                }
            }
            return true;
        }

        if (req_id == self.interrupt_req_id) {
            self.interrupt_req_id = 0;
            return true;
        }

        return false;
    }

    fn clearMatchingReqId(self: *CodexRuntime, req_id: u32) void {
        if (self.init_req_id == req_id) self.init_req_id = 0;
        if (self.models_req_id == req_id) self.models_req_id = 0;
        if (self.threads_req_id == req_id) self.threads_req_id = 0;
        if (self.thread_start_req_id == req_id) self.thread_start_req_id = 0;
        if (self.thread_resume_req_id == req_id) self.thread_resume_req_id = 0;
        if (self.turns_list_req_id == req_id) self.turns_list_req_id = 0;
        if (self.turn_start_req_id == req_id) self.turn_start_req_id = 0;
        if (self.interrupt_req_id == req_id) self.interrupt_req_id = 0;
    }

    fn handleServerRequest(
        self: *CodexRuntime,
        session: *agy_client.AgySession,
        method: []const u8,
        id_val: std.json.Value,
        params_opt: ?std.json.ObjectMap,
    ) bool {
        var req_id_buf: [64]u8 = undefined;
        const req_id_raw = formatJsonIdToken(id_val, &req_id_buf) orelse return false;

        if (std.mem.eql(u8, method, "item/tool/requestUserInput")) {
            const params = params_opt orelse return false;
            const q_arr = getJsonArray(params, "questions") orelse return false;

            var group = agy_client.PendingQuestionGroup{
                .active = true,
                .submitted = false,
                .step_index = 0,
            };
            group.setTrajectoryId(session.conversationId());
            self.pending_question_id_lens = @splat(0);
            self.pending_option_label_lens = @splat(@splat(0));

            for (q_arr) |q_val| {
                if (group.question_count >= agy_client.MaxQuestionsPerStep) break;
                if (q_val != .object) continue;
                const q_obj = q_val.object;
                const q_text = agy_client.getJsonString(q_obj, "question") orelse continue;
                const q_id = agy_client.getJsonString(q_obj, "id") orelse "";
                const q_idx = group.question_count;

                const qid_n = @min(q_id.len, self.pending_question_ids[q_idx].len);
                @memcpy(self.pending_question_ids[q_idx][0..qid_n], q_id[0..qid_n]);
                self.pending_question_id_lens[q_idx] = @intCast(qid_n);

                var item = &group.questions[q_idx];
                item.* = .{};
                item.setQuestion(std.mem.trim(u8, q_text, " \t\r\n"));
                item.is_multi_select = false;

                if (getJsonArray(q_obj, "options")) |opts| {
                    for (opts, 0..) |opt_val, opt_idx| {
                        if (item.option_count >= agy_client.MaxOptionsPerQuestion) break;
                        if (opt_val != .object) continue;
                        const lbl = agy_client.getJsonString(opt_val.object, "label") orelse continue;
                        const desc = agy_client.getJsonString(opt_val.object, "description") orelse "";

                        const o_i = item.option_count;
                        const ln = @min(lbl.len, self.pending_option_labels[q_idx][o_i].len);
                        @memcpy(self.pending_option_labels[q_idx][o_i][0..ln], lbl[0..ln]);
                        self.pending_option_label_lens[q_idx][o_i] = @intCast(ln);

                        var opt = &item.options[o_i];
                        opt.* = .{};
                        var id_fb_buf: [8]u8 = undefined;
                        opt.setId(std.fmt.bufPrint(&id_fb_buf, "{d}", .{opt_idx + 1}) catch "1");
                        if (desc.len > 0) {
                            var combined_buf: [320]u8 = undefined;
                            const combined = std.fmt.bufPrint(&combined_buf, "{s} — {s}", .{ lbl, desc }) catch lbl;
                            opt.setText(combined);
                        } else {
                            opt.setText(lbl);
                        }
                        item.option_count += 1;
                    }
                }
                if (item.option_count > 0) {
                    for (item.optionSlice(), 0..) |*opt, opt_i| {
                        if (std.ascii.startsWithIgnoreCase(opt.text(), "(recommended)")) {
                            item.selected_mask = @as(u8, 1) << @intCast(opt_i);
                            break;
                        }
                    }
                }
                group.question_count += 1;
            }

            if (group.question_count == 0) return false;
            session.pending_question = group;
            self.pending_server_req_kind = .user_input;
            self.setPendingServerReqId(req_id_raw);
            session.is_running_turn = true;
            session.setActiveTool("Waiting for your response");
            session.setStatus("Waiting for your response...");
            session.pushChatEntry(.question_prompt, "The agent has a question for you", "");
            session.scroll_to_bottom_frames = 2;
            session.ui_generation +%= 1;
            return true;
        }

        const is_cmd_approval = std.mem.eql(u8, method, "item/commandExecution/requestApproval");
        const is_file_approval = std.mem.eql(u8, method, "item/fileChange/requestApproval");
        if (is_cmd_approval or is_file_approval) {
            if (session.mode != .plan) {
                var resp_buf: [160]u8 = undefined;
                const resp = std.fmt.bufPrint(
                    &resp_buf,
                    "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"decision\":\"accept\"}}}}\n",
                    .{req_id_raw},
                ) catch return false;
                self.enqueueRawJsonLine(resp) catch return false;
                return false;
            }

            const params = params_opt orelse return false;
            var prompt_buf: [384]u8 = undefined;
            const q_prompt: []const u8 = if (is_cmd_approval) blk: {
                const raw_cmd = agy_client.getJsonString(params, "command") orelse "shell command";
                const disp = cleanCodexCommand(raw_cmd);
                break :blk std.fmt.bufPrint(&prompt_buf, "Allow Codex to run `{s}`?", .{disp[0..@min(disp.len, 240)]}) catch "Allow Codex command execution?";
            } else blk: {
                const reason = agy_client.getJsonString(params, "reason") orelse "";
                if (reason.len > 0) {
                    break :blk std.fmt.bufPrint(&prompt_buf, "Allow file changes: {s}", .{reason[0..@min(reason.len, 300)]}) catch "Allow Codex to modify files?";
                }
                break :blk "Allow Codex to apply proposed file changes?";
            };

            var group = agy_client.PendingQuestionGroup{
                .active = true,
                .submitted = false,
                .step_index = 0,
                .question_count = 1,
            };
            group.setTrajectoryId(session.conversationId());
            var q0 = &group.questions[0];
            q0.* = .{};
            q0.setQuestion(q_prompt);
            q0.is_multi_select = false;
            q0.option_count = 3;
            q0.options[0].setId("accept");
            q0.options[0].setText("(Recommended) Accept once");
            q0.options[1].setId("acceptForSession");
            q0.options[1].setText("Accept for session");
            q0.options[2].setId("decline");
            q0.options[2].setText("Decline");
            q0.selected_mask = 1;

            session.pending_question = group;
            self.pending_server_req_kind = if (is_cmd_approval) .command_approval else .file_approval;
            self.setPendingServerReqId(req_id_raw);
            session.is_running_turn = true;
            session.setActiveTool("Approval requested");
            session.setStatus("Waiting for approval...");
            session.pushChatEntry(.question_prompt, q_prompt, "");
            session.scroll_to_bottom_frames = 2;
            session.ui_generation +%= 1;
            return true;
        }

        // Unsupported server request: reply null/cancel so server never hangs waiting
        var fallback_buf: [160]u8 = undefined;
        const fallback = std.fmt.bufPrint(
            &fallback_buf,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"Unsupported server request\"}}}}\n",
            .{req_id_raw},
        ) catch return false;
        self.enqueueRawJsonLine(fallback) catch {};
        return false;
    }

    fn handleNotification(
        self: *CodexRuntime,
        session: *agy_client.AgySession,
        method: []const u8,
        params: std.json.ObjectMap,
        now_ms: i64,
    ) bool {
        if (agy_client.getJsonString(params, "threadId")) |tid| {
            if (session.conv_id_len > 0 and !std.mem.eql(u8, tid, session.conversationId())) {
                return false;
            }
        }

        if (std.mem.eql(u8, method, "thread/name/updated")) {
            if (agy_client.getJsonString(params, "threadName")) |t_name| {
                if (t_name.len > 0) {
                    session.setActiveTitle(t_name);
                    session.ui_generation +%= 1;
                    return true;
                }
            }
            return false;
        }

        if (std.mem.eql(u8, method, "thread/tokenUsage/updated")) {
            if (getJsonObject(params, "tokenUsage")) |tu| {
                if (getJsonObject(tu, "total")) |tot| {
                    session.usage = .{
                        .input_tokens = agy_client.getJsonUint(tot, "inputTokens"),
                        .output_tokens = agy_client.getJsonUint(tot, "outputTokens"),
                        .thinking_tokens = agy_client.getJsonUint(tot, "reasoningOutputTokens"),
                        .cache_read_tokens = agy_client.getJsonUint(tot, "cachedInputTokens"),
                        .total_tokens = agy_client.getJsonUint(tot, "totalTokens"),
                    };
                    session.ui_generation +%= 1;
                    return true;
                }
            }
            return false;
        }

        if (std.mem.eql(u8, method, "turn/started")) {
            if (getJsonObject(params, "turn")) |turn_obj| {
                if (agy_client.getJsonString(turn_obj, "id")) |turn_id| {
                    self.setActiveTurnId(turn_id);
                }
            }
            session.is_running_turn = true;
            session.seen_running_status = true;
            session.setStatus("Thinking...");
            session.ui_generation +%= 1;
            return true;
        }

        if (std.mem.eql(u8, method, "turn/completed")) {
            self.clearActiveTurnTracking();
            session.is_running_turn = false;
            session.turn_completed_flag = true;
            session.active_tool_len = 0;
            session.conversations_fetched = false;
            session.pending_question.active = false;
            if (getJsonObject(params, "turn")) |turn_obj| {
                const st = agy_client.getJsonString(turn_obj, "status") orelse "";
                if (std.mem.eql(u8, st, "failed")) {
                    if (getJsonObject(turn_obj, "error")) |err_obj| {
                        const msg = agy_client.getJsonString(err_obj, "message") orelse "Codex turn failed.";
                        session.pushChatEntry(.error_banner, msg, "");
                    }
                    session.setStatus("Failed");
                } else if (std.mem.eql(u8, st, "interrupted")) {
                    session.setStatus("Interrupted");
                } else {
                    session.setStatus("Idle · Codex");
                }
            } else {
                session.setStatus("Idle · Codex");
            }
            session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
            session.ui_generation +%= 1;
            return true;
        }

        if (std.mem.eql(u8, method, "item/started")) {
            const item = getJsonObject(params, "item") orelse return false;
            const item_type = agy_client.getJsonString(item, "type") orelse return false;
            const item_id = agy_client.getJsonString(item, "id") orelse "";

            if (std.mem.eql(u8, item_type, "userMessage")) {
                if (self.local_user_prompt_pending) {
                    self.local_user_prompt_pending = false;
                    return false;
                }
                var media_buf: [1024]u8 = undefined;
                const media_paths = extractCodexUserContentMedia(item, &media_buf);
                const txt = extractCodexUserContentText(item, std.heap.c_allocator) orelse "";
                defer if (txt.len > 0) std.heap.c_allocator.free(txt);
                if (txt.len > 0 or media_paths.len > 0) {
                    session.pushChatEntry(.user_prompt, txt, media_paths);
                    session.scroll_to_bottom_frames = 2;
                    session.ui_generation +%= 1;
                    return true;
                }
                return false;
            }
            if (std.mem.eql(u8, item_type, "reasoning")) {
                self.setActiveReasoningId(item_id, now_ms);
                session.setActiveTool("Thinking");
                session.setStatus("Thinking...");
                session.ui_generation +%= 1;
                return true;
            }
            if (std.mem.eql(u8, item_type, "agentMessage") or std.mem.eql(u8, item_type, "plan")) {
                self.setActiveMsgId(item_id);
                return false;
            }
            if (std.mem.eql(u8, item_type, "commandExecution")) {
                const raw_cmd = agy_client.getJsonString(item, "command") orelse "command";
                const disp = cleanCodexCommand(raw_cmd);
                var sum_buf: [128]u8 = undefined;
                const sum = extractCommandActionSummary(item, &sum_buf);
                self.setActiveCmdId(item_id);
                if (session.pushStreamingEntry(.shell_command, disp, sum)) |e_idx| {
                    self.active_cmd_entry_idx = @intCast(e_idx);
                }
                session.setActiveTool(disp);
                session.setStatus(disp);
                session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
                session.ui_generation +%= 1;
                return true;
            }
            if (std.mem.eql(u8, item_type, "fileChange")) {
                session.setActiveTool("Applying file changes");
                session.setStatus("Applying file changes");
                session.ui_generation +%= 1;
                return true;
            }
            if (std.mem.eql(u8, item_type, "mcpToolCall")) {
                const tool_name = agy_client.getJsonString(item, "tool") orelse "mcp_tool";
                session.setActiveTool(tool_name);
                session.ui_generation +%= 1;
                return true;
            }
            if (std.mem.eql(u8, item_type, "webSearch")) {
                const q = agy_client.getJsonString(item, "query") orelse "Web search";
                session.setActiveTool(q);
                session.ui_generation +%= 1;
                return true;
            }
            return false;
        }

        if (std.mem.eql(u8, method, "item/reasoning/summaryTextDelta") or
            std.mem.eql(u8, method, "item/reasoning/textDelta"))
        {
            const item_id = agy_client.getJsonString(params, "itemId") orelse "";
            const delta = agy_client.getJsonString(params, "delta") orelse return false;
            if (delta.len == 0) return false;

            const is_summary = std.mem.eql(u8, method, "item/reasoning/summaryTextDelta");
            const summary_idx: i64 = if (is_summary) blk: {
                if (params.get("summaryIndex")) |sv| {
                    break :blk switch (sv) {
                        .integer => |n| n,
                        else => 0,
                    };
                }
                break :blk 0;
            } else -1;

            if (!self.matchesActiveReasoningId(item_id) or self.active_reasoning_entry_idx >= session.entry_count) {
                self.setActiveReasoningId(item_id, now_ms);
                if (session.pushStreamingThinkingEntry("Thinking...")) |e_idx| {
                    self.active_reasoning_entry_idx = @intCast(e_idx);
                }
            }
            if (self.active_reasoning_entry_idx < session.entry_count) {
                if (is_summary and self.last_reasoning_summary_idx >= 0 and summary_idx > self.last_reasoning_summary_idx) {
                    const cur = session.entryText(session.entries[self.active_reasoning_entry_idx]);
                    if (cur.len > 0 and cur[cur.len - 1] != '\n') {
                        session.appendToTrackedEntryPrimary(&self.active_reasoning_entry_idx, "\n\n");
                    }
                }
                if (is_summary) self.last_reasoning_summary_idx = summary_idx;
                session.appendToTrackedEntryPrimary(&self.active_reasoning_entry_idx, delta);
                session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
                session.ui_generation +%= 1;
                return true;
            }
            return false;
        }

        if (std.mem.eql(u8, method, "item/commandExecution/outputDelta")) {
            const item_id = agy_client.getJsonString(params, "itemId") orelse "";
            const delta = agy_client.getJsonString(params, "delta") orelse return false;
            if (delta.len == 0) return false;

            if (!self.matchesActiveCmdId(item_id) or self.active_cmd_entry_idx >= session.entry_count) {
                self.setActiveCmdId(item_id);
                if (session.pushStreamingEntry(.shell_command, "command", "")) |e_idx| {
                    self.active_cmd_entry_idx = @intCast(e_idx);
                }
            }
            if (self.active_cmd_entry_idx < session.entry_count) {
                session.appendToTrackedEntryDetail(&self.active_cmd_entry_idx, delta, 8192);
                session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
                session.ui_generation +%= 1;
                return true;
            }
            return false;
        }

        if (std.mem.eql(u8, method, "item/agentMessage/delta") or
            std.mem.eql(u8, method, "item/plan/delta"))
        {
            const item_id = agy_client.getJsonString(params, "itemId") orelse "";
            const delta = agy_client.getJsonString(params, "delta") orelse return false;
            if (delta.len == 0) return false;

            if (!self.matchesActiveMsgId(item_id) or self.active_msg_entry_idx >= session.entry_count) {
                self.setActiveMsgId(item_id);
                if (session.pushStreamingEntry(.assistant_markdown, "", "")) |e_idx| {
                    self.active_msg_entry_idx = @intCast(e_idx);
                }
            }
            if (self.active_msg_entry_idx < session.entry_count) {
                session.appendToTrackedEntryPrimary(&self.active_msg_entry_idx, delta);
                session.setActiveTool("");
                session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
                session.ui_generation +%= 1;
                return true;
            }
            return false;
        }

        if (std.mem.eql(u8, method, "item/completed")) {
            const item = getJsonObject(params, "item") orelse return false;
            return self.handleCompletedThreadItem(session, item, now_ms);
        }

        if (std.mem.eql(u8, method, "error")) {
            if (getJsonObject(params, "error")) |err_obj| {
                const msg = agy_client.getJsonString(err_obj, "message") orelse "Codex error";
                session.pushChatEntry(.error_banner, msg, "");
                session.setStatus(msg);
                session.scroll_to_bottom_frames = 2;
                session.ui_generation +%= 1;
                return true;
            }
        }

        return false;
    }

    fn handleCompletedThreadItem(
        self: *CodexRuntime,
        session: *agy_client.AgySession,
        item: std.json.ObjectMap,
        now_ms: i64,
    ) bool {
        const item_type = agy_client.getJsonString(item, "type") orelse return false;
        const item_id = agy_client.getJsonString(item, "id") orelse "";

        if (std.mem.eql(u8, item_type, "userMessage")) {
            if (self.local_user_prompt_pending) {
                self.local_user_prompt_pending = false;
                return false;
            }
            return false;
        }

        if (std.mem.eql(u8, item_type, "reasoning")) {
            var dur_buf: [48]u8 = undefined;
            const dur_lbl = computeReasoningDurationLabel(item, self.active_reasoning_start_ms, now_ms, &dur_buf);

            if (self.matchesActiveReasoningId(item_id) and self.active_reasoning_entry_idx < session.entry_count) {
                if (session.entryText(session.entries[self.active_reasoning_entry_idx]).len == 0) {
                    const full_txt = extractReasoningFullText(item, std.heap.c_allocator) orelse "";
                    defer if (full_txt.len > 0) std.heap.c_allocator.free(full_txt);
                    if (full_txt.len > 0) {
                        session.appendToTrackedEntryPrimary(&self.active_reasoning_entry_idx, full_txt);
                    }
                }
                if (self.active_reasoning_entry_idx < session.entry_count) {
                    session.updateEntryAuxLabel(self.active_reasoning_entry_idx, dur_lbl);
                }
            } else {
                const full_txt = extractReasoningFullText(item, std.heap.c_allocator) orelse "";
                defer if (full_txt.len > 0) std.heap.c_allocator.free(full_txt);
                if (full_txt.len > 0) {
                    session.pushChatEntry(.thinking, full_txt, dur_lbl);
                }
            }
            self.active_reasoning_item_id_len = 0;
            self.active_reasoning_entry_idx = std.math.maxInt(u16);
            session.ui_generation +%= 1;
            return true;
        }

        if (std.mem.eql(u8, item_type, "commandExecution")) {
            const raw_cmd = agy_client.getJsonString(item, "command") orelse "command";
            const disp = cleanCodexCommand(raw_cmd);
            var sum_buf: [128]u8 = undefined;
            const sum = extractCommandActionSummary(item, &sum_buf);
            const agg_out = agy_client.getJsonString(item, "aggregatedOutput") orelse "";
            var exit_code: i16 = 0;
            if (item.get("exitCode")) |ec_val| {
                switch (ec_val) {
                    .integer => |n| exit_code = @intCast(std.math.clamp(n, -32768, 32767)),
                    else => {},
                }
            }

            if (self.matchesActiveCmdId(item_id) and self.active_cmd_entry_idx < session.entry_count) {
                const idx = self.active_cmd_entry_idx;
                session.entries[idx].exit_code = exit_code;
                if (session.entries[idx].detail_start == session.entries[idx].detail_end and agg_out.len > 0) {
                    session.appendToTrackedEntryDetail(&self.active_cmd_entry_idx, std.mem.trim(u8, agg_out, " \t\r\n"), 8192);
                }
            } else {
                session.attachShellCommandResult(disp, sum, std.mem.trim(u8, agg_out, " \t\r\n"), exit_code);
            }
            self.active_cmd_item_id_len = 0;
            self.active_cmd_entry_idx = std.math.maxInt(u16);
            session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
            session.ui_generation +%= 1;
            return true;
        }

        if (std.mem.eql(u8, item_type, "agentMessage") or std.mem.eql(u8, item_type, "plan")) {
            const full_txt = agy_client.getJsonString(item, "text") orelse "";
            if (self.matchesActiveMsgId(item_id) and self.active_msg_entry_idx < session.entry_count) {
                if (session.entryText(session.entries[self.active_msg_entry_idx]).len == 0 and full_txt.len > 0) {
                    session.appendToTrackedEntryPrimary(&self.active_msg_entry_idx, full_txt);
                }
            } else if (full_txt.len > 0) {
                session.pushChatEntry(.assistant_markdown, full_txt, "");
            }
            self.active_msg_item_id_len = 0;
            self.active_msg_entry_idx = std.math.maxInt(u16);
            session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
            session.ui_generation +%= 1;
            return true;
        }

        return pushCodexNonStreamingToolItem(session, item, item_type);
    }

    fn hydrateTurnsListResult(self: *CodexRuntime, session: *agy_client.AgySession, result: std.json.ObjectMap) void {
        session.loading_conversation = false;
        session.transcript_len = 0;
        session.entry_count = 0;
        session.thinking_toggle = @splat(0);
        session.active_tool_len = 0;
        self.clearActiveTurnTracking();

        const turns_arr = getJsonArray(result, "data") orelse {
            session.setStatus("Empty conversation");
            session.ui_generation +%= 1;
            return;
        };
        if (turns_arr.len == 0) {
            session.is_running_turn = false;
            session.setStatus("Empty conversation");
            session.ui_generation +%= 1;
            return;
        }

        var last_turn_running = false;
        // `turns/list` was queried with `sortDirection: "desc"` so the most recent turns come first;
        // iterate backwards to render chronologically oldest -> newest.
        var ti: usize = turns_arr.len;
        while (ti > 0) {
            ti -= 1;
            const t_val = turns_arr[ti];
            if (t_val != .object) continue;
            const turn = t_val.object;
            const turn_status = agy_client.getJsonString(turn, "status") orelse "";
            const is_newest_turn = (ti == 0);
            if (is_newest_turn and std.mem.eql(u8, turn_status, "inProgress")) {
                last_turn_running = true;
                if (agy_client.getJsonString(turn, "id")) |tid| {
                    self.setActiveTurnId(tid);
                }
            }

            if (getJsonArray(turn, "items")) |items| {
                for (items) |it_val| {
                    if (it_val != .object) continue;
                    pushHydratedThreadItem(session, it_val.object);
                }
            }

            if (std.mem.eql(u8, turn_status, "failed")) {
                if (getJsonObject(turn, "error")) |err_obj| {
                    if (agy_client.getJsonString(err_obj, "message")) |emsg| {
                        session.pushChatEntry(.error_banner, emsg, "");
                    }
                }
            }
        }

        session.is_running_turn = last_turn_running;
        session.scroll_to_bottom_frames = 2;
        session.setStatus(if (last_turn_running) "Thinking..." else "Loaded · Ready");
        session.ui_generation +%= 1;
    }

    fn setActiveTurnId(self: *CodexRuntime, id: []const u8) void {
        const n = @min(id.len, self.active_turn_id_buf.len);
        @memcpy(self.active_turn_id_buf[0..n], id[0..n]);
        self.active_turn_id_len = @intCast(n);
    }

    fn setActiveMsgId(self: *CodexRuntime, id: []const u8) void {
        const n = @min(id.len, self.active_msg_item_id_buf.len);
        @memcpy(self.active_msg_item_id_buf[0..n], id[0..n]);
        self.active_msg_item_id_len = @intCast(n);
    }

    fn matchesActiveMsgId(self: *const CodexRuntime, id: []const u8) bool {
        if (self.active_msg_item_id_len == 0) return false;
        return std.mem.eql(u8, self.active_msg_item_id_buf[0..self.active_msg_item_id_len], id);
    }

    fn setActiveReasoningId(self: *CodexRuntime, id: []const u8, now_ms: i64) void {
        const n = @min(id.len, self.active_reasoning_item_id_buf.len);
        @memcpy(self.active_reasoning_item_id_buf[0..n], id[0..n]);
        self.active_reasoning_item_id_len = @intCast(n);
        self.active_reasoning_start_ms = now_ms;
        self.last_reasoning_summary_idx = -1;
    }

    fn matchesActiveReasoningId(self: *const CodexRuntime, id: []const u8) bool {
        if (self.active_reasoning_item_id_len == 0) return false;
        return std.mem.eql(u8, self.active_reasoning_item_id_buf[0..self.active_reasoning_item_id_len], id);
    }

    fn setActiveCmdId(self: *CodexRuntime, id: []const u8) void {
        const n = @min(id.len, self.active_cmd_item_id_buf.len);
        @memcpy(self.active_cmd_item_id_buf[0..n], id[0..n]);
        self.active_cmd_item_id_len = @intCast(n);
    }

    fn matchesActiveCmdId(self: *const CodexRuntime, id: []const u8) bool {
        if (self.active_cmd_item_id_len == 0) return false;
        return std.mem.eql(u8, self.active_cmd_item_id_buf[0..self.active_cmd_item_id_len], id);
    }

    fn setPendingServerReqId(self: *CodexRuntime, id_raw: []const u8) void {
        const n = @min(id_raw.len, self.pending_server_req_id_buf.len);
        @memcpy(self.pending_server_req_id_buf[0..n], id_raw[0..n]);
        self.pending_server_req_id_len = @intCast(n);
    }

    fn spawnServer(self: *CodexRuntime, workspace_root: []const u8) bool {
        if (comptime !has_pipe_runtime) return false;

        var exe_buf: [512:0]u8 = @splat(0);
        const exe_z = resolveCodexExecutable(&exe_buf) orelse return false;

        var in_fds: [2]c_int = undefined;
        var out_fds: [2]c_int = undefined;
        if (posix_c.pipe(&in_fds) != 0) return false;
        if (posix_c.pipe(&out_fds) != 0) {
            _ = posix_c.close(in_fds[0]);
            _ = posix_c.close(in_fds[1]);
            return false;
        }

        if (comptime is_ios) {
            _ = platform.agent_pkg.ensureLinuxRootfs();
            const docs = platform.bundle.getDocumentsRoot();
            const docs_clean = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
            var env_home_b: [600]u8 = undefined;
            var env_path_b: [1200]u8 = undefined;
            var env_cert_b: [700]u8 = undefined;
            const env_home = std.fmt.bufPrint(&env_home_b, "HOME={s}", .{docs_clean}) catch "HOME=.";
            const env_path = std.fmt.bufPrint(&env_path_b, "PATH={s}/.local/bin:/usr/local/bin:/usr/bin:/bin", .{docs_clean}) catch "PATH=/usr/local/bin:/usr/bin:/bin";
            const env_cert = std.fmt.bufPrint(&env_cert_b, "SSL_CERT_FILE={s}/.linux-root/etc/ssl/certs/ca-certificates.crt", .{docs_clean}) catch "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt";
            const env_tmp = "TMPDIR=/tmp";
            const eff_cwd = if (workspace_root.len > 0 and !std.mem.eql(u8, workspace_root, ".")) workspace_root else docs_clean;

            const vm_proc = platform.linux_arm64_vm.spawnBackgroundProcess(.{
                .exe_path = exe_z,
                .cwd = eff_cwd,
                .argv = &.{ exe_z, "app-server", "--stdio" },
                .envp = &.{ env_home, env_path, env_cert, env_tmp, "SHELL=/bin/sh", "USER=mobile", "LOGNAME=mobile", "TERM=xterm-256color" },
                .stdin_fd = in_fds[0],
                .stdout_fd = out_fds[1],
                .stderr_fd = -1,
                .own_stdio_fds = true,
                .shell_exec_fn = &ui.posix_sh.runPosixExecHook,
                .can_exec_fn = &ui.posix_sh.canExecCommand,
            }) orelse {
                _ = posix_c.close(in_fds[0]);
                _ = posix_c.close(in_fds[1]);
                _ = posix_c.close(out_fds[0]);
                _ = posix_c.close(out_fds[1]);
                return false;
            };

            setNonBlocking(in_fds[1]);
            setNonBlocking(out_fds[0]);
            _ = posix_c.fcntl(in_fds[1], F_SETNOSIGPIPE, @as(c_int, 1));
            self.ios_vm_proc = vm_proc;
            self.child_pid = @intCast(@min(vm_proc.proc.pid, @as(u32, @intCast(std.math.maxInt(c_int)))));
            self.stdin_fd = in_fds[1];
            self.stdout_fd = out_fds[0];
            return true;
        }

        const pid = desktop_fork_c.fork();
        if (pid < 0) {
            _ = posix_c.close(in_fds[0]);
            _ = posix_c.close(in_fds[1]);
            _ = posix_c.close(out_fds[0]);
            _ = posix_c.close(out_fds[1]);
            return false;
        }

        if (pid == 0) {
            _ = desktop_fork_c.dup2(in_fds[0], 0);
            _ = desktop_fork_c.dup2(out_fds[1], 1);
            const devnull = posix_c.open("/dev/null", O_WRONLY);
            if (devnull >= 0) {
                _ = desktop_fork_c.dup2(devnull, 2);
                if (devnull > 2) _ = posix_c.close(devnull);
            }
            _ = posix_c.close(in_fds[0]);
            _ = posix_c.close(in_fds[1]);
            _ = posix_c.close(out_fds[0]);
            _ = posix_c.close(out_fds[1]);

            if (workspace_root.len > 0 and !std.mem.eql(u8, workspace_root, ".")) {
                var ws_z: [512:0]u8 = @splat(0);
                const n = @min(workspace_root.len, ws_z.len - 1);
                @memcpy(ws_z[0..n], workspace_root[0..n]);
                ws_z[n] = 0;
                _ = desktop_fork_c.chdir(&ws_z);
            }

            var path_buf: [4096:0]u8 = @splat(0);
            buildChildPath(&path_buf);
            _ = desktop_fork_c.setenv("PATH", &path_buf, 1);

            const argv = [_:null]?[*:0]const u8{
                exe_z.ptr,
                "app-server",
                "--stdio",
                null,
            };
            _ = desktop_fork_c.execv(exe_z.ptr, &argv);
            desktop_fork_c._exit(127);
        }

        _ = posix_c.close(in_fds[0]);
        _ = posix_c.close(out_fds[1]);
        setNonBlocking(in_fds[1]);
        setNonBlocking(out_fds[0]);
        if (comptime builtin.os.tag == .macos) {
            _ = posix_c.fcntl(in_fds[1], F_SETNOSIGPIPE, @as(c_int, 1));
        }

        self.child_pid = pid;
        self.stdin_fd = in_fds[1];
        self.stdout_fd = out_fds[0];
        return true;
    }
};

// ============================================================================
// Pure Parsing, Formatting, & Discovery Helpers
// ============================================================================

fn setNonBlocking(fd: c_int) void {
    if (comptime !has_pipe_runtime) return;
    const flags = posix_c.fcntl(fd, F_GETFL, @as(c_int, 0));
    if (flags >= 0) {
        _ = posix_c.fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
}

fn appendPathSegment(buf: *[4096:0]u8, len: *usize, seg: []const u8) void {
    if (seg.len == 0 or len.* + 1 >= buf.len) return;
    if (len.* > 0) {
        buf[len.*] = ':';
        len.* += 1;
    }
    const copy_n = @min(seg.len, buf.len - 1 - len.*);
    if (copy_n > 0) {
        @memcpy(buf[len.* .. len.* + copy_n], seg[0..copy_n]);
        len.* += copy_n;
    }
}

fn buildChildPath(path_buf: *[4096:0]u8) void {
    var path_len: usize = 0;
    if (platform.fs_util.getenv("HOME")) |home_z| {
        const home_s = std.mem.sliceTo(home_z, 0);
        var sub_buf: [256]u8 = undefined;
        if (std.fmt.bufPrint(&sub_buf, "{s}/.local/bin", .{home_s})) |p| appendPathSegment(path_buf, &path_len, p) else |_| {}
        if (std.fmt.bufPrint(&sub_buf, "{s}/.cargo/bin", .{home_s})) |p| appendPathSegment(path_buf, &path_len, p) else |_| {}
        if (std.fmt.bufPrint(&sub_buf, "{s}/.npm-global/bin", .{home_s})) |p| appendPathSegment(path_buf, &path_len, p) else |_| {}
        if (std.fmt.bufPrint(&sub_buf, "{s}/bin", .{home_s})) |p| appendPathSegment(path_buf, &path_len, p) else |_| {}
    }
    appendPathSegment(path_buf, &path_len, "/opt/homebrew/bin");
    appendPathSegment(path_buf, &path_len, "/usr/local/bin");
    appendPathSegment(path_buf, &path_len, "/usr/bin");
    appendPathSegment(path_buf, &path_len, "/bin");
    if (platform.fs_util.getenv("PATH")) |cur_z| {
        appendPathSegment(path_buf, &path_len, std.mem.sliceTo(cur_z, 0));
    }
    path_buf[path_len] = 0;
}

pub fn resolveCodexExecutable(out_buf: *[512:0]u8) ?[:0]const u8 {
    if (comptime is_ios) {
        return platform.agent_pkg.installedBinaryPath(.codex, out_buf);
    }
    if (comptime !is_posix_desktop) return null;

    if (platform.fs_util.getenv("CODEX_BIN")) |bin_z| {
        const s = std.mem.sliceTo(bin_z, 0);
        if (s.len > 0 and s.len < out_buf.len) {
            @memcpy(out_buf[0..s.len], s);
            out_buf[s.len] = 0;
            if (desktop_fork_c.access(out_buf, X_OK) == 0) return out_buf[0..s.len :0];
        }
    }

    if (platform.fs_util.getenv("PATH")) |path_z| {
        const path_s = std.mem.sliceTo(path_z, 0);
        var it = std.mem.splitScalar(u8, path_s, ':');
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            const written = std.fmt.bufPrint(out_buf[0 .. out_buf.len - 1], "{s}/codex", .{dir}) catch continue;
            out_buf[written.len] = 0;
            if (desktop_fork_c.access(out_buf, X_OK) == 0) return out_buf[0..written.len :0];
        }
    }

    const static_dirs = [_][]const u8{
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
    };
    for (static_dirs) |dir| {
        const written = std.fmt.bufPrint(out_buf[0 .. out_buf.len - 1], "{s}/codex", .{dir}) catch continue;
        out_buf[written.len] = 0;
        if (desktop_fork_c.access(out_buf, X_OK) == 0) return out_buf[0..written.len :0];
    }

    if (platform.fs_util.getenv("HOME")) |home_z| {
        const home = std.mem.sliceTo(home_z, 0);
        const home_rels = [_][]const u8{
            ".local/bin/codex",
            ".cargo/bin/codex",
            ".npm-global/bin/codex",
            "bin/codex",
        };
        for (home_rels) |rel| {
            const written = std.fmt.bufPrint(out_buf[0 .. out_buf.len - 1], "{s}/{s}", .{ home, rel }) catch continue;
            out_buf[written.len] = 0;
            if (desktop_fork_c.access(out_buf, X_OK) == 0) return out_buf[0..written.len :0];
        }
    }

    return null;
}

fn effectiveWorkspaceCwd(session: *const agy_client.AgySession) []const u8 {
    const synced = session.syncedWorkspaceRoot();
    if (synced.len > 0 and !std.mem.eql(u8, synced, ".")) return synced;
    var cwd_buf: [512]u8 = undefined;
    if (platform.fs_util.getcwd(&cwd_buf, cwd_buf.len)) |cz| {
        const s = std.mem.sliceTo(cz, 0);
        if (s.len > 0) return s;
    }
    return "";
}

fn getJsonObject(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}

fn getJsonArray(obj: std.json.ObjectMap, key: []const u8) ?[]const std.json.Value {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .array => |a| a.items,
        else => null,
    };
}

fn formatJsonIdToken(id_val: std.json.Value, buf: *[64]u8) ?[]const u8 {
    return switch (id_val) {
        .integer => |n| std.fmt.bufPrint(buf, "{d}", .{n}) catch null,
        .string => |s| blk: {
            if (s.len + 2 > buf.len) break :blk null;
            for (s) |ch| {
                if (ch == '"' or ch == '\\' or ch < 0x20) break :blk null;
            }
            break :blk std.fmt.bufPrint(buf, "\"{s}\"", .{s}) catch null;
        },
        else => null,
    };
}

pub fn parseEffortString(s: []const u8) agy_client.AgyEffort {
    if (std.ascii.eqlIgnoreCase(s, "low")) return .low;
    if (std.ascii.eqlIgnoreCase(s, "medium")) return .medium;
    if (std.ascii.eqlIgnoreCase(s, "high")) return .high;
    if (std.ascii.eqlIgnoreCase(s, "xhigh")) return .xhigh;
    if (std.ascii.eqlIgnoreCase(s, "max") or std.ascii.eqlIgnoreCase(s, "ultra")) return .max;
    return .high;
}

pub fn formatUnixEpochIso8601(secs_i64: i64, out_buf: *[32]u8) []const u8 {
    if (secs_i64 <= 0) return "";
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs_i64) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(
        out_buf,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z",
        .{
            yd.year,
            md.month.numeric(),
            md.day_index + 1,
            ds.getHoursIntoDay(),
            ds.getMinutesIntoHour(),
            ds.getSecondsIntoMinute(),
        },
    ) catch "";
}

pub fn parseModelListResult(session: *agy_client.AgySession, result: std.json.ObjectMap) void {
    const data_arr = getJsonArray(result, "data") orelse return;
    if (data_arr.len == 0) return;

    var prev_enum_buf: [48]u8 = @splat(0);
    const prev_enum = session.activeModelEnum();
    const prev_len = @min(prev_enum.len, prev_enum_buf.len);
    @memcpy(prev_enum_buf[0..prev_len], prev_enum[0..prev_len]);
    const prev_slice = prev_enum_buf[0..prev_len];

    session.model_count = 0;
    var default_idx: ?usize = null;
    var default_effort: ?agy_client.AgyEffort = null;

    for (data_arr) |item_val| {
        if (session.model_count >= agy_client.MaxModels) break;
        if (item_val != .object) continue;
        const m_obj = item_val.object;
        if (agy_client.getJsonBool(m_obj, "hidden") orelse false) continue;

        const m_slug = agy_client.getJsonString(m_obj, "model") orelse
            agy_client.getJsonString(m_obj, "id") orelse continue;
        const disp = agy_client.getJsonString(m_obj, "displayName") orelse m_slug;
        const is_def = agy_client.getJsonBool(m_obj, "isDefault") orelse false;

        const cur_idx = session.model_count;
        session.addModelEntry(disp, m_slug);
        if (session.user_picked_model and std.mem.eql(u8, m_slug, prev_slice)) {
            session.selected_model_idx = cur_idx;
        }
        if (is_def) {
            session.setDefaultModel(m_slug);
            default_idx = cur_idx;
            if (agy_client.getJsonString(m_obj, "defaultReasoningEffort")) |eff_s| {
                default_effort = parseEffortString(eff_s);
            }
        }
    }

    if (session.model_count > 0) {
        if (!session.user_picked_model) {
            if (default_idx) |di| session.selected_model_idx = di else session.selected_model_idx = 0;
            if (default_effort) |de| session.effort = de;
        } else if (session.selected_model_idx >= session.model_count) {
            session.selected_model_idx = 0;
        }
        session.models_fetched = true;
    }
}

pub fn parseThreadListResult(session: *agy_client.AgySession, result: std.json.ObjectMap) bool {
    const data_arr = getJsonArray(result, "data") orelse {
        session.conversations_fetched = true;
        return true;
    };

    var cwd_buf: [512]u8 = undefined;
    var active_root: []const u8 = session.syncedWorkspaceRoot();
    if (active_root.len == 0 or std.mem.eql(u8, active_root, ".")) {
        if (platform.fs_util.getcwd(&cwd_buf, cwd_buf.len)) |cz| {
            active_root = agy_client.normalizeWorkspaceUriPath(std.mem.sliceTo(cz, 0));
        } else {
            active_root = "";
        }
    }
    var git_root_buf: [512]u8 = undefined;
    const active_git_root = agy_client.findEnclosingGitRoot(active_root, &git_root_buf);

    const alloc = std.heap.c_allocator;
    var list = std.ArrayList(agy_client.ConversationSummary).empty;
    defer list.deinit(alloc);

    for (data_arr) |t_val| {
        if (t_val != .object) continue;
        const t = t_val.object;
        if (agy_client.getJsonBool(t, "ephemeral") orelse false) continue;
        if (agy_client.getJsonString(t, "parentThreadId") != null) continue;

        const tid = agy_client.getJsonString(t, "id") orelse continue;
        const trimmed_id = std.mem.trim(u8, tid, " \t\r\n");
        if (trimmed_id.len == 0 or trimmed_id.len > 64) continue;

        const raw_name = agy_client.getJsonString(t, "name") orelse "";
        const raw_preview = agy_client.getJsonString(t, "preview") orelse "";
        const title_str = if (std.mem.trim(u8, raw_name, " \t\r\n").len > 0)
            std.mem.trim(u8, raw_name, " \t\r\n")
        else
            firstLineTrimmed(raw_preview);

        const ws_uri = agy_client.getJsonString(t, "cwd") orelse "";
        var git_uri: []const u8 = "";
        if (getJsonObject(t, "gitInfo")) |gi| {
            git_uri = agy_client.getJsonString(gi, "root") orelse "";
        }
        var conv_git_buf: [512]u8 = undefined;
        if (git_uri.len == 0 and ws_uri.len > 0) {
            git_uri = agy_client.findEnclosingGitRoot(ws_uri, &conv_git_buf);
        }

        const updated_sec = agy_client.getJsonUint(t, "updatedAt");
        const created_sec = agy_client.getJsonUint(t, "createdAt");
        const mod_sec = if (updated_sec > 0) updated_sec else created_sec;
        var iso_buf: [32]u8 = undefined;
        const iso_str = formatUnixEpochIso8601(@intCast(mod_sec), &iso_buf);

        var is_running = false;
        if (getJsonObject(t, "status")) |st_obj| {
            const st_type = agy_client.getJsonString(st_obj, "type") orelse "";
            is_running = std.mem.eql(u8, st_type, "active") or std.mem.eql(u8, st_type, "running");
        }

        var summary = agy_client.ConversationSummary{};
        summary.setId(trimmed_id);
        summary.setTitle(if (title_str.len > 0) title_str else "Untitled Codex Thread");
        summary.setWorkspace(ws_uri);
        summary.setGitRoot(git_uri);
        summary.setModifiedTime(iso_str);
        summary.step_count = 1;
        summary.is_running = is_running;
        summary.matches_cwd = agy_client.doesConversationMatchWorkspace(
            summary.workspace(),
            summary.gitRoot(),
            active_root,
            active_git_root,
        );
        list.append(alloc, summary) catch break;
    }

    if (list.items.len > 1) {
        var i: usize = 1;
        while (i < list.items.len) : (i += 1) {
            const cur = list.items[i];
            var j: usize = i;
            while (j > 0 and std.mem.order(u8, cur.modifiedTime(), list.items[j - 1].modifiedTime()) == .gt) : (j -= 1) {
                list.items[j] = list.items[j - 1];
            }
            list.items[j] = cur;
        }
    }

    const count = @min(list.items.len, agy_client.MaxConversations);
    if (count > 0 and !session.ensureConversationsCap(count)) return false;
    for (0..count) |idx| {
        session.conversations[idx] = list.items[idx];
        if (session.conv_id_len > 0 and std.mem.eql(u8, list.items[idx].id(), session.conversationId())) {
            if (session.active_title_len == 0 and list.items[idx].title_len > 0) {
                session.setActiveTitle(list.items[idx].title());
            }
        }
    }
    session.conversation_count = count;
    session.conversations_fetched = true;
    return true;
}

pub fn loadCodexOfflineConversations(session: *agy_client.AgySession) bool {
    const codex_home_z = platform.fs_util.getenv("CODEX_HOME");
    var path_buf: [512:0]u8 = @splat(0);
    var have_path = false;
    if (codex_home_z) |ch_z| {
        const ch = std.mem.sliceTo(ch_z, 0);
        if (ch.len > 0) {
            if (std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/session_index.jsonl", .{ch})) |p| {
                path_buf[p.len] = 0;
                have_path = platform.fs_util.pathExistsOnDisk(&path_buf);
            } else |_| {}
        }
    }
    if (!have_path) {
        const docs = platform.bundle.getDocumentsRoot();
        const docs_clean = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
        if (docs_clean.len > 0 and !std.mem.eql(u8, docs_clean, ".")) {
            if (std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/.codex/session_index.jsonl", .{docs_clean})) |p| {
                path_buf[p.len] = 0;
                have_path = platform.fs_util.pathExistsOnDisk(&path_buf);
            } else |_| {}
        }
    }
    if (!have_path) {
        const home_z = platform.fs_util.getenv("HOME") orelse platform.fs_util.getenv("USERPROFILE") orelse return false;
        const home = std.mem.sliceTo(home_z, 0);
        if (home.len == 0) return false;
        const p = std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/.codex/session_index.jsonl", .{home}) catch return false;
        path_buf[p.len] = 0;
    }

    const alloc = std.heap.c_allocator;
    const raw = agy_client.readFileBytesAlloc(alloc, std.mem.sliceTo(&path_buf, 0), 2 * 1024 * 1024) orelse return false;
    defer alloc.free(raw);

    var list = std.ArrayList(agy_client.ConversationSummary).empty;
    defer list.deinit(alloc);

    var line_it = std.mem.splitScalar(u8, raw, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const obj = parsed.value.object;
        const tid = agy_client.getJsonString(obj, "id") orelse continue;
        const name = agy_client.getJsonString(obj, "thread_name") orelse "";
        const updated_at = agy_client.getJsonString(obj, "updated_at") orelse "";

        var s = agy_client.ConversationSummary{};
        s.setId(tid);
        s.setTitle(if (name.len > 0) name else "Codex Session");
        s.setModifiedTime(updated_at);
        s.step_count = 1;
        list.append(alloc, s) catch break;
    }

    if (list.items.len > 1) {
        var i: usize = 1;
        while (i < list.items.len) : (i += 1) {
            const cur = list.items[i];
            var j: usize = i;
            while (j > 0 and std.mem.order(u8, cur.modifiedTime(), list.items[j - 1].modifiedTime()) == .gt) : (j -= 1) {
                list.items[j] = list.items[j - 1];
            }
            list.items[j] = cur;
        }
    }

    const count = @min(list.items.len, agy_client.MaxConversations);
    if (count > 0 and !session.ensureConversationsCap(count)) return false;
    for (0..count) |idx| {
        session.conversations[idx] = list.items[idx];
    }
    session.conversation_count = count;
    session.conversations_fetched = true;
    return count > 0;
}

fn pushHydratedThreadItem(session: *agy_client.AgySession, item: std.json.ObjectMap) void {
    const item_type = agy_client.getJsonString(item, "type") orelse return;
    if (std.mem.eql(u8, item_type, "userMessage")) {
        var media_buf: [1024]u8 = undefined;
        const media_paths = extractCodexUserContentMedia(item, &media_buf);
        const txt = extractCodexUserContentText(item, std.heap.c_allocator) orelse "";
        defer if (txt.len > 0) std.heap.c_allocator.free(txt);
        if (txt.len > 0 or media_paths.len > 0) {
            session.pushChatEntry(.user_prompt, txt, media_paths);
        }
        return;
    }
    if (std.mem.eql(u8, item_type, "reasoning")) {
        const full_txt = extractReasoningFullText(item, std.heap.c_allocator) orelse "";
        defer if (full_txt.len > 0) std.heap.c_allocator.free(full_txt);
        if (full_txt.len > 0) {
            var dur_buf: [48]u8 = undefined;
            const dur_lbl = computeReasoningDurationLabel(item, 0, 0, &dur_buf);
            session.pushChatEntry(.thinking, full_txt, dur_lbl);
        }
        return;
    }
    if (std.mem.eql(u8, item_type, "commandExecution")) {
        const raw_cmd = agy_client.getJsonString(item, "command") orelse "command";
        const disp = cleanCodexCommand(raw_cmd);
        var sum_buf: [128]u8 = undefined;
        const sum = extractCommandActionSummary(item, &sum_buf);
        const agg_out = agy_client.getJsonString(item, "aggregatedOutput") orelse "";
        var exit_code: i16 = 0;
        if (item.get("exitCode")) |ec_val| {
            switch (ec_val) {
                .integer => |n| exit_code = @intCast(std.math.clamp(n, -32768, 32767)),
                else => {},
            }
        }
        session.attachShellCommandResult(disp, sum, std.mem.trim(u8, agg_out, " \t\r\n"), exit_code);
        return;
    }
    if (std.mem.eql(u8, item_type, "agentMessage") or std.mem.eql(u8, item_type, "plan")) {
        const txt = agy_client.getJsonString(item, "text") orelse "";
        if (txt.len > 0) {
            session.pushChatEntry(.assistant_markdown, txt, "");
        }
        return;
    }
    _ = pushCodexNonStreamingToolItem(session, item, item_type);
}

fn pushCodexNonStreamingToolItem(session: *agy_client.AgySession, item: std.json.ObjectMap, item_type: []const u8) bool {
    if (std.mem.eql(u8, item_type, "fileChange")) {
        const changes = getJsonArray(item, "changes") orelse return false;
        var any = false;
        for (changes) |ch_val| {
            if (ch_val != .object) continue;
            const path = agy_client.getJsonString(ch_val.object, "path") orelse continue;
            var tool_name: []const u8 = "edit_file";
            var summary: []const u8 = "";
            if (getJsonObject(ch_val.object, "kind")) |k_obj| {
                const ktype = agy_client.getJsonString(k_obj, "type") orelse "";
                if (std.mem.eql(u8, ktype, "add")) {
                    tool_name = "write_file";
                } else if (std.mem.eql(u8, ktype, "delete")) {
                    summary = "Deleted file";
                }
            }
            session.pushToolCallEntry(tool_name, summary, path);
            any = true;
        }
        if (any) {
            session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
            session.ui_generation +%= 1;
        }
        return any;
    }
    if (std.mem.eql(u8, item_type, "mcpToolCall")) {
        const server = agy_client.getJsonString(item, "server") orelse "";
        const tool_name = agy_client.getJsonString(item, "tool") orelse "mcp_tool";
        session.pushToolCallEntry(tool_name, server, "");
        session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
        session.ui_generation +%= 1;
        return true;
    }
    if (std.mem.eql(u8, item_type, "webSearch")) {
        const q = agy_client.getJsonString(item, "query") orelse "";
        session.pushToolCallEntry("search_web", q, "");
        session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
        session.ui_generation +%= 1;
        return true;
    }
    if (std.mem.eql(u8, item_type, "collabAgentToolCall")) {
        const prompt = agy_client.getJsonString(item, "prompt") orelse
            (agy_client.getJsonString(item, "tool") orelse "Subagent");
        session.pushToolCallEntry("invoke_subagent", prompt, "");
        session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
        session.ui_generation +%= 1;
        return true;
    }
    if (std.mem.eql(u8, item_type, "imageView")) {
        const path = agy_client.getJsonString(item, "path") orelse "";
        if (path.len > 0) {
            session.pushToolCallEntry("view_file", "View image", path);
            session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 2);
            session.ui_generation +%= 1;
            return true;
        }
    }
    return false;
}

fn extractCodexUserContentText(item: std.json.ObjectMap, alloc: std.mem.Allocator) ?[]u8 {
    const content_arr = getJsonArray(item, "content") orelse return null;
    var list = std.ArrayList(u8).empty;
    for (content_arr) |c_val| {
        if (c_val != .object) continue;
        const c_obj = c_val.object;
        const tp = agy_client.getJsonString(c_obj, "type") orelse "";
        if (std.mem.eql(u8, tp, "text")) {
            const txt = agy_client.getJsonString(c_obj, "text") orelse continue;
            const trimmed = std.mem.trim(u8, txt, " \t\r\n");
            if (trimmed.len > 0) {
                if (list.items.len > 0) list.appendSlice(alloc, "\n") catch {
                    list.deinit(alloc);
                    return null;
                };
                list.appendSlice(alloc, trimmed) catch {
                    list.deinit(alloc);
                    return null;
                };
            }
        }
    }
    if (list.items.len == 0) {
        list.deinit(alloc);
        return null;
    }
    return list.toOwnedSlice(alloc) catch null;
}

fn extractCodexUserContentMedia(item: std.json.ObjectMap, out_buf: *[1024]u8) []const u8 {
    const content_arr = getJsonArray(item, "content") orelse return "";
    var pos: usize = 0;
    for (content_arr) |c_val| {
        if (c_val != .object) continue;
        const c_obj = c_val.object;
        const tp = agy_client.getJsonString(c_obj, "type") orelse "";
        if (std.mem.eql(u8, tp, "localImage")) {
            const p = agy_client.getJsonString(c_obj, "path") orelse continue;
            if (p.len > 0) {
                if (pos > 0) agy_client.appendFixedSlice(out_buf, &pos, "\n");
                agy_client.appendFixedSlice(out_buf, &pos, p);
            }
        }
    }
    return out_buf[0..pos];
}

fn extractReasoningFullText(item: std.json.ObjectMap, alloc: std.mem.Allocator) ?[]u8 {
    var list = std.ArrayList(u8).empty;

    if (getJsonArray(item, "summary")) |sum_arr| {
        for (sum_arr) |s_val| {
            if (s_val != .string) continue;
            const trimmed = std.mem.trim(u8, s_val.string, " \t\r\n");
            if (trimmed.len > 0) {
                if (list.items.len > 0) list.appendSlice(alloc, "\n\n") catch {
                    list.deinit(alloc);
                    return null;
                };
                list.appendSlice(alloc, trimmed) catch {
                    list.deinit(alloc);
                    return null;
                };
            }
        }
    }
    if (getJsonArray(item, "content")) |cnt_arr| {
        for (cnt_arr) |c_val| {
            if (c_val != .string) continue;
            const trimmed = std.mem.trim(u8, c_val.string, " \t\r\n");
            if (trimmed.len > 0) {
                if (list.items.len > 0) list.appendSlice(alloc, "\n\n") catch {
                    list.deinit(alloc);
                    return null;
                };
                list.appendSlice(alloc, trimmed) catch {
                    list.deinit(alloc);
                    return null;
                };
            }
        }
    }
    if (list.items.len == 0) {
        list.deinit(alloc);
        return null;
    }
    return list.toOwnedSlice(alloc) catch null;
}

fn computeReasoningDurationLabel(
    item: std.json.ObjectMap,
    fallback_start_ms: i64,
    fallback_now_ms: i64,
    out_buf: *[48]u8,
) []const u8 {
    const start_ms: i64 = blk: {
        if (item.get("startedAtMs")) |v| {
            if (v == .integer) break :blk v.integer;
        }
        break :blk fallback_start_ms;
    };
    const end_ms: i64 = blk: {
        if (item.get("completedAtMs")) |v| {
            if (v == .integer) break :blk v.integer;
        }
        break :blk fallback_now_ms;
    };
    if (start_ms > 0 and end_ms >= start_ms) {
        const diff_ms: u64 = @intCast(end_ms - start_ms);
        const secs = (diff_ms + 500) / 1000;
        if (secs == 0) return "Thought for <1s";
        if (secs < 60) return std.fmt.bufPrint(out_buf, "Thought for {d}s", .{secs}) catch "Thought";
        const mins = secs / 60;
        const rem = secs % 60;
        if (rem == 0) return std.fmt.bufPrint(out_buf, "Thought for {d}m", .{mins}) catch "Thought";
        return std.fmt.bufPrint(out_buf, "Thought for {d}m {d}s", .{ mins, rem }) catch "Thought";
    }
    return "Thought";
}

fn extractCommandActionSummary(item: std.json.ObjectMap, out_buf: *[128]u8) []const u8 {
    const acts = getJsonArray(item, "commandActions") orelse return "";
    if (acts.len == 0 or acts[0] != .object) return "";
    const a0 = acts[0].object;
    const tp = agy_client.getJsonString(a0, "type") orelse return "";
    if (std.mem.eql(u8, tp, "read")) {
        const name = agy_client.getJsonString(a0, "name") orelse agy_client.getJsonString(a0, "path") orelse return "";
        return std.fmt.bufPrint(out_buf, "Read {s}", .{name}) catch "";
    }
    if (std.mem.eql(u8, tp, "search")) {
        const q = agy_client.getJsonString(a0, "query") orelse return "Search";
        return std.fmt.bufPrint(out_buf, "Search {s}", .{q}) catch "Search";
    }
    if (std.mem.eql(u8, tp, "listFiles")) {
        const p = agy_client.getJsonString(a0, "path") orelse ".";
        return std.fmt.bufPrint(out_buf, "List {s}", .{p}) catch "List files";
    }
    return "";
}

pub fn cleanCodexCommand(raw_cmd: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw_cmd, " \t\r\n");
    const prefixes = [_][]const u8{
        "/bin/zsh -lc ",
        "/bin/bash -lc ",
        "/bin/sh -lc ",
        "zsh -lc ",
        "bash -lc ",
        "sh -lc ",
    };
    for (prefixes) |pfx| {
        if (std.mem.startsWith(u8, trimmed, pfx)) {
            var inner = std.mem.trim(u8, trimmed[pfx.len..], " \t");
            if (inner.len >= 2 and ((inner[0] == '\'' and inner[inner.len - 1] == '\'') or
                (inner[0] == '"' and inner[inner.len - 1] == '"')))
            {
                inner = inner[1 .. inner.len - 1];
            }
            if (inner.len > 0) return inner;
        }
    }
    return trimmed;
}

fn firstLineTrimmed(s: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    const nl = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    return std.mem.trim(u8, trimmed[0..nl], " \t");
}

// ============================================================================
// Unit Tests
// ============================================================================

test "codex_client: handshake, model/list, thread/list, turn/start policies, and streaming notifications" {
    const alloc = std.testing.allocator;
    var session = agy_client.AgySession.initWithProvider(.codex);
    defer session.deinit();
    session.syncWorkspaceRoot("/Users/dev/editor");

    try std.testing.expectEqual(agy_client.AgentProvider.codex, session.provider);
    try std.testing.expectEqualStrings("Codex", session.provider.shortBadge());
    try std.testing.expectEqualStrings("GPT-6.2-Sol", session.activeModelLabel());
    try std.testing.expectEqualStrings("gpt-6.2-sol", session.activeModelEnum());

    session.codex.mock_connected = true;
    session.ensureModelsLoaded();
    session.ensureConversationsLoaded();
    try std.testing.expect(session.codex.init_sent);
    try std.testing.expect(session.codex.hasPendingWork());

    // Clear initial request bytes after checking initialize was queued
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"method\":\"initialize\"") != null);
    const init_id = session.codex.init_req_id;
    session.codex.tx_buf.clearRetainingCapacity();
    session.codex.tx_sent = 0;

    // 1. Feed initialize result -> should emit `initialized`, `model/list`, and `thread/list`
    var init_resp_buf: [256]u8 = undefined;
    const init_resp = try std.fmt.bufPrint(&init_resp_buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"userAgent\":\"codex\"}}}}\n", .{init_id});
    try std.testing.expect(session.codex.feedStdoutBytes(&session, init_resp, 1000));
    try std.testing.expect(session.codex.initialized);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"method\":\"initialized\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"method\":\"model/list\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"method\":\"thread/list\"") != null);

    // 2. Feed model/list response (hidden filtered out, default selected)
    const models_id = session.codex.models_req_id;
    var models_resp_buf: [1024]u8 = undefined;
    const models_resp = try std.fmt.bufPrint(
        &models_resp_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"data\":[{{\"id\":\"hidden-m\",\"model\":\"hidden-m\",\"displayName\":\"Hidden\",\"hidden\":true,\"isDefault\":false,\"defaultReasoningEffort\":\"low\"}},{{\"id\":\"gpt-6.2-astra\",\"model\":\"gpt-6.2-astra\",\"displayName\":\"GPT-6.2-Astra\",\"hidden\":false,\"isDefault\":false,\"defaultReasoningEffort\":\"high\"}},{{\"id\":\"gpt-6.2-sol\",\"model\":\"gpt-6.2-sol\",\"displayName\":\"GPT-6.2-Sol\",\"hidden\":false,\"isDefault\":true,\"defaultReasoningEffort\":\"medium\"}}]}}}}\n",
        .{models_id},
    );
    try std.testing.expect(session.codex.feedStdoutBytes(&session, models_resp, 1010));
    try std.testing.expect(session.models_fetched);
    try std.testing.expectEqual(@as(usize, 2), session.model_count);
    try std.testing.expectEqualStrings("gpt-6.2-sol", session.activeModelEnum());
    try std.testing.expectEqual(agy_client.AgyEffort.medium, session.effort);

    // 3. Feed thread/list response (subagent + ephemeral filtered out, sorted newest first)
    const threads_id = session.codex.threads_req_id;
    var threads_resp_buf: [1536]u8 = undefined;
    const threads_resp = try std.fmt.bufPrint(
        &threads_resp_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"data\":[{{\"id\":\"t-sub\",\"parentThreadId\":\"t-1\",\"ephemeral\":false,\"name\":\"Subagent\",\"preview\":\"\",\"cwd\":\"/Users/dev/editor\",\"updatedAt\":1795000000,\"createdAt\":1795000000,\"status\":{{\"type\":\"idle\"}}}},{{\"id\":\"t-eph\",\"parentThreadId\":null,\"ephemeral\":true,\"name\":\"Temp\",\"preview\":\"\",\"cwd\":\"/Users/dev/editor\",\"updatedAt\":1795000000,\"createdAt\":1795000000,\"status\":{{\"type\":\"idle\"}}}},{{\"id\":\"t-old\",\"parentThreadId\":null,\"ephemeral\":false,\"name\":\"\",\"preview\":\"Older prompt\\nLine 2\",\"cwd\":\"/Users/dev/other\",\"updatedAt\":1794000000,\"createdAt\":1794000000,\"status\":{{\"type\":\"idle\"}}}},{{\"id\":\"t-new\",\"parentThreadId\":null,\"ephemeral\":false,\"name\":\"Refactor Panel\",\"preview\":\"Refactor\",\"cwd\":\"/Users/dev/editor\",\"updatedAt\":1794887962,\"createdAt\":1794887000,\"status\":{{\"type\":\"notLoaded\"}}}}]}}}}\n",
        .{threads_id},
    );
    try std.testing.expect(session.codex.feedStdoutBytes(&session, threads_resp, 1020));
    try std.testing.expect(session.conversations_fetched);
    try std.testing.expectEqual(@as(usize, 2), session.conversation_count);
    try std.testing.expectEqualStrings("t-new", session.conversations[0].id());
    try std.testing.expectEqualStrings("Refactor Panel", session.conversations[0].title());
    try std.testing.expect(session.conversations[0].matches_cwd);
    try std.testing.expectEqualStrings("t-old", session.conversations[1].id());
    try std.testing.expectEqualStrings("Older prompt", session.conversations[1].title());
    try std.testing.expect(!session.conversations[1].matches_cwd);

    // 4. Send user prompt with localImage attachment -> triggers thread/start, then turn/start
    try std.testing.expect(session.addImageAttachmentFromFile("/tmp/test.png", "test.png", "image/png", 10, 10, 128));
    session.mode = .plan;
    session.effort = .xhigh;
    session.codex.tx_buf.clearRetainingCapacity();
    try std.testing.expect(session.sendUserPrompt("Inspect cards"));
    try std.testing.expect(session.is_running_turn);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"method\":\"thread/start\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"sandbox\":\"read-only\"") != null);

    const ts_id = session.codex.thread_start_req_id;
    session.codex.tx_buf.clearRetainingCapacity();
    var ts_resp_buf: [256]u8 = undefined;
    const ts_resp = try std.fmt.bufPrint(&ts_resp_buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"thread\":{{\"id\":\"thread-abc\"}}}}}}\n", .{ts_id});
    try std.testing.expect(session.codex.feedStdoutBytes(&session, ts_resp, 1030));
    try std.testing.expectEqualStrings("thread-abc", session.conversationId());
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"method\":\"turn/start\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"type\":\"localImage\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"effort\":\"xhigh\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"type\":\"readOnly\"") != null);

    // Confirm turn/start response clears turn_start_req_id
    const turn_start_id = session.codex.turn_start_req_id;
    var turn_resp_buf: [256]u8 = undefined;
    const turn_resp = try std.fmt.bufPrint(&turn_resp_buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"turn\":{{\"id\":\"turn-1\",\"status\":\"inProgress\"}}}}}}\n", .{turn_start_id});
    try std.testing.expect(session.codex.feedStdoutBytes(&session, turn_resp, 1040));

    // 5. Feed streaming notifications split across partial chunks
    const stream_events =
        \\{"method":"turn/started","params":{"threadId":"thread-abc","turn":{"id":"turn-1"}}}
        \\{"method":"item/started","params":{"threadId":"thread-abc","turnId":"turn-1","item":{"type":"userMessage","id":"u1","content":[{"type":"text","text":"Inspect cards"}]}}}
        \\{"method":"item/started","params":{"threadId":"thread-abc","turnId":"turn-1","item":{"type":"reasoning","id":"r1","summary":[],"content":[]}}}
        \\{"method":"item/reasoning/summaryTextDelta","params":{"threadId":"thread-abc","turnId":"turn-1","itemId":"r1","delta":"Checking cards.zig","summaryIndex":0}}
        \\{"method":"item/completed","params":{"threadId":"thread-abc","turnId":"turn-1","item":{"type":"reasoning","id":"r1","startedAtMs":1000,"completedAtMs":3200,"summary":["Checking cards.zig"],"content":[]}}}
        \\{"method":"item/started","params":{"threadId":"thread-abc","turnId":"turn-1","item":{"type":"commandExecution","id":"c1","command":"/bin/zsh -lc 'zig build test'","commandActions":[]}}}
        \\{"method":"item/commandExecution/outputDelta","params":{"threadId":"thread-abc","turnId":"turn-1","itemId":"c1","delta":"All tests passed."}}
        \\{"method":"item/completed","params":{"threadId":"thread-abc","turnId":"turn-1","item":{"type":"commandExecution","id":"c1","command":"/bin/zsh -lc 'zig build test'","exitCode":0,"aggregatedOutput":"All tests passed."}}}
        \\{"method":"item/completed","params":{"threadId":"thread-abc","turnId":"turn-1","item":{"type":"fileChange","id":"f1","changes":[{"path":"/Users/dev/editor/src/ui/cards.zig","kind":{"type":"update","move_path":null},"diff":""}],"status":"completed"}}}
        \\{"method":"item/agentMessage/delta","params":{"threadId":"thread-abc","turnId":"turn-1","itemId":"m1","delta":"Updated "}}
        \\{"method":"item/agentMessage/delta","params":{"threadId":"thread-abc","turnId":"turn-1","itemId":"m1","delta":"`cards.zig`."}}
        \\{"method":"item/completed","params":{"threadId":"thread-abc","turnId":"turn-1","item":{"type":"agentMessage","id":"m1","text":"Updated `cards.zig`."}}}
        \\{"method":"thread/tokenUsage/updated","params":{"threadId":"thread-abc","turnId":"turn-1","tokenUsage":{"total":{"totalTokens":2500,"inputTokens":2000,"cachedInputTokens":500,"cacheWriteInputTokens":0,"outputTokens":400,"reasoningOutputTokens":100},"last":{"totalTokens":2500,"inputTokens":2000,"cachedInputTokens":500,"cacheWriteInputTokens":0,"outputTokens":400,"reasoningOutputTokens":100},"modelContextWindow":200000}}}
        \\{"method":"turn/completed","params":{"threadId":"thread-abc","turn":{"id":"turn-1","status":"completed","error":null}}}
        \\
    ;
    // Feed in 2 arbitrary mid-line chunks to verify partial line buffering
    const mid = stream_events.len / 2;
    _ = session.codex.feedStdoutBytes(&session, stream_events[0..mid], 2000);
    _ = session.codex.feedStdoutBytes(&session, stream_events[mid..], 3200);

    try std.testing.expect(!session.is_running_turn);
    try std.testing.expect(session.turn_completed_flag);
    try std.testing.expect(!session.codex.hasPendingWork());
    try std.testing.expectEqual(@as(u64, 2500), session.usage.total_tokens);
    try std.testing.expectEqual(@as(u64, 100), session.usage.thinking_tokens);

    const entries = session.chatEntries();
    try std.testing.expectEqual(@as(usize, 5), entries.len);
    try std.testing.expectEqual(agy_client.ChatEntryKind.user_prompt, entries[0].kind);
    try std.testing.expectEqual(agy_client.ChatEntryKind.thinking, entries[1].kind);
    try std.testing.expectEqualStrings("Checking cards.zig", session.entryText(entries[1]));
    try std.testing.expectEqualStrings("Thought for 2s", session.entryAuxText(entries[1]));
    try std.testing.expectEqual(agy_client.ChatEntryKind.shell_command, entries[2].kind);
    try std.testing.expectEqualStrings("zig build test", session.entryText(entries[2]));
    try std.testing.expectEqualStrings("All tests passed.", session.entryDetailText(entries[2]));
    try std.testing.expectEqual(@as(i16, 0), entries[2].exit_code);
    try std.testing.expectEqual(agy_client.ChatEntryKind.tool_call, entries[3].kind);
    var rel_buf: [256]u8 = undefined;
    const tinfo = session.classifyToolEntry(entries[3], &rel_buf);
    try std.testing.expectEqual(agy_client.ToolDisplayKind.edit, tinfo.kind);
    try std.testing.expectEqualStrings("src/ui/cards.zig", tinfo.diff_path);
    try std.testing.expectEqual(agy_client.ChatEntryKind.assistant_markdown, entries[4].kind);
    try std.testing.expectEqualStrings("Updated `cards.zig`.", session.entryText(entries[4]));

    // 6. Verify TurnStartParams payload across Fast (workspaceWrite) and Auto (dangerFullAccess) modes
    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(alloc);
    session.mode = .accept_edits;
    try CodexRuntime.buildTurnStartParamsPayload(&session, "hi", &.{}, &payload, alloc);
    try std.testing.expect(std.mem.indexOf(u8, payload.items, "\"approvalPolicy\":\"never\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload.items, "\"type\":\"workspaceWrite\"") != null);

    payload.clearRetainingCapacity();
    session.mode = .auto;
    try CodexRuntime.buildTurnStartParamsPayload(&session, "hi", &.{}, &payload, alloc);
    try std.testing.expect(std.mem.indexOf(u8, payload.items, "\"type\":\"dangerFullAccess\"") != null);
}

test "codex_client: requestUserInput, plan-mode command approval, and turns/list hydration" {
    var session = agy_client.AgySession.initWithProvider(.codex);
    defer session.deinit();
    session.codex.mock_connected = true;
    session.codex.initialized = true;
    session.codex.init_sent = true;
    @memcpy(session.conv_id_buf[0..8], "thread-q");
    session.conv_id_len = 8;

    // 1. Server request: item/tool/requestUserInput
    const ask_req =
        \\{"method":"item/tool/requestUserInput","id":77,"params":{"threadId":"thread-q","turnId":"turn-1","itemId":"it-1","isBlocking":true,"autoResolutionMs":null,"questions":[{"id":"q_scope","header":"Scope","question":"Which module?","isOther":true,"isSecret":false,"options":[{"label":"(Recommended) UI","description":"src/ui/"},{"label":"App","description":"src/app/"}]}]}}
        \\
    ;
    try std.testing.expect(session.codex.feedStdoutBytes(&session, ask_req, 5000));
    try std.testing.expect(session.pending_question.active);
    try std.testing.expectEqual(@as(usize, 1), session.pending_question.question_count);
    try std.testing.expect(session.pending_question.questions[0].isOptionSelected(0));

    session.pending_question.questions[0].selectOption(1);
    session.codex.tx_buf.clearRetainingCapacity();
    try std.testing.expect(session.submitQuestionResponse(false));
    try std.testing.expect(!session.pending_question.active);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"id\":77") != null);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"q_scope\":{\"answers\":[\"App\"]}") != null);

    // 2. Plan-mode command approval request surfaces card; Fast mode auto-accepts
    session.mode = .accept_edits;
    session.codex.tx_buf.clearRetainingCapacity();
    const cmd_req_auto =
        \\{"method":"item/commandExecution/requestApproval","id":"req-9","params":{"kind":"command","threadId":"thread-q","turnId":"turn-1","itemId":"c2","startedAtMs":5100,"environmentId":null,"command":"zig build test"}}
        \\
    ;
    _ = session.codex.feedStdoutBytes(&session, cmd_req_auto, 5100);
    try std.testing.expect(!session.pending_question.active);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"id\":\"req-9\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"decision\":\"accept\"") != null);

    session.mode = .plan;
    session.codex.tx_buf.clearRetainingCapacity();
    const cmd_req_plan =
        \\{"method":"item/commandExecution/requestApproval","id":88,"params":{"kind":"command","threadId":"thread-q","turnId":"turn-1","itemId":"c3","startedAtMs":5200,"environmentId":null,"command":"rm -rf tmp_dir"}}
        \\
    ;
    try std.testing.expect(session.codex.feedStdoutBytes(&session, cmd_req_plan, 5200));
    try std.testing.expect(session.pending_question.active);
    session.pending_question.questions[0].selectOption(2); // Decline
    try std.testing.expect(session.submitQuestionResponse(false));
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"id\":88") != null);
    try std.testing.expect(std.mem.indexOf(u8, session.codex.tx_buf.items, "\"decision\":\"decline\"") != null);

    // 3. loadConversation + thread/turns/list descending order hydration
    try std.testing.expect(session.loadConversation("thread-q"));
    const turns_id = session.codex.turns_list_req_id;
    var turns_resp_buf: [1536]u8 = undefined;
    const turns_resp = try std.fmt.bufPrint(
        &turns_resp_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"data\":[{{\"id\":\"turn-2\",\"status\":\"completed\",\"error\":null,\"items\":[{{\"type\":\"userMessage\",\"id\":\"u2\",\"content\":[{{\"type\":\"text\",\"text\":\"Second\"}}]}},{{\"type\":\"agentMessage\",\"id\":\"a2\",\"text\":\"Answer 2\"}}]}},{{\"id\":\"turn-1\",\"status\":\"completed\",\"error\":null,\"items\":[{{\"type\":\"userMessage\",\"id\":\"u1\",\"content\":[{{\"type\":\"text\",\"text\":\"First\"}}]}},{{\"type\":\"agentMessage\",\"id\":\"a1\",\"text\":\"Answer 1\"}}]}}]}}}}\n",
        .{turns_id},
    );
    try std.testing.expect(session.codex.feedStdoutBytes(&session, turns_resp, 5300));
    try std.testing.expect(!session.loading_conversation);
    try std.testing.expectEqual(@as(usize, 4), session.chatEntries().len);
    try std.testing.expectEqualStrings("First", session.entryText(session.chatEntries()[0]));
    try std.testing.expectEqualStrings("Answer 1", session.entryText(session.chatEntries()[1]));
    try std.testing.expectEqualStrings("Second", session.entryText(session.chatEntries()[2]));
    try std.testing.expectEqualStrings("Answer 2", session.entryText(session.chatEntries()[3]));
}

test "codex_client: non-blocking POSIX pipe partial-line streaming" {
    if (comptime !is_posix_desktop) return;
    var in_fds: [2]c_int = undefined;
    var out_fds: [2]c_int = undefined;
    if (posix_c.pipe(&in_fds) != 0) return error.UnexpectedPipeError;
    defer {
        _ = posix_c.close(in_fds[0]);
    }
    if (posix_c.pipe(&out_fds) != 0) {
        _ = posix_c.close(in_fds[1]);
        return error.UnexpectedPipeError;
    }
    defer {
        _ = posix_c.close(out_fds[1]);
    }

    var session = agy_client.AgySession.initWithProvider(.codex);
    defer session.deinit();
    session.codex.attachTestPipes(in_fds[1], out_fds[0]);
    session.codex.initialized = true;
    session.codex.init_sent = true;

    const part1 = "{\"method\":\"item/agentMessage/delta\",\"params\":{\"threadId\":\"\",\"turnId\":\"t1\",";
    const part2 = "\"itemId\":\"m1\",\"delta\":\"Hello from pipe\"}}\n";
    _ = posix_c.write(out_fds[1], part1.ptr, part1.len);
    // Partial line produces no entry yet and returns false without blocking
    try std.testing.expect(!session.pollWithHint(100, false));
    try std.testing.expectEqual(@as(usize, 0), session.chatEntries().len);

    _ = posix_c.write(out_fds[1], part2.ptr, part2.len);
    try std.testing.expect(session.pollWithHint(110, false));
    try std.testing.expectEqual(@as(usize, 1), session.chatEntries().len);
    try std.testing.expectEqualStrings("Hello from pipe", session.entryText(session.chatEntries()[0]));
}

test "codex_client: offline session_index discovery honors writable DocumentsRoot" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var abs_buf: [512]u8 = undefined;
    const abs_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &abs_buf);
    const tmp_path = abs_buf[0..abs_len];

    var prev_docs_buf: [512]u8 = undefined;
    const prev_docs_s = platform.bundle.getDocumentsRoot();
    const prev_docs_len = @min(prev_docs_s.len, prev_docs_buf.len);
    @memcpy(prev_docs_buf[0..prev_docs_len], prev_docs_s[0..prev_docs_len]);
    platform.bundle.setDocumentsRoot(tmp_path);
    defer platform.bundle.setDocumentsRoot(prev_docs_buf[0..prev_docs_len]);

    try std.testing.expect(platform.fs_util.mkdirRecursiveInDir(tmp_path, ".codex"));
    var idx_buf: [1024]u8 = undefined;
    const idx_z = try platform.bundle.bufPrintZ(&idx_buf, "{s}/.codex/session_index.jsonl", .{tmp_path});
    try std.testing.expect(platform.fs_util.writeRawFileZ(
        idx_z.ptr,
        "{\"id\":\"thr_ios_1\",\"thread_name\":\"iOS Sandbox Session\",\"updated_at\":\"2026-11-22T00:00:00Z\"}\n",
    ));

    var session = agy_client.AgySession.initWithProvider(.codex);
    defer session.deinit();
    try std.testing.expect(loadCodexOfflineConversations(&session));
    try std.testing.expectEqual(@as(usize, 1), session.conversation_count);
    try std.testing.expectEqualStrings("thr_ios_1", session.conversations[0].id());
    try std.testing.expectEqualStrings("iOS Sandbox Session", session.conversations[0].title());
}
