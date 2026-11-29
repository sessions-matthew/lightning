//! Hardware-Accelerated Skia Vector VCS Commit DAG & 2D Node Graph Viewer (`src/ui/vcs_graph_viewer.zig`).
//!
//! Renders the `*VCS Graph*` buffer type using native Skia vector graphics (zero ASCII art):
//!   1. **Swimlane DAG View**:
//!      - Multi-lane commit swimlanes with anti-aliased cubic Bézier curves (`PathBuilder.cubicTo`)
//!        and outer neon glow strokes connecting `parent1` and `parent2` ($B + C - A$ merges).
//!      - Concentric vector commit nodes (`drawCircle`) with `@HEAD` emerald halos, merge double-rings,
//!        and $\mathbb{Z}[\mathcal{A}_\bot]$ amber conflict rings.
//!      - Interactive rounded commit cards (`drawRoundRect`) with vector ref pills (`@HEAD`, branch name,
//!        `MERGE B+C-A`, `Z[A_bot]`), author/timezone badges, and 1-click `Diff ↗` split-view pills.
//!      - Right-hand Vector Commit & Algebra Inspector card showing parent topology and $\mathbb{Z}[\mathcal{A}_\bot]$ status.
//!   2. **2D Interactive Node Canvas View**:
//!      - Built on `nodeGraph` (`src/ui/node_graph.zig`) with pan & cursor-anchored zoom across a 2D grid stage,
//!        draggable commit node cards, `parent1`/`parent2` → `tree` pins, and glowing cubic Bézier wires.

const std = @import("std");
const skia = @import("skia");
const root = @import("root.zig");
const node_graph = @import("node_graph.zig");
const c = skia.c;
const Color = skia.Color;
const Rect = skia.Rect;
const Context = root.Context;

pub const MaxGraphCommits: usize = 128;
pub const MaxLanes: usize = 6;
pub const MaxCommitFiles: usize = 12;

pub const VcsGraphCommitFile = struct {
    status: u8 = 'M',
    path: [80]u8 = @splat(0),
    path_len: u8 = 0,

    pub fn setPath(self: *VcsGraphCommitFile, s: []const u8) void {
        const n = @min(s.len, self.path.len);
        @memcpy(self.path[0..n], s[0..n]);
        self.path_len = @intCast(n);
    }
    pub fn pathSlice(self: *const VcsGraphCommitFile) []const u8 {
        return self.path[0..self.path_len];
    }
};

pub const VcsGraphCommit = struct {
    id: u32 = 0,
    parent1: ?u32 = null,
    parent2: ?u32 = null,
    has_conflicts: bool = false,
    is_head: bool = false,
    is_locked: bool = false,
    lane: u8 = 0,
    hash_label: [16]u8 = @splat(0),
    hash_len: u8 = 0,
    branch_label: [32]u8 = @splat(0),
    branch_len: u8 = 0,
    author: [48]u8 = @splat(0),
    author_len: u8 = 0,
    tz_label: [12]u8 = @splat(0),
    tz_len: u8 = 0,
    subject: [96]u8 = @splat(0),
    subject_len: u8 = 0,
    files: [MaxCommitFiles]VcsGraphCommitFile = @splat(.{}),
    file_count: u8 = 0,

    pub fn setHash(self: *VcsGraphCommit, s: []const u8) void {
        const n = @min(s.len, self.hash_label.len);
        @memcpy(self.hash_label[0..n], s[0..n]);
        self.hash_len = @intCast(n);
    }
    pub fn hashSlice(self: *const VcsGraphCommit) []const u8 {
        return self.hash_label[0..self.hash_len];
    }

    pub fn setBranch(self: *VcsGraphCommit, s: []const u8) void {
        const n = @min(s.len, self.branch_label.len);
        @memcpy(self.branch_label[0..n], s[0..n]);
        self.branch_len = @intCast(n);
    }
    pub fn branchSlice(self: *const VcsGraphCommit) []const u8 {
        return self.branch_label[0..self.branch_len];
    }

    pub fn setAuthor(self: *VcsGraphCommit, s: []const u8) void {
        const n = @min(s.len, self.author.len);
        @memcpy(self.author[0..n], s[0..n]);
        self.author_len = @intCast(n);
    }
    pub fn authorSlice(self: *const VcsGraphCommit) []const u8 {
        return self.author[0..self.author_len];
    }

    pub fn setTz(self: *VcsGraphCommit, s: []const u8) void {
        const n = @min(s.len, self.tz_label.len);
        @memcpy(self.tz_label[0..n], s[0..n]);
        self.tz_len = @intCast(n);
    }
    pub fn tzSlice(self: *const VcsGraphCommit) []const u8 {
        return self.tz_label[0..self.tz_len];
    }

    pub fn setSubject(self: *VcsGraphCommit, s: []const u8) void {
        const n = @min(s.len, self.subject.len);
        @memcpy(self.subject[0..n], s[0..n]);
        self.subject_len = @intCast(n);
    }
    pub fn subjectSlice(self: *const VcsGraphCommit) []const u8 {
        return self.subject[0..self.subject_len];
    }
};

pub const VcsGraphData = struct {
    commits: [MaxGraphCommits]VcsGraphCommit = @splat(.{}),
    commit_count: usize = 0,
    active_branch: [32]u8 = @splat(0),
    active_branch_len: u8 = 0,
    active_worktree: [32]u8 = @splat(0),
    active_worktree_len: u8 = 0,
    head_commit: u32 = 0,
    oplog_count: u32 = 0,
    is_zvcs: bool = true,

    pub fn setBranch(self: *VcsGraphData, s: []const u8) void {
        const n = @min(s.len, self.active_branch.len);
        @memcpy(self.active_branch[0..n], s[0..n]);
        self.active_branch_len = @intCast(n);
    }
    pub fn branchSlice(self: *const VcsGraphData) []const u8 {
        return if (self.active_branch_len > 0) self.active_branch[0..self.active_branch_len] else "main";
    }

    pub fn setWorktree(self: *VcsGraphData, s: []const u8) void {
        const n = @min(s.len, self.active_worktree.len);
        @memcpy(self.active_worktree[0..n], s[0..n]);
        self.active_worktree_len = @intCast(n);
    }
    pub fn worktreeSlice(self: *const VcsGraphData) []const u8 {
        return if (self.active_worktree_len > 0) self.active_worktree[0..self.active_worktree_len] else "main-wt";
    }
};

pub const VcsGraphMode = enum(u8) {
    swimlane_dag = 0,
    node_canvas_2d = 1,
};

pub const VcsGraphViewState = struct {
    mode: VcsGraphMode = .swimlane_dag,
    scroll_y: f32 = 0.0,
    selected_idx: usize = 0,
    expanded_mask: [2]u64 = .{ 1, 0 },
    hovered_idx: ?usize = null,
    hovered_file_idx: ?usize = null,
    hovered_inline_file_idx: ?usize = null,
    node_graph_state: node_graph.NodeGraphState(MaxGraphCommits) = .{},

    pub fn isExpanded(self: *const VcsGraphViewState, idx: usize) bool {
        if (idx >= 128) return false;
        const word = idx / 64;
        const bit: u6 = @intCast(idx % 64);
        return (self.expanded_mask[word] & (@as(u64, 1) << bit)) != 0;
    }

    pub fn toggleExpanded(self: *VcsGraphViewState, idx: usize) void {
        if (idx < 128) {
            const word = idx / 64;
            const bit: u6 = @intCast(idx % 64);
            self.expanded_mask[word] ^= (@as(u64, 1) << bit);
        }
    }

    pub fn setExpanded(self: *VcsGraphViewState, idx: usize, exp: bool) void {
        if (idx < 128) {
            const word = idx / 64;
            const bit: u6 = @intCast(idx % 64);
            const mask = (@as(u64, 1) << bit);
            if (exp) {
                self.expanded_mask[word] |= mask;
            } else {
                self.expanded_mask[word] &= ~mask;
            }
        }
    }
};

pub const VcsGraphResult = struct {
    open_diff_requested: bool = false,
    select_commit_requested: bool = false,
    context_menu_requested: bool = false,
    split_diff_to_side: bool = false,
    refresh_requested: bool = false,
    selected_commit_ref: [24]u8 = @splat(0),
    selected_commit_ref_len: u8 = 0,
    selected_file_path: [80]u8 = @splat(0),
    selected_file_path_len: u8 = 0,

    pub fn setCommitRef(self: *VcsGraphResult, s: []const u8) void {
        const n = @min(s.len, self.selected_commit_ref.len);
        @memcpy(self.selected_commit_ref[0..n], s[0..n]);
        self.selected_commit_ref_len = @intCast(n);
    }
    pub fn commitRefSlice(self: *const VcsGraphResult) []const u8 {
        return self.selected_commit_ref[0..self.selected_commit_ref_len];
    }

    pub fn setFilePath(self: *VcsGraphResult, s: []const u8) void {
        const n = @min(s.len, self.selected_file_path.len);
        @memcpy(self.selected_file_path[0..n], s[0..n]);
        self.selected_file_path_len = @intCast(n);
    }
    pub fn filePathSlice(self: *const VcsGraphResult) []const u8 {
        return self.selected_file_path[0..self.selected_file_path_len];
    }
};

const LANE_COLORS = [MaxLanes]u32{
    Color.rgb(52, 211, 153), // Lane 0: Emerald
    Color.rgb(56, 189, 248), // Lane 1: Cyan
    Color.rgb(168, 85, 247), // Lane 2: Violet
    Color.rgb(251, 191, 36), // Lane 3: Amber
    Color.rgb(244, 63, 94), // Lane 4: Rose
    Color.rgb(129, 140, 248), // Lane 5: Indigo
};

pub fn assignSwimlanes(data: *VcsGraphData) void {
    var active_lane_target: [MaxLanes]?u32 = @splat(null);
    for (data.commits[0..data.commit_count], 0..) |*cm, idx| {
        var chosen_lane: usize = 0;
        var found = false;
        for (0..MaxLanes) |l| {
            if (active_lane_target[l]) |target_id| {
                if (target_id == cm.id) {
                    chosen_lane = l;
                    found = true;
                    break;
                }
            }
        }
        if (!found) {
            for (0..MaxLanes) |l| {
                if (active_lane_target[l] == null) {
                    chosen_lane = l;
                    found = true;
                    break;
                }
            }
            if (!found) chosen_lane = idx % MaxLanes;
        }
        cm.lane = @intCast(chosen_lane);
        active_lane_target[chosen_lane] = cm.parent1;

        if (cm.parent2) |p2| {
            var p2_exists = false;
            for (0..MaxLanes) |l| {
                if (active_lane_target[l] == p2) {
                    p2_exists = true;
                    break;
                }
            }
            if (!p2_exists) {
                for (0..MaxLanes) |l| {
                    if (l != chosen_lane and active_lane_target[l] == null) {
                        active_lane_target[l] = p2;
                        break;
                    }
                }
            }
        }
    }
}

/// Parses `zig_vcs log --json` output into `VcsGraphData` and computes swimlane tracks.
pub fn parseZigVcsJsonLog(json_text: []const u8, branch_name: []const u8, out: *VcsGraphData) void {
    out.* = .{};
    out.setBranch(branch_name);
    out.setWorktree("main-wt");
    out.is_zvcs = true;

    var pos: usize = 0;
    while (pos < json_text.len and out.commit_count < MaxGraphCommits) {
        const id_key = std.mem.indexOfPos(u8, json_text, pos, "\"id\":") orelse break;
        const obj_end = std.mem.indexOfScalarPos(u8, json_text, id_key, '}') orelse json_text.len;
        const obj_slice = json_text[id_key..obj_end];

        var cm = VcsGraphCommit{};
        cm.id = parseJsonU32(obj_slice, "\"id\":") orelse 0;
        cm.parent1 = parseJsonOptionalU32(obj_slice, "\"parent1\":");
        cm.parent2 = parseJsonOptionalU32(obj_slice, "\"parent2\":");
        cm.has_conflicts = std.mem.indexOf(u8, obj_slice, "\"has_conflicts\":true") != null;

        var h_buf: [16]u8 = undefined;
        const h_str = std.fmt.bufPrint(&h_buf, "c{d}", .{cm.id}) catch "c0";
        cm.setHash(h_str);
        cm.setTz("-0800");

        if (parseJsonString(obj_slice, "\"author\":\"")) |auth| {
            const lt = std.mem.indexOfScalar(u8, auth, '<') orelse auth.len;
            cm.setAuthor(std.mem.trim(u8, auth[0..lt], " "));
        } else {
            cm.setAuthor("developer");
        }

        if (parseJsonString(obj_slice, "\"message\":\"")) |msg| {
            cm.setSubject(msg);
        } else {
            cm.setSubject("(no message)");
        }

        parseJsonCommitFiles(obj_slice, &cm);

        if (out.commit_count == 0) {
            cm.is_head = true;
            cm.setBranch(branch_name);
            out.head_commit = cm.id;
        }
        cm.is_locked = (cm.id > 0 and cm.id <= out.head_commit);

        out.commits[out.commit_count] = cm;
        out.commit_count += 1;
        pos = if (obj_end < json_text.len) obj_end + 1 else json_text.len;
    }

    assignSwimlanes(out);
}

fn parseJsonU32(s: []const u8, key: []const u8) ?u32 {
    const idx = std.mem.indexOf(u8, s, key) orelse return null;
    const after = s[idx + key.len ..];
    var end: usize = 0;
    while (end < after.len and std.ascii.isDigit(after[end])) : (end += 1) {}
    if (end == 0) return null;
    return std.fmt.parseInt(u32, after[0..end], 10) catch null;
}

fn parseJsonOptionalU32(s: []const u8, key: []const u8) ?u32 {
    const idx = std.mem.indexOf(u8, s, key) orelse return null;
    const after = s[idx + key.len ..];
    if (std.mem.startsWith(u8, after, "null")) return null;
    return parseJsonU32(s, key);
}

fn parseJsonString(s: []const u8, key: []const u8) ?[]const u8 {
    const idx = std.mem.indexOf(u8, s, key) orelse return null;
    const after = s[idx + key.len ..];
    var end: usize = 0;
    while (end < after.len) : (end += 1) {
        if (after[end] == '"' and (end == 0 or after[end - 1] != '\\')) break;
    }
    return after[0..end];
}

fn parseJsonCommitFiles(obj_slice: []const u8, cm: *VcsGraphCommit) void {
    cm.file_count = 0;
    const files_key = "\"files\":[";
    const key_idx = std.mem.indexOf(u8, obj_slice, files_key) orelse return;
    const after = obj_slice[key_idx + files_key.len ..];
    const close_br = std.mem.indexOfScalar(u8, after, ']') orelse after.len;
    const arr_slice = after[0..close_br];

    var pos: usize = 0;
    while (pos < arr_slice.len and cm.file_count < MaxCommitFiles) {
        const q_start = std.mem.indexOfScalarPos(u8, arr_slice, pos, '"') orelse break;
        var q_end = q_start + 1;
        while (q_end < arr_slice.len) : (q_end += 1) {
            if (arr_slice[q_end] == '"' and arr_slice[q_end - 1] != '\\') break;
        }
        if (q_end > q_start + 1) {
            const entry = arr_slice[q_start + 1 .. q_end];
            var cf = VcsGraphCommitFile{};
            if (entry.len > 2 and entry[1] == ':') {
                cf.status = entry[0];
                cf.setPath(entry[2..]);
            } else {
                cf.status = 'M';
                cf.setPath(entry);
            }
            cm.files[cm.file_count] = cf;
            cm.file_count += 1;
        }
        pos = q_end + 1;
    }
}

pub fn renderVcsGraphViewer(
    uic: *Context,
    id: []const u8,
    w: f32,
    h: f32,
    data: *const VcsGraphData,
    view_state: *VcsGraphViewState,
) VcsGraphResult {
    var result = VcsGraphResult{};
    var scope = uic.scopedState(id);
    defer scope.end();

    const avail_w = uic.availableWidth();
    const total_w: f32 = if (w <= 0) avail_w else w;
    const total_h: f32 = if (h <= 0) uic.availableHeight() else h;
    const header_h: f32 = 38.0;
    const canvas_h: f32 = @max(80.0, total_h - header_h);

    var outer = uic.column(.{
        .w = .pixels(total_w),
        .h = .pixels(total_h),
        .gap = 0,
        .bg_color = uic.theme.bg_canvas,
    });
    defer outer.end();

    if (view_state.selected_idx >= data.commit_count and data.commit_count > 0) {
        view_state.selected_idx = 0;
    }

    // ========================================================================
    // 1. Top Vector Control Bar
    // ========================================================================
    {
        var bar = uic.row(.{
            .w = .pixels(total_w),
            .h = .pixels(header_h),
            .padding = root.Padding.xy(12, 6),
            .gap = 6,
            .bg_color = Color.rgb(16, 21, 31),
            .border_color = uic.theme.border_subtle,
            .border_width = 1.0,
            .border_edges = .bottom_only,
        });
        defer bar.end();

        if (total_w >= 680.0) {
            _ = uic.chip(uic.fmt("@{s} (c{d})##vcsg_br", .{
                data.branchSlice(),
                data.head_commit,
            }), .{
                .active = true,
                .bordered = true,
                .mono = true,
            });
        }

        if (uic.chip("Swimlane DAG##vcsg_mode_swim", .{
            .active = (view_state.mode == .swimlane_dag),
            .bordered = true,
        })) {
            view_state.mode = .swimlane_dag;
        }
        if (uic.chip("2D Node Canvas##vcsg_mode_2d", .{
            .active = (view_state.mode == .node_canvas_2d),
            .bordered = true,
        })) {
            view_state.mode = .node_canvas_2d;
        }

        if (view_state.mode == .swimlane_dag and data.commit_count > 0) {
            var exp_count: usize = 0;
            for (0..data.commit_count) |idx| {
                if (view_state.isExpanded(idx)) exp_count += 1;
            }
            const any_multi = (exp_count > 1);
            if (uic.chip(if (any_multi) "Collapse All##vcsg_exp_all" else "Expand All##vcsg_exp_all", .{
                .active = any_multi,
                .bordered = true,
            })) {
                for (0..data.commit_count) |idx| {
                    view_state.setExpanded(idx, !any_multi);
                }
            }
        }

        const right_cluster_w: f32 = if (total_w >= 620.0) 224.0 else 118.0;
        if (uic.availableWidth() > right_cluster_w) {
            uic.spacer(uic.availableWidth() - right_cluster_w);
        }

        if (data.commit_count > 0) {
            const sel_cm = &data.commits[view_state.selected_idx];
            if (total_w >= 620.0) {
                if (uic.btn(uic.fmt("Diff {s}##vcsg_open_diff", .{sel_cm.hashSlice()}), .{ .w = .pixels(88), .h = 24 })) {
                    result.open_diff_requested = true;
                    result.split_diff_to_side = false;
                    result.setCommitRef(sel_cm.hashSlice());
                }
            }
            if (uic.btn("Split Diff ↗##vcsg_split_diff", .{ .w = .pixels(86), .h = 24 })) {
                result.open_diff_requested = true;
                result.split_diff_to_side = true;
                result.setCommitRef(sel_cm.hashSlice());
            }
        }
        if (uic.btn("↺##vcsg_refresh", .{ .w = .pixels(26), .h = 24 })) {
            result.refresh_requested = true;
        }
    }

    // ========================================================================
    // 2. Mode B: 2D Pan/Zoom Draggable DAG Node Canvas (`src/ui/node_graph.zig`)
    // ========================================================================
    if (view_state.mode == .node_canvas_2d) {
        render2DNodeCanvasMode(uic, total_w, canvas_h, data, view_state, &result);
        return result;
    }

    // ========================================================================
    // 3. Mode A: Clean Single-Line Swimlane DAG + Multi-Commit Inline Drawers
    // ========================================================================
    const resolved_canvas = uic.resolveIdAndLabel("##vcs_swimlane_canvas");
    const canvas_rect = uic.nextRect(total_w, canvas_h);
    const header_row_h: f32 = 34.0;
    const drawer_meta_h: f32 = 24.0;
    const inline_file_row_h: f32 = 24.0;
    const top_pad: f32 = 14.0;

    var row_tops: [MaxGraphCommits]f32 = @splat(0.0);
    var row_heights: [MaxGraphCommits]f32 = @splat(header_row_h);
    var accum_y: f32 = 0.0;
    for (0..data.commit_count) |idx| {
        row_tops[idx] = accum_y;
        var rh = header_row_h;
        if (view_state.isExpanded(idx)) {
            const f_cnt = @max(@as(usize, 1), data.commits[idx].file_count);
            rh += drawer_meta_h + @as(f32, @floatFromInt(f_cnt)) * inline_file_row_h + 10.0;
        }
        row_heights[idx] = rh;
        accum_y += rh;
    }

    const content_h = top_pad * 2.0 + @max(header_row_h, accum_y);
    const max_scroll_y = @max(0.0, content_h - canvas_h);

    const list_right = canvas_rect.right - 14.0;
    const rail_base_x = canvas_rect.left + 26.0;
    const lane_spacing: f32 = 20.0;

    // Determine max active lane to size rail gutter cleanly
    var max_lane: usize = 0;
    for (data.commits[0..data.commit_count]) |cm| {
        if (cm.lane > max_lane) max_lane = cm.lane;
    }
    const card_left_x = rail_base_x + @as(f32, @floatFromInt(max_lane)) * lane_spacing + 22.0;

    if (uic.pass == .input) {
        const hovered = uic.isHovered(canvas_rect);
        const prev_hov = view_state.hovered_idx;
        const prev_hov_file = view_state.hovered_file_idx;
        const prev_hov_inline = view_state.hovered_inline_file_idx;
        view_state.hovered_idx = null;
        view_state.hovered_file_idx = null;
        view_state.hovered_inline_file_idx = null;
        if (hovered) {
            uic.hot_id = resolved_canvas.wid;
            if (uic.scroll_dy != 0.0) {
                const snapped = root.snapScrollAxis(uic.scroll_dx, uic.scroll_dy);
                const next_y = std.math.clamp(view_state.scroll_y - snapped.dy, 0.0, max_scroll_y);
                if (next_y != view_state.scroll_y) {
                    view_state.scroll_y = next_y;
                    uic.markDirty(canvas_rect);
                    uic.invalidateWindow();
                }
            }

            if (uic.mouse_x < list_right and data.commit_count > 0) {
                const rel_y = (uic.mouse_y - canvas_rect.top - top_pad) + view_state.scroll_y;
                if (rel_y >= 0.0) {
                    var hit_idx: ?usize = null;
                    for (0..data.commit_count) |idx| {
                        if (rel_y >= row_tops[idx] and rel_y < row_tops[idx] + row_heights[idx]) {
                            hit_idx = idx;
                            break;
                        }
                    }
                    if (hit_idx) |idx| {
                        view_state.hovered_idx = idx;
                        uic.setCursor(.pointing_hand);
                        const local_y = rel_y - row_tops[idx];
                        const is_exp = view_state.isExpanded(idx);
                        const files_start_y = header_row_h + drawer_meta_h + 2.0;
                        if (is_exp and local_y >= files_start_y and data.commits[idx].file_count > 0) {
                            const f_idx: usize = @intFromFloat(@floor((local_y - files_start_y) / inline_file_row_h));
                            if (f_idx < data.commits[idx].file_count) {
                                view_state.hovered_inline_file_idx = f_idx;
                                if (uic.mouse_pressed) {
                                    uic.focused_id = resolved_canvas.wid;
                                    view_state.selected_idx = idx;
                                    result.open_diff_requested = true;
                                    result.split_diff_to_side = (uic.mouse_x >= list_right - 58.0);
                                    result.setCommitRef(data.commits[idx].hashSlice());
                                    result.setFilePath(data.commits[idx].files[f_idx].pathSlice());
                                    uic.markDirty(outer.rect);
                                    uic.invalidateWindow();
                                    if (uic.platform_ctx) |pctx| {
                                        pctx.needs_continuous_redraw = true;
                                    }
                                } else if (uic.right_mouse_pressed) {
                                    uic.focused_id = resolved_canvas.wid;
                                    view_state.selected_idx = idx;
                                    result.context_menu_requested = true;
                                    result.setCommitRef(data.commits[idx].hashSlice());
                                    result.setFilePath(data.commits[idx].files[f_idx].pathSlice());
                                    uic.markDirty(outer.rect);
                                    uic.invalidateWindow();
                                }
                            }
                        } else if (uic.mouse_pressed) {
                            uic.focused_id = resolved_canvas.wid;
                            view_state.selected_idx = idx;
                            result.select_commit_requested = true;
                            result.setCommitRef(data.commits[idx].hashSlice());
                            result.setFilePath("");
                            const diff_pill_left = list_right - 68.0;
                            if ((uic.mouse_x >= diff_pill_left and uic.mouse_x <= list_right - 4.0) or uic.mouse_click_count >= 2) {
                                result.open_diff_requested = true;
                                result.split_diff_to_side = true;
                                view_state.setExpanded(idx, true);
                            } else if (local_y < header_row_h) {
                                view_state.toggleExpanded(idx);
                            }
                            uic.markDirty(outer.rect);
                            uic.invalidateWindow();
                            if (uic.platform_ctx) |pctx| {
                                pctx.needs_continuous_redraw = true;
                            }
                        } else if (uic.right_mouse_pressed) {
                            uic.focused_id = resolved_canvas.wid;
                            view_state.selected_idx = idx;
                            result.context_menu_requested = true;
                            result.setCommitRef(data.commits[idx].hashSlice());
                            result.setFilePath("");
                            uic.markDirty(outer.rect);
                            uic.invalidateWindow();
                        }
                    }
                }
            }
        }
        if (view_state.hovered_idx != prev_hov or view_state.hovered_file_idx != prev_hov_file or view_state.hovered_inline_file_idx != prev_hov_inline) {
            uic.markDirty(canvas_rect);
        }
        view_state.scroll_y = std.math.clamp(view_state.scroll_y, 0.0, max_scroll_y);
    }

    if (uic.shouldPaint(canvas_rect)) {
        const save_clip = uic.canvas.save();
        defer uic.canvas.restoreToCount(save_clip);
        uic.canvas.clipRect(canvas_rect, .intersect, false);

        // Deep slate vector canvas background
        uic.paint.setStyle(.fill);
        uic.paint.setColor(Color.rgb(11, 15, 23));
        uic.canvas.drawRect(canvas_rect, uic.paint);

        if (data.commit_count == 0) {
            uic.paint.setColor(uic.theme.text_muted);
            uic.drawTextCached(
                uic.font_body,
                "No commits found in repository.",
                canvas_rect.left + 28.0,
                canvas_rect.top + 42.0,
            );
            return result;
        }

        // --------------------------------------------------------------------
        // Pass 1: Anti-Aliased Cubic Bézier Swimlane & Merge Wires
        // --------------------------------------------------------------------
        for (data.commits[0..data.commit_count], 0..) |cm, idx| {
            const x0 = rail_base_x + @as(f32, @floatFromInt(cm.lane)) * lane_spacing;
            const y0 = canvas_rect.top + top_pad + row_tops[idx] + header_row_h * 0.5 - view_state.scroll_y;
            const col0 = LANE_COLORS[cm.lane % MaxLanes];

            if (cm.parent1) |p1_id| {
                if (findCommitIndexById(data, p1_id)) |p1_idx| {
                    const p1_cm = data.commits[p1_idx];
                    const x1 = rail_base_x + @as(f32, @floatFromInt(p1_cm.lane)) * lane_spacing;
                    const y1 = canvas_rect.top + top_pad + row_tops[p1_idx] + header_row_h * 0.5 - view_state.scroll_y;
                    const is_active_edge = (view_state.selected_idx == idx or view_state.selected_idx == p1_idx);
                    drawBezierCommitEdge(uic, x0, y0, x1, y1, col0, is_active_edge);
                }
            }

            if (cm.parent2) |p2_id| {
                if (findCommitIndexById(data, p2_id)) |p2_idx| {
                    const p2_cm = data.commits[p2_idx];
                    const x2 = rail_base_x + @as(f32, @floatFromInt(p2_cm.lane)) * lane_spacing;
                    const y2 = canvas_rect.top + top_pad + row_tops[p2_idx] + header_row_h * 0.5 - view_state.scroll_y;
                    const col2 = LANE_COLORS[(p2_cm.lane + 1) % MaxLanes];
                    drawBezierCommitEdge(uic, x0, y0, x2, y2, col2, true);
                }
            }
        }

        // --------------------------------------------------------------------
        // Pass 2: Clean Single-Line Commit Rows + Recessed Multi-Expand Drawers
        // --------------------------------------------------------------------
        for (data.commits[0..data.commit_count], 0..) |cm, idx| {
            const row_y = canvas_rect.top + top_pad + row_tops[idx] - view_state.scroll_y;
            const cur_row_h = row_heights[idx];
            if (row_y + cur_row_h < canvas_rect.top or row_y > canvas_rect.bottom) continue;

            const cy = row_y + header_row_h * 0.5;
            const cx = rail_base_x + @as(f32, @floatFromInt(cm.lane)) * lane_spacing;
            const lane_col = if (cm.has_conflicts)
                Color.rgb(251, 191, 36)
            else
                LANE_COLORS[cm.lane % MaxLanes];
            const is_selected = (view_state.selected_idx == idx);
            const is_expanded = view_state.isExpanded(idx);
            const is_hovered = (view_state.hovered_idx != null and view_state.hovered_idx.? == idx);

            // Vector Commit Node Circle
            if (cm.is_head or is_selected or cm.parent2 != null or cm.has_conflicts) {
                uic.paint.setStyle(.fill);
                uic.paint.setColor(Color.withAlpha(lane_col, if (cm.is_head or is_selected) 64 else 38));
                uic.canvas.drawCircle(cx, cy, if (cm.is_head or is_selected) 9.5 else 8.0, uic.paint);
            }

            uic.paint.setStyle(.fill);
            uic.paint.setColor(Color.rgb(11, 15, 23));
            uic.canvas.drawCircle(cx, cy, 5.5, uic.paint);

            uic.paint.setStyle(.stroke);
            uic.paint.setStrokeWidth(if (cm.is_head or is_selected) 2.4 else 1.8);
            uic.paint.setColor(lane_col);
            uic.canvas.drawCircle(cx, cy, 5.0, uic.paint);

            if (cm.is_head or is_selected or cm.parent2 != null) {
                uic.paint.setStyle(.fill);
                uic.paint.setColor(if (cm.is_head) Color.rgb(52, 211, 153) else Color.white);
                uic.canvas.drawCircle(cx, cy, 2.6, uic.paint);
            }

            const row_w = @max(160.0, list_right - card_left_x);
            const hdr_rect = Rect.xywh(card_left_x, row_y + 2.0, row_w, header_row_h - 4.0);

            // Subtle row highlight on hover/selection/expansion (no heavy box border around every row)
            if (is_selected or is_hovered or is_expanded) {
                uic.paint.setStyle(.fill);
                uic.paint.setColor(if (is_selected)
                    Color.rgb(22, 32, 48)
                else if (is_hovered)
                    Color.rgb(18, 26, 40)
                else
                    Color.rgb(15, 22, 34));
                uic.canvas.drawRoundRect(hdr_rect, 6.0, 6.0, uic.paint);

                if (is_selected) {
                    uic.paint.setStyle(.stroke);
                    uic.paint.setStrokeWidth(1.0);
                    uic.paint.setColor(Color.withAlpha(lane_col, 140));
                    uic.canvas.drawRoundRect(hdr_rect, 6.0, 6.0, uic.paint);
                }
            }

            // Single-line Commit Row Content: Chevron + Hash Pill + Ref Pills + Subject + Right Metadata
            var cur_x = card_left_x + 8.0;
            const baseline_y = row_y + 21.5;
            const pill_y = row_y + 7.5;

            uic.paint.setStyle(.fill);
            uic.paint.setColor(if (is_expanded) lane_col else Color.rgb(100, 116, 139));
            uic.drawTextCached(uic.font_mono, if (is_expanded) "▾" else "▸", cur_x, baseline_y);
            cur_x += 16.0;

            cur_x += drawVectorPill(uic, cur_x, pill_y, cm.hashSlice(), lane_col, is_selected or cm.is_head) + 6.0;

            if (cm.is_head) {
                cur_x += drawVectorPill(uic, cur_x, pill_y, uic.fmt("@{s}", .{data.branchSlice()}), Color.rgb(52, 211, 153), true) + 6.0;
            }
            if (cm.parent2) |p2| {
                cur_x += drawVectorPill(uic, cur_x, pill_y, uic.fmt("merge c{d}+c{d}", .{ cm.parent1 orelse 0, p2 }), Color.rgb(168, 85, 247), false) + 6.0;
            }
            if (cm.has_conflicts) {
                cur_x += drawVectorPill(uic, cur_x, pill_y, "⚡ conflict", Color.rgb(251, 191, 36), true) + 6.0;
            }

            // Right-side fixed metadata columns (Diff pill + file count badge + optional author)
            const diff_pill_x = list_right - 56.0;
            _ = drawVectorPill(uic, diff_pill_x, pill_y, "Diff ↗", Color.rgb(56, 189, 248), is_hovered or is_selected);

            const files_badge = uic.fmt("{d}f", .{cm.file_count});
            const files_badge_x = diff_pill_x - 36.0;
            uic.paint.setStyle(.fill);
            uic.paint.setColor(Color.rgb(148, 163, 184));
            uic.drawTextCached(uic.font_mono, files_badge, files_badge_x, baseline_y);

            var right_limit_x = files_badge_x - 10.0;
            if (row_w >= 480.0) {
                const auth_w = uic.measureTextCached(uic.font_mono, cm.authorSlice());
                const auth_x = right_limit_x - auth_w - 8.0;
                if (auth_x > cur_x + 140.0) {
                    uic.paint.setColor(Color.rgb(100, 116, 139));
                    uic.drawTextCached(uic.font_mono, cm.authorSlice(), auth_x, baseline_y);
                    right_limit_x = auth_x - 12.0;
                }
            }

            // Commit Subject (cleanly clipped before right metadata)
            const max_subj_w = @max(40.0, right_limit_x - cur_x);
            const subj_clip = uic.canvas.save();
            uic.canvas.clipRect(Rect.xywh(cur_x, row_y, max_subj_w, header_row_h), .intersect, false);
            uic.paint.setStyle(.fill);
            uic.paint.setColor(if (is_selected or is_expanded) Color.white else Color.rgb(226, 232, 240));
            uic.drawTextCached(uic.font_body, cm.subjectSlice(), cur_x, baseline_y);
            uic.canvas.restoreToCount(subj_clip);

            // Recessed Inline Expanded Drawer (Multiple Commits Can Be Expanded Simultaneously)
            if (is_expanded) {
                const drawer_y = row_y + header_row_h;
                const drawer_h = cur_row_h - header_row_h - 6.0;
                const drawer_rect = Rect.xywh(card_left_x + 14.0, drawer_y, row_w - 14.0, drawer_h);

                uic.paint.setStyle(.fill);
                uic.paint.setColor(Color.rgb(14, 20, 32));
                uic.canvas.drawRoundRect(drawer_rect, 6.0, 6.0, uic.paint);

                uic.paint.setStyle(.stroke);
                uic.paint.setStrokeWidth(1.0);
                uic.paint.setColor(Color.rgb(28, 39, 56));
                uic.canvas.drawRoundRect(drawer_rect, 6.0, 6.0, uic.paint);

                // Left accent bar on expanded drawer
                uic.paint.setStyle(.fill);
                uic.paint.setColor(lane_col);
                uic.canvas.drawRoundRect(Rect.xywh(drawer_rect.left + 1.0, drawer_y + 4.0, 2.5, drawer_h - 8.0), 1.2, 1.2, uic.paint);

                // Compact Metadata & Algebraic Status Header inside Drawer
                const meta_y = drawer_y + 16.5;
                const topo_info = if (cm.parent2) |p2|
                    uic.fmt("{s} (UTC{s})  ·  Merge c{d} + c{d} - base", .{ cm.authorSlice(), cm.tzSlice(), cm.parent1 orelse 0, p2 })
                else if (cm.parent1) |p1|
                    uic.fmt("{s} (UTC{s})  ·  parent c{d}", .{ cm.authorSlice(), cm.tzSlice(), p1 })
                else
                    uic.fmt("{s} (UTC{s})  ·  root commit", .{ cm.authorSlice(), cm.tzSlice() });

                const inv_badge = if (cm.has_conflicts) "  ·  ⚡ PathSum Conflict in Z[A_bot]" else "  ·  ✓ PathSum Clean (∑ c_i = 1)";
                const meta_clip = uic.canvas.save();
                uic.canvas.clipRect(Rect.xywh(drawer_rect.left + 12.0, drawer_y, drawer_rect.right - drawer_rect.left - 20.0, drawer_meta_h), .intersect, false);
                uic.paint.setColor(Color.rgb(148, 163, 184));
                uic.drawTextCached(uic.font_mono, topo_info, drawer_rect.left + 12.0, meta_y);
                const topo_w = uic.measureTextCached(uic.font_mono, topo_info);
                uic.paint.setColor(if (cm.has_conflicts) Color.rgb(251, 191, 36) else Color.rgb(52, 211, 153));
                uic.drawTextCached(uic.font_mono, inv_badge, drawer_rect.left + 12.0 + topo_w, meta_y);
                uic.canvas.restoreToCount(meta_clip);

                // Changed Files List inside Drawer
                const files_top_y = drawer_y + drawer_meta_h + 2.0;
                if (cm.file_count == 0) {
                    uic.paint.setColor(Color.rgb(100, 116, 139));
                    uic.drawTextCached(uic.font_mono, "(No file changes in this commit)", drawer_rect.left + 12.0, files_top_y + 15.0);
                } else {
                    for (cm.files[0..cm.file_count], 0..) |*cf, f_idx| {
                        const fy = files_top_y + @as(f32, @floatFromInt(f_idx)) * inline_file_row_h;
                        const is_f_hov = is_hovered and (view_state.hovered_inline_file_idx != null and view_state.hovered_inline_file_idx.? == f_idx);
                        const f_rect = Rect.xywh(drawer_rect.left + 8.0, fy, (drawer_rect.right - drawer_rect.left) - 16.0, inline_file_row_h - 2.0);
                        const st_col = switch (cf.status) {
                            'A' => Color.rgb(52, 211, 153),
                            'D' => Color.rgb(244, 63, 94),
                            'U' => Color.rgb(251, 191, 36),
                            else => Color.rgb(56, 189, 248),
                        };

                        if (is_f_hov) {
                            uic.paint.setStyle(.fill);
                            uic.paint.setColor(Color.rgb(24, 35, 54));
                            uic.canvas.drawRoundRect(f_rect, 4.0, 4.0, uic.paint);
                        }

                        var st_buf: [2]u8 = .{ cf.status, 0 };
                        const p_w = drawVectorPill(uic, f_rect.left + 4.0, fy + 1.5, st_buf[0..1], st_col, is_f_hov);

                        // Render directory prefix in muted slate and filename in bright white
                        const full_p = cf.pathSlice();
                        const f_text_x = f_rect.left + 10.0 + p_w;
                        const max_fw = @max(40.0, (f_rect.right - 92.0) - f_text_x);
                        const f_clip = uic.canvas.save();
                        uic.canvas.clipRect(Rect.xywh(f_text_x, fy, max_fw, inline_file_row_h), .intersect, false);
                        uic.paint.setStyle(.fill);
                        if (std.mem.lastIndexOfScalar(u8, full_p, '/')) |slash| {
                            const dir_part = full_p[0 .. slash + 1];
                            const base_part = full_p[slash + 1 ..];
                            uic.paint.setColor(Color.rgb(100, 116, 139));
                            uic.drawTextCached(uic.font_mono, dir_part, f_text_x, fy + 15.0);
                            const dir_w = uic.measureTextCached(uic.font_mono, dir_part);
                            uic.paint.setColor(if (is_f_hov) Color.white else Color.rgb(241, 245, 249));
                            uic.drawTextCached(uic.font_mono, base_part, f_text_x + dir_w, fy + 15.0);
                        } else {
                            uic.paint.setColor(if (is_f_hov) Color.white else Color.rgb(241, 245, 249));
                            uic.drawTextCached(uic.font_mono, full_p, f_text_x, fy + 15.0);
                        }
                        uic.canvas.restoreToCount(f_clip);

                        _ = drawVectorPill(uic, f_rect.right - 84.0, fy + 1.5, "Diff", Color.rgb(56, 189, 248), is_f_hov);
                        _ = drawVectorPill(uic, f_rect.right - 40.0, fy + 1.5, "↗", Color.rgb(168, 85, 247), is_f_hov);
                    }
                }
            }
        }

        // Scrollbar thumb
        if (content_h > canvas_h + 1.0) {
            const track_h = canvas_h - 8.0;
            const thumb_h = @max(24.0, track_h * (canvas_h / content_h));
            const thumb_y = canvas_rect.top + 4.0 + (track_h - thumb_h) * (view_state.scroll_y / max_scroll_y);
            uic.paint.setStyle(.fill);
            uic.paint.setColor(Color.argb(90, 100, 116, 139));
            uic.canvas.drawRoundRect(Rect.xywh(canvas_rect.right - 6.0, thumb_y, 4.0, thumb_h), 2.0, 2.0, uic.paint);
        }
    }

    return result;
}

fn findCommitIndexById(data: *const VcsGraphData, target_id: u32) ?usize {
    for (data.commits[0..data.commit_count], 0..) |cm, idx| {
        if (cm.id == target_id) return idx;
    }
    return null;
}

fn drawBezierCommitEdge(
    uic: *Context,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    color: u32,
    is_active: bool,
) void {
    const pb = skia.PathBuilder.init() catch return;
    defer pb.deinit();

    pb.moveTo(x0, y0);
    if (@abs(x1 - x0) < 0.5) {
        pb.lineTo(x1, y1);
    } else {
        const ctrl_dy = @max(18.0, (y1 - y0) * 0.48);
        pb.cubicTo(x0, y0 + ctrl_dy, x1, y1 - ctrl_dy, x1, y1);
    }

    if (pb.detach()) |path| {
        defer path.deinit();
        uic.paint.setStyle(.stroke);
        uic.paint.setStrokeCap(.round);
        uic.paint.setStrokeJoin(.round);

        if (is_active) {
            uic.paint.setStrokeWidth(5.5);
            uic.paint.setColor(Color.withAlpha(color, 52));
            uic.canvas.drawPath(path, uic.paint);

            uic.paint.setStrokeWidth(2.4);
            uic.paint.setColor(color);
            uic.canvas.drawPath(path, uic.paint);
        } else {
            uic.paint.setStrokeWidth(1.9);
            uic.paint.setColor(Color.withAlpha(color, 185));
            uic.canvas.drawPath(path, uic.paint);
        }

        uic.paint.setStrokeCap(.butt);
        uic.paint.setStrokeJoin(.miter);
    } else |_| {}
}

fn drawVectorPill(
    uic: *Context,
    x: f32,
    y: f32,
    text: []const u8,
    accent: u32,
    filled_glow: bool,
) f32 {
    const text_w = uic.measureTextCached(uic.font_mono, text);
    const pill_w = text_w + 14.0;
    const pill_h: f32 = 19.0;
    const r = Rect.xywh(x, y, pill_w, pill_h);

    uic.paint.setStyle(.fill);
    uic.paint.setColor(Color.withAlpha(accent, if (filled_glow) 46 else 24));
    uic.canvas.drawRoundRect(r, 5.0, 5.0, uic.paint);

    uic.paint.setStyle(.stroke);
    uic.paint.setStrokeWidth(1.0);
    uic.paint.setColor(Color.withAlpha(accent, if (filled_glow) 200 else 120));
    uic.canvas.drawRoundRect(r, 5.0, 5.0, uic.paint);

    uic.paint.setStyle(.fill);
    uic.paint.setColor(if (filled_glow) Color.white else accent);
    uic.drawTextCached(uic.font_mono, text, x + 7.0, y + 13.5);
    return pill_w;
}

fn render2DNodeCanvasMode(
    uic: *Context,
    w: f32,
    h: f32,
    data: *const VcsGraphData,
    view_state: *VcsGraphViewState,
    result: *VcsGraphResult,
) void {
    const count = @min(data.commit_count, 12);
    var nodes: [12]node_graph.GraphNode = undefined;
    var edges: [24]node_graph.GraphEdge = undefined;
    var edge_count: usize = 0;

    const pin_in = &[_]node_graph.GraphPin{
        .{ .label = "parent1", .color = Color.rgb(56, 189, 248) },
        .{ .label = "parent2", .color = Color.rgb(168, 85, 247) },
    };
    const pin_out = &[_]node_graph.GraphPin{
        .{ .label = "tree Z[A]", .color = Color.rgb(52, 211, 153) },
    };

    // Compute true topological DAG generation (oldest = 0 on left -> @HEAD on right)
    // so parallel branches share the same column and all edges flow strictly left-to-right.
    var gens: [12]usize = @splat(0);
    var max_gen: usize = 0;
    var rev_i: usize = count;
    while (rev_i > 0) {
        rev_i -= 1;
        const cm = &data.commits[rev_i];
        var g: usize = 0;
        if (cm.parent1) |p1| {
            if (findCommitIndexById(data, p1)) |p1_idx| {
                if (p1_idx < count) g = @max(g, gens[p1_idx] + 1);
            }
        }
        if (cm.parent2) |p2| {
            if (findCommitIndexById(data, p2)) |p2_idx| {
                if (p2_idx < count) g = @max(g, gens[p2_idx] + 1);
            }
        }
        gens[rev_i] = g;
        if (g > max_gen) max_gen = g;
    }

    const col_pitch: f32 = 224.0;
    const total_span_w = @as(f32, @floatFromInt(max_gen)) * col_pitch;
    const start_x = -total_span_w * 0.5 - 92.0;

    for (0..count) |i| {
        const cm = &data.commits[i];
        const x_pos: f32 = start_x + @as(f32, @floatFromInt(gens[i])) * col_pitch;
        const y_pos: f32 = -110.0 + @as(f32, @floatFromInt(cm.lane)) * 145.0;
        const raw_sub = cm.subjectSlice();
        const short_sub = raw_sub[0..@min(raw_sub.len, 24)];

        nodes[i] = .{
            .id = @intCast(cm.id + 1),
            .title = uic.fmt("{s} · {d}f", .{ cm.hashSlice(), cm.file_count }),
            .subtitle = short_sub,
            .default_x = x_pos,
            .default_y = y_pos,
            .width = 184.0,
            .accent_color = if (cm.has_conflicts) Color.rgb(251, 191, 36) else LANE_COLORS[cm.lane % MaxLanes],
            .inputs = if (cm.parent2 != null) pin_in[0..2] else if (cm.parent1 != null) pin_in[0..1] else &.{},
            .outputs = pin_out,
            .status_badge = if (cm.is_head) "@HEAD" else if (cm.has_conflicts) "⚡ Z[A]" else if (cm.branchSlice().len > 0) cm.branchSlice() else cm.authorSlice(),
        };

        if (cm.parent1) |p1| {
            if (findCommitIndexById(data, p1)) |p1_idx| {
                if (p1_idx < count and edge_count < edges.len) {
                    edges[edge_count] = .{
                        .from_node = @intCast(p1 + 1),
                        .from_pin = 0,
                        .to_node = @intCast(cm.id + 1),
                        .to_pin = 0,
                        .active = (view_state.selected_idx == i),
                    };
                    edge_count += 1;
                }
            }
        }
        if (cm.parent2) |p2| {
            if (findCommitIndexById(data, p2)) |p2_idx| {
                if (p2_idx < count and edge_count < edges.len) {
                    edges[edge_count] = .{
                        .from_node = @intCast(p2 + 1),
                        .from_pin = 0,
                        .to_node = @intCast(cm.id + 1),
                        .to_pin = 1,
                        .active = true,
                    };
                    edge_count += 1;
                }
            }
        }
    }

    const ng_res = uic.nodeGraph(
        MaxGraphCommits,
        "vcs_2d_node_canvas",
        &view_state.node_graph_state,
        nodes[0..count],
        edges[0..edge_count],
        .{
            .w = .pixels(w),
            .h = .pixels(h),
            .corner_radius = 0.0,
            .show_grid = true,
        },
    );

    if (ng_res.clicked_node) |nid| {
        const cid: u32 = nid - 1;
        if (findCommitIndexById(data, cid)) |c_idx| {
            view_state.selected_idx = c_idx;
            result.select_commit_requested = true;
            result.setCommitRef(data.commits[c_idx].hashSlice());
            result.setFilePath("");
            if (uic.mouse_click_count >= 2) {
                result.open_diff_requested = true;
                result.split_diff_to_side = true;
            }
            uic.invalidateWindow();
            if (uic.platform_ctx) |pctx| {
                pctx.needs_continuous_redraw = true;
            }
        }
    } else if (uic.pass == .input and uic.right_mouse_pressed) {
        if (ng_res.hovered_node) |nid| {
            const cid: u32 = nid - 1;
            if (findCommitIndexById(data, cid)) |c_idx| {
                view_state.selected_idx = c_idx;
                result.context_menu_requested = true;
                result.setCommitRef(data.commits[c_idx].hashSlice());
                result.setFilePath("");
                uic.invalidateWindow();
            }
        }
    }
}

test "vcs_graph_viewer: parseZigVcsJsonLog and swimlane assignment" {
    const sample_json =
        \\{"commits":[{"id":3,"parent1":2,"parent2":1,"author":"Alice <a@b>","message":"Merge branch feat","timestamp":1700000300,"has_conflicts":false},{"id":2,"parent1":1,"parent2":null,"author":"Bob <b@c>","message":"Main work","timestamp":1700000200,"has_conflicts":false},{"id":1,"parent1":0,"parent2":null,"author":"Alice <a@b>","message":"Init","timestamp":1700000100,"has_conflicts":false}]}
    ;
    var data = VcsGraphData{};
    parseZigVcsJsonLog(sample_json, "main", &data);
    try std.testing.expectEqual(@as(usize, 3), data.commit_count);
    try std.testing.expectEqual(@as(u32, 3), data.commits[0].id);
    try std.testing.expectEqual(@as(?u32, 2), data.commits[0].parent1);
    try std.testing.expectEqual(@as(?u32, 1), data.commits[0].parent2);
    try std.testing.expectEqualStrings("c3", data.commits[0].hashSlice());
    try std.testing.expectEqualStrings("Merge branch feat", data.commits[0].subjectSlice());
}
