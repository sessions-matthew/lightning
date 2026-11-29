//! Minimal compact macOS titlebar (top 28pt) with centered file / Quick Open pill (`Cmd+P`).

const skia = @import("skia");
const ui = @import("ui");
const platform = @import("platform");
const builtin = @import("builtin");
const state_mod = @import("../state.zig");
const EditorState = state_mod.EditorState;
const PlatformContext = platform.PlatformContext;
const is_windows = (builtin.os.tag == .windows);

pub const TitlebarHeight: f32 = 36.0;

pub fn effectiveTitlebarHeight(ctx: *const PlatformContext) f32 {
    return ui.effectiveTitlebarHeight(ctx, TitlebarHeight, 44.0);
}

pub fn build(
    state: *EditorState,
    ctx: *const PlatformContext,
) skia.c.sk_rect_t {
    const uic = &state.ui_ctx;
    const active_opt = state.activeFileIndex();
    const is_touch = uic.isTouchMode();
    const insets = ui.SafeAreaInsets.fromContext(ctx);
    const safe_top = insets.top;
    const safe_left = insets.left;
    const safe_right = insets.right;
    const bar_h = effectiveTitlebarHeight(ctx);

    const bar_rect = uic.beginBox(0, bar_h, .{
        .direction = .row,
        .padding = ui.Padding.all(0),
        .gap = 0,
        .bg_color = uic.theme.bg_panel,
        .border_color = uic.theme.border_subtle,
        .border_width = 1.0,
        .border_edges = .bottom_only,
    });
    defer uic.endBox();

    const inner_top = bar_rect.top + safe_top;
    const inner_h = @max(1.0, bar_h - safe_top);
    var min_pill_left: f32 = 90.0;

    if ((comptime is_windows) or is_touch) {
        // Left: Integrated VS Code-style File / Edit / View menu bar items
        const menus = [_]ui.MenuBarItem(state_mod.ContextMenuTarget){
            .{ .label = "File", .target = .titlebar_file_menu, .width = if (is_touch) 44.0 else 38.0 },
            .{ .label = "Edit", .target = .titlebar_edit_menu, .width = if (is_touch) 44.0 else 38.0 },
            .{ .label = "View", .target = .titlebar_view_menu, .width = if (is_touch) 48.0 else 42.0 },
        };
        const active_menu_target: ?state_mod.ContextMenuTarget = if (state.context_menu.open and
            (state.context_menu_target == .titlebar_file_menu or
                state.context_menu_target == .titlebar_edit_menu or
                state.context_menu_target == .titlebar_view_menu))
            state.context_menu_target
        else
            null;
        var menu_end_x: f32 = bar_rect.left + 8.0 + safe_left;
        switch (uic.menuBar(
            state_mod.ContextMenuTarget,
            &menus,
            active_menu_target,
            menu_end_x,
            inner_top,
            inner_h,
            bar_rect,
            &menu_end_x,
        )) {
            .none => {},
            .close => {
                state.context_menu.close();
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            },
            .open => |act| {
                state.openContextMenuAt(
                    act.target,
                    state.doc.split_tree.active_pane,
                    active_opt,
                    false,
                    act.x,
                    act.y,
                );
            },
        }
        min_pill_left = menu_end_x + 6.0;
    }

    const win_cap_w = uic.windowsCaptionButtonsIfNeeded(bar_rect, TitlebarHeight - 1.0);

    const ws_name = state.workspaceName();
    const mod_label = comptime ui.primaryModName();
    const label_str = if (ctx.is_fullscreen)
        mod_label ++ "+P"
    else if (active_opt) |f_idx| blk: {
        const wfs = state.workspaceFiles();
        const file = wfs[f_idx];
        if (file.is_agent) {
            const a_slot = state.ensureAgentSlot(file.agent_slot);
            const conv_title = state.agent_sessions[a_slot].activeTitle();
            break :blk if (conv_title.len > 0)
                uic.fmt("{s} · {s} — {s}", .{ ws_name, file.name, conv_title })
            else
                uic.fmt("{s} — {s}", .{ ws_name, file.name });
        }
        if (file.is_git_diff_preview) {
            break :blk uic.fmt("{s} · *Git Diff* — {s}", .{ ws_name, wfs[state.gitDiffPreviewSourceIndex()].path });
        }
        if (file.is_markdown_preview) {
            break :blk uic.fmt("{s} · {s} — {s}", .{ ws_name, file.name, state.markdownPreviewSourcePath(f_idx) });
        }
        if (file.is_waveform_preview) {
            break :blk uic.fmt("{s} · *Waveform Preview* — {s}", .{ ws_name, wfs[state.waveformPreviewSourceIndex()].path });
        }
        if (file.is_app_preview) {
            break :blk uic.fmt("{s} · *App Simulator*", .{ws_name});
        }
        break :blk if (state.isFileDirty(f_idx))
            uic.fmt("{s} — {s} ●", .{ ws_name, file.path })
        else
            uic.fmt("{s} — {s}", .{ ws_name, file.path });
    } else if (!state.hasOpenedWorkspace())
        (if (state.isScratchDirty())
            (if (is_touch) "Lightning · *scratch* ●" else "Lightning · *scratch* ●  (" ++ mod_label ++ "+S)")
        else
            (if (is_touch) "Lightning  (Tap to Open Folder)" else "Lightning  (" ++ mod_label ++ "+O to Open Folder)"))
    else if (state.isScratchDirty())
        (if (is_touch) uic.fmt("{s} — *scratch* ●", .{ws_name}) else uic.fmt("{s} — *scratch* ●  (" ++ mod_label ++ "+S)", .{ws_name}))
    else
        (if (is_touch) uic.fmt("{s} — *scratch*  (Tap to Search / Open)", .{ws_name}) else uic.fmt("{s} — *scratch*  (" ++ mod_label ++ "+P / " ++ mod_label ++ "+O)", .{ws_name}));

    const text_w = uic.measureTextCached(uic.font_body, label_str);
    const min_pill_w: f32 = if (is_touch) 220.0 else 300.0;
    const margin_w: f32 = if (is_touch) 320.0 else 240.0;
    const pill_w: f32 = if (ctx.is_fullscreen)
        @max(64.0, text_w + 20.0)
    else
        @min(@max(min_pill_w, ctx.width - margin_w), @max(min_pill_w, text_w + 28.0));
    const pill_h: f32 = if (is_touch) 28.0 else 24.0;
    const pill_x: f32 = if (ctx.is_fullscreen)
        ctx.width - pill_w - 12.0 - safe_right
    else
        (ctx.width - pill_w) * 0.5;
    const pill_y = inner_top + (inner_h - pill_h) * 0.5;
    const right_edge = if (win_cap_w > 0.0) bar_rect.right - win_cap_w - 8.0 else bar_rect.right - 10.0 - safe_right;
    const show_pill = if (ctx.is_fullscreen)
        (pill_x > ctx.width * 0.5 + 110.0)
    else
        (pill_x > min_pill_left and pill_x + pill_w < right_edge - 90.0);
    const pill_rect = skia.Rect.xywh(pill_x, pill_y, pill_w, pill_h);

    const nav_size: f32 = if (is_touch) 28.0 else 22.0;
    const nav_step: f32 = if (is_touch) 30.0 else 24.0;
    if (show_pill) {
        if (!ctx.is_fullscreen and pill_x > min_pill_left + nav_step * 2.0) {
            const nav_y = inner_top + (inner_h - nav_size) * 0.5;
            const back_r = skia.Rect.xywh(pill_x - nav_step * 2.0 - 4.0, nav_y, nav_size, nav_size);
            const fwd_r = skia.Rect.xywh(pill_x - nav_step - 4.0, nav_y, nav_size, nav_size);
            if (uic.titlebarIconButton("tb_nav_prev", .arrow_left, back_r, bar_rect, false)) {
                state.cyclePaneBuffer(state.activePaneIndex(), -1);
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
            if (uic.titlebarIconButton("tb_nav_next", .arrow_right, fwd_r, bar_rect, false)) {
                state.cyclePaneBuffer(state.activePaneIndex(), 1);
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
        }

        if (uic.searchPill(
            "titlebar_command_palette_pill",
            label_str,
            state.doc.show_command_palette,
            pill_rect,
            bar_rect,
        )) {
            state.doc.show_command_palette = !state.doc.show_command_palette;
            if (state.doc.show_command_palette) {
                state.setPaletteQuery("");
                uic.focusScoped(&.{"vscode_workbench"}, "##palette_input");
            } else {
                uic.focused_id = state.activeEditorWidgetId();
            }
        } else if (uic.rightClicked(pill_rect)) {
            state.openContextMenu(.titlebar_pill, state.activePaneIndex(), active_opt, false);
        }
    }

    if (!ctx.is_fullscreen) {
        const btn_size: f32 = if (is_touch) 28.0 else 22.0;
        const btn_step: f32 = if (is_touch) 30.0 else 24.0;
        const toggle_y = inner_top + (inner_h - btn_size) * 0.5;
        const toggle_count: f32 = if (is_touch) 4.0 else 3.0;
        const x0 = right_edge - toggle_count * btn_step + 2.0;
        if (!show_pill or pill_rect.right + 10.0 < x0) {
            var cur_x = x0;
            if (is_touch) {
                const r_kb = skia.Rect.xywh(cur_x, toggle_y, btn_size, btn_size);
                if (uic.titlebarIconButton("tb_toggle_kb", .keyboard, r_kb, bar_rect, ctx.soft_keyboard_visible)) {
                    ctx.triggerWindowAction(PlatformContext.ActionToggleSoftKeyboard, 0, 0);
                    if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
                }
                cur_x += btn_step;
            }
            const r_left = skia.Rect.xywh(cur_x, toggle_y, btn_size, btn_size);
            const r_bot = skia.Rect.xywh(cur_x + btn_step, toggle_y, btn_size, btn_size);
            const r_right = skia.Rect.xywh(cur_x + btn_step * 2.0, toggle_y, btn_size, btn_size);
            if (uic.titlebarIconButton("tb_toggle_sidebar", .layout_sidebar_left, r_left, bar_rect, state.doc.show_sidebar)) {
                state.doc.show_sidebar = !state.doc.show_sidebar;
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
            if (uic.titlebarIconButton("tb_toggle_panel", .layout_panel_bottom, r_bot, bar_rect, state.doc.show_bottom_panel)) {
                state.doc.show_bottom_panel = !state.doc.show_bottom_panel;
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
            if (uic.titlebarIconButton("tb_toggle_agent", .layout_sidebar_right, r_right, bar_rect, state.doc.show_agent_panel)) {
                state.doc.show_agent_panel = !state.doc.show_agent_panel;
                state.doc.right_panel_active = state.doc.show_agent_panel;
                uic.focused_id = state.activeEditorWidgetId();
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
        }
    }

    return bar_rect;
}
