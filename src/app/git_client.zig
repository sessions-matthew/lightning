//! Git / Source Control Client & Output Parsers (`src/app/git_client.zig`).
//! Uses `platform.InlineString` for value-copied commit metadata safe across `.dylib` reloads.

const std = @import("std");
const platform = @import("platform");
const workspace_defaults = @import("workspace_defaults.zig");
const SampleFile = workspace_defaults.SampleFile;

const popen = platform.fs_util.popen;
const pclose = platform.fs_util.pclose;

pub const GitBranchSeparator = "---GIT_BRANCH_SEP---";
pub const GitLogSeparator = "---GIT_LOG_SEP---";

pub const GitFileStatus = struct {
    staged: bool = false,
    unstaged: bool = false,
    untracked: bool = false,
    staged_char: u8 = ' ',
    unstaged_char: u8 = ' ',

    pub fn isClean(self: GitFileStatus) bool {
        return !self.staged and !self.unstaged and !self.untracked;
    }
};

pub const MaxCommits: usize = 64;
pub const CommitPageSize: usize = 100;
pub const MaxCommitFiles: usize = 128;

pub const GitCommitFile = struct {
    path: platform.InlineString(128) = .{},
    status: u8 = 'M',
};

pub const GitCommitEntry = struct {
    hash_str: platform.InlineString(16) = .{},
    subject_str: platform.InlineString(128) = .{},
    rel_time_str: platform.InlineString(32) = .{},
    files_list: std.ArrayListUnmanaged(GitCommitFile) = .empty,
    files_changed: u16 = 0,
    files_loaded: bool = false,
    files_loading: bool = false,

    pub fn hash(self: *const GitCommitEntry) []const u8 {
        return self.hash_str.slice();
    }

    pub fn subject(self: *const GitCommitEntry) []const u8 {
        return self.subject_str.slice();
    }

    pub fn relTime(self: *const GitCommitEntry) []const u8 {
        return self.rel_time_str.slice();
    }

    pub fn fileCount(self: *const GitCommitEntry) usize {
        return self.files_list.items.len;
    }

    pub fn addFile(self: *GitCommitEntry, alloc: std.mem.Allocator, file_path: []const u8, status_char: u8) void {
        self.files_changed +|= 1;
        if (self.files_list.items.len < MaxCommitFiles and file_path.len > 0) {
            var item = GitCommitFile{ .status = status_char };
            item.path.set(file_path);
            self.files_list.append(alloc, item) catch {};
        }
        self.files_loaded = true;
    }

    pub fn clearFiles(self: *GitCommitEntry, alloc: std.mem.Allocator) void {
        _ = alloc;
        self.files_list.clearRetainingCapacity();
        self.files_changed = 0;
        self.files_loaded = false;
        self.files_loading = false;
    }

    pub fn deinit(self: *GitCommitEntry, alloc: std.mem.Allocator) void {
        self.files_list.deinit(alloc);
        self.files_list = .empty;
    }
};

pub fn runCommand(cmd_z: [*:0]const u8) bool {
    const fp = popen(cmd_z, "r") orelse return false;
    var drain: [512]u8 = undefined;
    while (std.c.fread(&drain, 1, drain.len, fp) > 0) {}
    return pclose(fp) == 0;
}

const dev_null_redirect = if (@import("builtin").os.tag == .windows) ">NUL 2>&1" else ">/dev/null 2>&1";
const stderr_null_redirect = if (@import("builtin").os.tag == .windows) "2>NUL" else "2>/dev/null";

pub fn formatGitCmd(buf: []u8, ws_root: []const u8, comptime subcmd_fmt: []const u8, args: anytype) ?[*:0]const u8 {
    var sub_buf: [512]u8 = undefined;
    const sub = std.fmt.bufPrint(&sub_buf, subcmd_fmt, args) catch return null;
    const has_dir = ws_root.len > 0 and !std.mem.eql(u8, ws_root, ".");
    const full = if (has_dir)
        std.fmt.bufPrint(buf[0 .. buf.len - 1], "git -C \"{s}\" {s}", .{ ws_root, sub }) catch return null
    else
        std.fmt.bufPrint(buf[0 .. buf.len - 1], "git {s}", .{sub}) catch return null;
    buf[full.len] = 0;
    return @ptrCast(full.ptr);
}

pub fn runPathCommand(comptime fmt_str: []const u8, path: []const u8) void {
    var cmd_buf: [256]u8 = undefined;
    if (std.fmt.bufPrint(&cmd_buf, fmt_str ++ "\x00", .{path})) |slice| {
        const cmd_z: [*:0]const u8 = @ptrCast(slice.ptr);
        _ = runCommand(cmd_z);
    } else |_| {}
}

pub fn stagePathInDir(ws_root: []const u8, path: []const u8) void {
    var cmd_buf: [768]u8 = undefined;
    if (formatGitCmd(&cmd_buf, ws_root, "add -- \"{s}\" " ++ dev_null_redirect, .{path})) |cmd_z| {
        _ = runCommand(cmd_z);
    }
}

pub fn stagePath(path: []const u8) void {
    stagePathInDir("", path);
}

pub fn unstagePathInDir(ws_root: []const u8, path: []const u8) void {
    var cmd_buf: [768]u8 = undefined;
    if (formatGitCmd(&cmd_buf, ws_root, "reset HEAD -- \"{s}\" " ++ dev_null_redirect, .{path})) |cmd_z| {
        _ = runCommand(cmd_z);
    }
}

pub fn unstagePath(path: []const u8) void {
    unstagePathInDir("", path);
}

pub fn stageAllInDir(ws_root: []const u8) void {
    var cmd_buf: [768]u8 = undefined;
    if (formatGitCmd(&cmd_buf, ws_root, "add -A " ++ dev_null_redirect, .{})) |cmd_z| {
        _ = runCommand(cmd_z);
    }
}

pub fn stageAll() void {
    stageAllInDir("");
}

pub fn unstageAllInDir(ws_root: []const u8) void {
    var cmd_buf: [768]u8 = undefined;
    if (formatGitCmd(&cmd_buf, ws_root, "reset HEAD " ++ dev_null_redirect, .{})) |cmd_z| {
        _ = runCommand(cmd_z);
    }
}

pub fn unstageAll() void {
    unstageAllInDir("");
}

pub fn discardPathInDir(ws_root: []const u8, path: []const u8) void {
    var cmd_buf: [768]u8 = undefined;
    if (formatGitCmd(&cmd_buf, ws_root, "checkout -- \"{s}\" " ++ dev_null_redirect, .{path})) |cmd_z| {
        _ = runCommand(cmd_z);
    }
}

pub fn discardPath(path: []const u8) void {
    discardPathInDir("", path);
}

pub const CommitError = error{
    WriteMessageFailed,
    GitCommitFailed,
};

pub fn commitWithMessageInDir(ws_root: []const u8, full_msg: []const u8) CommitError!void {
    var cmd_buf: [768]u8 = undefined;
    const cmd_z = formatGitCmd(&cmd_buf, ws_root, "commit -F - " ++ dev_null_redirect, .{}) orelse return error.WriteMessageFailed;
    const fp = popen(cmd_z, "w") orelse return error.WriteMessageFailed;
    const written = std.c.fwrite(full_msg.ptr, 1, full_msg.len, fp);
    const rc = pclose(fp);
    if (written != full_msg.len) return error.WriteMessageFailed;
    if (rc != 0) return error.GitCommitFailed;
}

pub fn commitWithMessage(full_msg: []const u8) CommitError!void {
    return commitWithMessageInDir("", full_msg);
}

fn applyPorcelainXY(st: *GitFileStatus, xy: *const [2]u8) void {
    if (xy[0] != ' ' and xy[0] != '?') {
        st.staged = true;
        st.staged_char = xy[0];
    }
    if (xy[1] != ' ' and xy[1] != '?') {
        st.unstaged = true;
        st.unstaged_char = xy[1];
    }
    if (xy[0] == '?' and xy[1] == '?') {
        st.untracked = true;
        st.unstaged_char = '?';
    }
}

/// Parses `git status --porcelain` output directly into the `out_statuses` slice.
pub fn parsePorcelainStatus(porcelain_out: []const u8, wfs: []const SampleFile, out_statuses: []GitFileStatus) void {
    @memset(out_statuses, .{});
    const limit = @min(wfs.len, out_statuses.len);
    if (limit == 0 or porcelain_out.len == 0) return;

    var path_map: std.StringHashMapUnmanaged(u32) = .empty;
    defer path_map.deinit(std.heap.c_allocator);
    var use_map = false;
    if (limit >= 32) {
        if (path_map.ensureTotalCapacity(std.heap.c_allocator, @intCast(limit))) |_| {
            use_map = true;
            for (wfs[0..limit], 0..) |*wf, idx| {
                if (wf.isSpecial() or wf.path.len == 0) continue;
                _ = path_map.getOrPutValue(std.heap.c_allocator, wf.path, @intCast(idx)) catch {};
            }
        } else |_| {}
    }

    var lines = std.mem.splitScalar(u8, porcelain_out, '\n');
    while (lines.next()) |line| {
        if (line.len < 4) continue;
        const xy = line[0..2];
        var raw_path = line[3..];
        if (std.mem.indexOf(u8, raw_path, " -> ")) |arrow_idx| {
            raw_path = raw_path[arrow_idx + 4 ..];
        }
        const path = std.mem.trim(u8, raw_path, " \t\r\"");
        if (path.len == 0) continue;

        if (use_map) {
            if (path_map.get(path)) |idx| {
                applyPorcelainXY(&out_statuses[idx], xy);
            }
            var search_from: usize = 0;
            while (std.mem.indexOfScalarPos(u8, path, search_from, '/')) |slash_i| {
                search_from = slash_i + 1;
                const suffix = path[search_from..];
                if (suffix.len == 0) break;
                if (path_map.get(suffix)) |idx| {
                    applyPorcelainXY(&out_statuses[idx], xy);
                }
            }
        } else {
            for (wfs[0..limit], 0..) |*wf, idx| {
                if (wf.isSpecial()) continue;
                if (std.mem.eql(u8, wf.path, path) or
                    (path.len > wf.path.len and
                        path[path.len - wf.path.len - 1] == '/' and
                        std.mem.endsWith(u8, path, wf.path)))
                {
                    applyPorcelainXY(&out_statuses[idx], xy);
                }
            }
        }
    }
}

fn parseCommitHeaderLine(trimmed: []const u8) ?GitCommitEntry {
    if (!std.mem.startsWith(u8, trimmed, "COMMIT|")) return null;
    const after_prefix = trimmed["COMMIT|".len..];
    const first_pipe = std.mem.indexOfScalar(u8, after_prefix, '|') orelse return null;
    const h = after_prefix[0..first_pipe];
    const rest = after_prefix[first_pipe + 1 ..];

    var s: []const u8 = rest;
    var r: []const u8 = "recent";
    if (std.mem.lastIndexOfScalar(u8, rest, '|')) |last_pipe| {
        s = rest[0..last_pipe];
        const raw_r = rest[last_pipe + 1 ..];
        if (raw_r.len > 0) r = raw_r;
    }

    var entry = GitCommitEntry{};
    entry.hash_str.set(h);
    entry.subject_str.set(s);
    entry.rel_time_str.set(r);
    return entry;
}

fn parseNameStatusLine(trimmed: []const u8) ?struct { status: u8, path: []const u8 } {
    if (trimmed.len == 0) return null;
    var status_char: u8 = 'M';
    var file_path: []const u8 = trimmed;
    if (std.mem.indexOfScalar(u8, trimmed, '\t')) |first_tab| {
        const status_tok = std.mem.trim(u8, trimmed[0..first_tab], " \t");
        if (status_tok.len > 0) {
            status_char = status_tok[0];
        }
        const rest = trimmed[first_tab + 1 ..];
        if (std.mem.lastIndexOfScalar(u8, rest, '\t')) |last_tab| {
            file_path = std.mem.trim(u8, rest[last_tab + 1 ..], " \t\r\"");
        } else {
            file_path = std.mem.trim(u8, rest, " \t\r\"");
        }
    }
    if (file_path.len == 0) return null;
    return .{ .status = status_char, .path = file_path };
}

/// Parses paginated `git log --pretty=format:'COMMIT|%h|%s|%cr'` (with optional `--name-status` lines)
/// into `out_list`, stopping after `page_limit` commits and setting `out_has_more` if a `(page_limit + 1)`th header appears.
pub fn parseGitLogList(
    alloc: std.mem.Allocator,
    log_out: []const u8,
    page_limit: usize,
    out_list: *std.ArrayListUnmanaged(GitCommitEntry),
    out_has_more: *bool,
) void {
    out_has_more.* = false;
    var parsed_in_page: usize = 0;
    var lines = std.mem.splitScalar(u8, log_out, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r'");
        if (trimmed.len == 0) continue;

        if (std.mem.startsWith(u8, trimmed, "COMMIT|")) {
            const entry = parseCommitHeaderLine(trimmed) orelse continue;
            if (parsed_in_page >= page_limit) {
                out_has_more.* = true;
                break;
            }
            out_list.append(alloc, entry) catch break;
            parsed_in_page += 1;
        } else if (parsed_in_page > 0 and out_list.items.len > 0) {
            if (parseNameStatusLine(trimmed)) |nf| {
                out_list.items[out_list.items.len - 1].addFile(alloc, nf.path, nf.status);
            }
        }
    }
}

/// Parses `git log --name-status` (or `--name-only`) `--pretty=format:'COMMIT|%h|%s|%cr'` output into `out_commits`.
pub fn parseGitLog(log_out: []const u8, wfs: []const SampleFile, out_commits: []GitCommitEntry) usize {
    _ = wfs;
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, log_out, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r'");
        if (trimmed.len == 0) continue;

        if (std.mem.startsWith(u8, trimmed, "COMMIT|")) {
            if (count >= out_commits.len) break;
            const entry = parseCommitHeaderLine(trimmed) orelse continue;
            out_commits[count] = entry;
            count += 1;
        } else if (count > 0) {
            if (parseNameStatusLine(trimmed)) |nf| {
                out_commits[count - 1].addFile(std.heap.c_allocator, nf.path, nf.status);
            }
        }
    }
    return count;
}

/// Parses `git diff-tree --no-commit-id -m --first-parent --relative --name-status -r --root <sha>` output into `commit`.
pub fn parseGitCommitFiles(
    alloc: std.mem.Allocator,
    diff_out: []const u8,
    truncated_at_cap: bool,
    commit: *GitCommitEntry,
) void {
    commit.clearFiles(alloc);
    const effective = if (truncated_at_cap) blk: {
        if (std.mem.lastIndexOfScalar(u8, diff_out, '\n')) |nl| {
            break :blk diff_out[0..nl];
        }
        break :blk "";
    } else diff_out;

    var lines = std.mem.splitScalar(u8, effective, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r'");
        if (trimmed.len == 0) continue;
        if (parseNameStatusLine(trimmed)) |nf| {
            commit.addFile(alloc, nf.path, nf.status);
        }
    }
    commit.files_loaded = true;
    commit.files_loading = false;
}

pub fn queryBranchInDir(ws_root: []const u8, out_branch: *platform.InlineString(64)) bool {
    var cmd_buf: [768]u8 = undefined;
    const cmd_z = formatGitCmd(&cmd_buf, ws_root, "rev-parse --abbrev-ref HEAD " ++ stderr_null_redirect, .{}) orelse return false;
    const fp = popen(cmd_z, "r") orelse return false;
    defer _ = pclose(fp);
    var out_buf: [128]u8 = undefined;
    const n = std.c.fread(&out_buf, 1, out_buf.len, fp);
    const trimmed = std.mem.trim(u8, out_buf[0..n], " \t\r\n");
    out_branch.set(trimmed);
    return trimmed.len > 0;
}

pub fn queryBranch(out_branch: *platform.InlineString(64)) bool {
    return queryBranchInDir("", out_branch);
}

pub fn queryStatusInDir(ws_root: []const u8, wfs: []const SampleFile, out_statuses: []GitFileStatus) bool {
    var cmd_buf: [768]u8 = undefined;
    const cmd_z = formatGitCmd(&cmd_buf, ws_root, "status --porcelain -uall " ++ stderr_null_redirect, .{}) orelse return false;
    const fp = popen(cmd_z, "r") orelse return false;
    defer _ = pclose(fp);
    var out_buf: [16384]u8 = undefined;
    var total: usize = 0;
    while (total < out_buf.len) {
        const n = std.c.fread(out_buf[total..].ptr, 1, out_buf.len - total, fp);
        if (n == 0) break;
        total += n;
    }
    parsePorcelainStatus(out_buf[0..total], wfs, out_statuses);
    return true;
}

pub fn queryStatus(wfs: []const SampleFile, out_statuses: []GitFileStatus) bool {
    return queryStatusInDir("", wfs, out_statuses);
}

pub fn queryRecentCommitsPageInDir(
    alloc: std.mem.Allocator,
    ws_root: []const u8,
    page_size: usize,
    out_list: *std.ArrayListUnmanaged(GitCommitEntry),
    out_has_more: *bool,
) bool {
    out_has_more.* = false;
    const eff_page = @max(@as(usize, 1), page_size);
    const query_n = eff_page + 1;
    var sub_buf: [256]u8 = undefined;
    const log_subcmd = if (@import("builtin").os.tag == .windows)
        std.fmt.bufPrint(&sub_buf, "log -n {d} --pretty=format:\"COMMIT|%h|%s|%cr\" 2>NUL", .{query_n}) catch return false
    else
        std.fmt.bufPrint(&sub_buf, "log -n {d} --pretty=format:'COMMIT|%h|%s|%cr' 2>/dev/null", .{query_n}) catch return false;
    var cmd_buf: [768]u8 = undefined;
    const cmd_z = formatGitCmd(&cmd_buf, ws_root, "{s}", .{log_subcmd}) orelse return false;
    const fp = popen(cmd_z, "r") orelse return false;
    defer _ = pclose(fp);
    var out_buf: [32768]u8 = undefined;
    var total: usize = 0;
    while (total < out_buf.len) {
        const n = std.c.fread(out_buf[total..].ptr, 1, out_buf.len - total, fp);
        if (n == 0) break;
        total += n;
    }
    if (total > 0) {
        parseGitLogList(alloc, out_buf[0..total], eff_page, out_list, out_has_more);
    }
    return true;
}

pub fn queryRecentCommitsInDir(ws_root: []const u8, wfs: []const SampleFile, out_commits: []GitCommitEntry) ?usize {
    const log_subcmd = if (@import("builtin").os.tag == .windows)
        "log -n 32 --relative --name-status --pretty=format:\"COMMIT|%h|%s|%cr\" 2>NUL"
    else
        "log -n 32 --relative --name-status --pretty=format:'COMMIT|%h|%s|%cr' 2>/dev/null";
    var cmd_buf: [768]u8 = undefined;
    const cmd_z = formatGitCmd(&cmd_buf, ws_root, "{s}", .{log_subcmd}) orelse return null;
    const fp = popen(cmd_z, "r") orelse return null;
    defer _ = pclose(fp);
    var out_buf: [32768]u8 = undefined;
    var total: usize = 0;
    while (total < out_buf.len) {
        const n = std.c.fread(out_buf[total..].ptr, 1, out_buf.len - total, fp);
        if (n == 0) break;
        total += n;
    }
    if (total == 0) return 0;
    return parseGitLog(out_buf[0..total], wfs, out_commits);
}

pub fn queryRecentCommits(wfs: []const SampleFile, out_commits: []GitCommitEntry) ?usize {
    return queryRecentCommitsInDir("", wfs, out_commits);
}

/// Non-blocking asynchronous Git status & commit history poller.
/// Uses `platform.SubprocessPoller` to drain output incrementally
/// during `Pass.input` without stalling the UI render thread.
pub const GitStatusPoller = struct {
    poller: platform.SubprocessPoller(131072) = .{},

    pub fn setWorkingDir(self: *GitStatusPoller, dir: []const u8) void {
        self.poller.setWorkingDir(dir);
    }

    pub fn deinit(self: *GitStatusPoller) void {
        self.poller.deinit();
    }

    pub fn isBusy(self: *const GitStatusPoller) bool {
        return self.poller.isBusy();
    }

    pub fn requestRefresh(self: *GitStatusPoller) void {
        const cmd = if (@import("builtin").os.tag == .windows)
            "git --no-optional-locks rev-parse --abbrev-ref HEAD 2>NUL & echo. & echo ---GIT_BRANCH_SEP--- & git --no-optional-locks log -n 101 --pretty=format:\"COMMIT|%h|%s|%cr\" 2>NUL & echo. & echo ---GIT_LOG_SEP--- & git --no-optional-locks status --porcelain -uall 2>NUL"
        else
            "git --no-optional-locks rev-parse --abbrev-ref HEAD 2>/dev/null; printf '\\n---GIT_BRANCH_SEP---\\n'; git --no-optional-locks log -n 101 --pretty=format:'COMMIT|%h|%s|%cr'; printf '\\n---GIT_LOG_SEP---\\n'; git --no-optional-locks status --porcelain -uall";
        self.poller.request(cmd);
    }

    /// Polls the non-blocking subprocess poller. Returns `true` when the background `git` command
    /// finishes and `out_statuses`, `out_commits`, and `out_has_more` have been updated.
    pub fn poll(
        self: *GitStatusPoller,
        alloc: std.mem.Allocator,
        wfs: []const SampleFile,
        out_branch: ?*platform.InlineString(64),
        out_statuses: []GitFileStatus,
        out_commits: *std.ArrayListUnmanaged(GitCommitEntry),
        out_has_more: *bool,
    ) bool {
        const payload = self.poller.poll() orelse return false;
        out_has_more.* = false;

        var remainder = payload;
        if (std.mem.indexOf(u8, remainder, GitBranchSeparator)) |b_idx| {
            if (out_branch) |branch_ptr| {
                const raw_branch = std.mem.trim(u8, remainder[0..b_idx], " \t\r\n");
                branch_ptr.set(raw_branch);
            }
            remainder = remainder[b_idx + GitBranchSeparator.len ..];
        }

        if (std.mem.indexOf(u8, remainder, GitLogSeparator)) |sep_idx| {
            const log_part = remainder[0..sep_idx];
            const porcelain_part = remainder[sep_idx + GitLogSeparator.len ..];
            parseGitLogList(alloc, log_part, CommitPageSize, out_commits, out_has_more);
            parsePorcelainStatus(porcelain_part, wfs, out_statuses);
        } else {
            parsePorcelainStatus(remainder, wfs, out_statuses);
        }
        return true;
    }
};

/// Non-blocking paginated Git log poller (`git log --skip=N -n page+1`).
pub const GitCommitPagePoller = struct {
    poller: platform.SubprocessPoller(65536) = .{},
    requested_limit: usize = CommitPageSize,

    pub fn setWorkingDir(self: *GitCommitPagePoller, dir: []const u8) void {
        self.poller.setWorkingDir(dir);
    }

    pub fn deinit(self: *GitCommitPagePoller) void {
        self.poller.deinit();
    }

    pub fn isBusy(self: *const GitCommitPagePoller) bool {
        return self.poller.isBusy();
    }

    pub fn requestPage(self: *GitCommitPagePoller, skip: usize, page_size: usize) bool {
        if (self.isBusy()) return false;
        const eff_page = @max(@as(usize, 1), page_size);
        const query_n = eff_page + 1;
        var cmd_buf: [512]u8 = undefined;
        const cmd = if (@import("builtin").os.tag == .windows)
            std.fmt.bufPrint(
                &cmd_buf,
                "git --no-optional-locks log --skip={d} -n {d} --pretty=format:\"COMMIT|%h|%s|%cr\" 2>NUL",
                .{ skip, query_n },
            ) catch return false
        else
            std.fmt.bufPrint(
                &cmd_buf,
                "git --no-optional-locks log --skip={d} -n {d} --pretty=format:'COMMIT|%h|%s|%cr' 2>/dev/null",
                .{ skip, query_n },
            ) catch return false;
        self.requested_limit = eff_page;
        self.poller.request(cmd);
        return self.isBusy();
    }

    pub fn poll(
        self: *GitCommitPagePoller,
        alloc: std.mem.Allocator,
        out_page: *std.ArrayListUnmanaged(GitCommitEntry),
        out_has_more: *bool,
    ) bool {
        const payload = self.poller.poll() orelse return false;
        parseGitLogList(alloc, payload, self.requested_limit, out_page, out_has_more);
        return true;
    }
};

/// Non-blocking per-commit changed-files poller with bounded deduplicating request queue.
pub const GitCommitFilesPoller = struct {
    poller: platform.SubprocessPoller(65536) = .{},
    active_hash: platform.InlineString(40) = .{},
    queue: [32]platform.InlineString(40) = @splat(.{}),
    queue_len: u8 = 0,

    pub fn setWorkingDir(self: *GitCommitFilesPoller, dir: []const u8) void {
        self.poller.setWorkingDir(dir);
    }

    pub fn deinit(self: *GitCommitFilesPoller) void {
        self.poller.deinit();
        self.active_hash.clear();
        self.queue_len = 0;
    }

    pub fn isBusy(self: *const GitCommitFilesPoller) bool {
        return self.poller.isBusy() or self.active_hash.len > 0 or self.queue_len > 0;
    }

    pub fn isValidCommitHex(commit_hash: []const u8) bool {
        if (commit_hash.len < 4 or commit_hash.len > 40) return false;
        for (commit_hash) |ch| {
            if (!std.ascii.isHex(ch)) return false;
        }
        return true;
    }

    fn startHash(self: *GitCommitFilesPoller, commit_hash: []const u8) bool {
        if (!isValidCommitHex(commit_hash)) return false;
        var cmd_buf: [512]u8 = undefined;
        const cmd = if (@import("builtin").os.tag == .windows)
            std.fmt.bufPrint(
                &cmd_buf,
                "git --no-optional-locks diff-tree --no-commit-id -m --first-parent --relative --name-status -r --root {s} 2>NUL",
                .{commit_hash},
            ) catch return false
        else
            std.fmt.bufPrint(
                &cmd_buf,
                "git --no-optional-locks diff-tree --no-commit-id -m --first-parent --relative --name-status -r --root {s} 2>/dev/null",
                .{commit_hash},
            ) catch return false;
        self.poller.request(cmd);
        if (self.poller.isBusy()) {
            self.active_hash.set(commit_hash);
            return true;
        }
        self.active_hash.clear();
        return false;
    }

    pub fn enqueue(self: *GitCommitFilesPoller, commit_hash: []const u8) bool {
        if (!isValidCommitHex(commit_hash)) return false;
        if (self.active_hash.len > 0 and std.mem.eql(u8, self.active_hash.slice(), commit_hash)) {
            return true;
        }
        for (self.queue[0..self.queue_len]) |*q| {
            if (std.mem.eql(u8, q.slice(), commit_hash)) return true;
        }
        if (!self.poller.isBusy() and self.active_hash.len == 0) {
            return self.startHash(commit_hash);
        }
        if (self.queue_len >= self.queue.len) return false;
        self.queue[self.queue_len].set(commit_hash);
        self.queue_len += 1;
        return true;
    }

    pub fn poll(self: *GitCommitFilesPoller, alloc: std.mem.Allocator, commits: []GitCommitEntry) bool {
        const payload = self.poller.poll() orelse return false;
        const completed_hash = self.active_hash.slice();
        if (completed_hash.len > 0) {
            for (commits) |*c| {
                if (std.mem.eql(u8, c.hash(), completed_hash)) {
                    parseGitCommitFiles(alloc, payload, payload.len >= 65536, c);
                    break;
                }
            }
        }
        self.active_hash.clear();

        while (self.queue_len > 0) {
            var next_hash = self.queue[0];
            var j: usize = 0;
            while (j + 1 < self.queue_len) : (j += 1) {
                self.queue[j] = self.queue[j + 1];
            }
            self.queue_len -= 1;
            if (self.startHash(next_hash.slice())) {
                for (commits) |*c| {
                    if (std.mem.eql(u8, c.hash(), self.active_hash.slice())) {
                        c.files_loading = true;
                        break;
                    }
                }
                break;
            }
        }
        return true;
    }
};

/// Quotes a shell argument safely for `/bin/sh -c` on POSIX or `cmd.exe /C` on Windows.
/// Returns `null` if the argument contains control characters or unquotable metacharacters.
pub fn quoteShellArg(out_buf: []u8, arg: []const u8) ?[]const u8 {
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

/// Reads the current Git branch or detached HEAD directly from `.git/HEAD` without spawning a subprocess.
/// Guards against macOS `SF_DATALESS` iCloud files so Thread 0 never stalls in kernel hydration.
pub fn readBranchHeadFast(ws_root: []const u8, out_branch: *platform.InlineString(64)) bool {
    const clean_root = std.mem.trimEnd(u8, ws_root, "/\\");
    const has_dir = clean_root.len > 0 and !std.mem.eql(u8, clean_root, ".");

    var git_path_z: [512:0]u8 = @splat(0);
    const git_path_s = if (has_dir)
        std.fmt.bufPrint(git_path_z[0 .. git_path_z.len - 1], "{s}/.git", .{clean_root}) catch return false
    else
        std.fmt.bufPrint(git_path_z[0 .. git_path_z.len - 1], ".git", .{}) catch return false;
    git_path_z[git_path_s.len] = 0;

    var head_z: [512:0]u8 = @splat(0);
    if (platform.fs_util.isDirectoryOnDisk(&git_path_z)) {
        const hs = std.fmt.bufPrint(head_z[0 .. head_z.len - 1], "{s}/HEAD", .{git_path_s}) catch return false;
        head_z[hs.len] = 0;
    } else if (platform.fs_util.regularFileSizeOnDisk(&git_path_z) != null) {
        if (platform.fs_util.isDatalessFileOnDisk(&git_path_z)) {
            platform.fs_util.triggerAsyncICloudDownload(&git_path_z);
            return false;
        }
        const gfp = std.c.fopen(&git_path_z, "rb") orelse return false;
        var gbuf: [384]u8 = undefined;
        const gn = std.c.fread(&gbuf, 1, gbuf.len, gfp);
        _ = std.c.fclose(gfp);
        const gtrim = std.mem.trim(u8, gbuf[0..gn], " \t\r\n");
        if (!std.mem.startsWith(u8, gtrim, "gitdir:")) return false;
        const raw_dir = std.mem.trim(u8, gtrim["gitdir:".len..], " \t\r\n");
        if (raw_dir.len == 0) return false;
        const is_abs = raw_dir[0] == '/' or raw_dir[0] == '\\' or (raw_dir.len >= 2 and raw_dir[1] == ':');
        const hs = if (is_abs or !has_dir)
            std.fmt.bufPrint(head_z[0 .. head_z.len - 1], "{s}/HEAD", .{std.mem.trimEnd(u8, raw_dir, "/\\")}) catch return false
        else
            std.fmt.bufPrint(head_z[0 .. head_z.len - 1], "{s}/{s}/HEAD", .{ clean_root, std.mem.trimEnd(u8, raw_dir, "/\\") }) catch return false;
        head_z[hs.len] = 0;
    } else {
        return false;
    }

    if (platform.fs_util.isDatalessFileOnDisk(&head_z)) {
        platform.fs_util.triggerAsyncICloudDownload(&head_z);
        return false;
    }

    const fp = std.c.fopen(&head_z, "rb") orelse return false;
    defer _ = std.c.fclose(fp);
    var head_buf: [256]u8 = undefined;
    const n = std.c.fread(&head_buf, 1, head_buf.len, fp);
    const trimmed = std.mem.trim(u8, head_buf[0..n], " \t\r\n");
    if (trimmed.len == 0) return false;

    if (std.mem.startsWith(u8, trimmed, "ref: refs/heads/")) {
        const br = trimmed["ref: refs/heads/".len..];
        if (br.len == 0) return false;
        out_branch.set(br);
        return out_branch.len > 0;
    }
    if (std.mem.startsWith(u8, trimmed, "ref: ")) {
        const ref_path = trimmed["ref: ".len..];
        const base = std.fs.path.basename(ref_path);
        if (base.len == 0) return false;
        out_branch.set(base);
        return out_branch.len > 0;
    }
    if (trimmed.len >= 7) {
        for (trimmed) |ch| {
            if (!std.ascii.isHex(ch)) return false;
        }
        out_branch.set(trimmed[0..@min(trimmed.len, 8)]);
        return out_branch.len > 0;
    }
    return false;
}

/// Non-blocking asynchronous Git/zig_vcs diff poller for `*Git Diff*`.
pub const GitDiffPoller = struct {
    poller: platform.SubprocessPoller(16384) = .{},

    pub fn setWorkingDir(self: *GitDiffPoller, dir: []const u8) void {
        self.poller.setWorkingDir(dir);
    }

    pub fn deinit(self: *GitDiffPoller) void {
        self.poller.deinit();
    }

    pub fn isBusy(self: *const GitDiffPoller) bool {
        return self.poller.isBusy();
    }

    pub fn poll(self: *GitDiffPoller) ?[]const u8 {
        return self.poller.poll();
    }

    pub fn requestDiff(
        self: *GitDiffPoller,
        ws_root: []const u8,
        rel_path: []const u8,
        commit_sha: []const u8,
        staged: bool,
        is_untracked: bool,
        has_zvcs_db: bool,
    ) void {
        self.setWorkingDir(ws_root);

        var q_path_buf: [512]u8 = undefined;
        var q_sha_buf: [128]u8 = undefined;
        const q_path = if (rel_path.len > 0) (quoteShellArg(&q_path_buf, rel_path) orelse return) else "";
        const q_sha = if (commit_sha.len > 0) (quoteShellArg(&q_sha_buf, commit_sha) orelse return) else "";

        var cmd_buf: [1024]u8 = undefined;
        const is_win = (@import("builtin").os.tag == .windows);

        const cmd: []const u8 = if (q_sha.len > 0 and q_path.len > 0) blk: {
            if (is_win) {
                break :blk std.fmt.bufPrint(&cmd_buf, "git --no-optional-locks show --format=short -U4 {s} -- {s} 2>NUL", .{ q_sha, q_path }) catch return;
            } else if (has_zvcs_db) {
                const zvcs_cmd = if (std.mem.indexOf(u8, commit_sha, "..") != null) "diff" else "show";
                break :blk std.fmt.bufPrint(
                    &cmd_buf,
                    "out=$(git --no-optional-locks show --format=short -U4 {s} -- {s} 2>/dev/null); if [ -n \"$out\" ]; then printf '%s\\n' \"$out\"; else (./zig-out/bin/zig_vcs {s} {s} {s} || zig_vcs {s} {s} {s}) 2>/dev/null; fi",
                    .{ q_sha, q_path, zvcs_cmd, q_sha, q_path, zvcs_cmd, q_sha, q_path },
                ) catch return;
            } else {
                break :blk std.fmt.bufPrint(&cmd_buf, "git --no-optional-locks show --format=short -U4 {s} -- {s} 2>/dev/null", .{ q_sha, q_path }) catch return;
            }
        } else if (q_sha.len > 0) blk: {
            if (is_win) {
                break :blk std.fmt.bufPrint(&cmd_buf, "git --no-optional-locks show --format=short -U4 {s} 2>NUL", .{q_sha}) catch return;
            } else if (has_zvcs_db) {
                const zvcs_cmd = if (std.mem.indexOf(u8, commit_sha, "..") != null) "diff" else "show";
                break :blk std.fmt.bufPrint(
                    &cmd_buf,
                    "out=$(git --no-optional-locks show --format=short -U4 {s} 2>/dev/null); if [ -n \"$out\" ]; then printf '%s\\n' \"$out\"; else (./zig-out/bin/zig_vcs {s} {s} || zig_vcs {s} {s}) 2>/dev/null; fi",
                    .{ q_sha, zvcs_cmd, q_sha, zvcs_cmd, q_sha },
                ) catch return;
            } else {
                break :blk std.fmt.bufPrint(&cmd_buf, "git --no-optional-locks show --format=short -U4 {s} 2>/dev/null", .{q_sha}) catch return;
            }
        } else if (staged and q_path.len > 0) blk: {
            if (is_win) {
                break :blk std.fmt.bufPrint(&cmd_buf, "git --no-optional-locks diff --cached -U4 -- {s} 2>NUL", .{q_path}) catch return;
            } else {
                break :blk std.fmt.bufPrint(&cmd_buf, "git --no-optional-locks diff --cached -U4 -- {s} 2>/dev/null", .{q_path}) catch return;
            }
        } else if (q_path.len > 0 and is_untracked) blk: {
            if (is_win) {
                break :blk std.fmt.bufPrint(&cmd_buf, "git --no-optional-locks diff --no-index -U4 -- NUL {s} 2>NUL", .{q_path}) catch return;
            } else {
                break :blk std.fmt.bufPrint(&cmd_buf, "git --no-optional-locks diff --no-index -U4 -- /dev/null {s} 2>/dev/null", .{q_path}) catch return;
            }
        } else if (q_path.len > 0) blk: {
            if (is_win) {
                break :blk std.fmt.bufPrint(&cmd_buf, "git --no-optional-locks diff -U4 -- {s} 2>NUL", .{q_path}) catch return;
            } else if (has_zvcs_db) {
                break :blk std.fmt.bufPrint(
                    &cmd_buf,
                    "out=$(git --no-optional-locks diff -U4 -- {s} 2>/dev/null); if [ -z \"$out\" ]; then out=$(git --no-optional-locks diff HEAD -U4 -- {s} 2>/dev/null); fi; if [ -n \"$out\" ]; then printf '%s\\n' \"$out\"; else (./zig-out/bin/zig_vcs diff @ {s} || zig_vcs diff @ {s}) 2>/dev/null; fi",
                    .{ q_path, q_path, q_path, q_path },
                ) catch return;
            } else {
                break :blk std.fmt.bufPrint(
                    &cmd_buf,
                    "out=$(git --no-optional-locks diff -U4 -- {s} 2>/dev/null); if [ -n \"$out\" ]; then printf '%s\\n' \"$out\"; else git --no-optional-locks diff HEAD -U4 -- {s} 2>/dev/null; fi",
                    .{ q_path, q_path },
                ) catch return;
            }
        } else blk: {
            if (is_win) {
                break :blk "git --no-optional-locks diff -U4 2>NUL";
            } else if (has_zvcs_db) {
                break :blk "out=$(git --no-optional-locks diff -U4 2>/dev/null); if [ -n \"$out\" ]; then printf '%s\\n' \"$out\"; else (./zig-out/bin/zig_vcs diff || zig_vcs diff) 2>/dev/null; fi";
            } else {
                break :blk "git --no-optional-locks diff -U4 2>/dev/null";
            }
        };

        self.poller.request(cmd);
    }
};

pub const GitActionKind = enum {
    stage_path,
    unstage_path,
    stage_all,
    unstage_all,
    discard_path,
    commit,
};

pub const QueuedGitAction = struct {
    kind: GitActionKind = .stage_path,
    arg: platform.InlineString(512) = .{},
    stage_all_first: bool = false,
    reload_disk_after: bool = false,
};

pub const GitActionCompletion = struct {
    kind: GitActionKind = .stage_path,
    succeeded: bool = false,
    reload_disk_after: bool = false,
    error_summary: platform.InlineString(120) = .{},
};

/// Non-blocking FIFO queue for mutating Git working-tree commands (`add`, `reset`, `checkout`, `commit`).
pub const GitActionPoller = struct {
    poller: platform.SubprocessPoller(4096) = .{},
    active_kind: GitActionKind = .stage_path,
    active_reload_disk: bool = false,
    is_active: bool = false,
    temp_commit_path: [512:0]u8 = @splat(0),
    temp_commit_active: bool = false,
    commit_seq: u32 = 0,
    queue: [16]QueuedGitAction = @splat(.{}),
    queue_len: u8 = 0,

    pub fn setWorkingDir(self: *GitActionPoller, dir: []const u8) void {
        self.poller.setWorkingDir(dir);
    }

    fn cleanupTempCommitFile(self: *GitActionPoller) void {
        if (self.temp_commit_active) {
            _ = platform.fs_util.unlink(&self.temp_commit_path);
            self.temp_commit_active = false;
            self.temp_commit_path[0] = 0;
        }
    }

    pub fn deinit(self: *GitActionPoller) void {
        self.poller.deinit();
        self.cleanupTempCommitFile();
        self.is_active = false;
        self.active_reload_disk = false;
        self.queue_len = 0;
    }

    pub fn isBusy(self: *const GitActionPoller) bool {
        return self.is_active or self.poller.isBusy() or self.queue_len > 0;
    }

    fn startItem(self: *GitActionPoller, item: QueuedGitAction) bool {
        self.cleanupTempCommitFile();

        var cmd_buf: [1024]u8 = undefined;
        var q_arg_buf: [768]u8 = undefined;
        const is_win = (@import("builtin").os.tag == .windows);
        const is_wasm = @import("builtin").cpu.arch.isWasm();

        const cmd: []const u8 = switch (item.kind) {
            .stage_path => blk: {
                const q_p = quoteShellArg(&q_arg_buf, item.arg.slice()) orelse return false;
                break :blk if (is_win)
                    std.fmt.bufPrint(&cmd_buf, "(git --no-optional-locks add -- {s}) 2>&1 & call echo __GIT_RC:%ERRORLEVEL%__", .{q_p}) catch return false
                else
                    std.fmt.bufPrint(&cmd_buf, "(git --no-optional-locks add -- {s}) 2>&1; printf '\\n__GIT_RC:%d__' $?", .{q_p}) catch return false;
            },
            .unstage_path => blk: {
                const q_p = quoteShellArg(&q_arg_buf, item.arg.slice()) orelse return false;
                break :blk if (is_win)
                    std.fmt.bufPrint(&cmd_buf, "(git --no-optional-locks reset HEAD -- {s}) 2>&1 & call echo __GIT_RC:%ERRORLEVEL%__", .{q_p}) catch return false
                else
                    std.fmt.bufPrint(&cmd_buf, "(git --no-optional-locks reset HEAD -- {s}) 2>&1; printf '\\n__GIT_RC:%d__' $?", .{q_p}) catch return false;
            },
            .stage_all => if (is_win)
                "(git --no-optional-locks add -A) 2>&1 & call echo __GIT_RC:%ERRORLEVEL%__"
            else
                "(git --no-optional-locks add -A) 2>&1; printf '\\n__GIT_RC:%d__' $?",
            .unstage_all => if (is_win)
                "(git --no-optional-locks reset HEAD) 2>&1 & call echo __GIT_RC:%ERRORLEVEL%__"
            else
                "(git --no-optional-locks reset HEAD) 2>&1; printf '\\n__GIT_RC:%d__' $?",
            .discard_path => blk: {
                const q_p = quoteShellArg(&q_arg_buf, item.arg.slice()) orelse return false;
                break :blk if (is_win)
                    std.fmt.bufPrint(&cmd_buf, "(git --no-optional-locks checkout -- {s}) 2>&1 & call echo __GIT_RC:%ERRORLEVEL%__", .{q_p}) catch return false
                else
                    std.fmt.bufPrint(&cmd_buf, "(git --no-optional-locks checkout -- {s}) 2>&1; printf '\\n__GIT_RC:%d__' $?", .{q_p}) catch return false;
            },
            .commit => blk: {
                const msg = item.arg.slice();
                if (msg.len == 0) return false;
                self.commit_seq +%= 1;
                const pid: i64 = if (comptime (is_win or is_wasm)) 0 else @intCast(std.c.getpid());
                const tmp_root = std.mem.trimEnd(u8, platform.fs_util.tempDirPath(), "/\\");
                const path_s = std.fmt.bufPrint(
                    self.temp_commit_path[0 .. self.temp_commit_path.len - 1],
                    "{s}/lightning-commit-{d}-{d}.txt",
                    .{ tmp_root, pid, self.commit_seq },
                ) catch return false;
                self.temp_commit_path[path_s.len] = 0;
                if (!platform.fs_util.writeRawFileZ(&self.temp_commit_path, msg)) {
                    self.temp_commit_path[0] = 0;
                    return false;
                }
                self.temp_commit_active = true;
                const q_tmp = quoteShellArg(&q_arg_buf, path_s) orelse {
                    self.cleanupTempCommitFile();
                    return false;
                };
                if (item.stage_all_first) {
                    break :blk if (is_win)
                        std.fmt.bufPrint(&cmd_buf, "(git --no-optional-locks add -A && git --no-optional-locks commit -F {s}) 2>&1 & call echo __GIT_RC:%ERRORLEVEL%__", .{q_tmp}) catch {
                            self.cleanupTempCommitFile();
                            return false;
                        }
                    else
                        std.fmt.bufPrint(&cmd_buf, "(git --no-optional-locks add -A && git --no-optional-locks commit -F {s}) 2>&1; printf '\\n__GIT_RC:%d__' $?", .{q_tmp}) catch {
                            self.cleanupTempCommitFile();
                            return false;
                        };
                } else {
                    break :blk if (is_win)
                        std.fmt.bufPrint(&cmd_buf, "(git --no-optional-locks commit -F {s}) 2>&1 & call echo __GIT_RC:%ERRORLEVEL%__", .{q_tmp}) catch {
                            self.cleanupTempCommitFile();
                            return false;
                        }
                    else
                        std.fmt.bufPrint(&cmd_buf, "(git --no-optional-locks commit -F {s}) 2>&1; printf '\\n__GIT_RC:%d__' $?", .{q_tmp}) catch {
                            self.cleanupTempCommitFile();
                            return false;
                        };
                }
            },
        };

        self.poller.request(cmd);
        if (self.poller.isBusy()) {
            self.active_kind = item.kind;
            self.active_reload_disk = item.reload_disk_after;
            self.is_active = true;
            return true;
        }
        self.cleanupTempCommitFile();
        return false;
    }

    pub fn enqueue(self: *GitActionPoller, item: QueuedGitAction) bool {
        if (!self.is_active and !self.poller.isBusy()) {
            return self.startItem(item);
        }
        if (self.queue_len >= self.queue.len) return false;
        self.queue[self.queue_len] = item;
        self.queue_len += 1;
        return true;
    }

    pub fn parseCompletionPayload(
        kind: GitActionKind,
        reload_disk_after: bool,
        payload: []const u8,
    ) GitActionCompletion {
        var out = GitActionCompletion{
            .kind = kind,
            .succeeded = false,
            .reload_disk_after = reload_disk_after,
        };
        const marker = "__GIT_RC:";
        var body = payload;
        if (std.mem.lastIndexOf(u8, payload, marker)) |m_idx| {
            body = std.mem.trimEnd(u8, payload[0..m_idx], " \t\r\n");
            const after = payload[m_idx + marker.len ..];
            const end_idx = std.mem.indexOf(u8, after, "__") orelse after.len;
            const rc_str = std.mem.trim(u8, after[0..end_idx], " \t\r\n");
            if (std.fmt.parseInt(i32, rc_str, 10)) |rc| {
                out.succeeded = (rc == 0);
            } else |_| {
                out.succeeded = false;
            }
        }
        if (!out.succeeded) {
            var lines = std.mem.splitScalar(u8, body, '\n');
            while (lines.next()) |line| {
                const t = std.mem.trim(u8, line, " \t\r");
                if (t.len > 0) {
                    out.error_summary.set(t);
                    break;
                }
            }
        }
        return out;
    }

    pub fn poll(self: *GitActionPoller) ?GitActionCompletion {
        const payload = self.poller.poll() orelse return null;
        self.cleanupTempCommitFile();
        const result = parseCompletionPayload(self.active_kind, self.active_reload_disk, payload);
        self.is_active = false;
        self.active_reload_disk = false;

        while (self.queue_len > 0) {
            const next_item = self.queue[0];
            var j: usize = 0;
            while (j + 1 < self.queue_len) : (j += 1) {
                self.queue[j] = self.queue[j + 1];
            }
            self.queue_len -= 1;
            if (self.startItem(next_item)) break;
        }
        return result;
    }
};

test "git_client: parsePorcelainStatus and parseGitLog" {
    const files = [_]SampleFile{
        .{ .name = "main.zig", .path = "src/app/main.zig", .folder = "src/app", .initial_source = "" },
        .{ .name = "root.zig", .path = "src/ui/root.zig", .folder = "src/ui", .initial_source = "" },
    };
    const porcelain =
        "M  src/app/main.zig\n" ++
        " M src/ui/root.zig\n";
    var statuses: [2]GitFileStatus = @splat(.{});
    parsePorcelainStatus(porcelain, &files, &statuses);
    try std.testing.expect(statuses[0].staged);
    try std.testing.expect(!statuses[0].unstaged);
    try std.testing.expect(!statuses[1].staged);
    try std.testing.expect(statuses[1].unstaged);

    const log_sample =
        "COMMIT|a1b2c3d|Refactor UI widgets|2 hours ago\n" ++
        "M\tsrc/app/main.zig\n" ++
        "A\tsrc/ui/root.zig\n";
    var commits: [4]GitCommitEntry = @splat(.{});
    const n = parseGitLog(log_sample, &files, &commits);
    defer for (commits[0..n]) |*c| c.deinit(std.heap.c_allocator);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("a1b2c3d", commits[0].hash());
    try std.testing.expectEqualStrings("Refactor UI widgets", commits[0].subject());
    try std.testing.expectEqualStrings("2 hours ago", commits[0].relTime());
    try std.testing.expectEqual(@as(u16, 2), commits[0].files_changed);
    try std.testing.expectEqual(@as(usize, 2), commits[0].fileCount());
    try std.testing.expectEqualStrings("src/app/main.zig", commits[0].files_list.items[0].path.slice());
    try std.testing.expectEqual(@as(u8, 'M'), commits[0].files_list.items[0].status);
    try std.testing.expectEqualStrings("src/ui/root.zig", commits[0].files_list.items[1].path.slice());
    try std.testing.expectEqual(@as(u8, 'A'), commits[0].files_list.items[1].status);
}

test "git_client: GitStatusPoller non-blocking requestRefresh and poll" {
    var poller = GitStatusPoller{};
    defer poller.deinit();

    var statuses: [workspace_defaults.WORKSPACE_FILES.len]GitFileStatus = @splat(.{});
    var commits: std.ArrayListUnmanaged(GitCommitEntry) = .empty;
    defer {
        for (commits.items) |*c| c.deinit(std.testing.allocator);
        commits.deinit(std.testing.allocator);
    }
    var has_more = false;

    poller.requestRefresh();
    try std.testing.expect(poller.isBusy());

    // First immediate poll should return without blocking (false while child is still executing)
    _ = poller.poll(std.testing.allocator, &workspace_defaults.WORKSPACE_FILES, null, &statuses, &commits, &has_more);
}

test "git_client: parseGitLogList pagination and pipe subjects" {
    const alloc = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);

    for (0..101) |i| {
        if (i == 0) {
            try buf.print(alloc, "COMMIT|{x:0>7}|feat: handle a | b pipes|1 min ago\n", .{0x1000000 + i});
        } else {
            try buf.print(alloc, "COMMIT|{x:0>7}|Commit #{d}|{d} mins ago\n", .{ 0x1000000 + i, i, i + 1 });
        }
    }

    var page1: std.ArrayListUnmanaged(GitCommitEntry) = .empty;
    defer {
        for (page1.items) |*c| c.deinit(alloc);
        page1.deinit(alloc);
    }
    var has_more = false;
    parseGitLogList(alloc, buf.items, 100, &page1, &has_more);
    try std.testing.expectEqual(@as(usize, 100), page1.items.len);
    try std.testing.expect(has_more);
    try std.testing.expectEqualStrings("feat: handle a | b pipes", page1.items[0].subject());
    try std.testing.expectEqualStrings("1 min ago", page1.items[0].relTime());
    try std.testing.expect(!page1.items[0].files_loaded);

    // Fewer than page_limit commits -> has_more = false
    var short_buf: std.ArrayList(u8) = .empty;
    defer short_buf.deinit(alloc);
    for (0..42) |i| {
        try short_buf.print(alloc, "COMMIT|{x:0>7}|Short #{d}|yesterday\n", .{ 0x2000000 + i, i });
    }
    var page2: std.ArrayListUnmanaged(GitCommitEntry) = .empty;
    defer {
        for (page2.items) |*c| c.deinit(alloc);
        page2.deinit(alloc);
    }
    has_more = true;
    parseGitLogList(alloc, short_buf.items, 100, &page2, &has_more);
    try std.testing.expectEqual(@as(usize, 42), page2.items.len);
    try std.testing.expect(!has_more);
}

test "git_client: parseGitCommitFiles handles renames, truncation, and empty commits" {
    const alloc = std.testing.allocator;
    var entry = GitCommitEntry{};
    defer entry.deinit(alloc);
    entry.files_loading = true;

    const diff_sample =
        "M\tsrc/app/state.zig\n" ++
        "A\tsrc/app/new_mod.zig\n" ++
        "R100\tsrc/old_name.zig\tsrc/new_name.zig\n" ++
        "M\tsrc/truncated_half_path";
    parseGitCommitFiles(alloc, diff_sample, true, &entry);
    try std.testing.expect(entry.files_loaded);
    try std.testing.expect(!entry.files_loading);
    try std.testing.expectEqual(@as(usize, 3), entry.fileCount());
    try std.testing.expectEqual(@as(u16, 3), entry.files_changed);
    try std.testing.expectEqual(@as(u8, 'M'), entry.files_list.items[0].status);
    try std.testing.expectEqualStrings("src/app/state.zig", entry.files_list.items[0].path.slice());
    try std.testing.expectEqual(@as(u8, 'A'), entry.files_list.items[1].status);
    try std.testing.expectEqual(@as(u8, 'R'), entry.files_list.items[2].status);
    try std.testing.expectEqualStrings("src/new_name.zig", entry.files_list.items[2].path.slice());

    // Empty commit (`--allow-empty`) must still mark files_loaded = true and clear loading
    entry.files_loading = true;
    parseGitCommitFiles(alloc, "", false, &entry);
    try std.testing.expect(entry.files_loaded);
    try std.testing.expect(!entry.files_loading);
    try std.testing.expectEqual(@as(usize, 0), entry.fileCount());
    try std.testing.expectEqual(@as(u16, 0), entry.files_changed);
}

test "git_client: GitCommitPagePoller and GitCommitFilesPoller validation and queueing" {
    var page_poller = GitCommitPagePoller{};
    defer page_poller.deinit();
    try std.testing.expect(!page_poller.isBusy());
    try std.testing.expect(page_poller.requestPage(100, CommitPageSize));
    try std.testing.expect(page_poller.isBusy());
    // Busy page poller rejects duplicate overlapping request
    try std.testing.expect(!page_poller.requestPage(200, CommitPageSize));

    var files_poller = GitCommitFilesPoller{};
    defer files_poller.deinit();
    try std.testing.expect(!GitCommitFilesPoller.isValidCommitHex("abc")); // too short
    try std.testing.expect(!GitCommitFilesPoller.isValidCommitHex("9ea00e7; rm -rf")); // non-hex rejected
    try std.testing.expect(GitCommitFilesPoller.isValidCommitHex("9ea00e7"));

    try std.testing.expect(!files_poller.enqueue("bad;hash"));
    try std.testing.expect(files_poller.enqueue("9ea00e7"));
    try std.testing.expect(files_poller.isBusy());
    // Duplicate active hash returns true without growing queue
    try std.testing.expect(files_poller.enqueue("9ea00e7"));
    try std.testing.expectEqual(@as(u8, 0), files_poller.queue_len);
    // Distinct hashes queue and deduplicate
    try std.testing.expect(files_poller.enqueue("31cad59"));
    try std.testing.expect(files_poller.enqueue("31cad59"));
    try std.testing.expectEqual(@as(u8, 1), files_poller.queue_len);
}

test "git_client: parsePorcelainStatus scales to 4,105 workspace files including renames and subdir suffixes" {
    const alloc = std.testing.allocator;
    const total_files: usize = 4105;
    const path_storage = try alloc.alloc([32:0]u8, total_files);
    defer alloc.free(path_storage);
    const wfs = try alloc.alloc(SampleFile, total_files);
    defer alloc.free(wfs);
    const statuses = try alloc.alloc(GitFileStatus, total_files);
    defer alloc.free(statuses);

    for (0..total_files) |i| {
        const raw_p = try std.fmt.bufPrint(path_storage[i][0..path_storage[i].len], "src/pkg/mod_{d:0>4}.zig", .{i});
        path_storage[i][raw_p.len] = 0;
        const p: [:0]const u8 = path_storage[i][0..raw_p.len :0];
        wfs[i] = .{
            .name = p,
            .path = p,
            .folder = "src/pkg",
            .initial_source = "",
        };
    }

    var porcelain_buf: std.ArrayList(u8) = .empty;
    defer porcelain_buf.deinit(alloc);

    // 200 porcelain entries mixing staged, unstaged, untracked, renames, and subdirectory-prefixed paths
    for (0..200) |k| {
        const target_idx = k * 20;
        if (k == 0) {
            // Rename + workspace-subdirectory prefix suffix match
            try porcelain_buf.appendSlice(alloc, "R  subdir/old_name.zig -> subdir/src/pkg/mod_0000.zig\n");
        } else if (k % 3 == 0) {
            try porcelain_buf.print(alloc, "M  {s}\n", .{wfs[target_idx].path});
        } else if (k % 3 == 1) {
            try porcelain_buf.print(alloc, " M {s}\n", .{wfs[target_idx].path});
        } else {
            try porcelain_buf.print(alloc, "?? {s}\n", .{wfs[target_idx].path});
        }
    }

    parsePorcelainStatus(porcelain_buf.items, wfs, statuses);

    // Entry 0 (renamed with leading `subdir/` prefix)
    try std.testing.expect(statuses[0].staged);
    try std.testing.expectEqual(@as(u8, 'R'), statuses[0].staged_char);
    try std.testing.expect(!statuses[0].unstaged);

    // Verify all 200 affected slots and unaffected neighbors
    for (0..200) |k| {
        const target_idx = k * 20;
        if (k == 0) continue;
        if (k % 3 == 0) {
            try std.testing.expect(statuses[target_idx].staged);
            try std.testing.expectEqual(@as(u8, 'M'), statuses[target_idx].staged_char);
        } else if (k % 3 == 1) {
            try std.testing.expect(statuses[target_idx].unstaged);
            try std.testing.expectEqual(@as(u8, 'M'), statuses[target_idx].unstaged_char);
        } else {
            try std.testing.expect(statuses[target_idx].untracked);
            try std.testing.expectEqual(@as(u8, '?'), statuses[target_idx].unstaged_char);
        }
        try std.testing.expect(!statuses[target_idx + 1].staged);
        try std.testing.expect(!statuses[target_idx + 1].unstaged);
        try std.testing.expect(!statuses[target_idx + 1].untracked);
    }
}

test "git_client: quoteShellArg, readBranchHeadFast, GitDiffPoller, and GitActionPoller" {
    // 1. Shell quoting with spaces, quotes, dollar signs, and control-char rejection
    var qbuf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("'ECE 585/G6_Code/sim.c'", quoteShellArg(&qbuf, "ECE 585/G6_Code/sim.c").?);
    try std.testing.expectEqualStrings("'a'\\''b.c'", quoteShellArg(&qbuf, "a'b.c").?);
    try std.testing.expectEqualStrings("'$HOME/file.c'", quoteShellArg(&qbuf, "$HOME/file.c").?);
    try std.testing.expect(quoteShellArg(&qbuf, "bad\npath") == null);
    try std.testing.expect(quoteShellArg(&qbuf, "bad\x00path") == null);

    // 2. Fast `.git/HEAD` reader for branch ref, detached SHA, and worktree `gitdir:` file
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var tmp_buf: [512]u8 = undefined;
    const tmp_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &tmp_buf);
    const tmp_abs = tmp_buf[0..tmp_len];

    var repo_dir_z: [512:0]u8 = @splat(0);
    const repo_dir = try std.fmt.bufPrint(repo_dir_z[0 .. repo_dir_z.len - 1], "{s}/repo_std", .{tmp_abs});
    repo_dir_z[repo_dir.len] = 0;
    var git_dir_z: [512:0]u8 = @splat(0);
    const git_dir = try std.fmt.bufPrint(git_dir_z[0 .. git_dir_z.len - 1], "{s}/.git", .{repo_dir});
    git_dir_z[git_dir.len] = 0;
    _ = platform.fs_util.mkdir(&repo_dir_z, 0o755);
    _ = platform.fs_util.mkdir(&git_dir_z, 0o755);

    var head_z: [512:0]u8 = @splat(0);
    const head_s = try std.fmt.bufPrint(head_z[0 .. head_z.len - 1], "{s}/HEAD", .{git_dir});
    head_z[head_s.len] = 0;
    try std.testing.expect(platform.fs_util.writeRawFileZ(&head_z, "ref: refs/heads/feat/nonblocking\n"));

    var br = platform.InlineString(64){};
    try std.testing.expect(readBranchHeadFast(repo_dir, &br));
    try std.testing.expectEqualStrings("feat/nonblocking", br.slice());

    try std.testing.expect(platform.fs_util.writeRawFileZ(&head_z, "9ea00e7deadbeef1234567890\n"));
    try std.testing.expect(readBranchHeadFast(repo_dir, &br));
    try std.testing.expectEqualStrings("9ea00e7d", br.slice());

    // Worktree `.git` file pointing to external gitdir
    var wt_dir_z: [512:0]u8 = @splat(0);
    const wt_dir = try std.fmt.bufPrint(wt_dir_z[0 .. wt_dir_z.len - 1], "{s}/repo_wt", .{tmp_abs});
    wt_dir_z[wt_dir.len] = 0;
    var wt_real_z: [512:0]u8 = @splat(0);
    const wt_real = try std.fmt.bufPrint(wt_real_z[0 .. wt_real_z.len - 1], "{s}/wt_gitdir", .{tmp_abs});
    wt_real_z[wt_real.len] = 0;
    _ = platform.fs_util.mkdir(&wt_dir_z, 0o755);
    _ = platform.fs_util.mkdir(&wt_real_z, 0o755);

    var wt_real_head_z: [512:0]u8 = @splat(0);
    const wt_real_head = try std.fmt.bufPrint(wt_real_head_z[0 .. wt_real_head_z.len - 1], "{s}/HEAD", .{wt_real});
    wt_real_head_z[wt_real_head.len] = 0;
    try std.testing.expect(platform.fs_util.writeRawFileZ(&wt_real_head_z, "ref: refs/heads/wt-branch\n"));

    var wt_gitfile_z: [512:0]u8 = @splat(0);
    const wt_gitfile = try std.fmt.bufPrint(wt_gitfile_z[0 .. wt_gitfile_z.len - 1], "{s}/.git", .{wt_dir});
    wt_gitfile_z[wt_gitfile.len] = 0;
    var gitdir_line_buf: [512]u8 = undefined;
    const gitdir_line = try std.fmt.bufPrint(&gitdir_line_buf, "gitdir: {s}\n", .{wt_real});
    try std.testing.expect(platform.fs_util.writeRawFileZ(&wt_gitfile_z, gitdir_line));

    try std.testing.expect(readBranchHeadFast(wt_dir, &br));
    try std.testing.expectEqualStrings("wt-branch", br.slice());

    // 3. GitActionPoller completion parsing
    const ok_res = GitActionPoller.parseCompletionPayload(.commit, false, "[main abc1234] msg\n__GIT_RC:0__\n");
    try std.testing.expect(ok_res.succeeded);
    try std.testing.expectEqual(GitActionKind.commit, ok_res.kind);

    const err_res = GitActionPoller.parseCompletionPayload(.stage_path, false, "fatal: pathspec 'missing.c' did not match\n__GIT_RC:128__\n");
    try std.testing.expect(!err_res.succeeded);
    try std.testing.expect(std.mem.startsWith(u8, err_res.error_summary.slice(), "fatal: pathspec"));

    // 4. GitDiffPoller + GitActionPoller non-blocking spawn & completion in an isolated /tmp non-git dir
    const pid_val: i64 = if (comptime (@import("builtin").os.tag == .windows or @import("builtin").cpu.arch.isWasm())) 0 else @intCast(std.c.getpid());
    var non_git_dir_z: [512:0]u8 = @splat(0);
    const non_git_dir = try std.fmt.bufPrint(
        non_git_dir_z[0 .. non_git_dir_z.len - 1],
        "{s}/lightning-git-test-{d}",
        .{ std.mem.trimEnd(u8, platform.fs_util.tempDirPath(), "/\\"), pid_val },
    );
    non_git_dir_z[non_git_dir.len] = 0;
    _ = platform.fs_util.mkdir(&non_git_dir_z, 0o755);
    defer _ = platform.fs_util.rmdir(&non_git_dir_z);

    var diff_poller = GitDiffPoller{};
    defer diff_poller.deinit();
    diff_poller.requestDiff(non_git_dir, "sim.c", "", false, false, false);
    try std.testing.expect(diff_poller.isBusy());
    var diff_done = false;
    var attempts: usize = 0;
    while (attempts < 500) : (attempts += 1) {
        if (diff_poller.poll() != null) {
            diff_done = true;
            break;
        }
        const ts = std.c.timespec{ .sec = 0, .nsec = 1_000_000 };
        _ = std.c.nanosleep(&ts, null);
    }
    try std.testing.expect(diff_done);
    try std.testing.expect(!diff_poller.isBusy());

    var act_poller = GitActionPoller{};
    defer act_poller.deinit();
    act_poller.setWorkingDir(non_git_dir);
    var c_item = QueuedGitAction{ .kind = .commit };
    c_item.arg.set("test commit\nwith newline and 'quotes'");
    try std.testing.expect(act_poller.enqueue(c_item));
    var s_item = QueuedGitAction{ .kind = .stage_path };
    s_item.arg.set("missing_nonexistent.c");
    try std.testing.expect(act_poller.enqueue(s_item));
    try std.testing.expect(act_poller.isBusy());
    try std.testing.expectEqual(@as(u8, 1), act_poller.queue_len);

    var completions: usize = 0;
    attempts = 0;
    while (attempts < 1000 and completions < 2) : (attempts += 1) {
        if (act_poller.poll()) |comp| {
            try std.testing.expect(!comp.succeeded); // non_git_dir is not a git repo
            completions += 1;
        }
        const ts = std.c.timespec{ .sec = 0, .nsec = 1_000_000 };
        _ = std.c.nanosleep(&ts, null);
    }
    try std.testing.expectEqual(@as(usize, 2), completions);
    try std.testing.expect(!act_poller.isBusy());
    try std.testing.expect(!act_poller.temp_commit_active);
}
