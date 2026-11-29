//! Main Editor Application (`libeditor_app.dylib`) featuring a VS Code-style Workbench:
//!   - Top Unified Titlebar + Command Palette Search Pill (`views/titlebar.zig`)
//!   - Far-left Activity Bar with vector icons (`views/activity_bar.zig`)
//!   - Scrollable Explorer & Outline Side Bar (`views/explorer.zig`)
//!   - Multi-tab Code Editor with Syntax Highlighting, Line Gutter, Minimap & Integrated Terminal (`views/editor_pane.zig`)
//!   - Bottom Status Bar (`views/status_bar.zig`)
//!
//! Run with: `zig build run` (and hot-reload live with `zig build app`).

const ui = @import("ui");
const platform = @import("platform");
const PlatformContext = platform.PlatformContext;

const state_mod = @import("state.zig");
const EditorState = state_mod.EditorState;
const STATE_VERSION = state_mod.STATE_VERSION;

const titlebar_view = @import("views/titlebar.zig");
const activity_bar_view = @import("views/activity_bar.zig");
const explorer_view = @import("views/explorer.zig");
const editor_pane_view = @import("views/editor_pane.zig");

comptime {
    ui.exportReconciledPlugin(EditorState, "doc", STATE_VERSION, buildWorkbench);
}

fn buildWorkbench(state: *EditorState, ctx: *PlatformContext) void {
    const uic = &state.ui_ctx;
    state.syncCrashBreadcrumbs(ctx);
    state.pollWorkspaceWatch();
    state.syncCrashBreadcrumbs(ctx);
    defer ctx.setWatchdogSubphase("");

    var scope = uic.scopedState("vscode_workbench");
    defer scope.end();

    const active_activity = &state.doc.active_sidebar_view;

    if (uic.pass == .input and ctx.is_touch_mode) {
        if (ctx.height > 900.0 and state.doc.bottom_panel_height < 300.0) {
            state.doc.bottom_panel_height = 320.0;
        }
        if (ctx.width < 760.0) {
            state.doc.sidebar_width = @min(state.doc.sidebar_width, @max(160.0, ctx.width * 0.42));
            state.doc.agent_panel_width = @min(state.doc.agent_panel_width, @max(240.0, ctx.width * 0.45));
            if (state.doc.show_sidebar and state.doc.show_agent_panel) {
                state.doc.show_sidebar = false;
            }
        }
    }

    // 1. Unified Titlebar with Command Palette Search Pill (36pt desktop, 44pt+safe area touch)
    const tb_h = titlebar_view.effectiveTitlebarHeight(ctx);
    const insets = ui.SafeAreaInsets.fromContext(ctx);
    ctx.setWatchdogSubphase("view:titlebar");
    _ = titlebar_view.build(state, ctx);

    uic.blockContextMenuBackdrop(&state.context_menu);

    // 2. Main Workbench Row (Activity Bar + Explorer Sidebar + Editor Groups, filling to bottom safe inset)
    const body_h = @max(100.0, ctx.height - tb_h - insets.bottom);
    {
        var body = uic.row(.{
            .h = .pixels(body_h),
            .padding = .{ .left = insets.left, .right = insets.right, .top = 0, .bottom = 0 },
            .gap = 0,
            .bg_color = uic.theme.bg_panel,
        });
        defer body.end();

        ctx.setWatchdogSubphase("view:activity_bar");
        const act_out = activity_bar_view.build(state, active_activity);
        if (act_out.layout_changed) {
            if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
        }

        const show_sidebar = uic.latch(bool, state.doc.show_sidebar);
        const sidebar_view = uic.latch(u8, active_activity.*);
        const sidebar_anchor: f32 = insets.left + (if (ctx.is_touch_mode) @as(f32, 54.0) else @as(f32, 48.0));

        if (show_sidebar) {
            ctx.setWatchdogSubphase("view:sidebar");
            _ = explorer_view.build(state, sidebar_view);
            _ = uic.resizableSash("##sidebar_splitter", true, body_h, &state.doc.sidebar_width, 160.0, 420.0, sidebar_anchor, false);
        }

        ctx.setWatchdogSubphase("view:editor_pane");
        editor_pane_view.build(state);

        const show_agent_panel = uic.latch(bool, state.doc.show_agent_panel);
        if (show_agent_panel) {
            ctx.setWatchdogSubphase("view:agent_panel");
            _ = uic.resizableSash("##agent_panel_splitter", true, body_h, &state.doc.agent_panel_width, 260.0, 560.0, ctx.width - insets.right, true);
            editor_pane_view.buildRightPanel(state, body_h);
        }
    }

    uic.safeAreaBottomBar(insets.bottom, uic.theme.bg_panel);

    // 3. Floating Command & File Palette Overlay (`Cmd+P` / `Shift+Cmd+P`), Open Workspace (`Cmd+O`), Save As / New Folder Prompt, or Right-Click Context Menu
    ctx.setWatchdogSubphase("view:overlay");
    const show_cmd_palette = uic.latch(bool, state.doc.show_command_palette);
    const show_open_ws = uic.latch(bool, state.show_open_workspace_prompt);
    const show_save_as = uic.latch(bool, state.show_save_as_prompt);
    const show_new_folder = uic.latch(bool, state.show_new_folder_prompt);
    const show_ctx_menu = uic.latch(bool, state.context_menu.open);
    if (show_cmd_palette) {
        const palette_rect = ui.Context.topCenteredOverlayRect(
            ctx.width,
            tb_h + 2.0,
            320.0,
            560.0,
            0.58,
            268.0,
        );
        editor_pane_view.buildCommandPaletteOverlay(state, palette_rect);
    } else if (show_open_ws) {
        const open_ws_rect = ui.Context.topCenteredOverlayRect(
            ctx.width,
            tb_h + 12.0,
            480.0,
            620.0,
            0.62,
            320.0,
        );
        editor_pane_view.buildOpenWorkspacePromptOverlay(state, open_ws_rect);
    } else if (show_save_as or show_new_folder) {
        const save_as_rect = ui.Context.topCenteredOverlayRect(
            ctx.width,
            tb_h + 18.0,
            380.0,
            480.0,
            0.50,
            118.0,
        );
        if (show_save_as) {
            editor_pane_view.buildSaveAsPromptOverlay(state, save_as_rect);
        } else {
            editor_pane_view.buildNewFolderPromptOverlay(state, save_as_rect);
        }
    } else if (show_ctx_menu) {
        editor_pane_view.buildContextMenuOverlay(state);
    }

    if (uic.pass == .input and state.doc.show_sidebar and state.doc.active_sidebar_view == 0) {
        if (explorer_view.computeActiveRenderSignature(state) != state.last_explorer_active_sig) {
            if (uic.reconciler != null) uic.notifyStateChanged() else uic.requestNextFrame();
        }
    }
}

fn runWorkbenchFrame(
    state: *EditorState,
    pctx: *platform.PlatformContext,
    show_dirty_overlay: bool,
) bool {
    return ui.runSettledTwoPhaseFrame(
        &state.ui_ctx,
        pctx,
        &state.frame_arena,
        &state.reconciler,
        show_dirty_overlay,
        state,
        buildWorkbench,
    );
}

test {
    _ = state_mod;
    _ = @import("agy_client.zig");
    _ = @import("codex_client.zig");
    _ = @import("supercomplete.zig");
    _ = @import("analysis.zig");
    _ = @import("git_client.zig");
    _ = @import("commands.zig");
    _ = @import("plugin_manager.zig");
    _ = @import("views/agent_panel.zig");
}

test "Workbench Views: full 2-phase Pass.input -> Pass.paint layout determinism across all panels and overlays" {
    const std = @import("std");
    const skia = @import("skia");

    const surface = try skia.Surface.initRasterN32Premul(1280, 800);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    const state = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(state);
    state.* = .{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    state.initResources(&pctx);
    defer state.deinitResources();

    // Enable sidebar, bottom panel, agent panel, minimap, and a 2-pane split
    state.doc.show_sidebar = true;
    state.doc.show_bottom_panel = true;
    state.doc.show_agent_panel = true;
    state.doc.show_minimap = true;
    state.openFile(0);
    state.splitPaneHorizontal(0);
    state.openFile(1);

    // Frame 1: Full redraw with all panels open -> runs Pass.input + Pass.paint
    pctx.force_full_redraw = true;
    const painted_1 = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(painted_1);

    // Frame 2: Open Command Palette overlay and verify 2-phase Pass.input + Pass.paint
    state.doc.show_command_palette = true;
    pctx.force_full_redraw = true;
    const painted_2 = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(painted_2);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Frame 3: Close Command Palette, open Right-Click Context Menus across all 13 targets, and verify 2-phase determinism
    state.doc.show_command_palette = false;
    state.context_menu_folder.set("src/ui");
    state.context_menu_label.set("buildWorkbench");
    state.context_menu_line = 42;
    const targets = [_]state_mod.ContextMenuTarget{
        .code_editor,
        .pdf_viewer,
        .terminal,
        .explorer_file,
        .explorer_folder,
        .outline_symbol,
        .search_match,
        .git_change,
        .git_commit,
        .plugin_item,
        .problem_item,
        .agent_message,
        .titlebar_pill,
        .pane_modeline,
        .titlebar_file_menu,
        .titlebar_edit_menu,
        .titlebar_view_menu,
    };
    for (targets) |t| {
        state.openContextMenu(t, 0, 0, t == .terminal);
        pctx.force_full_redraw = true;
        const painted_ctx = runWorkbenchFrame(state, &pctx, false);
        try std.testing.expect(painted_ctx);
        try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    }

    // Exercise in-app Open File / Workspace Folder Picker modal overlay (`show_open_workspace_prompt`)
    state.context_menu.open = false;
    state.show_open_workspace_prompt = true;
    state.open_workspace_path.set(".");
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    state.show_open_workspace_prompt = false;

    // Exercise *Waveform Preview* split pane and dedicated plugin Activity Bar sidebars
    state.context_menu.open = false;
    state.doc.show_sidebar = true;
    state.doc.active_sidebar_view = 2; // Simple Plugins browser panel
    state.openWaveformPreviewBuffer(true);
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    for (0..state.plugins.plugin_count) |p_idx| {
        if (state.plugins.plugins[p_idx].sidebar_icon != .none) {
            state.doc.active_sidebar_view = @intCast(3 + p_idx);
            pctx.force_full_redraw = true;
            try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
            try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
        }
    }

    // Exercise *Git Diff* in Unified and Split modes alongside the Git Source Control & Lens plugin
    for (0..state.plugins.plugin_count) |p_idx| {
        if (state.plugins.plugins[p_idx].sidebar_icon == .git) {
            state.doc.active_sidebar_view = @intCast(3 + p_idx);
            break;
        }
    }
    state.doc.show_agent_panel = false;
    state.doc.show_bottom_panel = false;
    state.doc.split_tree = .{};
    state.doc.panes[0] = .{};
    state.openFile(0);
    state.openGitDiffForFile("src/app/state.zig", "", false, true);
    state.git_diff_views[1].mode = .unified;
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Exercise full-pane Split (Side-by-Side) diff mode
    state.doc.split_tree = .{};
    state.doc.panes[0] = .{};
    state.openGitDiffForFile("src/app/state.zig", "", false, false);
    state.git_diff_views[0].mode = .split;
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Exercise Bottom Panel Output Log tab (clean editor output without plugin views)
    state.doc.show_bottom_panel = true;
    state.appendOutput("Test", "Sample output line 1");
    state.appendOutput("Build", "Compilation successful");
    const bottom_tab = state.ui_ctx.useState(u8, "bottom_panel_tab", 0);
    bottom_tab.* = 2; // Select OUTPUT tab
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Exercise *PDF Preview* and PDF Reader plugin across Page, Split, and Dark Paper modes
    _ = state.plugins.loadOrReloadDylib(state, "zig-out/plugins/libpdf_reader.dylib");
    for (0..state.plugins.plugin_count) |p_idx| {
        if (state.plugins.plugins[p_idx].sidebar_icon == .pdf) {
            state.doc.active_sidebar_view = @intCast(3 + p_idx);
            break;
        }
    }

    state.doc.show_sidebar = true;
    state.doc.show_bottom_panel = false;
    state.doc.show_agent_panel = false;
    state.doc.split_tree = .{};
    state.doc.panes[0] = .{};
    state.openPdfPreviewBuffer(false);
    state.pdf_views[0].current_page = 0;
    state.pdf_views[0].zoom = 1.05;
    state.pdf_views[0].invert_paper = false;
    state.pdf_views[0].show_outline = true;
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    state.openPdfPreviewBuffer(true);
    state.pdf_views[1].current_page = 1;
    state.pdf_views[1].zoom = 1.0;
    state.pdf_views[1].invert_paper = true;
    state.pdf_views[1].show_outline = false;
    state.openFindBar();
    state.find_query.set("UART");
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    state.doc.show_find_bar = false;

    // Exercise Agent Panel with an active `CORTEX_STEP_TYPE_ASK_QUESTION` card (single + multi-select + write-in)
    state.doc.show_agent_panel = true;
    const ask_traj =
        \\{"status":"CASCADE_RUN_STATUS_RUNNING","trajectory":{"trajectoryId":"traj-1","steps":[
        \\  {"type":"CORTEX_STEP_TYPE_USER_INPUT","status":"CORTEX_STEP_STATUS_DONE","userInput":{"userResponse":"Help me configure the build"}},
        \\  {"type":"CORTEX_STEP_TYPE_ASK_QUESTION","status":"CORTEX_STEP_STATUS_WAITING",
        \\   "askQuestion":{"questions":[
        \\     {"question":"Which optimization mode should we target?","isMultiSelect":false,"options":[
        \\       {"id":"1","text":"(Recommended) ReleaseSafe"},
        \\       {"id":"2","text":"ReleaseFast"}
        \\     ]},
        \\     {"question":"Which artifacts should we build?","isMultiSelect":true,"options":[
        \\       {"id":"1","text":"Host executable (lightning)"},
        \\       {"id":"2","text":"Editor dylib (libeditor_app.dylib)"}
        \\     ]}
        \\   ]}}
        \\]}}
    ;
    try std.testing.expect(state.agy.parseTrajectoryResponse(ask_traj));
    try std.testing.expect(state.agy.pending_question.active);
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
}

test "Outline View: rendering Zig files in Explorer Outline and @Symbol palette without corruption" {
    const std = @import("std");
    const skia = @import("skia");

    const scale: f32 = 2.0;
    const logical_w: f32 = 1280.0;
    const logical_h: f32 = 800.0;
    const surface = try skia.Surface.initRasterN32Premul(
        @intFromFloat(logical_w * scale),
        @intFromFloat(logical_h * scale),
    );
    defer surface.deinit();

    const font_mgr = try skia.FontMgr.initDefault();
    defer font_mgr.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{
        .font_mgr = font_mgr.ptr,
        .width = logical_w,
        .height = logical_h,
        .dpi_scale = scale,
    };
    pctx.bindHostStores(&store, &snap);

    const state = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(state);
    state.* = .{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    state.initResources(&pctx);
    defer state.deinitResources();

    // Open `src/app/analysis.zig` (or first `.zig` file in workspace)
    var zig_idx: usize = 0;
    for (state.workspaceFiles(), 0..) |wf, idx| {
        if (std.mem.eql(u8, wf.path, "src/app/analysis.zig")) {
            zig_idx = idx;
            break;
        } else if (wf.language == .zig) {
            zig_idx = idx;
        }
    }
    state.openFile(zig_idx);
    state.doc.show_sidebar = true;
    state.doc.active_sidebar_view = 0;
    state.doc.sec_open_editors = true;
    state.doc.sec_files = false; // Collapse workspace tree so OUTLINE is prominently visible
    state.doc.sec_outline = true;
    state.doc.outline_group_fn = true;
    state.doc.outline_group_types = true;

    const canvas = surface.canvas();
    _ = canvas.save();
    canvas.scale(scale, scale);
    pctx.canvas = canvas.ptr;
    pctx.force_full_redraw = true;
    const painted = runWorkbenchFrame(state, &pctx, false);
    canvas.restore();
    try std.testing.expect(painted);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Verify all cached symbols after full UI pass are valid ASCII identifiers and non-corrupted
    const syms = state.symbolsForFile(zig_idx);
    try std.testing.expect(syms.len > 0);
    for (syms) |s| {
        try std.testing.expect(s.name.len > 0);
        try std.testing.expect(std.mem.eql(u8, s.kind, "fn") or std.mem.eql(u8, s.kind, "st") or std.mem.eql(u8, s.kind, "ct"));
        for (s.name) |ch| {
            try std.testing.expect(std.ascii.isAlphanumeric(ch) or ch == '_');
        }
    }

    // Also render `src/app/views/explorer.zig` with `@` Go-to-Symbol Command Palette open
    for (state.workspaceFiles(), 0..) |wf, idx| {
        if (std.mem.eql(u8, wf.path, "src/app/views/explorer.zig")) {
            zig_idx = idx;
            break;
        }
    }
    state.openFile(zig_idx);
    state.doc.show_command_palette = true;
    state.palette_query.set("@");
    _ = canvas.save();
    canvas.scale(scale, scale);
    pctx.canvas = canvas.ptr;
    pctx.force_full_redraw = true;
    const painted_exp = runWorkbenchFrame(state, &pctx, false);
    canvas.restore();
    try std.testing.expect(painted_exp);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    const exp_syms = state.symbolsForFile(zig_idx);
    try std.testing.expect(exp_syms.len > 0);
    for (exp_syms) |s| {
        try std.testing.expect(s.name.len > 0);
        try std.testing.expect(std.mem.eql(u8, s.kind, "fn") or std.mem.eql(u8, s.kind, "st") or std.mem.eql(u8, s.kind, "ct"));
        for (s.name) |ch| {
            try std.testing.expect(std.ascii.isAlphanumeric(ch) or ch == '_');
        }
    }
}

test "Workbench Monkey-Tester: randomized command dispatch, split-pane topology invariants, and Pass.input == Pass.paint rect-count determinism" {
    const std = @import("std");
    const skia = @import("skia");
    const commands = @import("commands.zig");

    const surface = try skia.Surface.initRasterN32Premul(1280, 800);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    const state = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(state);
    state.* = .{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    state.initResources(&pctx);
    defer state.deinitResources();

    const safe_cmds = [_]commands.CommandId{
        .command_palette,
        .quick_open,
        .agy_toggle_panel,
        .agy_cycle_mode,
        .agy_cycle_effort,
        .agent_switch_provider,
        .new_agent_buffer,
        .new_agent_side,
        .new_codex_agent_buffer,
        .open_markdown_preview,
        .open_markdown_preview_side,
        .create_bound_markdown_preview,
        .create_bound_markdown_preview_side,
        .open_git_diff_preview,
        .open_git_diff_preview_side,
        .open_waveform_preview,
        .open_waveform_preview_side,
        .split_right,
        .split_down,
        .move_tab_next_split,
        .close_active_tab,
        .close_active_split,
        .focus_group_1,
        .focus_group_2,
        .toggle_sidebar,
        .toggle_terminal_panel,
        .toggle_waveform_panel,
        .toggle_minimap,
        .toggle_dirty_overlay,
        .open_scratch_buffer,
        .find_in_workspace,
        .find_in_file,
        .goto_symbol_mode,
        .goto_line_mode,
    };

    var prng = std.Random.DefaultPrng.init(0x7788_99AA_BBCC_DDEE);
    const rand = prng.random();

    for (0..60) |_| {
        const cmd = safe_cmds[rand.uintLessThan(usize, safe_cmds.len)];
        commands.execute(state, cmd, rand.boolean(), null);

        // Occasionally open a random workspace file
        if (rand.boolean() and state.fileCount() > 0) {
            state.openFile(rand.uintLessThan(usize, state.fileCount()));
        }

        // Invariant 1: SplitTree pane_count always within [1, MaxEditorPanes]
        try std.testing.expect(state.paneCount() >= 1);
        try std.testing.expect(state.paneCount() <= state_mod.MaxEditorPanes);

        // Invariant 2: Steady-state 2-phase frame consumes the exact same number of layout rects in Pass.input and Pass.paint
        pctx.force_full_redraw = true;
        const painted = runWorkbenchFrame(state, &pctx, false);
        try std.testing.expect(painted);
        try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    }
}

test "Multiple Agent Buffers (*agent-N*): shared agy hub state, independent sessions, and 2-phase rect determinism" {
    const std = @import("std");
    const skia = @import("skia");
    const commands = @import("commands.zig");

    const surface = try skia.Surface.initRasterN32Premul(1280, 800);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    const state = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(state);
    state.* = .{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    state.initResources(&pctx);
    defer state.deinitResources();

    // Pre-populate simulated Antigravity Hub credentials and model/conversation catalogs on `state.agy`
    state.agy.ls_port = 52431;
    state.agy.alt_port = 52432;
    const tok = "shared-hub-csrf-token-1234";
    @memcpy(state.agy.csrf_buf[0..tok.len], tok);
    state.agy.csrf_len = tok.len;
    state.agy.models_attempted = true;
    state.agy.models_fetched = true;
    state.agy.conversations_attempted = true;
    state.agy.conversations_fetched = true;

    // 1. Create `*agent-1*` in the active pane and `*agent-2*` split to the side
    commands.execute(state, .new_agent_buffer, false, null);
    try std.testing.expect(state.agent_slot_used[0]);
    const agt1_idx = state.activeFileIndex().?;
    try std.testing.expect(state.workspaceFiles()[agt1_idx].is_agent);
    try std.testing.expectEqual(@as(u8, 0), state.workspaceFiles()[agt1_idx].agent_slot);
    try std.testing.expectEqualStrings("*agent-1*", state.workspaceFiles()[agt1_idx].name);

    commands.execute(state, .new_agent_side, false, null);
    try std.testing.expect(state.agent_slot_used[1]);
    try std.testing.expectEqual(@as(usize, 2), state.paneCount());
    const agt2_idx = state.activeFileIndex().?;
    try std.testing.expect(state.workspaceFiles()[agt2_idx].is_agent);
    try std.testing.expectEqual(@as(u8, 1), state.workspaceFiles()[agt2_idx].agent_slot);
    try std.testing.expectEqualStrings("*agent-2*", state.workspaceFiles()[agt2_idx].name);

    // 2. Verify both `*agent-1*` and `*agent-2*` share the exact same `agy` process hub credentials
    try std.testing.expectEqual(@as(u16, 52431), state.agent_sessions[0].ls_port);
    try std.testing.expectEqual(@as(u16, 52431), state.agent_sessions[1].ls_port);
    try std.testing.expectEqualStrings(tok, state.agent_sessions[0].csrfToken());
    try std.testing.expectEqualStrings(tok, state.agent_sessions[1].csrfToken());

    // 3. Verify each agent buffer maintains independent prompt text, mode, and conversation state
    state.agent_prompts[0].set("Prompt for agent 1");
    state.agent_prompts[1].set("Prompt for agent 2");
    state.agent_sessions[0].mode = .plan;
    state.agent_sessions[1].mode = .accept_edits;
    try std.testing.expectEqualStrings("Prompt for agent 2", state.activeAgyPrompt().slice());
    try std.testing.expectEqual(state.agent_sessions[1].mode, state.activeAgySession().mode);

    // 4. Render full workbench with both `*agent-1*`, `*agent-2*`, and the right-side Agent Panel visible
    state.doc.show_agent_panel = true;
    pctx.force_full_redraw = true;
    const painted = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(painted);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // 5. Killing `*agent-2*` releases its agent slot cleanly while preserving `*agent-1*`
    state.killBuffer(agt2_idx);
    try std.testing.expect(!state.agent_slot_used[1]);
    try std.testing.expect(state.agent_slot_used[0]);
    if (state.paneCount() > 1) state.closeSplitPane(1);

    // 6. Open `*agent-1*` in the right side panel (with a code file in center pane 0), populate 40 chat entries while `is_running_turn = true`, and verify:
    //    - Offscreen entries are virtualized (culled to 1 rect each) after initial height caching
    //    - `Pass.input` and `Pass.paint` consume the exact same number of layout rects (`last_input_rect_count == last_paint_rect_count`)
    //    - Streaming a new token into the right-panel `*agent-1*` only marks the right panel rect dirty (not the full 1280x800 window)
    state.openFileInPane(0, 0);
    state.openFileInPane(state_mod.MaxEditorPanes, agt1_idx);
    const agt1_sess = &state.agent_sessions[0];
    agt1_sess.is_running_turn = true;
    for (0..20) |turn_i| {
        var u_buf: [64]u8 = undefined;
        const u_msg = try std.fmt.bufPrint(&u_buf, "User prompt #{d} with `inline code`", .{turn_i});
        agt1_sess.pushChatEntry(.user_prompt, u_msg, "");

        var a_buf: [256]u8 = undefined;
        const a_msg = try std.fmt.bufPrint(
            &a_buf,
            "### Step {d}\nHere is a multi-line explanation for step {d}.\n- Bullet item A\n- Bullet item B\n```zig\nconst x: usize = {d};\n```",
            .{ turn_i, turn_i, turn_i },
        );
        agt1_sess.pushChatEntry(.assistant_markdown, a_msg, "");
    }
    agt1_sess.scroll_to_bottom_frames = 2;
    agt1_sess.ui_generation +%= 1;

    // Frame A & B: initial measurement, scrollbar gutter stabilization, & auto-scroll settle within Frame A itself
    _ = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    try std.testing.expect(state.reconciler.last_stats.settle_passes >= 2);
    const initial_rects = state.ui_ctx.last_input_rect_count;

    _ = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Frame C: no changes while running -> offscreen historical entries remain culled in Pass.input AND Pass.paint is skipped completely
    const idle_painted = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(!idle_painted);
    const culled_rects = state.ui_ctx.last_input_rect_count;
    try std.testing.expect(culled_rects <= initial_rects);
    try std.testing.expect(culled_rects < 180);

    // Frame D & E: stream a new assistant message -> only the right panel region is damaged and scroll_y settles immediately
    agt1_sess.pushChatEntry(.assistant_markdown, "Streaming new token chunk...\nSecond line of streamed chunk.", "");
    agt1_sess.scroll_to_bottom_frames = 2;
    agt1_sess.ui_generation +%= 1;
    const stream_painted = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(stream_painted);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    try std.testing.expect(state.ui_ctx.last_input_rect_count < 180);
    const total_win_area = pctx.width * pctx.height;
    try std.testing.expect(state.ui_ctx.dirty_rect != null);
    try std.testing.expect(ui.Rect.area(state.ui_ctx.dirty_rect.?) < total_win_area * 0.45);

    _ = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // 6b. Verify the right-side panel supports opening arbitrary buffers and splitting inside the side panel
    state.splitPaneVertical(state_mod.MaxEditorPanes);
    try std.testing.expectEqual(@as(usize, 2), state.rightPaneCount());
    state.openFileInPane(state_mod.MaxEditorPanes + 1, 0);
    pctx.force_full_redraw = true;
    const split_painted = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(split_painted);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    state.closeSplitPane(state_mod.MaxEditorPanes + 1);
    try std.testing.expectEqual(@as(usize, 1), state.rightPaneCount());
    state.setActivePaneSlot(0);

    // 7. Paste a clipboard screenshot via Cmd+V into the active `*agent-1*` buffer and verify:
    //    - Pending attachment is added to `state.agent_sessions[0]`
    //    - Two-phase layout determinism (`last_input_rect_count == last_paint_rect_count`) holds with the pending attachment strip visible
    //    - Sending an image-only prompt works and renders the user_prompt attachment thumbnail in the transcript
    const sample_png = [_]u8{
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
        0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
        0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
        0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
        0x42, 0x60, 0x82,
    };
    platform.setTestClipboardImage(.{
        .data = &sample_png,
        .mime_type = "image/png",
        .filename = "clipboard_screenshot.png",
        .source_path = "",
    });
    defer platform.setTestClipboardImage(null);

    state.doc.split_tree.active_pane = 0;
    pctx.key_events[0] = .{
        .key = .key_v,
        .cmd = true,
    };
    pctx.key_event_count = 1;
    const paste_painted = runWorkbenchFrame(state, &pctx, false);
    pctx.key_event_count = 0;
    try std.testing.expect(paste_painted);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    try std.testing.expectEqual(@as(usize, 1), state.agent_sessions[0].pendingAttachments().len);

    // Send the pasted image attachment and verify two-phase layout determinism on the sent transcript bubble
    state.agent_prompts[0].clear();
    state.sendAgyPromptFromSession(&state.agent_sessions[0], &state.agent_prompts[0], 0);
    try std.testing.expectEqual(@as(usize, 0), state.agent_sessions[0].pendingAttachments().len);
    try std.testing.expect(state.agent_sessions[0].chatEntries().len >= 1);

    const sent_painted = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(sent_painted);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // 8. Large Workspace Explorer Tree Virtualization & Watch Signature Stability:
    //    - Register 300 nested files across 15 subdirectories and expand all folders
    //    - Verify `state.cached_tree_nodes_list` caches all 300+ visible nodes in O(N)
    //    - Verify viewport virtualization keeps `last_input_rect_count` strictly bounded (< 220 rects)
    //      and preserves `last_input_rect_count == last_paint_rect_count` across scrolling and folder toggles
    //    - Verify toggling folder expansion keeps `state.last_watch_sig == state.computeWorkspaceWatchSignature()`
    state.agent_sessions[0].closeSocket();
    state.agent_sessions[0].is_running_turn = false;
    state.agent_sessions[0].active_poll_frames = 0;
    state.agent_sessions[0].scroll_to_bottom_frames = 0;
    state.agy.closeSocket();
    state.agy.is_running_turn = false;
    state.agy.active_poll_frames = 0;
    state.agy.scroll_to_bottom_frames = 0;
    state.has_opened_workspace = true;
    for (0..15) |dir_i| {
        for (0..20) |file_i| {
            var path_buf: [128]u8 = undefined;
            const rel_path = try std.fmt.bufPrint(&path_buf, "subsys/mod_{d:0>2}/driver_{d:0>2}.c", .{ dir_i, file_i });
            state.registerDiscoveredWorkspaceFile(rel_path);
        }
    }
    state.setAllFolderNodesExpanded(true);
    try std.testing.expectEqual(state.last_watch_sig, state.computeWorkspaceWatchSignature());

    state.doc.show_sidebar = true;
    state.doc.active_sidebar_view = 0;
    state.doc.sec_files = true;

    _ = runWorkbenchFrame(state, &pctx, true);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    try std.testing.expect(state.cached_tree_nodes_list.items.len >= 315);
    // Even with 315+ expanded tree rows, virtualized Explorer only lays out visible rows + overscan
    try std.testing.expect(state.ui_ctx.last_input_rect_count < 220);

    // Scroll the Explorer sidebar down and verify two-phase layout rect count determinism holds
    pctx.mouse_x = 120.0;
    pctx.mouse_y = 300.0;
    pctx.scroll_dy = -420.0;
    const tree_scroll_painted = runWorkbenchFrame(state, &pctx, false);
    pctx.scroll_dy = 0.0;
    try std.testing.expect(tree_scroll_painted);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    try std.testing.expect(state.ui_ctx.last_input_rect_count < 220);

    // Collapse a folder and verify watch signature stays synchronized without false-positive disk rescans
    state.setFolderExpanded("subsys/mod_00", false);
    try std.testing.expectEqual(state.last_watch_sig, state.computeWorkspaceWatchSignature());
    const collapse_painted = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(collapse_painted);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Interactive Explorer directory click expand/collapse test (including empty dir & scroll reset):
    // Clicking a directory row in Explorer toggles state mid-frame, requests an immediate follow-up frame,
    // and repaints the updated tree without needing any extra input event.
    // Reset sidebar scroll to top so `!aaa_empty_dir` is the first visible tree row (y ~ 99)
    const empty_dir_slot = state.folder_count;
    state.ensureFolderSlot(empty_dir_slot);
    state.folder_storage[empty_dir_slot].set("!aaa_empty_dir");
    state.folder_count = empty_dir_slot + 1;
    state.workspace_tree_gen +%= 1;

    pctx.mouse_x = 120.0;
    pctx.mouse_y = 300.0;
    pctx.scroll_dy = 2000.0;
    _ = runWorkbenchFrame(state, &pctx, false);
    pctx.scroll_dy = 0.0;
    _ = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(state.isFolderExpanded("!aaa_empty_dir"));

    // Click to collapse `!aaa_empty_dir`: settles and paints updated tree on the click-release frame itself
    pctx.mouse_x = 110.0;
    pctx.mouse_y = 99.0;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    pctx.mouse_released = false;
    _ = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_down = false;
    pctx.mouse_pressed = false;
    pctx.mouse_released = true;
    pctx.needs_continuous_redraw = false;
    const click_collapse_painted = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_released = false;
    try std.testing.expect(click_collapse_painted);
    try std.testing.expect(!state.isFolderExpanded("!aaa_empty_dir"));
    try std.testing.expect(state.reconciler.last_stats.settle_passes >= 2);
    if (!state.isAnyGitPollerBusy() and !state.hub_poller.isBusy()) try std.testing.expect(!pctx.needs_continuous_redraw);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    pctx.force_full_redraw = false;
    pctx.needs_continuous_redraw = false;
    const idle_after_collapse = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(!idle_after_collapse);
    try std.testing.expect(state.ui_ctx.dirty_rect == null);

    // Click again to expand `!aaa_empty_dir`: settles on the release frame with 0% idle on the next frame
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    _ = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_down = false;
    pctx.mouse_pressed = false;
    pctx.mouse_released = true;
    pctx.needs_continuous_redraw = false;
    const click_expand_painted = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_released = false;
    try std.testing.expect(click_expand_painted);
    try std.testing.expect(state.isFolderExpanded("!aaa_empty_dir"));
    try std.testing.expect(state.reconciler.last_stats.settle_passes >= 2);
    if (!state.isAnyGitPollerBusy() and !state.hub_poller.isBusy()) try std.testing.expect(!pctx.needs_continuous_redraw);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    pctx.force_full_redraw = false;
    const idle_after_expand = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(!idle_after_expand);
    try std.testing.expect(state.ui_ctx.dirty_rect == null);

    // Interactive Explorer file click + external split-pane switch selection sync:
    // Collapse folders so a root file row is visible near the top of the Explorer tree,
    // click that file row, and verify same-frame repaint + signature synchronization.
    state.setAllFolderNodesExpanded(false);
    pctx.mouse_x = -1.0;
    pctx.mouse_y = -1.0;
    _ = runWorkbenchFrame(state, &pctx, false);
    var file_row_opt: ?usize = null;
    var target_file_idx: usize = 0;
    for (state.cached_tree_nodes_list.items, 0..) |node, r_i| {
        if (!node.is_folder and 88.0 + (@as(f32, @floatFromInt(r_i)) + 0.5) * 22.0 < 600.0) {
            if (state.activeFileIndex() == null or state.activeFileIndex().? != node.item_idx) {
                file_row_opt = r_i;
                target_file_idx = node.item_idx;
                break;
            }
        }
    }
    try std.testing.expect(file_row_opt != null);
    const click_file_y: f32 = 88.0 + (@as(f32, @floatFromInt(file_row_opt.?)) + 0.5) * 22.0;

    pctx.mouse_x = 110.0;
    pctx.mouse_y = click_file_y;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    _ = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_down = false;
    pctx.mouse_pressed = false;
    pctx.mouse_released = true;
    pctx.needs_continuous_redraw = false;
    const click_file_painted = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_released = false;
    try std.testing.expect(click_file_painted);
    try std.testing.expectEqual(@as(?usize, target_file_idx), state.activeFileIndex());
    try std.testing.expect(state.reconciler.last_stats.settle_passes >= 2);
    try std.testing.expectEqual(explorer_view.computeActiveRenderSignature(state), state.last_explorer_active_sig);
    if (!state.isAnyGitPollerBusy() and !state.hub_poller.isBusy()) try std.testing.expect(!pctx.needs_continuous_redraw);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    pctx.force_full_redraw = false;
    pctx.needs_continuous_redraw = false;
    const idle_after_file_click = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(!idle_after_file_click);
    try std.testing.expect(state.ui_ctx.dirty_rect == null);

    // Switch open file outside Explorer via split-pane click (editor_pane runs after explorer_view):
    // same-frame settle updates Explorer selection immediately on Frame N, and Frame N+1 is 0% idle.
    pctx.mouse_x = -1.0;
    pctx.mouse_y = -1.0;
    const other_file_idx: usize = if (target_file_idx == 0) 1 else 0;
    state.splitPaneVertical(0);
    state.openFileInPane(0, target_file_idx);
    state.openFileInPane(1, other_file_idx);
    _ = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expectEqual(@as(?usize, other_file_idx), state.activeFileIndex());

    const p0_rect = state.pane_rects[0];
    pctx.mouse_x = (p0_rect.left + p0_rect.right) * 0.5;
    pctx.mouse_y = (p0_rect.top + p0_rect.bottom) * 0.5;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    pctx.needs_continuous_redraw = false;
    const click_pane_painted = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_down = false;
    pctx.mouse_pressed = false;
    try std.testing.expect(click_pane_painted);
    try std.testing.expectEqual(@as(?usize, target_file_idx), state.activeFileIndex());
    try std.testing.expect(state.reconciler.last_stats.settle_passes >= 2);
    try std.testing.expectEqual(explorer_view.computeActiveRenderSignature(state), state.last_explorer_active_sig);
    if (!state.isAnyGitPollerBusy() and !state.hub_poller.isBusy()) try std.testing.expect(!pctx.needs_continuous_redraw);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    pctx.force_full_redraw = false;
    pctx.needs_continuous_redraw = false;
    const idle_after_pane = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(!idle_after_pane);
    try std.testing.expect(state.ui_ctx.dirty_rect == null);

    if (state.paneCount() > 1) state.closeSplitPane(1);

    // 9. Explorer Outline Symbol Virtualization & Zero-Damage Idle Verification:
    //    - Verify OUTLINE section handles switching between a buffer with many symbols and a Markdown buffer
    //      with fewer headings without out-of-bounds slice panics or Pass.input/Pass.paint rect mismatch
    //    - Verify an idle frame with Explorer + CodeEditor + Agent Panel open produces 0% damage (dirty_rect == null)
    state.doc.sec_outline = true;
    state.doc.show_agent_panel = true;
    state.openFile(0);
    state.openFile(1);
    state.doc.panes[0].active_tab = 0;
    _ = runWorkbenchFrame(state, &pctx, true);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Switch active tab to Markdown buffer and verify two-phase determinism
    state.doc.panes[0].active_tab = 1;
    _ = runWorkbenchFrame(state, &pctx, true);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Settle scroll heights across one normal frame, then verify the next idle frame skips Pass.paint (dirty_rect == null)
    pctx.mouse_x = -1.0;
    pctx.mouse_y = -1.0;
    pctx.force_full_redraw = false;
    _ = runWorkbenchFrame(state, &pctx, false);
    const idle_painted_2 = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(!idle_painted_2);
    try std.testing.expect(state.ui_ctx.dirty_rect == null);
}

test "Workbench Views: touch mode layout determinism across titlebar, activity bar, coding bar, and context menu" {
    const std = @import("std");
    const skia = @import("skia");

    const surface = try skia.Surface.initRasterN32Premul(1032, 760);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{
        .width = 1032.0,
        .height = 760.0,
        .is_touch_mode = true,
        .safe_area_top = 24.0,
        .safe_area_bottom = 20.0,
        .safe_area_left = 12.0,
        .safe_area_right = 12.0,
    };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    const state = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(state);
    state.* = .{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    state.initResources(&pctx);
    defer state.deinitResources();

    state.doc.show_sidebar = true;
    state.doc.show_bottom_panel = true;
    state.doc.show_agent_panel = true;
    state.openFile(0);

    // 1. Wide tablet viewport (1032x760) in touch mode with safe area + Touch Coding Accessory Bar
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    try std.testing.expectEqual(@as(f32, 68.0), titlebar_view.effectiveTitlebarHeight(&pctx));

    // 2. Context menu overlay in touch mode (34pt items)
    state.openContextMenu(.code_editor, 0, 0, false);
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    state.context_menu.close();

    // 3. Compact touch viewport (< 760pt) auto-closes sidebar when both sidebar and agent panel are open
    pctx.width = 640.0;
    state.doc.show_sidebar = true;
    state.doc.show_agent_panel = true;
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expect(!state.doc.show_sidebar);
    try std.testing.expect(state.doc.show_agent_panel);
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // 4. Verify idle frame in touch mode settles to zero GPU work (`dirty_rect == null`)
    state.doc.show_bottom_panel = false;
    pctx.mouse_x = -1.0;
    pctx.mouse_y = -1.0;
    pctx.force_full_redraw = false;
    _ = runWorkbenchFrame(state, &pctx, false);
    const idle_painted = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(!idle_painted);
    try std.testing.expect(state.ui_ctx.dirty_rect == null);
}

test "Multi-Window Workbench: independent workspaces, Cmd+N empty window, simultaneous file I/O, and hot-reload isolation" {
    const std = @import("std");
    const skia = @import("skia");
    const workspace_fs = state_mod.workspace_fs;

    // Preserve process CWD invariant across multi-window operations
    var orig_cwd_buf: [512]u8 = undefined;
    const orig_cwd = if (platform.fs_util.getcwd(&orig_cwd_buf, orig_cwd_buf.len)) |p|
        std.mem.sliceTo(p, 0)
    else
        return error.GetCwdFailed;

    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var ws_a_buf: [512]u8 = undefined;
    const ws_a_len = try std.Io.Dir.realPathFile(tmp_a.dir, std.testing.io, ".", &ws_a_buf);
    const ws_a_abs = ws_a_buf[0..ws_a_len];

    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();
    var ws_b_buf: [512]u8 = undefined;
    const ws_b_len = try std.Io.Dir.realPathFile(tmp_b.dir, std.testing.io, ".", &ws_b_buf);
    const ws_b_abs = ws_b_buf[0..ws_b_len];

    // Seed workspace A
    try std.testing.expect(workspace_fs.mkdirRecursiveInWorkspace(ws_a_abs, "sub"));
    var alpha_path_z: [512:0]u8 = @splat(0);
    const alpha_z = workspace_fs.resolvePathInWorkspaceZ(ws_a_abs, "alpha.zig", &alpha_path_z).?;
    const alpha_init = "pub const ws_marker_a = \"ALPHA_UNIQUE_TOKEN\";\n";
    try std.testing.expect(workspace_fs.writeSliceToDiskAtomic(alpha_z.ptr, alpha_init));
    var path_z_buf: [512:0]u8 = @splat(0);
    const notes_a_z = workspace_fs.resolvePathInWorkspaceZ(ws_a_abs, "sub/notes_a.md", &path_z_buf).?;
    try std.testing.expect(workspace_fs.writeSliceToDiskAtomic(notes_a_z.ptr, "# Workspace A Notes\n"));

    // Seed workspace B
    try std.testing.expect(workspace_fs.mkdirRecursiveInWorkspace(ws_b_abs, "sub"));
    const beta_z = workspace_fs.resolvePathInWorkspaceZ(ws_b_abs, "beta.zig", &path_z_buf).?;
    const beta_init = "pub const ws_marker_b = \"BETA_UNIQUE_TOKEN\";\n";
    try std.testing.expect(workspace_fs.writeSliceToDiskAtomic(beta_z.ptr, beta_init));
    const notes_b_z = workspace_fs.resolvePathInWorkspaceZ(ws_b_abs, "sub/notes_b.md", &path_z_buf).?;
    try std.testing.expect(workspace_fs.writeSliceToDiskAtomic(notes_b_z.ptr, "# Workspace B Notes\n"));

    const surface = try skia.Surface.initRasterN32Premul(1280, 800);
    defer surface.deinit();

    // Instantiate 3 concurrent windows sharing one process without touching process CWD
    var store0 = platform.StateStore.init(std.testing.allocator);
    defer store0.deinit();
    var snap0 = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap0.deinit();
    var pctx0 = platform.PlatformContext{ .window_id = 0, .width = 1280.0, .height = 800.0 };
    pctx0.bindHostStores(&store0, &snap0);
    pctx0.canvas = surface.canvas().ptr;
    pctx0.setInitialWorkspace(ws_a_abs);

    var store1 = platform.StateStore.init(std.testing.allocator);
    defer store1.deinit();
    var snap1 = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap1.deinit();
    var pctx1 = platform.PlatformContext{ .window_id = 1, .width = 1280.0, .height = 800.0 };
    pctx1.bindHostStores(&store1, &snap1);
    pctx1.canvas = surface.canvas().ptr;
    pctx1.setInitialWorkspace(ws_b_abs);

    var store2 = platform.StateStore.init(std.testing.allocator);
    defer store2.deinit();
    var snap2 = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap2.deinit();
    var pctx2 = platform.PlatformContext{ .window_id = 2, .width = 1280.0, .height = 800.0, .start_empty_workspace = true };
    pctx2.bindHostStores(&store2, &snap2);
    pctx2.canvas = surface.canvas().ptr;

    const win0 = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(win0);
    win0.* = .{ .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    win0.initResources(&pctx0);
    var win0_alive = true;
    defer if (win0_alive) win0.deinitResources();

    const win1 = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(win1);
    win1.* = .{ .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    win1.initResources(&pctx1);
    var win1_alive = true;
    defer if (win1_alive) win1.deinitResources();

    const win2 = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(win2);
    win2.* = .{ .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    win2.initResources(&pctx2);
    var win2_alive = true;
    defer if (win2_alive) win2.deinitResources();

    // 1. Verify strict per-window workspace isolation at startup & process CWD untouched
    try std.testing.expect(win0.hasOpenedWorkspace());
    try std.testing.expectEqualStrings(ws_a_abs, win0.workspaceRoot());
    const alpha_idx = win0.findWorkspaceFileIndexByPath("alpha.zig").?;
    try std.testing.expect(win0.findWorkspaceFileIndexByPath("sub/notes_a.md") != null);
    try std.testing.expect(win0.findWorkspaceFileIndexByPath("beta.zig") == null);

    try std.testing.expect(win1.hasOpenedWorkspace());
    try std.testing.expectEqualStrings(ws_b_abs, win1.workspaceRoot());
    const beta_idx = win1.findWorkspaceFileIndexByPath("beta.zig").?;
    try std.testing.expect(win1.findWorkspaceFileIndexByPath("sub/notes_b.md") != null);
    try std.testing.expect(win1.findWorkspaceFileIndexByPath("alpha.zig") == null);

    try std.testing.expect(!win2.hasOpenedWorkspace());
    try std.testing.expectEqualStrings("No Folder Opened", win2.workspaceName());
    try std.testing.expectEqual(@as(usize, 0), win2.nonSpecialFileCount());

    var now_cwd_buf: [512]u8 = undefined;
    const now_cwd = std.mem.sliceTo(platform.fs_util.getcwd(&now_cwd_buf, now_cwd_buf.len).?, 0);
    try std.testing.expectEqualStrings(orig_cwd, now_cwd);

    // 2. Interleaved two-phase frame rendering across all 3 windows
    win0.openFile(alpha_idx);
    win1.openFile(beta_idx);
    win2.doc.show_sidebar = true;

    const pctxs = [_]*platform.PlatformContext{ &pctx0, &pctx1, &pctx2 };
    const wins = [_]*EditorState{ win0, win1, win2 };
    for (wins, pctxs) |w, pc| {
        pc.force_full_redraw = true;
        try std.testing.expect(runWorkbenchFrame(w, pc, false));
        try std.testing.expectEqual(w.ui_ctx.last_input_rect_count, w.ui_ctx.last_paint_rect_count);
    }
    for (wins, pctxs) |w, pc| {
        pc.mouse_x = -1.0;
        pc.mouse_y = -1.0;
        pc.force_full_redraw = false;
        _ = runWorkbenchFrame(w, pc, false);
        try std.testing.expectEqual(w.ui_ctx.last_input_rect_count, w.ui_ctx.last_paint_rect_count);
        const idle = runWorkbenchFrame(w, pc, false);
        try std.testing.expect(!idle);
        try std.testing.expect(w.ui_ctx.dirty_rect == null);
    }

    // 3. Simultaneous file editing/saving/creating across workspaces A and B without cross-contamination
    const edited_a = "pub const ws_marker_a = \"ALPHA_EDITED_IN_WIN0\";\n";
    win0.buffers[alpha_idx].resetWithSlice(edited_a);
    try std.testing.expect(win0.saveFileToDisk(alpha_idx));

    win1.save_as_path.set("created_in_b.zig");
    win1.openScratchInActivePane();
    win1.scratch_buf.setText("// CREATED_IN_WS_B\n");
    try std.testing.expect(win1.saveActiveOrScratchToNewFile());

    try std.testing.expect(workspace_fs.fileExistsInWorkspace(ws_b_abs, "created_in_b.zig"));
    try std.testing.expect(!workspace_fs.fileExistsInWorkspace(ws_a_abs, "created_in_b.zig"));
    try std.testing.expect(!workspace_fs.fileExistsOnDisk("created_in_b.zig"));

    // Verify alpha.zig on disk in ws_a contains the edit from win0
    const alpha_disk_fp = std.c.fopen(alpha_z.ptr, "rb") orelse return error.OpenEditedAlphaFailed;
    defer _ = std.c.fclose(alpha_disk_fp);
    var disk_buf: [256]u8 = undefined;
    const disk_n = std.c.fread(&disk_buf, 1, disk_buf.len, alpha_disk_fp);
    try std.testing.expectEqualStrings(edited_a, disk_buf[0..disk_n]);

    // 4. Verify isolated Workspace Search across Window 0 vs Window 1
    win0.workspace_search.set("ALPHA_EDITED_IN_WIN0");
    try std.testing.expectEqual(@as(usize, 1), win0.workspaceSearchMatches().len);
    win0.workspace_search.set("BETA_UNIQUE_TOKEN");
    try std.testing.expectEqual(@as(usize, 0), win0.workspaceSearchMatches().len);

    win1.workspace_search.set("BETA_UNIQUE_TOKEN");
    try std.testing.expectEqual(@as(usize, 1), win1.workspaceSearchMatches().len);
    win1.workspace_search.set("ALPHA_EDITED_IN_WIN0");
    try std.testing.expectEqual(@as(usize, 0), win1.workspaceSearchMatches().len);

    // 5. Simulate live .dylib hot-reload across all 3 windows simultaneously
    for (wins, pctxs) |w, pc| {
        w.onBeforeReload(pc);
        try pc.saveSnapshotJson(std.testing.allocator, w.doc);
    }
    win0.deinitResources();
    win0_alive = false;
    win1.deinitResources();
    win1_alive = false;
    win2.deinitResources();
    win2_alive = false;

    const win0_after = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(win0_after);
    win0_after.* = .{ .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    win0_after.initResources(&pctx0);
    defer win0_after.deinitResources();
    if (pctx0.loadSnapshotJson(state_mod.EditorDocument, std.testing.allocator)) |d| win0_after.doc = d;
    win0_after.onAfterReload();

    const win1_after = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(win1_after);
    win1_after.* = .{ .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    win1_after.initResources(&pctx1);
    defer win1_after.deinitResources();
    if (pctx1.loadSnapshotJson(state_mod.EditorDocument, std.testing.allocator)) |d| win1_after.doc = d;
    win1_after.onAfterReload();

    const win2_after = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(win2_after);
    win2_after.* = .{ .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    win2_after.initResources(&pctx2);
    defer win2_after.deinitResources();
    if (pctx2.loadSnapshotJson(state_mod.EditorDocument, std.testing.allocator)) |d| win2_after.doc = d;
    win2_after.onAfterReload();

    try std.testing.expect(win0_after.hasOpenedWorkspace());
    try std.testing.expectEqualStrings(ws_a_abs, win0_after.workspaceRoot());
    try std.testing.expect(win1_after.hasOpenedWorkspace());
    try std.testing.expectEqualStrings(ws_b_abs, win1_after.workspaceRoot());
    try std.testing.expect(!win2_after.hasOpenedWorkspace());
    try std.testing.expectEqualStrings("No Folder Opened", win2_after.workspaceName());

    // 6. Open workspace B inside the empty Cmd+N window without affecting Window 0
    try std.testing.expect(win2_after.openWorkspaceDirectory(ws_b_abs));
    try std.testing.expect(win2_after.hasOpenedWorkspace());
    try std.testing.expectEqualStrings(ws_b_abs, win2_after.workspaceRoot());
    try std.testing.expect(win2_after.findWorkspaceFileIndexByPath("beta.zig") != null);
    try std.testing.expectEqualStrings(ws_a_abs, win0_after.workspaceRoot());
}

test "Workbench Reconciler: byte-for-byte pixel equivalence across Explorer, file switching, and bottom debug split resize" {
    const std = @import("std");
    const skia = @import("skia");
    const workspace_fs = state_mod.workspace_fs;

    var tmp_ws = std.testing.tmpDir(.{});
    defer tmp_ws.cleanup();
    var ws_buf: [512]u8 = undefined;
    const ws_len = try std.Io.Dir.realPathFile(tmp_ws.dir, std.testing.io, ".", &ws_buf);
    const ws_abs = ws_buf[0..ws_len];

    try std.testing.expect(workspace_fs.mkdirRecursiveInWorkspace(ws_abs, "!00_folder"));
    var path_z_buf: [512:0]u8 = @splat(0);
    const child_z = workspace_fs.resolvePathInWorkspaceZ(ws_abs, "!00_folder/child.zig", &path_z_buf).?;
    try std.testing.expect(workspace_fs.writeSliceToDiskAtomic(child_z.ptr, "pub fn childFn() u32 {\n    return 1;\n}\n"));
    const target_z = workspace_fs.resolvePathInWorkspaceZ(ws_abs, "!01_target.zig", &path_z_buf).?;
    try std.testing.expect(workspace_fs.writeSliceToDiskAtomic(target_z.ptr, "pub fn targetFn() u32 {\n    return 42;\n}\n"));

    const W: i32 = 1280;
    const H: i32 = 800;
    const row_bytes: usize = @intCast(W * 4);
    const inc_pixels = try std.testing.allocator.alloc(u8, row_bytes * @as(usize, @intCast(H)));
    defer std.testing.allocator.free(inc_pixels);
    @memset(inc_pixels, 0);

    const ref_pixels = try std.testing.allocator.alloc(u8, row_bytes * @as(usize, @intCast(H)));
    defer std.testing.allocator.free(ref_pixels);
    @memset(ref_pixels, 0);

    const info = skia.ImageInfo.initBgra8888Premul(W, H);
    const inc_surface = try skia.Surface.initRasterDirect(info, inc_pixels.ptr, row_bytes);
    defer inc_surface.deinit();
    const ref_surface = try skia.Surface.initRasterDirect(info, ref_pixels.ptr, row_bytes);
    defer ref_surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{
        .width = @floatFromInt(W),
        .height = @floatFromInt(H),
    };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = inc_surface.canvas().ptr;
    pctx.setInitialWorkspace(ws_abs);

    const state = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(state);
    state.* = .{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    state.initResources(&pctx);
    defer state.deinitResources();

    state.doc.show_sidebar = true;
    state.doc.active_sidebar_view = 0;
    state.doc.sec_files = true;
    state.doc.show_agent_panel = false;
    state.doc.show_bottom_panel = true;
    state.doc.bottom_panel_height = 200.0;
    state.doc.bottom_panel_tab = 1; // Start on Problems tab
    state.openFile(0);
    state.appendOutput("Test", "Reconciler pixel equivalence output line 1");

    state.setAllFolderNodesExpanded(false);
    state.setFolderExpanded("!00_folder", true);
    state.workspace_tree_gen +%= 1;

    const Verify = struct {
        fn expectEqualClean(
            label: []const u8,
            st: *EditorState,
            pc: *platform.PlatformContext,
            inc_surf: skia.Surface,
            ref_surf: skia.Surface,
            inc_px: []const u8,
            ref_px: []u8,
        ) !void {
            try std.testing.expect(!st.reconciler.last_stats.overflowed);
            try std.testing.expectEqual(st.ui_ctx.last_input_rect_count, st.ui_ctx.last_paint_rect_count);

            const saved_mp = pc.mouse_pressed;
            const saved_mr = pc.mouse_released;
            const saved_rmp = pc.right_mouse_pressed;
            const saved_rmr = pc.right_mouse_released;
            const saved_dx = pc.scroll_dx;
            const saved_dy = pc.scroll_dy;
            const saved_mag = pc.magnify_delta;
            const saved_kc = pc.key_event_count;
            const saved_tl = pc.text_input_len;
            const saved_hot = st.ui_ctx.hot_id;
            const saved_prev_hot = st.ui_ctx.prev_hot_id;
            const saved_act = st.ui_ctx.active_id;
            const saved_prev_act = st.ui_ctx.prev_active_id;

            pc.mouse_pressed = false;
            pc.mouse_released = false;
            pc.right_mouse_pressed = false;
            pc.right_mouse_released = false;
            pc.scroll_dx = 0;
            pc.scroll_dy = 0;
            pc.magnify_delta = 0;
            pc.key_event_count = 0;
            pc.text_input_len = 0;

            @memset(ref_px, 0);
            pc.canvas = ref_surf.canvas().ptr;
            pc.force_full_redraw = true;
            {
                st.ui_ctx.in_settle_pass = true;
                defer st.ui_ctx.in_settle_pass = false;
                try std.testing.expect(ui.runTwoPhaseFrame(&st.ui_ctx, pc, &st.frame_arena, false, st, buildWorkbench));
            }
            pc.canvas = inc_surf.canvas().ptr;
            pc.force_full_redraw = false;

            pc.mouse_pressed = saved_mp;
            pc.mouse_released = saved_mr;
            pc.right_mouse_pressed = saved_rmp;
            pc.right_mouse_released = saved_rmr;
            pc.scroll_dx = saved_dx;
            pc.scroll_dy = saved_dy;
            pc.magnify_delta = saved_mag;
            pc.key_event_count = saved_kc;
            pc.text_input_len = saved_tl;
            st.ui_ctx.hot_id = saved_hot;
            st.ui_ctx.prev_hot_id = saved_prev_hot;
            st.ui_ctx.active_id = saved_act;
            st.ui_ctx.prev_active_id = saved_prev_act;

            if (!std.mem.eql(u8, ref_px, inc_px)) {
                const w_u: usize = @intCast(W);
                const h_u: usize = @intCast(H);
                var diff_count: usize = 0;
                var first_printed = false;
                for (0..h_u) |py| {
                    for (0..w_u) |px| {
                        const off = (py * w_u + px) * 4;
                        if (!std.mem.eql(u8, ref_px[off .. off + 4], inc_px[off .. off + 4])) {
                            diff_count += 1;
                            if (!first_printed) {
                                first_printed = true;
                                std.debug.print(
                                    "\n[WorkbenchPixelMismatch:{s}] first at ({d},{d}) ref={any} inc={any} dirty={any} pct={d:.2}\n",
                                    .{ label, px, py, ref_px[off .. off + 4], inc_px[off .. off + 4], st.ui_ctx.dirty_rect, st.reconciler.last_stats.dirty_pct },
                                );
                            }
                        }
                    }
                }
                std.debug.print("[WorkbenchPixelMismatch:{s}] total={d}\n", .{ label, diff_count });
                return error.PixelMismatch;
            }
        }
    };

    // Initial full render + verify pixel equivalence
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try Verify.expectEqualClean("initial", state, &pctx, inc_surface, ref_surface, inc_pixels, ref_pixels);

    // Find exact rows for `!00_folder` and `!01_target.zig`
    const wfs = state.workspaceFiles();
    const wfolders = state.workspaceFolders();
    var folder_row_opt: ?usize = null;
    for (state.cached_tree_nodes_list.items, 0..) |node, r_i| {
        if (node.is_folder) {
            const full_path = if (node.from_folder_list)
                wfolders[node.item_idx].slice()[0..node.path_len]
            else
                wfs[node.item_idx].path[0..node.path_len];
            if (std.mem.eql(u8, full_path, "!00_folder")) {
                folder_row_opt = r_i;
                break;
            }
        }
    }
    try std.testing.expect(folder_row_opt != null);
    const folder_y: f32 = 88.0 + (@as(f32, @floatFromInt(folder_row_opt.?)) + 0.5) * 22.0;

    // (a) Explorer folder collapse & expand
    pctx.mouse_x = 110.0;
    pctx.mouse_y = folder_y;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    _ = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_down = false;
    pctx.mouse_pressed = false;
    pctx.mouse_released = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    pctx.mouse_released = false;
    try std.testing.expect(!state.isFolderExpanded("!00_folder"));
    try Verify.expectEqualClean("folder_collapse", state, &pctx, inc_surface, ref_surface, inc_pixels, ref_pixels);
    try std.testing.expect(state.reconciler.last_stats.dirty_pct < 95.0);

    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    _ = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_down = false;
    pctx.mouse_pressed = false;
    pctx.mouse_released = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    pctx.mouse_released = false;
    try std.testing.expect(state.isFolderExpanded("!00_folder"));
    try Verify.expectEqualClean("folder_expand", state, &pctx, inc_surface, ref_surface, inc_pixels, ref_pixels);
    try std.testing.expect(state.reconciler.last_stats.dirty_pct < 95.0);

    // (b) Explorer file click switching active buffer
    var target_row_opt: ?usize = null;
    var target_file_idx: usize = 0;
    for (state.cached_tree_nodes_list.items, 0..) |node, r_i| {
        if (!node.is_folder and std.mem.eql(u8, wfs[node.item_idx].path, "!01_target.zig")) {
            target_row_opt = r_i;
            target_file_idx = node.item_idx;
            break;
        }
    }
    try std.testing.expect(target_row_opt != null);
    const file_y: f32 = 88.0 + (@as(f32, @floatFromInt(target_row_opt.?)) + 0.5) * 22.0;

    pctx.mouse_x = 110.0;
    pctx.mouse_y = file_y;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    _ = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_down = false;
    pctx.mouse_pressed = false;
    pctx.mouse_released = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    pctx.mouse_released = false;
    try std.testing.expectEqual(@as(?usize, target_file_idx), state.activeFileIndex());
    try Verify.expectEqualClean("file_switch", state, &pctx, inc_surface, ref_surface, inc_pixels, ref_pixels);

    // (c) Vertical drag of mode-line sash (`ml.bar_r`) growing and shrinking bottom panel
    const p0 = state.pane_rects[0];
    const sash_x = p0.left + (p0.right - p0.left) * 0.55;
    const sash_y = p0.bottom - 11.0;

    pctx.mouse_x = sash_x;
    pctx.mouse_y = sash_y;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    _ = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_pressed = false;

    const h_before = state.doc.bottom_panel_height;
    pctx.mouse_y = sash_y - 64.0;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expect(state.doc.bottom_panel_height > h_before + 30.0);
    try Verify.expectEqualClean("bottom_split_grow", state, &pctx, inc_surface, ref_surface, inc_pixels, ref_pixels);
    try std.testing.expect(state.reconciler.last_stats.dirty_pct < 95.0);

    const h_grown = state.doc.bottom_panel_height;
    pctx.mouse_y = sash_y + 44.0;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expect(state.doc.bottom_panel_height < h_grown - 40.0);
    try Verify.expectEqualClean("bottom_split_shrink", state, &pctx, inc_surface, ref_surface, inc_pixels, ref_pixels);
    try std.testing.expect(state.reconciler.last_stats.dirty_pct < 95.0);

    pctx.mouse_down = false;
    pctx.mouse_released = true;
    _ = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_released = false;
    try Verify.expectEqualClean("bottom_split_release", state, &pctx, inc_surface, ref_surface, inc_pixels, ref_pixels);

    // (d) Switching bottom panel tabs (`Problems` -> `Output` -> `Problems`)
    const findCommitted = struct {
        fn rect(st: *const EditorState, wid: ui.WidgetId) ?skia.c.sk_rect_t {
            for (st.reconciler.committed[0..st.reconciler.committed_count]) |entry| {
                if (entry.wid == wid) return entry.bounds;
            }
            return null;
        }
    };
    const out_tab_r = findCommitted.rect(state, ui.scopedIdPath(&.{ "vscode_workbench", "editor_pane" }, "Output##output_tab")) orelse return error.MissingOutputTab;
    pctx.mouse_x = (out_tab_r.left + out_tab_r.right) * 0.5;
    pctx.mouse_y = (out_tab_r.top + out_tab_r.bottom) * 0.5;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    pctx.mouse_down = false;
    pctx.mouse_pressed = false;
    pctx.mouse_released = true;
    _ = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_released = false;
    try std.testing.expectEqual(@as(u8, 2), state.doc.bottom_panel_tab);
    try Verify.expectEqualClean("bottom_tab_output", state, &pctx, inc_surface, ref_surface, inc_pixels, ref_pixels);
    try std.testing.expect(state.reconciler.last_stats.dirty_pct < 95.0);

    const prob_tab_r = findCommitted.rect(state, ui.scopedIdPath(&.{ "vscode_workbench", "editor_pane" }, "Problems##prob_tab")) orelse return error.MissingProblemsTab;
    pctx.mouse_x = (prob_tab_r.left + prob_tab_r.right) * 0.5;
    pctx.mouse_y = (prob_tab_r.top + prob_tab_r.bottom) * 0.5;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    pctx.mouse_down = false;
    pctx.mouse_pressed = false;
    pctx.mouse_released = true;
    _ = runWorkbenchFrame(state, &pctx, false);
    pctx.mouse_released = false;
    try std.testing.expectEqual(@as(u8, 1), state.doc.bottom_panel_tab);
    try Verify.expectEqualClean("bottom_tab_problems", state, &pctx, inc_surface, ref_surface, inc_pixels, ref_pixels);
    try std.testing.expect(state.reconciler.last_stats.dirty_pct < 95.0);

    // (e) Confirm 0% idle early-exit on subsequent frame
    pctx.mouse_x = -1.0;
    pctx.mouse_y = -1.0;
    _ = runWorkbenchFrame(state, &pctx, false); // settles hover-off
    const idle_ok = runWorkbenchFrame(state, &pctx, false);
    try std.testing.expect(!idle_ok);
    try std.testing.expect(state.ui_ctx.dirty_rect == null);
    if (!state.isAnyGitPollerBusy() and !state.hub_poller.isBusy()) try std.testing.expect(!pctx.needs_continuous_redraw);
}

test "Multi-provider Agent Buffers: side-by-side Antigravity and Codex sessions + hot-reload preservation" {
    const std = @import("std");
    const skia = @import("skia");
    const commands = @import("commands.zig");
    const agy_client = @import("agy_client.zig");

    const surface = try skia.Surface.initRasterN32Premul(1280, 800);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    const state = try std.testing.allocator.create(EditorState);
    var destroyed_state = false;
    defer if (!destroyed_state) {
        state.deinitResources();
        std.testing.allocator.destroy(state);
    };
    state.* = .{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    state.initResources(&pctx);

    // Pre-populate simulated Antigravity Hub state on `state.agy`
    state.agy.ls_port = 52431;
    state.agy.alt_port = 52432;
    const tok = "shared-agy-token-5678";
    @memcpy(state.agy.csrf_buf[0..tok.len], tok);
    state.agy.csrf_len = tok.len;
    state.agy.models_attempted = true;
    state.agy.models_fetched = true;
    state.agy.conversations_attempted = true;
    state.agy.conversations_fetched = true;
    state.agy.addModelEntry("Antigravity Test Model", "agy-model-1");

    // Create `*agent-1*` (.antigravity) and `*agent-2*` (.codex via `.new_codex_agent_side`)
    commands.execute(state, .new_agent_buffer, false, null);
    try std.testing.expect(state.agent_slot_used[0]);
    try std.testing.expectEqual(agy_client.AgentProvider.antigravity, state.agent_sessions[0].provider);
    try std.testing.expectEqual(@as(u16, 52431), state.agent_sessions[0].ls_port);
    try std.testing.expectEqual(@as(usize, 7), state.agent_sessions[0].model_count);

    commands.execute(state, .new_codex_agent_side, false, null);
    try std.testing.expect(state.agent_slot_used[1]);
    try std.testing.expectEqual(agy_client.AgentProvider.codex, state.agent_sessions[1].provider);
    try std.testing.expectEqual(@as(u16, 0), state.agent_sessions[1].ls_port);
    try std.testing.expectEqual(@as(usize, 0), state.agent_sessions[1].csrf_len);

    // Populate Codex-only conversation on `*agent-2*` and verify `syncAgyHubState()` isolates providers
    state.agent_sessions[1].conversations_attempted = true;
    state.agent_sessions[1].conversations_fetched = true;
    var codex_conv = agy_client.ConversationSummary{};
    const c_id = "codex-thread-xyz";
    @memcpy(codex_conv.id_buf[0..c_id.len], c_id);
    codex_conv.id_len = c_id.len;
    const c_title = "Codex Only Thread";
    @memcpy(codex_conv.title_buf[0..c_title.len], c_title);
    codex_conv.title_len = c_title.len;
    state.agent_sessions[1].copyConversationsFrom(&.{codex_conv});
    state.syncAgyHubState();

    try std.testing.expectEqual(@as(usize, 0), state.agy.conversation_count);
    try std.testing.expectEqual(@as(usize, 0), state.agent_sessions[0].conversation_count);
    try std.testing.expectEqual(@as(usize, 1), state.agent_sessions[1].conversation_count);
    try std.testing.expectEqual(@as(usize, 7), state.agent_sessions[0].model_count);
    try std.testing.expectEqual(@as(usize, 6), state.agent_sessions[1].model_count);
    try std.testing.expectEqualStrings("GPT-6.2-Sol", state.agent_sessions[1].models[0].baseLabel());

    // Render workbench with both side-by-side providers, right Agent Panel, and Open Buffers section
    state.doc.show_agent_panel = true;
    state.doc.show_sidebar = true;
    state.doc.active_sidebar_view = 0;
    state.doc.sec_open_editors = true;
    pctx.force_full_redraw = true;
    try std.testing.expect(runWorkbenchFrame(state, &pctx, false));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Cycle provider via `.agent_switch_provider` on active `*agent-2*` (`codex` -> `antigravity` -> `codex`)
    commands.execute(state, .agent_switch_provider, false, null);
    try std.testing.expectEqual(agy_client.AgentProvider.antigravity, state.agent_sessions[1].provider);
    commands.execute(state, .agent_switch_provider, false, null);
    try std.testing.expectEqual(agy_client.AgentProvider.codex, state.agent_sessions[1].provider);

    // Push transcripts into both sessions and simulate hot-reload
    state.agent_sessions[0].pushChatEntry(.assistant_markdown, "Antigravity reply kept across reload", "");
    state.agent_sessions[1].pushChatEntry(.assistant_markdown, "Codex reply kept across reload", "");

    const store_before = store.count();
    state.onBeforeReload(&pctx);
    try std.testing.expect(store.count() > store_before);
    state.deinitResources();
    std.testing.allocator.destroy(state);
    destroyed_state = true;

    const fresh = try std.testing.allocator.create(EditorState);
    defer {
        fresh.deinitResources();
        std.testing.allocator.destroy(fresh);
    }
    fresh.* = .{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    fresh.initResources(&pctx);
    fresh.onAfterReload();
    try std.testing.expectEqual(store_before, store.count());

    try std.testing.expect(fresh.agent_slot_used[0]);
    try std.testing.expect(fresh.agent_slot_used[1]);
    try std.testing.expectEqual(agy_client.AgentProvider.antigravity, fresh.agent_sessions[0].provider);
    try std.testing.expectEqual(agy_client.AgentProvider.codex, fresh.agent_sessions[1].provider);
    try std.testing.expectEqual(@as(u16, 0), fresh.agent_sessions[1].ls_port);
    try std.testing.expectEqual(@as(usize, 1), fresh.agent_sessions[0].chatEntries().len);
    try std.testing.expectEqual(@as(usize, 1), fresh.agent_sessions[1].chatEntries().len);
    try std.testing.expectEqualStrings(
        "Antigravity reply kept across reload",
        fresh.agent_sessions[0].entryText(fresh.agent_sessions[0].chatEntries()[0]),
    );
    try std.testing.expectEqualStrings(
        "Codex reply kept across reload",
        fresh.agent_sessions[1].entryText(fresh.agent_sessions[1].chatEntries()[0]),
    );
}
