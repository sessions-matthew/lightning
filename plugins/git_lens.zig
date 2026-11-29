//! Native Zig `.dylib` Editor Plugin: Git Source Control & Diff Lens (`plugins/git_lens.zig`).
//!
//! Features:
//!   - Dedicated Activity Bar Source Control view (`.sidebar_icon = .git`).
//!   - Queries shared host Git status, branch, and commit history via `ctx.getGitStatus()`.
//!   - Dispatches Git working-tree actions via host `ctx.gitAction(...)` (zero duplicate subprocesses).
//!   - Interactive Staging (`+`), Unstaging (`-`, `Unstage All`), Discard (`↺`), and Multiline Commit input.
//!   - Collapsible `STAGED CHANGES`, `CHANGES`, `COMMITS` history tree, and `BLAME & DIFF LENS` inspector.
//!   - Status bar blame badge showing the author & short commit hash of the current line.

const std = @import("std");
const sdk = @import("plugin_sdk");

const GitLensState = struct {
    initialized: bool = false,
    git_installed: bool = false,

    // Collapsible section states
    sec_staged: bool = true,
    sec_changes: bool = true,
    sec_commits: bool = true,
    sec_blame: bool = true,

    // Deferred stage-all confirmation & action state (preserves Pass.input == Pass.paint layout determinism)
    confirm_stage_all: bool = false,
    next_confirm_stage_all: bool = false,
    pending_stage_all_toggle: bool = false,
    has_pending_action: bool = false,
    pending_action: sdk.GitAction = .refresh,
    pending_action_arg: sdk.InlineString(512) = .{},
    pending_save_dirty: bool = false,
    pending_reload_disk: bool = false,
    pending_stage_all_before_commit: bool = false,

    // Source Control UI state (actual files & commits are streamed directly from host snapshot)
    branch: sdk.InlineString(64) = .{},
    commit_msg: sdk.InlineString(512) = .{},
    expanded_commits: [128]u64 = @splat(0),
    expanded_commit_count: u16 = 0,
    pending_toggle_commit: sdk.InlineString(40) = .{},
    pending_load_files_hash: sdk.InlineString(40) = .{},
    pending_load_more: bool = false,

    // Blame & Diff Lens state
    last_queried_line: u32 = 0,
    last_queried_file_hash: u64 = 0,
    commit_sha: sdk.InlineString(16) = .{},
    author: sdk.InlineString(64) = .{},
    summary: sdk.InlineString(128) = .{},
    diff_hunk: sdk.InlineString(512) = .{},
    last_status: sdk.InlineString(128) = .{},

    fn isCommitExpanded(self: *const GitLensState, commit_hash: []const u8) bool {
        const h = std.hash.Fnv1a_64.hash(commit_hash);
        for (self.expanded_commits[0..self.expanded_commit_count]) |eh| {
            if (eh == h) return true;
        }
        return false;
    }

    fn setCommitExpanded(self: *GitLensState, commit_hash: []const u8, expanded: bool) void {
        const h = std.hash.Fnv1a_64.hash(commit_hash);
        for (self.expanded_commits[0..self.expanded_commit_count], 0..) |eh, idx| {
            if (eh == h) {
                if (!expanded) {
                    var j = idx;
                    while (j + 1 < self.expanded_commit_count) : (j += 1) {
                        self.expanded_commits[j] = self.expanded_commits[j + 1];
                    }
                    self.expanded_commit_count -= 1;
                }
                return;
            }
        }
        if (expanded) {
            if (self.expanded_commit_count >= self.expanded_commits.len) {
                var j: usize = 0;
                while (j + 1 < self.expanded_commit_count) : (j += 1) {
                    self.expanded_commits[j] = self.expanded_commits[j + 1];
                }
                self.expanded_commit_count -= 1;
            }
            self.expanded_commits[self.expanded_commit_count] = h;
            self.expanded_commit_count += 1;
        }
    }

    fn toggleCommitExpanded(self: *GitLensState, commit_hash: []const u8) bool {
        const next = !self.isCommitExpanded(commit_hash);
        self.setCommitExpanded(commit_hash, next);
        return next;
    }

    fn queueAction(
        self: *GitLensState,
        ctx: *sdk.PluginContext,
        action: sdk.GitAction,
        arg: []const u8,
        save_dirty: bool,
        reload_disk: bool,
    ) void {
        self.has_pending_action = true;
        self.pending_action = action;
        self.pending_action_arg.set(arg);
        self.pending_save_dirty = save_dirty;
        self.pending_reload_disk = reload_disk;
        self.pending_stage_all_before_commit = false;
        ctx.requestContinuousRedraw();
    }
};

comptime {
    std.debug.assert(@sizeOf(GitLensState) <= 8192);
}

const GitLensIoState = struct {
    blame_poller: sdk.SubprocessPoller(1024) = .{},
    diff_poller: sdk.SubprocessPoller(1024) = .{},
    blame_line: u32 = 0,
    blame_notify: bool = false,
    diff_notify: bool = false,
};

comptime {
    std.debug.assert(@sizeOf(GitLensIoState) <= 8192);
}

fn quoteShellArg(out_buf: []u8, arg: []const u8) ?[]const u8 {
    for (arg) |ch| {
        if (ch == 0 or ch == '\r' or ch == '\n') return null;
    }
    if (comptime @import("builtin").os.tag == .windows) {
        for (arg) |ch| {
            switch (ch) {
                '"', '%', '&', '|', '<', '>', '^' => return null,
                else => {},
            }
        }
        return std.fmt.bufPrint(out_buf, "\"{s}\"", .{arg}) catch null;
    } else {
        var w: usize = 0;
        if (w >= out_buf.len) return null;
        out_buf[w] = '\'';
        w += 1;
        for (arg) |ch| {
            if (ch == '\'') {
                if (w + 4 > out_buf.len) return null;
                @memcpy(out_buf[w .. w + 4], "'\\''");
                w += 4;
            } else {
                if (w >= out_buf.len) return null;
                out_buf[w] = ch;
                w += 1;
            }
        }
        if (w >= out_buf.len) return null;
        out_buf[w] = '\'';
        w += 1;
        return out_buf[0..w];
    }
}

fn probeBinary(name: []const u8) bool {
    return sdk.fs_util.hasExecutableInPath(name);
}

fn syncBranchFromHost(ctx: *sdk.PluginContext, st: *GitLensState) void {
    var snap: sdk.GitStatusSnapshot = .{};
    if (ctx.getGitStatus(&snap)) {
        st.branch.set(snap.branch.toZig());
    }
}

fn ensureInitialized(ctx: *sdk.PluginContext, state: *GitLensState) void {
    if (state.initialized) return;
    state.initialized = true;
    state.git_installed = probeBinary("git");
    state.sec_staged = true;
    state.sec_changes = true;
    state.sec_commits = true;
    state.sec_blame = true;
    syncBranchFromHost(ctx, state);
}

fn parseGitBlamePorcelain(output: []const u8, state: *GitLensState) void {
    if (output.len == 0) return;
    var lines = std.mem.splitScalar(u8, output, '\n');
    if (lines.next()) |first_line| {
        if (first_line.len >= 8) {
            state.commit_sha.set(first_line[0..8]);
        }
    }
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "author ")) {
            state.author.set(line["author ".len..]);
        } else if (std.mem.startsWith(u8, line, "summary ")) {
            state.summary.set(line["summary ".len..]);
        }
    }
}

fn requestGitBlame(
    ctx: *sdk.PluginContext,
    state: *GitLensState,
    io: *GitLensIoState,
    file_path: []const u8,
    line_1based: u32,
    notify: bool,
) void {
    state.last_queried_line = line_1based;
    state.last_queried_file_hash = std.hash.Fnv1a_64.hash(file_path);
    if (!state.git_installed or file_path.len == 0 or file_path[0] == '*') return;

    var q_path_buf: [512]u8 = undefined;
    const q_path = quoteShellArg(&q_path_buf, file_path) orelse return;

    var cmd_buf: [768]u8 = undefined;
    const err_redir = if (@import("builtin").os.tag == .windows) "2>NUL" else "2>/dev/null";
    const cmd = std.fmt.bufPrint(
        &cmd_buf,
        "git --no-optional-locks blame --porcelain -L{d},{d} -- {s} " ++ err_redir,
        .{ line_1based, line_1based, q_path },
    ) catch return;

    io.blame_poller.setWorkingDir(ctx.workspaceRoot());
    io.blame_line = line_1based;
    io.blame_notify = notify;
    io.blame_poller.request(cmd);
    if (io.blame_poller.isBusy()) {
        _ = ctx.gitAction(.poll_keepalive, "");
    }
}

fn requestGitDiff(
    ctx: *sdk.PluginContext,
    state: *GitLensState,
    io: *GitLensIoState,
    file_path: []const u8,
    notify: bool,
) void {
    if (!state.git_installed or file_path.len == 0 or file_path[0] == '*') return;

    var q_path_buf: [512]u8 = undefined;
    const q_path = quoteShellArg(&q_path_buf, file_path) orelse return;

    var cmd_buf: [768]u8 = undefined;
    const err_redir = if (@import("builtin").os.tag == .windows) "2>NUL" else "2>/dev/null";
    const cmd = std.fmt.bufPrint(
        &cmd_buf,
        "git --no-optional-locks diff -U2 -- {s} " ++ err_redir,
        .{q_path},
    ) catch return;

    io.diff_poller.setWorkingDir(ctx.workspaceRoot());
    io.diff_notify = notify;
    io.diff_poller.request(cmd);
    if (io.diff_poller.isBusy()) {
        _ = ctx.gitAction(.poll_keepalive, "");
    }
}

fn splitFolderAndBasename(rel_path: []const u8) struct { folder: []const u8, name: []const u8 } {
    if (std.mem.lastIndexOfScalar(u8, rel_path, '/')) |slash_idx| {
        return .{
            .folder = if (slash_idx == 0) "." else rel_path[0..slash_idx],
            .name = rel_path[slash_idx + 1 ..],
        };
    }
    return .{ .folder = ".", .name = rel_path };
}

fn fileIconText(name: []const u8) []const u8 {
    const ext = std.fs.path.extension(name);
    if (ext.len <= 1) return "·";
    const raw = ext[1..];
    if (std.mem.eql(u8, raw, "json")) return "{}";
    if (std.mem.eql(u8, raw, "sh") or std.mem.eql(u8, raw, "zsh") or std.mem.eql(u8, raw, "bash")) return "$";
    return raw[0..@min(raw.len, 2)];
}

fn isPathActive(active_path: []const u8, rel_path: []const u8) bool {
    if (active_path.len == 0 or rel_path.len == 0) return false;
    if (std.mem.eql(u8, active_path, rel_path)) return true;
    if (active_path.len > rel_path.len and
        active_path[active_path.len - rel_path.len - 1] == '/' and
        std.mem.endsWith(u8, active_path, rel_path))
    {
        return true;
    }
    return false;
}

fn executePendingAction(ctx: *sdk.PluginContext, st: *GitLensState) void {
    if (st.pending_save_dirty) {
        ctx.syncWorkspaceGit(true, false);
    }
    if (st.pending_stage_all_before_commit) {
        _ = ctx.gitAction(.stage_all, "");
    }
    if (st.pending_action == .commit) {
        const msg = std.mem.trim(u8, st.pending_action_arg.slice(), " \t\r\n");
        if (msg.len == 0) {
            ctx.setStatusNotice("Git: Enter a commit message first");
            return;
        }
        if (ctx.gitAction(.commit, msg)) {
            st.commit_msg.clear();
            st.diff_hunk.clear();
            st.last_queried_line = 0;
            st.last_queried_file_hash = 0;
            syncBranchFromHost(ctx, st);
        } else {
            ctx.setStatusNotice("Git commit failed");
        }
        ctx.syncWorkspaceGit(false, false);
    } else {
        _ = ctx.gitAction(st.pending_action, st.pending_action_arg.slice());
        syncBranchFromHost(ctx, st);
        ctx.syncWorkspaceGit(false, st.pending_reload_disk);
    }
}

fn handleCommitRequest(ctx: *sdk.PluginContext, st: *GitLensState, staged_count: usize, unstaged_count: usize) void {
    const msg = std.mem.trim(u8, st.commit_msg.slice(), " \t\r\n");
    if (msg.len == 0) {
        ctx.setStatusNotice("Git: Enter a commit message before committing");
        return;
    }
    if (staged_count > 0) {
        st.next_confirm_stage_all = false;
        st.pending_stage_all_toggle = true;
        st.queueAction(ctx, .commit, msg, false, false);
    } else if (unstaged_count > 0) {
        st.next_confirm_stage_all = true;
        st.pending_stage_all_toggle = true;
        ctx.requestContinuousRedraw();
    } else {
        ctx.setStatusNotice("Git: Working tree clean — nothing to commit");
    }
}

fn registerCommands(ctx: *sdk.PluginContext) void {
    ctx.registerCommand(
        "git_lens.blame_line",
        "Git: Blame Active Cursor Line",
        "Git & Version Control",
        "Blame",
    );
    ctx.registerCommand(
        "git_lens.diff_file",
        "Git: Refresh File Diff Hunk Preview",
        "Git & Version Control",
        "Diff",
    );
    ctx.registerCommand(
        "git_lens.stage_active_file",
        "Git: Stage Active File",
        "Git & Version Control",
        "+",
    );
    ctx.registerCommand(
        "git_lens.unstage_all",
        "Git: Unstage All Staged Changes",
        "Git & Version Control",
        "-",
    );
    ctx.registerCommand(
        "git_lens.refresh_status",
        "Git: Refresh Source Control Status",
        "Git & Version Control",
        "↺",
    );
}

fn onInit(ctx: *sdk.PluginContext) void {
    registerCommands(ctx);
    const st = ctx.useState(GitLensState, "state", .{});
    _ = ctx.useState(GitLensIoState, "io", .{});
    ensureInitialized(ctx, st);
}

fn onDeinit(ctx: *sdk.PluginContext) void {
    const io = ctx.useState(GitLensIoState, "io", .{});
    io.blame_poller.deinit();
    io.diff_poller.deinit();
}

fn onBeforeReload(ctx: *sdk.PluginContext) void {
    const io = ctx.useState(GitLensIoState, "io", .{});
    io.blame_poller.deinit();
    io.diff_poller.deinit();
}

fn onReload(ctx: *sdk.PluginContext) void {
    registerCommands(ctx);
    const st = ctx.useState(GitLensState, "state", .{});
    _ = ctx.useState(GitLensIoState, "io", .{});
    ensureInitialized(ctx, st);
    syncBranchFromHost(ctx, st);
}

fn onBufferSave(ctx: *sdk.PluginContext, buf: sdk.BufferInfo) void {
    const st = ctx.useState(GitLensState, "state", .{});
    const io = ctx.useState(GitLensIoState, "io", .{});
    ensureInitialized(ctx, st);
    requestGitBlame(ctx, st, io, buf.file_path, @intCast(buf.cursor_line + 1), false);
    requestGitDiff(ctx, st, io, buf.file_path, false);
    _ = ctx.gitAction(.refresh, "");
    syncBranchFromHost(ctx, st);
}

fn onPollIo(ctx: *sdk.PluginContext) void {
    const st = ctx.useState(GitLensState, "state", .{});
    const io = ctx.useState(GitLensIoState, "io", .{});
    ensureInitialized(ctx, st);
    if (st.branch.len == 0) {
        syncBranchFromHost(ctx, st);
    }

    var changed = false;
    if (io.blame_poller.poll()) |payload| {
        parseGitBlamePorcelain(payload, st);
        if (io.blame_notify) {
            io.blame_notify = false;
            const msg = ctx.fmt(
                "Git Blame L{d}: [{s}] {s} — {s}",
                .{ io.blame_line, st.commit_sha.slice(), st.author.slice(), st.summary.slice() },
            );
            st.last_status.set(msg);
            ctx.setStatusNotice(msg);
        }
        changed = true;
    }
    if (io.diff_poller.poll()) |payload| {
        st.diff_hunk.set(payload);
        if (io.diff_notify) {
            io.diff_notify = false;
            const msg = ctx.fmt("Git Diff refreshed ({d} bytes)", .{st.diff_hunk.len});
            st.last_status.set(msg);
            ctx.setStatusNotice(msg);
        }
        changed = true;
    }

    if (changed) {
        ctx.requestContinuousRedraw();
    }
    if (io.blame_poller.isBusy() or io.diff_poller.isBusy()) {
        _ = ctx.gitAction(.poll_keepalive, "");
    }
}

fn onCommand(ctx: *sdk.PluginContext, cmd_id: []const u8) void {
    const st = ctx.useState(GitLensState, "state", .{});
    const io = ctx.useState(GitLensIoState, "io", .{});
    ensureInitialized(ctx, st);

    if (std.mem.eql(u8, cmd_id, "git_lens.blame_line")) {
        if (ctx.activeBuffer()) |buf| {
            const line_1based: u32 = @intCast(buf.cursor_line + 1);
            requestGitBlame(ctx, st, io, buf.file_path, line_1based, true);
        }
    } else if (std.mem.eql(u8, cmd_id, "git_lens.diff_file")) {
        if (ctx.activeBuffer()) |buf| {
            requestGitDiff(ctx, st, io, buf.file_path, true);
        }
    } else if (std.mem.eql(u8, cmd_id, "git_lens.stage_active_file")) {
        if (ctx.activeBuffer()) |buf| {
            if (buf.file_path.len > 0) {
                ctx.syncWorkspaceGit(true, false);
                _ = ctx.gitAction(.stage_path, buf.file_path);
                syncBranchFromHost(ctx, st);
                ctx.syncWorkspaceGit(false, false);
                ctx.setStatusNotice(ctx.fmt("Staged active file: {s}", .{buf.file_path}));
            }
        }
    } else if (std.mem.eql(u8, cmd_id, "git_lens.unstage_all")) {
        _ = ctx.gitAction(.unstage_all, "");
        syncBranchFromHost(ctx, st);
        ctx.syncWorkspaceGit(false, false);
        ctx.setStatusNotice("Unstaged all changes");
    } else if (std.mem.eql(u8, cmd_id, "git_lens.refresh_status")) {
        _ = ctx.gitAction(.refresh, "");
        syncBranchFromHost(ctx, st);
        ctx.syncWorkspaceGit(false, false);
        ctx.setStatusNotice("Refreshed Git status");
    } else if (std.mem.startsWith(u8, cmd_id, "git_lens.toggle_commit:")) {
        const commit_hash = cmd_id["git_lens.toggle_commit:".len..];
        if (commit_hash.len > 0) {
            const now_expanded = st.toggleCommitExpanded(commit_hash);
            if (now_expanded) {
                _ = ctx.gitAction(.load_commit_files, commit_hash);
            }
            ctx.requestContinuousRedraw();
        }
    }
}

fn renderStatusBar(ctx: *sdk.PluginContext) void {
    const st = ctx.useState(GitLensState, "state", .{});
    ensureInitialized(ctx, st);
    const sha = if (st.commit_sha.len > 0) st.commit_sha.slice() else st.branch.slice();
    const label = if (st.author.len > 0)
        ctx.fmt("git {s} ({s})##git_lens_chip", .{ sha, st.author.slice() })
    else if (sha.len > 0)
        ctx.fmt("git {s}##git_lens_chip", .{sha})
    else
        "git##git_lens_chip";
    if (ctx.ui.chip(label, false)) {
        onCommand(ctx, "git_lens.blame_line");
    }
}

const CommitRowKind = enum {
    commit,
    commit_file,
    commit_more_files,
    commit_empty_or_loading,
    commit_selected_subj,
};

const CommitTreeRow = struct {
    kind: CommitRowKind,
    commit_idx: usize,
    file_idx: usize = 0,
};

fn renderSidebar(ctx: *sdk.PluginContext) void {
    const st = ctx.useState(GitLensState, "state", .{});
    ensureInitialized(ctx, st);

    if (ctx.ui.isInputPass()) {
        if (st.pending_stage_all_toggle) {
            st.confirm_stage_all = st.next_confirm_stage_all;
            st.pending_stage_all_toggle = false;
        }
        if (st.has_pending_action) {
            st.has_pending_action = false;
            executePendingAction(ctx, st);
        }
        if (st.pending_toggle_commit.len > 0) {
            var h_buf: [40]u8 = undefined;
            const h_src = st.pending_toggle_commit.slice();
            const h_len = @min(h_src.len, h_buf.len);
            @memcpy(h_buf[0..h_len], h_src[0..h_len]);
            st.pending_toggle_commit.clear();
            const toggle_hash = h_buf[0..h_len];
            const now_expanded = st.toggleCommitExpanded(toggle_hash);
            if (now_expanded) {
                _ = ctx.gitAction(.load_commit_files, toggle_hash);
            }
        }
        if (st.pending_load_files_hash.len > 0) {
            var h_buf: [40]u8 = undefined;
            const h_src = st.pending_load_files_hash.slice();
            const h_len = @min(h_src.len, h_buf.len);
            @memcpy(h_buf[0..h_len], h_src[0..h_len]);
            st.pending_load_files_hash.clear();
            _ = ctx.gitAction(.load_commit_files, h_buf[0..h_len]);
        }
        if (st.pending_load_more) {
            st.pending_load_more = false;
            _ = ctx.gitAction(.load_more_commits, "");
        }
    }

    var snap: sdk.GitStatusSnapshot = .{};
    _ = ctx.getGitStatus(&snap);
    if (snap.branch.len > 0) {
        st.branch.set(snap.branch.toZig());
    }

    var staged_count: usize = 0;
    var unstaged_count: usize = 0;
    if (snap.files_ptr) |files_ptr| {
        for (0..snap.file_count) |i| {
            const f = files_ptr[i];
            if (f.staged) staged_count += 1;
            if (f.unstaged or f.untracked) unstaged_count += 1;
        }
    }

    const active_path = if (ctx.activeBuffer()) |b| b.file_path else "";
    const branch_name = st.branch.slice();

    // 1. Source Control Header
    if (branch_name.len > 0) {
        ctx.ui.label(ctx.fmt("SOURCE CONTROL · {s}", .{branch_name}));
    } else {
        ctx.ui.label("SOURCE CONTROL");
    }
    ctx.ui.spacer(0, 2);

    // 2. Multiline Commit Message Input & Single Commit Button
    const commit_tf = ctx.ui.textAreaInline(
        "##vc_commit_input",
        &st.commit_msg,
        "Message (Cmd+Enter to commit)...",
        64.0,
    );
    if (commit_tf.submitted) {
        handleCommitRequest(ctx, st, staged_count, unstaged_count);
    }

    const commit_label = if (staged_count > 0)
        ctx.fmt("Commit ({d} Staged)##vc_commit_btn", .{staged_count})
    else
        "Commit##vc_commit_btn";

    if (ctx.ui.button(commit_label, 0, 26)) {
        handleCommitRequest(ctx, st, staged_count, unstaged_count);
    }

    // Inline Stage-All Confirmation Prompt (when Commit pressed with 0 staged & >0 unstaged changes)
    if (st.confirm_stage_all) {
        ctx.ui.spacer(0, 2);
        ctx.ui.label(ctx.fmt("Stage all {d} modified file(s) and commit?", .{unstaged_count}));
        if (ctx.ui.button("Yes (Stage All & Commit)##vc_prompt_yes", 0, 24)) {
            st.next_confirm_stage_all = false;
            st.pending_stage_all_toggle = true;
            const msg = std.mem.trim(u8, st.commit_msg.slice(), " \t\r\n");
            st.queueAction(ctx, .commit, msg, true, false);
            st.pending_stage_all_before_commit = true;
        }
        if (ctx.ui.button("Cancel##vc_prompt_cancel", 0, 24)) {
            st.next_confirm_stage_all = false;
            st.pending_stage_all_toggle = true;
            ctx.requestContinuousRedraw();
        }
        ctx.ui.spacer(0, 2);
    }

    // 3. Collapsible STAGED CHANGES Section
    const staged_badge = ctx.fmt("{d}", .{staged_count});
    const staged_sec = ctx.ui.collapsibleSectionWithAction(
        "STAGED CHANGES##sec_vc_staged",
        &st.sec_staged,
        staged_badge,
        "−",
    );
    if (staged_sec.action_clicked and staged_count > 0) {
        st.queueAction(ctx, .unstage_all, "", false, false);
    }
    if (staged_sec.expanded) {
        if (staged_count == 0) {
            ctx.ui.label("No staged changes.");
        } else if (snap.files_ptr) |files_ptr| {
            var s_idx: usize = 0;
            for (0..snap.file_count) |i| {
                const f = files_ptr[i];
                if (!f.staged) continue;
                const rel_path = f.path.toZig();
                const parts = splitFolderAndBasename(rel_path);
                const status_char: u8 = if (f.status != 0) f.status else 'M';
                const meta_str = if (!std.mem.eql(u8, parts.folder, "."))
                    ctx.fmt("{s} {c}", .{ parts.folder, status_char })
                else
                    ctx.fmt("{c}", .{status_char});

                const res = ctx.ui.listItemEx(.{
                    .label = ctx.fmt("{s}##vc_staged_{d}", .{ parts.name, s_idx }),
                    .meta = meta_str,
                    .accent = .staged_green,
                    .icon_text = fileIconText(parts.name),
                    .selected = isPathActive(active_path, rel_path),
                    .action_label = "-",
                    .secondary_action_label = "↗",
                });
                if (res.action_clicked) {
                    st.queueAction(ctx, .unstage_path, rel_path, false, false);
                } else if (res.secondary_action_clicked) {
                    _ = ctx.openFilePath(rel_path);
                } else if (res.clicked) {
                    ctx.openGitDiff(rel_path, "", true, false);
                }
                s_idx += 1;
            }

            if (ctx.ui.chip("Unstage All##vc_unstage_all", false)) {
                st.queueAction(ctx, .unstage_all, "", false, false);
            }
        }
    }

    // 4. Collapsible CHANGES Section (Clean Flat List + Manual Refresh `↺`)
    const changes_badge = ctx.fmt("{d}", .{unstaged_count});
    const chg_sec = ctx.ui.collapsibleSectionWithAction(
        "CHANGES##sec_vc_changes",
        &st.sec_changes,
        changes_badge,
        "↺",
    );
    if (chg_sec.action_clicked) {
        st.queueAction(ctx, .refresh, "", false, false);
    }
    if (chg_sec.expanded) {
        if (unstaged_count == 0) {
            ctx.ui.label("Working tree clean.");
        } else if (snap.files_ptr) |files_ptr| {
            var u_idx: usize = 0;
            for (0..snap.file_count) |i| {
                const f = files_ptr[i];
                if (!f.unstaged and !f.untracked) continue;
                const rel_path = f.path.toZig();
                const parts = splitFolderAndBasename(rel_path);
                const status_char: u8 = if (f.untracked) '?' else if (f.status != 0) f.status else 'M';
                const meta_str = if (!std.mem.eql(u8, parts.folder, "."))
                    ctx.fmt("{s} {c}", .{ parts.folder, status_char })
                else
                    ctx.fmt("{c}", .{status_char});

                const res = ctx.ui.listItemEx(.{
                    .label = ctx.fmt("{s}##vc_chg_{d}", .{ parts.name, u_idx }),
                    .meta = meta_str,
                    .accent = .modified_amber,
                    .icon_text = fileIconText(parts.name),
                    .selected = isPathActive(active_path, rel_path),
                    .action_label = "+",
                    .secondary_action_label = "↺",
                });
                if (res.action_clicked) {
                    st.queueAction(ctx, .stage_path, rel_path, true, false);
                } else if (res.secondary_action_clicked) {
                    st.queueAction(ctx, .discard_path, rel_path, false, true);
                } else if (res.clicked) {
                    ctx.openGitDiff(rel_path, "", false, false);
                }
                u_idx += 1;
            }
        }
    }

    // 5. Collapsible COMMITS History Tree (Viewport-Virtualized + Lazy-Loaded Pagination & Per-Commit Files)
    const commits_badge = if (snap.has_more_commits)
        ctx.fmt("{d}+", .{snap.commit_count})
    else
        ctx.fmt("{d}", .{snap.commit_count});
    if (ctx.ui.collapsibleSection("COMMITS##sec_vc_commits", &st.sec_commits, commits_badge)) {
        if (snap.commit_count == 0 or snap.commits_ptr == null) {
            ctx.ui.label("No commit history found.");
        } else if (snap.commits_ptr) |commits_ptr| {
            var total_rows: usize = 0;
            for (0..snap.commit_count) |c_idx| {
                const commit = commits_ptr[c_idx];
                const c_hash = commit.hash.toZig();
                const is_expanded = st.isCommitExpanded(c_hash);
                const selected = (st.commit_sha.len > 0 and std.mem.startsWith(u8, st.commit_sha.slice(), c_hash));
                total_rows += 1;
                if (is_expanded) {
                    if (!commit.files_loaded or commit.file_count == 0 or commit.files_ptr == null) {
                        total_rows += 1;
                    } else {
                        total_rows += commit.file_count;
                        if (commit.files_changed > commit.file_count) {
                            total_rows += 1;
                        }
                    }
                } else if (selected) {
                    total_rows += 1;
                }
            }

            const rows: []CommitTreeRow = ctx.allocator().alloc(CommitTreeRow, total_rows) catch &.{};
            var first_unloaded_hash: []const u8 = "";
            var r_pos: usize = 0;
            for (0..snap.commit_count) |c_idx| {
                if (r_pos >= rows.len) break;
                const commit = commits_ptr[c_idx];
                const c_hash = commit.hash.toZig();
                const is_expanded = st.isCommitExpanded(c_hash);
                const selected = (st.commit_sha.len > 0 and std.mem.startsWith(u8, st.commit_sha.slice(), c_hash));
                rows[r_pos] = .{ .kind = .commit, .commit_idx = c_idx };
                r_pos += 1;
                if (is_expanded) {
                    if (!commit.files_loaded or commit.file_count == 0 or commit.files_ptr == null) {
                        if (!commit.files_loaded and !commit.files_loading and first_unloaded_hash.len == 0) {
                            first_unloaded_hash = c_hash;
                        }
                        if (r_pos < rows.len) {
                            rows[r_pos] = .{ .kind = .commit_empty_or_loading, .commit_idx = c_idx };
                            r_pos += 1;
                        }
                    } else {
                        for (0..commit.file_count) |f_idx| {
                            if (r_pos >= rows.len) break;
                            rows[r_pos] = .{ .kind = .commit_file, .commit_idx = c_idx, .file_idx = f_idx };
                            r_pos += 1;
                        }
                        if (commit.files_changed > commit.file_count and r_pos < rows.len) {
                            rows[r_pos] = .{ .kind = .commit_more_files, .commit_idx = c_idx };
                            r_pos += 1;
                        }
                    }
                } else if (selected and r_pos < rows.len) {
                    rows[r_pos] = .{ .kind = .commit_selected_subj, .commit_idx = c_idx };
                    r_pos += 1;
                }
            }

            const active_rows = rows[0..r_pos];
            const vr = ctx.ui.computeVirtualRange(active_rows.len, 27.0, 6);
            if (ctx.ui.isInputPass()) {
                if (first_unloaded_hash.len > 0 and st.pending_load_files_hash.len == 0) {
                    st.pending_load_files_hash.set(first_unloaded_hash);
                    ctx.requestContinuousRedraw();
                }
                if (snap.has_more_commits and !snap.loading_more_commits and !st.pending_load_more and vr.end + 15 >= active_rows.len) {
                    st.pending_load_more = true;
                    ctx.requestContinuousRedraw();
                }
            }

            if (vr.top_spacer_h > 0) ctx.ui.spacer(0, vr.top_spacer_h);
            for (active_rows[vr.first..vr.end]) |row| {
                const commit = commits_ptr[row.commit_idx];
                const c_hash = commit.hash.toZig();
                const c_subj = commit.subject.toZig();
                const c_rel_time = commit.rel_time.toZig();
                switch (row.kind) {
                    .commit => {
                        const is_expanded = st.isCommitExpanded(c_hash);
                        const selected = (st.commit_sha.len > 0 and std.mem.startsWith(u8, st.commit_sha.slice(), c_hash));
                        const res = ctx.ui.listItemEx(.{
                            .label = ctx.fmt("{s}  {s}##vc_commit_{d}", .{ c_hash, c_subj, row.commit_idx }),
                            .meta = c_rel_time,
                            .icon_text = if (is_expanded) "▾" else "▸",
                            .accent = if (selected) .info_cyan else .default,
                            .selected = selected,
                            .action_label = "↗",
                        });
                        if (res.action_clicked) {
                            ctx.openGitDiff("", c_hash, false, false);
                        } else if (res.clicked) {
                            st.pending_toggle_commit.set(c_hash);
                            ctx.requestContinuousRedraw();
                        } else if (res.right_clicked) {
                            _ = ctx.openFilePath(ctx.fmt("*commit_context_menu*:{s}", .{c_hash}));
                        }
                    },
                    .commit_file => {
                        if (commit.files_ptr) |c_files_ptr| {
                            const cf = c_files_ptr[row.file_idx];
                            const rel_path = cf.path.toZig();
                            const status_char: u8 = if (cf.status != 0) cf.status else 'M';
                            const parts = splitFolderAndBasename(rel_path);
                            const meta_str = if (!std.mem.eql(u8, parts.folder, "."))
                                ctx.fmt("{s} {c}", .{ parts.folder, status_char })
                            else
                                ctx.fmt("{c}", .{status_char});

                            const res = ctx.ui.listItemEx(.{
                                .label = ctx.fmt("{s}##vc_cfile_{d}_{d}", .{ parts.name, row.commit_idx, row.file_idx }),
                                .meta = meta_str,
                                .accent = if (status_char == 'A') .staged_green else .modified_amber,
                                .icon_text = fileIconText(parts.name),
                                .selected = isPathActive(active_path, rel_path),
                                .indent_level = 1,
                                .action_label = "↗",
                            });
                            if (res.action_clicked) {
                                _ = ctx.openFilePath(rel_path);
                            } else if (res.clicked) {
                                ctx.openGitDiff(rel_path, c_hash, false, false);
                            } else if (res.right_clicked) {
                                _ = ctx.openFilePath(ctx.fmt("*commit_context_menu*:{s}", .{c_hash}));
                            }
                        }
                    },
                    .commit_more_files => {
                        const res = ctx.ui.listItemEx(.{
                            .label = ctx.fmt("+{d} more file(s)...##vc_cmore_{d}", .{ commit.files_changed - commit.file_count, row.commit_idx }),
                            .icon_text = "…",
                            .indent_level = 1,
                        });
                        if (res.clicked) {
                            ctx.openGitDiff("", c_hash, false, false);
                        }
                    },
                    .commit_empty_or_loading => {
                        const status_label = if (!commit.files_loaded)
                            ctx.fmt("Loading changed files...##vc_cload_{d}", .{row.commit_idx})
                        else
                            ctx.fmt("No modified files in commit.##vc_cempty_{d}", .{row.commit_idx});
                        _ = ctx.ui.listItemEx(.{
                            .label = status_label,
                            .icon_text = "·",
                            .indent_level = 1,
                        });
                    },
                    .commit_selected_subj => {
                        _ = ctx.ui.listItemEx(.{
                            .label = ctx.fmt("{s}##vc_csubj_{d}", .{ c_subj, row.commit_idx }),
                            .icon_text = "·",
                            .indent_level = 1,
                        });
                    },
                }
            }
            if (vr.bottom_spacer_h > 0) ctx.ui.spacer(0, vr.bottom_spacer_h);

            if (snap.has_more_commits) {
                const load_more_label = if (snap.loading_more_commits)
                    "Loading more commits...##vc_load_more"
                else
                    ctx.fmt("Load More Commits ({d} loaded)...##vc_load_more", .{snap.commit_count});
                if (ctx.ui.button(load_more_label, 0, 24)) {
                    if (!snap.loading_more_commits) {
                        st.pending_load_more = true;
                        ctx.requestContinuousRedraw();
                    }
                }
            }
        }
    }

    // 6. Collapsible BLAME & DIFF LENS Inspector
    if (ctx.ui.collapsibleSection("BLAME & DIFF LENS##sec_vc_blame", &st.sec_blame, "")) {
        if (ctx.ui.isInputPass()) {
            if (ctx.activeBuffer()) |buf| {
                if (buf.file_path.len > 0 and buf.file_path[0] != '*') {
                    const cur_line: u32 = @intCast(buf.cursor_line + 1);
                    const cur_hash = std.hash.Fnv1a_64.hash(buf.file_path);
                    if (st.last_queried_line != cur_line or st.last_queried_file_hash != cur_hash) {
                        const io = ctx.useState(GitLensIoState, "io", .{});
                        requestGitBlame(ctx, st, io, buf.file_path, cur_line, false);
                    }
                }
            }
        }
        if (st.last_status.len > 0) {
            ctx.ui.monoLabel(st.last_status.slice());
            ctx.ui.spacer(0, 4);
        }

        ctx.ui.label(ctx.fmt("Commit: {s}", .{st.commit_sha.slice()}));
        ctx.ui.label(ctx.fmt("Author: {s}", .{st.author.slice()}));
        ctx.ui.monoLabel(ctx.fmt("\"{s}\"", .{st.summary.slice()}));

        if (st.diff_hunk.len > 0) {
            ctx.ui.spacer(0, 4);
            ctx.ui.label("HUNK PREVIEW");
            ctx.ui.monoLabel(st.diff_hunk.slice());
        }

        ctx.ui.spacer(0, 4);
        if (ctx.ui.button("Open Side-by-Side Diff##vc_open_diff_btn", 0, 24)) {
            if (active_path.len > 0) {
                ctx.openGitDiff(active_path, st.commit_sha.slice(), false, true);
            }
        }
    }
}

comptime {
    sdk.exportEditorPlugin(.{
        .id = "builtin.git_lens",
        .display_name = "Git Source Control & Lens",
        .version = "0.1.0",
        .sidebar_title = "SOURCE CONTROL",
        .sidebar_icon = .git,
        .init = &onInit,
        .before_reload = &onBeforeReload,
        .on_reload = &onReload,
        .deinit = &onDeinit,
        .on_poll_io = &onPollIo,
        .on_command = &onCommand,
        .on_buffer_save = &onBufferSave,
        .render_sidebar = &renderSidebar,
        .render_status_bar = &renderStatusBar,
    });
}
