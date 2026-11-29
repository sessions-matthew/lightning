//! Isolated Two-Pass Settling & Retained Widget-Tree Reconciler Example (`examples/reconciler/main.zig`).
//!
//! Demonstrates deterministic `Pass.input` settle re-passes + retained `WidgetCommitEntry`
//! diffing across a 4-region workbench layout:
//!   1. Top Titlebar / Control Strip (with optional live telemetry HUD and upstream status badge)
//!   2. Left Scrollable File Explorer (`empty_dir/` + 60-file `src/core/` directory)
//!   3. Right Editor Summary + Resizable Bottom Debug Split (`Variables`, `Call Stack`, `Reconciler Log`)
//!   4. Floating `overlayBox` Card with movable anchors and 6px drop-shadow cleanup

const std = @import("std");
const skia = @import("skia");
const c = skia.c;
const Color = skia.Color;
const Rect = skia.Rect;
const ui = @import("ui");
const Padding = ui.Padding;
const platform = @import("platform");
const PlatformContext = platform.PlatformContext;

pub const DemoConfig = struct {
    show_dirty_overlay: bool = true,
};

pub const MaxLogEntries: usize = 8;

pub const ReconcilerDemoState = struct {
    frame_arena: std.heap.ArenaAllocator,
    fonts: ui.FontSet,
    ui_ctx: ui.Context,
    reconciler: ui.Reconciler = .{},
    doc: DemoConfig = .{},

    show_live_hud: bool = false,
    upstream_flag: bool = false,
    empty_dir_expanded: bool = false,
    core_dir_expanded: bool = false,
    selected_file_idx: i32 = 0,
    debug_panel_h: f32 = 170.0,
    debug_tab: u8 = 0,
    overlay_open: bool = false,
    overlay_pos_idx: u8 = 0,

    logs: [MaxLogEntries]platform.InlineString(64) = @splat(.{}),
    log_count: usize = 0,

    pub fn init(self: *ReconcilerDemoState, ctx: *PlatformContext) void {
        self.fonts = ui.FontSet.init(ctx, .{});
        self.ui_ctx = self.fonts.initContext(self.frame_arena.allocator(), ctx);
        self.show_live_hud = true;
        self.recordLog("Reconciler ready");
    }

    pub fn deinit(self: *ReconcilerDemoState) void {
        self.ui_ctx.deinit();
        self.fonts.deinit();
        self.frame_arena.deinit();
    }

    pub fn recordLog(self: *ReconcilerDemoState, msg: []const u8) void {
        if (self.log_count < MaxLogEntries) {
            self.logs[self.log_count].set(msg);
            self.log_count += 1;
        } else {
            for (0..MaxLogEntries - 1) |i| {
                self.logs[i] = self.logs[i + 1];
            }
            self.logs[MaxLogEntries - 1].set(msg);
        }
    }
};

comptime {
    ui.exportReconciledPlugin(ReconcilerDemoState, "doc", 1, buildReconciledDemo);
}

pub fn buildReconciledDemo(state: *ReconcilerDemoState, ctx: *PlatformContext) void {
    const uic = &state.ui_ctx;

    // 1. Top Titlebar (with optional live telemetry HUD badges in interactive mode)
    if (state.show_live_hud) {
        const stats = state.reconciler.last_stats;
        const b_passes = uic.fmt("Pass:{d}", .{stats.settle_passes});
        const b_tracked = uic.fmt("Track:{d}", .{stats.tracked_count});
        const b_dirty = uic.fmt("Dirty:{d:.1}% ({d})", .{ stats.dirty_pct, stats.dirty_rect_count });
        const b_diff = uic.fmt("+{d}/-{d}/~{d}/M{d}", .{ stats.added_count, stats.removed_count, stats.updated_count, stats.moved_count });
        const badges = [_]ui.BadgeSpec{
            .{ .text = b_passes, .accent = stats.settle_passes > 1 },
            .{ .text = b_tracked },
            .{ .text = b_dirty, .accent = stats.dirty_pct > 0.0 and stats.dirty_pct < 50.0 },
            .{ .text = b_diff },
        };
        uic.titlebar("UI Reconciler Workbench", &badges);
    } else {
        const static_badges = [_]ui.BadgeSpec{
            .{ .text = "SETTLED-2P", .accent = true },
            .{ .text = "RETAINED-DIFF" },
        };
        uic.titlebar("UI Reconciler Workbench", &static_badges);
    }

    // Top Action & Upstream Status Strip (rendered BEFORE downstream controls to exercise Pass.input settling)
    {
        var strip = uic.row(.{
            .w = .fill,
            .h = .pixels(38),
            .padding = Padding.xy(12, 6),
            .gap = 8,
            .bg_color = uic.theme.bg_panel,
            .border_color = uic.theme.border_subtle,
            .border_width = 1.0,
            .border_edges = .{ .bottom = true },
        });
        defer strip.end();

        if (state.upstream_flag) {
            uic.badge("UPSTREAM: ARMED", Color.rgb(34, 84, 61), Color.rgb(134, 239, 172));
        } else {
            uic.badge("UPSTREAM: IDLE", uic.theme.bg_card, uic.theme.text_muted);
        }

        if (uic.btn(if (state.overlay_open) "Hide Card##ov_tog" else "Show Card##ov_tog", .{ .w = .pixels(108), .h = 24 })) {
            state.overlay_open = !state.overlay_open;
            state.recordLog(if (state.overlay_open) "Opened floating card" else "Closed floating card");
        }
        if (uic.btn("Move Card##ov_mv", .{ .w = .pixels(104), .h = 24 })) {
            state.overlay_pos_idx ^= 1;
            state.overlay_open = true;
            state.recordLog("Moved floating card");
        }
        if (uic.btn(if (state.doc.show_dirty_overlay) "HUD Overlay: ON##hud_tog" else "HUD Overlay: OFF##hud_tog", .{ .w = .pixels(140), .h = 24 })) {
            state.doc.show_dirty_overlay = !state.doc.show_dirty_overlay;
        }
    }

    // 2 + 3. Main Body Split: Left Scrollable File Explorer | Right Editor + Bottom Debug Split
    {
        var body = uic.row(.{ .w = .fill, .h = .fill, .gap = 0 });
        defer body.end();

        // Region 2: Left File Explorer
        {
            var exp_col = uic.column(.{
                .w = .pixels(250),
                .h = .fill,
                .padding = Padding.all(0),
                .gap = 0,
                .bg_color = uic.theme.bg_panel,
                .border_color = uic.theme.border_subtle,
                .border_width = 1.0,
                .border_edges = .{ .right = true },
            });
            defer exp_col.end();

            {
                var exp_hdr = uic.row(.{
                    .w = .fill,
                    .h = .pixels(28),
                    .padding = Padding.xy(10, 4),
                    .gap = 6,
                    .bg_color = uic.theme.bg_panel,
                    .border_color = uic.theme.border_subtle,
                    .border_width = 1.0,
                    .border_edges = .{ .bottom = true },
                });
                defer exp_hdr.end();
                uic.monoLabel("EXPLORER", uic.theme.text_muted);
                uic.fillSpacer(120);
                const sel_tag = if (state.selected_file_idx >= 0)
                    uic.fmt("sel #{d:0>2}", .{@as(u32, @intCast(state.selected_file_idx))})
                else
                    "none";
                uic.monoLabel(sel_tag, uic.theme.accent_hover);
                if (uic.btn("-##exp_collapse", .{ .w = .pixels(22), .h = 18 })) {
                    state.empty_dir_expanded = false;
                    state.core_dir_expanded = false;
                    state.recordLog("Collapsed all folders");
                }
            }

            {
                var exp_scope = uic.scopedState("explorer");
                defer exp_scope.end();
                var sp = uic.scrollPanel("explorer_scroll", .{
                    .w = .fill,
                    .h = .fill,
                    .padding = Padding.all(6),
                    .gap = 2,
                    .bg_color = uic.theme.bg_panel,
                });
                defer sp.end();

                const empty_res = uic.treeFolderNodeEx("empty_dir##empty_dir", 0, &state.empty_dir_expanded, "0");
                if (empty_res.clicked) {
                    state.recordLog(if (state.empty_dir_expanded) "Expanded empty_dir" else "Collapsed empty_dir");
                }
                if (state.empty_dir_expanded) {
                    var empty_g = uic.scopedId("empty_msg");
                    defer empty_g.end();
                    uic.monoLabel("  (empty directory)", uic.theme.text_muted);
                }

                const core_res = uic.treeFolderNodeEx("src/core##src_core", 0, &state.core_dir_expanded, "60");
                if (core_res.clicked) {
                    state.recordLog(if (state.core_dir_expanded) "Expanded src/core" else "Collapsed src/core");
                }
                if (state.core_dir_expanded) {
                    for (0..60) |i| {
                        var row_g = uic.scopedId(i);
                        defer row_g.end();
                        const fname = uic.fmt("module_{d:0>2}.zig", .{i});
                        const item_res = uic.listItemEx(.{
                            .label = fname,
                            .indent_level = 1,
                            .selected = (state.selected_file_idx == @as(i32, @intCast(i))),
                            .mono_label = true,
                            .icon_text = "zig",
                            .icon_color = uic.theme.accent_hover,
                            .meta = if (i % 5 == 0) "M" else "",
                            .meta_color = uic.theme.warning,
                        });
                        if (item_res.clicked) {
                            state.selected_file_idx = @intCast(i);
                            state.recordLog(fname);
                        }
                    }
                }
            }
        }

        // Region 3: Right Editor Summary + Resizable Bottom Debug Split
        {
            var right_col = uic.column(.{ .w = .fill, .h = .fill, .padding = Padding.all(0), .gap = 0 });
            defer right_col.end();

            const sash_h: f32 = 5.0;
            const ed_h = @max(60.0, uic.availableHeight() - sash_h - state.debug_panel_h);

            // Upper Editor Inspector Pane
            {
                var ed_col = uic.column(.{
                    .w = .fill,
                    .h = .pixels(ed_h),
                    .padding = Padding.all(16),
                    .gap = 8,
                    .bg_color = uic.theme.bg_canvas,
                });
                defer ed_col.end();

                const active_title = if (state.selected_file_idx >= 0)
                    uic.fmt("Active File: src/core/module_{d:0>2}.zig", .{@as(u32, @intCast(state.selected_file_idx))})
                else
                    "Active File: <none>";
                uic.heading(active_title);

                uic.monoLabel(
                    uic.fmt(
                        "empty_dir={s}  src/core={s}  debug_h={d:.0}  upstream={s}",
                        .{
                            if (state.empty_dir_expanded) "open" else "closed",
                            if (state.core_dir_expanded) "open" else "closed",
                            state.debug_panel_h,
                            if (state.upstream_flag) "armed" else "idle",
                        },
                    ),
                    uic.theme.text_muted,
                );
                uic.divider();

                if (state.core_dir_expanded and state.selected_file_idx >= 0) {
                    const idx_u: u32 = @intCast(state.selected_file_idx);
                    uic.monoLabel(uic.fmt("pub fn handler_{d:0>2}(val: u32) u32 {{ return val *% 31 + {d}; }}", .{ idx_u, idx_u }), uic.theme.text_primary);
                } else {
                    uic.label("Expand src/core in the explorer or resize the debug panel below.", null);
                }

                if (uic.btn("Flip Upstream Flag##downstream_btn", .{ .w = .pixels(196), .h = 28, .variant = .primary })) {
                    state.upstream_flag = !state.upstream_flag;
                    state.recordLog(if (state.upstream_flag) "Upstream -> ARMED" else "Upstream -> IDLE");
                }
            }

            // Resizable horizontal splitter anchored at window bottom
            _ = uic.resizableSash("debug_split_sash", false, 0, &state.debug_panel_h, 110.0, 320.0, ctx.height, true);

            // Bottom Debug Split Panel
            {
                var dbg_col = uic.column(.{
                    .w = .fill,
                    .h = .pixels(state.debug_panel_h),
                    .padding = Padding.all(0),
                    .gap = 0,
                    .bg_color = uic.theme.bg_panel,
                    .border_color = uic.theme.border_subtle,
                    .border_width = 1.0,
                    .border_edges = .{ .top = true },
                });
                defer dbg_col.end();

                {
                    var tab_row = uic.row(.{
                        .w = .fill,
                        .h = .pixels(28),
                        .padding = Padding.xy(8, 2),
                        .gap = 8,
                        .bg_color = uic.theme.bg_panel,
                        .border_color = uic.theme.border_subtle,
                        .border_width = 1.0,
                        .border_edges = .{ .bottom = true },
                    });
                    defer tab_row.end();

                    if (uic.panelTabWithBadge("Variables##dbg_vars", state.debug_tab == 0, 3)) {
                        state.debug_tab = 0;
                        state.recordLog("Tab -> Variables");
                    }
                    if (uic.panelTabWithBadge("Call Stack##dbg_stack", state.debug_tab == 1, 2)) {
                        state.debug_tab = 1;
                        state.recordLog("Tab -> Call Stack");
                    }
                    if (uic.panelTabWithBadge("Reconciler Log##dbg_log", state.debug_tab == 2, state.log_count)) {
                        state.debug_tab = 2;
                    }
                }

                {
                    var tab_body = uic.column(.{
                        .w = .fill,
                        .h = .fill,
                        .padding = Padding.all(10),
                        .gap = 4,
                        .bg_color = uic.theme.bg_panel,
                    });
                    defer tab_body.end();

                    switch (state.debug_tab) {
                        0 => {
                            var vg = uic.scopedId("tab_vars");
                            defer vg.end();
                            uic.monoLabel("selected_idx : i32 = " ++ "", null);
                            uic.monoLabel(uic.fmt("  value = {d}", .{state.selected_file_idx}), uic.theme.accent_hover);
                            uic.divider();
                            uic.monoLabel(uic.fmt("overlay_pos  : u8  = {d}", .{state.overlay_pos_idx}), uic.theme.text_primary);
                            uic.monoLabel(uic.fmt("debug_h      : f32 = {d:.1}", .{state.debug_panel_h}), uic.theme.text_muted);
                        },
                        1 => {
                            var sg = uic.scopedId("tab_stack");
                            defer sg.end();
                            uic.badge("FRAME #0 ACTIVE", Color.rgb(42, 58, 92), Color.rgb(165, 195, 255));
                            uic.monoLabel("#0  ui.reconciler.runSettledTwoPhaseFrame", uic.theme.text_primary);
                            uic.monoLabel("#1  examples.reconciler.buildReconciledDemo", uic.theme.text_muted);
                        },
                        else => {
                            var lg = uic.scopedId("tab_logs");
                            defer lg.end();
                            const n_show = @min(state.log_count, 5);
                            if (n_show == 0) {
                                uic.monoLabel("(no logged transitions)", uic.theme.text_muted);
                            } else {
                                for (0..n_show) |k| {
                                    const entry_idx = state.log_count - 1 - k;
                                    uic.monoLabel(uic.fmt("- {s}", .{state.logs[entry_idx].slice()}), uic.theme.text_primary);
                                }
                            }
                        },
                    }
                }
            }
        }
    }

    // 4. Floating Overlay Card
    if (state.overlay_open) {
        const ov_rect = if (state.overlay_pos_idx == 0)
            Rect.xywh(ctx.width - 306.0, 96.0, 276.0, 148.0)
        else
            Rect.xywh(ctx.width - 426.0, 206.0, 276.0, 148.0);
        uic.setBlockingOverlay(ov_rect);

        var ov = uic.overlayBox(ov_rect, .{
            .direction = .column,
            .padding = Padding.all(14),
            .gap = 8,
            .bg_color = uic.theme.bg_card,
            .border_color = uic.theme.accent,
            .border_width = 1.0,
            .corner_radius = 8.0,
        });
        defer ov.end();

        uic.heading("Floating Card");
        uic.monoLabel(if (state.overlay_pos_idx == 0) "Anchor: Top-Right" else "Anchor: Mid-Right", uic.theme.text_muted);

        var ov_btns = uic.row(.{ .w = .fill, .h = .pixels(28), .gap = 8 });
        defer ov_btns.end();

        if (uic.btn("Repos##ov_card_move", .{ .w = .pixels(110), .h = 26 })) {
            state.overlay_pos_idx ^= 1;
            state.recordLog("Card repositioned");
        }
        if (uic.btn("Dismiss##ov_card_close", .{ .w = .pixels(110), .h = 26, .variant = .danger })) {
            state.overlay_open = false;
            state.recordLog("Card dismissed");
        }
    }
}

// ============================================================================
// Adversarial Pixel-Equivalence Test Harness (Clean Full Render == Incremental)
// ============================================================================

const TestHarness = struct {
    const W: i32 = 960;
    const H: i32 = 640;

    allocator: std.mem.Allocator,
    store: platform.StateStore,
    snap: platform.SnapshotBuffer,
    pctx: PlatformContext,
    pixels: []u8,
    surface: skia.Surface,
    state: *ReconcilerDemoState,

    fn create(allocator: std.mem.Allocator) !*TestHarness {
        const self = try allocator.create(TestHarness);
        errdefer allocator.destroy(self);

        const row_bytes: usize = @intCast(W * 4);
        const pixels = try allocator.alloc(u8, row_bytes * @as(usize, @intCast(H)));
        errdefer allocator.free(pixels);
        @memset(pixels, 0);

        const info = skia.ImageInfo.initBgra8888Premul(W, H);
        const surface = try skia.Surface.initRasterDirect(info, pixels.ptr, row_bytes);
        errdefer surface.deinit();

        const demo_state = try allocator.create(ReconcilerDemoState);
        errdefer allocator.destroy(demo_state);

        self.* = .{
            .allocator = allocator,
            .store = platform.StateStore.init(allocator),
            .snap = platform.SnapshotBuffer.init(allocator),
            .pctx = PlatformContext{ .width = @floatFromInt(W), .height = @floatFromInt(H) },
            .pixels = pixels,
            .surface = surface,
            .state = demo_state,
        };
        self.pctx.bindHostStores(&self.store, &self.snap);
        self.pctx.canvas = self.surface.canvas().ptr;
        self.pctx.force_full_redraw = true;

        self.state.* = .{
            .frame_arena = std.heap.ArenaAllocator.init(allocator),
            .fonts = ui.FontSet.init(&self.pctx, .{}),
            .ui_ctx = undefined,
        };
        self.state.ui_ctx = self.state.fonts.initContext(self.state.frame_arena.allocator(), &self.pctx);
        self.state.show_live_hud = false;

        return self;
    }

    fn destroy(self: *TestHarness) void {
        self.state.deinit();
        self.allocator.destroy(self.state);
        self.surface.deinit();
        self.allocator.free(self.pixels);
        self.snap.deinit();
        self.store.deinit();
        self.allocator.destroy(self);
    }

    fn step(self: *TestHarness) bool {
        self.pctx.frame_count +%= 1;
        return ui.runSettledTwoPhaseFrame(
            &self.state.ui_ctx,
            &self.pctx,
            &self.state.frame_arena,
            &self.state.reconciler,
            false,
            self.state,
            buildReconciledDemo,
        );
    }

    fn findWidBounds(self: *const TestHarness, scopes: []const []const u8, label: []const u8) ?c.sk_rect_t {
        const wid = ui.scopedIdPath(scopes, label);
        for (self.state.reconciler.committed[0..self.state.reconciler.committed_count]) |entry| {
            if (entry.wid == wid) return entry.bounds;
        }
        return null;
    }

    fn findLoopItemBounds(self: *const TestHarness, loop_idx: usize, label: []const u8) ?c.sk_rect_t {
        var seed = std.hash.Fnv1a_64.hash("explorer");
        var h_idx = std.hash.Fnv1a_64.init();
        h_idx.update(std.mem.asBytes(&seed));
        const v: u64 = @intCast(loop_idx);
        h_idx.update(std.mem.asBytes(&v));
        seed = h_idx.final();

        var h_lbl = std.hash.Fnv1a_64.init();
        h_lbl.update(std.mem.asBytes(&seed));
        h_lbl.update(label);
        const raw = h_lbl.final();
        const wid: ui.WidgetId = if (raw == 0) 1 else raw;

        for (self.state.reconciler.committed[0..self.state.reconciler.committed_count]) |entry| {
            if (entry.wid == wid) return entry.bounds;
        }
        return null;
    }

    fn clickCenter(self: *TestHarness, rect: c.sk_rect_t) bool {
        const cx = (rect.left + rect.right) * 0.5;
        const cy = (rect.top + rect.bottom) * 0.5;
        self.pctx.mouse_x = cx;
        self.pctx.mouse_y = cy;
        self.pctx.mouse_down = true;
        self.pctx.mouse_pressed = true;
        self.pctx.mouse_released = false;
        _ = self.step();

        self.pctx.mouse_down = false;
        self.pctx.mouse_pressed = false;
        self.pctx.mouse_released = true;
        const painted = self.step();

        self.pctx.mouse_released = false;
        return painted;
    }

    fn readExplorerScroll(self: *TestHarness) ui.ScrollState {
        self.pctx.pushScope("explorer");
        defer self.pctx.popScope();
        return self.pctx.useState(ui.ScrollState, "explorer_scroll", .{}).*;
    }
};

fn expectIncrementalMatchesCleanRender(inc: *TestHarness, label: []const u8) !void {
    const clean = try TestHarness.create(inc.allocator);
    defer clean.destroy();

    // Clone settled application state & pointer coordinates (without one-shot edges)
    clean.state.show_live_hud = inc.state.show_live_hud;
    clean.state.upstream_flag = inc.state.upstream_flag;
    clean.state.empty_dir_expanded = inc.state.empty_dir_expanded;
    clean.state.core_dir_expanded = inc.state.core_dir_expanded;
    clean.state.selected_file_idx = inc.state.selected_file_idx;
    clean.state.debug_panel_h = inc.state.debug_panel_h;
    clean.state.debug_tab = inc.state.debug_tab;
    clean.state.overlay_open = inc.state.overlay_open;
    clean.state.overlay_pos_idx = inc.state.overlay_pos_idx;
    clean.state.logs = inc.state.logs;
    clean.state.log_count = inc.state.log_count;

    {
        clean.pctx.pushScope("explorer");
        defer clean.pctx.popScope();
        clean.pctx.useState(ui.ScrollState, "explorer_scroll", .{}).* = inc.readExplorerScroll();
    }

    clean.pctx.mouse_x = inc.pctx.mouse_x;
    clean.pctx.mouse_y = inc.pctx.mouse_y;
    clean.pctx.mouse_down = inc.pctx.mouse_down;

    try std.testing.expect(clean.step());

    if (!std.mem.eql(u8, clean.pixels, inc.pixels)) {
        const w_usize: usize = @intCast(TestHarness.W);
        var y: usize = 0;
        var first_diff_printed = false;
        var diff_count: usize = 0;
        while (y < @as(usize, @intCast(TestHarness.H))) : (y += 1) {
            var x: usize = 0;
            while (x < w_usize) : (x += 1) {
                const off = (y * w_usize + x) * 4;
                if (!std.mem.eql(u8, clean.pixels[off .. off + 4], inc.pixels[off .. off + 4])) {
                    diff_count += 1;
                    if (!first_diff_printed) {
                        first_diff_printed = true;
                        std.debug.print(
                            "\n[PixelMismatch:{s}] first at ({d},{d}) clean={any} inc={any} dirty={any} pct={d:.2} dl_len={d}\n",
                            .{
                                label,
                                x,
                                y,
                                clean.pixels[off .. off + 4],
                                inc.pixels[off .. off + 4],
                                inc.pctx.last_dirty_rect,
                                inc.state.reconciler.last_stats.dirty_pct,
                                inc.state.ui_ctx.damage_list.len,
                            },
                        );
                        const fx: f32 = @floatFromInt(x);
                        const fy: f32 = @floatFromInt(y);
                        for (inc.state.ui_ctx.damage_list.rects[0..inc.state.ui_ctx.damage_list.len], 0..) |dr, di| {
                            std.debug.print("  dl[{d}]: ({d:.1}, {d:.1}, {d:.1}, {d:.1})\n", .{ di, dr.left, dr.top, dr.right, dr.bottom });
                        }
                        for (inc.state.reconciler.committed[0..inc.state.reconciler.committed_count], 0..) |ent, ei| {
                            if (fx >= ent.bounds.left - 8 and fx <= ent.bounds.right + 8 and
                                fy >= ent.bounds.top - 8 and fy <= ent.bounds.bottom + 8)
                            {
                                std.debug.print("  near[{d}] wid={x}: ({d:.1}, {d:.1}, {d:.1}, {d:.1}) hash={x}\n", .{
                                    ei, ent.wid, ent.bounds.left, ent.bounds.top, ent.bounds.right, ent.bounds.bottom, ent.visual_hash,
                                });
                            }
                        }
                    }
                }
            }
        }
        std.debug.print("[PixelMismatch:{s}] total differing pixels = {d}\n", .{ label, diff_count });
        return error.PixelMismatch;
    }
}

test "reconciler example: pixel equivalence across all 6 adversarial transitions and 0% idle optimization" {
    const inc = try TestHarness.create(std.testing.allocator);
    defer inc.destroy();

    // Frame 1: Initial full render
    try std.testing.expect(inc.step());
    try expectIncrementalMatchesCleanRender(inc, "initial_render");

    // Idle frame right after initial render must exit early with 0% GPU work
    try std.testing.expect(!inc.step());
    try std.testing.expectEqual(@as(f32, 0.0), inc.state.reconciler.last_stats.dirty_pct);

    // Scenario 1a: Expand & collapse empty folder (`empty_dir`)
    const empty_r = inc.findWidBounds(&.{"explorer"}, "empty_dir##empty_dir") orelse return error.MissingWidget;
    try std.testing.expect(inc.clickCenter(empty_r));
    try std.testing.expect(inc.state.empty_dir_expanded);
    try std.testing.expectEqual(@as(u8, 2), inc.state.reconciler.last_stats.settle_passes);
    try expectIncrementalMatchesCleanRender(inc, "expand_empty_dir");

    try std.testing.expect(inc.clickCenter(empty_r));
    try std.testing.expect(!inc.state.empty_dir_expanded);
    try std.testing.expectEqual(@as(u8, 2), inc.state.reconciler.last_stats.settle_passes);
    try expectIncrementalMatchesCleanRender(inc, "collapse_empty_dir");

    // Scenario 1b: Expand 60-file folder (`src/core`), select item, scroll to bottom, then collapse -> scroll clamps to 0 cleanly
    const core_r = inc.findWidBounds(&.{"explorer"}, "src/core##src_core") orelse return error.MissingWidget;
    try std.testing.expect(inc.clickCenter(core_r));
    try std.testing.expect(inc.state.core_dir_expanded);
    try std.testing.expectEqual(@as(u8, 3), inc.state.reconciler.last_stats.settle_passes);
    try expectIncrementalMatchesCleanRender(inc, "expand_60_file_dir");

    // Scenario 2: Select a different open file in File Explorer with partial damage (< 45%)
    const item4_r = inc.findLoopItemBounds(4, "module_04.zig") orelse return error.MissingWidget;
    // Move mouse away after clicking? No, keep cursor on row 4 so clean matches hover+selected cleanly!
    try std.testing.expect(inc.clickCenter(item4_r));
    try std.testing.expectEqual(@as(i32, 4), inc.state.selected_file_idx);
    try std.testing.expect(inc.state.reconciler.last_stats.dirty_pct < 45.0);
    try expectIncrementalMatchesCleanRender(inc, "select_explorer_file_partial");

    // Wheel scroll down to bottom inside explorer_scroll
    const exp_scroll_r = inc.findWidBounds(&.{"explorer"}, "explorer_scroll##scrolled") orelse
        Rect.xywh(10, 120, 220, 400);
    inc.pctx.mouse_x = (exp_scroll_r.left + exp_scroll_r.right) * 0.5;
    inc.pctx.mouse_y = (exp_scroll_r.top + exp_scroll_r.bottom) * 0.5;
    inc.pctx.scroll_dy = -1600.0;
    try std.testing.expect(inc.step());
    inc.pctx.scroll_dy = 0.0;
    try std.testing.expect(inc.readExplorerScroll().scroll_y > 100.0);
    try expectIncrementalMatchesCleanRender(inc, "scroll_60_file_dir_bottom");

    // Collapse 60-file dir via sticky Explorer header button while scrolled down -> scroll_y clamps to 0.0 in the same frame!
    const collapse_btn_r = inc.findWidBounds(&.{}, "-##exp_collapse") orelse return error.MissingWidget;
    try std.testing.expect(inc.clickCenter(collapse_btn_r));
    try std.testing.expect(!inc.state.core_dir_expanded);
    try std.testing.expectEqual(@as(f32, 0.0), inc.readExplorerScroll().scroll_y);
    try std.testing.expectEqual(@as(u8, 3), inc.state.reconciler.last_stats.settle_passes);
    try expectIncrementalMatchesCleanRender(inc, "collapse_60_file_dir_clamped_scroll");

    // Scenario 3: Drag horizontal resizableSash (`debug_split_sash`) grow & shrink, then switch Debug Tabs
    const sash_r = inc.findWidBounds(&.{}, "debug_split_sash") orelse return error.MissingWidget;
    inc.pctx.mouse_x = (sash_r.left + sash_r.right) * 0.5;
    inc.pctx.mouse_y = (sash_r.top + sash_r.bottom) * 0.5;
    inc.pctx.mouse_down = true;
    inc.pctx.mouse_pressed = true;
    _ = inc.step();

    // Drag upward to grow bottom debug panel, release and verify exact pixel match
    inc.pctx.mouse_pressed = false;
    inc.pctx.mouse_y = @as(f32, @floatFromInt(TestHarness.H)) - 245.0;
    try std.testing.expect(inc.step());
    try std.testing.expectApproxEqAbs(@as(f32, 245.0), inc.state.debug_panel_h, 1.0);
    inc.pctx.mouse_down = false;
    inc.pctx.mouse_released = true;
    _ = inc.step();
    inc.pctx.mouse_released = false;
    try expectIncrementalMatchesCleanRender(inc, "drag_debug_sash_grow");

    // Re-grab sash at its new grown position and drag downward to shrink bottom debug panel
    const grown_sash_r = inc.findWidBounds(&.{}, "debug_split_sash") orelse return error.MissingWidget;
    inc.pctx.mouse_x = (grown_sash_r.left + grown_sash_r.right) * 0.5;
    inc.pctx.mouse_y = (grown_sash_r.top + grown_sash_r.bottom) * 0.5;
    inc.pctx.mouse_down = true;
    inc.pctx.mouse_pressed = true;
    _ = inc.step();

    inc.pctx.mouse_pressed = false;
    inc.pctx.mouse_y = @as(f32, @floatFromInt(TestHarness.H)) - 145.0;
    try std.testing.expect(inc.step());
    try std.testing.expectApproxEqAbs(@as(f32, 145.0), inc.state.debug_panel_h, 1.0);
    inc.pctx.mouse_down = false;
    inc.pctx.mouse_released = true;
    _ = inc.step();
    inc.pctx.mouse_released = false;
    try expectIncrementalMatchesCleanRender(inc, "drag_debug_sash_shrink");

    // Switch debug tabs: Variables -> Call Stack -> Reconciler Log
    const stack_tab_r = inc.findWidBounds(&.{}, "Call Stack##dbg_stack") orelse return error.MissingWidget;
    try std.testing.expect(inc.clickCenter(stack_tab_r));
    try std.testing.expectEqual(@as(u8, 1), inc.state.debug_tab);
    try expectIncrementalMatchesCleanRender(inc, "switch_debug_tab_call_stack");

    const log_tab_r = inc.findWidBounds(&.{}, "Reconciler Log##dbg_log") orelse return error.MissingWidget;
    try std.testing.expect(inc.clickCenter(log_tab_r));
    try std.testing.expectEqual(@as(u8, 2), inc.state.debug_tab);
    try expectIncrementalMatchesCleanRender(inc, "switch_debug_tab_reconciler_log");

    // Scenario 4: Open, move, and dismiss floating overlayBox card (verify zero 6px shadow residue)
    const show_ov_r = inc.findWidBounds(&.{}, "Show Card##ov_tog") orelse return error.MissingWidget;
    try std.testing.expect(inc.clickCenter(show_ov_r));
    try std.testing.expect(inc.state.overlay_open);
    try expectIncrementalMatchesCleanRender(inc, "open_floating_overlay");

    const move_ov_r = inc.findWidBounds(&.{}, "Repos##ov_card_move") orelse return error.MissingWidget;
    try std.testing.expect(inc.clickCenter(move_ov_r));
    try std.testing.expectEqual(@as(u8, 1), inc.state.overlay_pos_idx);
    try expectIncrementalMatchesCleanRender(inc, "move_floating_overlay");

    const close_ov_r = inc.findWidBounds(&.{}, "Dismiss##ov_card_close") orelse return error.MissingWidget;
    try std.testing.expect(inc.clickCenter(close_ov_r));
    try std.testing.expect(!inc.state.overlay_open);
    try expectIncrementalMatchesCleanRender(inc, "close_floating_overlay_no_shadow_residue");

    // Scenario 5: Downstream button mutating state read by upstream toolbar badge (zero-frame lag)
    const flip_r = inc.findWidBounds(&.{}, "Flip Upstream Flag##downstream_btn") orelse return error.MissingWidget;
    try std.testing.expect(!inc.state.upstream_flag);
    try std.testing.expect(inc.clickCenter(flip_r));
    try std.testing.expect(inc.state.upstream_flag);
    try std.testing.expectEqual(@as(u8, 2), inc.state.reconciler.last_stats.settle_passes);
    try expectIncrementalMatchesCleanRender(inc, "downstream_mutates_upstream_zero_lag");

    // Scenario 6: Idle frame after settled state produces 0 GPU work
    try std.testing.expect(!inc.step());
    try std.testing.expect(!inc.state.reconciler.last_stats.frame_painted);
    try std.testing.expectEqual(@as(f32, 0.0), inc.state.reconciler.last_stats.dirty_pct);
}
