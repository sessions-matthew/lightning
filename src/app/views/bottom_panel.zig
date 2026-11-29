//! Workbench Bottom Panel (`Cmd+J`): Integrated VTerm Terminal, Problems/Diagnostics list,
//! multi-channel Output Console, and active plugin Debug Console (`Shift+Cmd+Y`).

const std = @import("std");
const builtin = @import("builtin");
const skia = @import("skia");
const ui = @import("ui");
const state_mod = @import("../state.zig");
const EditorState = state_mod.EditorState;
const DiagnosticItem = state_mod.DiagnosticItem;

pub fn buildBottomPanel(
    state: *EditorState,
    file_idx: usize,
    height: f32,
    active_tab: *u8,
    diags: []const DiagnosticItem,
) void {
    const uic = &state.ui_ctx;
    const wfs = state.workspaceFiles();
    const active_file_name = if (wfs.len > 0) wfs[file_idx % wfs.len].name else "*scratch*";
    const active_buf = if (wfs.len > 0) blk: {
        const clamped = file_idx % wfs.len;
        state.ensureFileLoaded(clamped);
        break :blk &state.buffers[clamped];
    } else &state.scratch_buf;

    const has_debug_console = uic.latch(bool, state.plugins.hasBottomPanelPlugin());
    const latched_dbg_active = uic.latch(bool, state.plugins.debug_active);
    if (!has_debug_console and active_tab.* == 3) {
        active_tab.* = 0;
    }
    const latched_tab = uic.latch(u8, active_tab.*);

    var panel = uic.column(.{
        .h = .pixels(height),
        .gap = 0,
        .bg_color = uic.theme.bg_panel,
    });
    defer panel.end();

    uic.divider();

    {
        var header = uic.row(.{
            .h = .pixels(28),
            .padding = ui.Padding.xy(12, 2),
            .gap = 12,
        });
        defer header.end();

        if (uic.panelTabWithBadge("Problems##prob_tab", latched_tab == 1, diags.len)) active_tab.* = 1;
        if (uic.panelTab("Output##output_tab", latched_tab == 2)) active_tab.* = 2;
        if (uic.panelTab("Terminal##term_tab", latched_tab == 0)) {
            active_tab.* = 0;
            uic.focused_id = ui.id("workbench_vterm");
        }
        if (has_debug_console) {
            const dbg_label = if (latched_dbg_active) "Debug Console ●##debug_console_tab" else "Debug Console##debug_console_tab";
            if (uic.panelTab(dbg_label, latched_tab == 3)) {
                active_tab.* = 3;
                state.plugins.requestBottomPanelInputFocus(state);
            }
        }

        if (latched_tab == 0) {
            const is_wasm_sh = uic.latch(bool, state.vterm.wasm_shell_active);
            const is_wasm_busy = uic.latch(bool, state.vterm.wasm_shell_active and state.vterm.wasm_shell.isBusy());
            const latched_ctrl_armed = uic.latch(bool, state.vterm.ctrl_armed);
            const is_mobile = comptime (builtin.os.tag == .ios or (builtin.os.tag == .linux and builtin.abi == .android));
            // `zsh` (~28px), `wasm-sh` (~56px), or `● wasm-sh` (~70px) + 4 x 20px buttons + optional mobile Ctrl chip
            uic.fillSpacer((if (is_wasm_busy) @as(f32, 180.0) else if (is_wasm_sh) @as(f32, 168.0) else @as(f32, 140.0)) + (if (is_mobile) @as(f32, 50.0) else @as(f32, 0.0)));
            uic.monoLabel(
                if (is_wasm_busy) "● wasm-sh" else if (is_wasm_sh) "wasm-sh" else "zsh",
                if (is_wasm_busy) skia.Color.rgb(251, 191, 36) else uic.theme.text_muted,
            );
            if (comptime is_mobile) {
                if (uic.chip("Ctrl##bp_ctrl_btn", .{
                    .h = 20.0,
                    .mono = true,
                    .bordered = true,
                    .active = latched_ctrl_armed,
                    .pad_x = 7.0,
                })) {
                    state.vterm.ctrl_armed = !state.vterm.ctrl_armed;
                    uic.focused_id = ui.id("workbench_vterm");
                    if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
                }
            }
            if (uic.toolbarIconBtn("##term_new_btn", .plus, 20.0, 20.0, true, null)) {
                state.createTerminalBuffer(false);
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
            if (uic.toolbarIconBtn("##term_split_btn", .split_horizontal, 20.0, 20.0, true, null)) {
                state.createTerminalBuffer(true);
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
            if (uic.toolbarIconBtn("##term_clear_btn", .trash, 20.0, 20.0, true, null)) {
                state.vterm.clearScreen();
                if (state.vterm.wasm_shell_active and !state.vterm.wasm_shell.isBusy()) {
                    state.vterm.wasm_shell.writePrompt(&state.vterm);
                }
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
            if (uic.toolbarIconBtn("##bp_close_btn", .close, 20.0, 20.0, true, null)) {
                state.doc.show_bottom_panel = false;
                uic.focused_id = state.activeEditorWidgetId();
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
        } else if (latched_tab == 3 and has_debug_console) {
            state.plugins.renderActiveBottomPanelHeader(state);
            if (uic.toolbarIconBtn("##bp_close_btn", .close, 20.0, 20.0, true, null)) {
                state.doc.show_bottom_panel = false;
                uic.focused_id = state.activeEditorWidgetId();
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
        } else {
            uic.fillSpacer(24.0);
            if (uic.toolbarIconBtn("##bp_close_btn", .close, 20.0, 20.0, true, null)) {
                state.doc.show_bottom_panel = false;
                uic.focused_id = state.activeEditorWidgetId();
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
        }
    }

    uic.divider();

    const body_h = @max(40.0, height - 30.0);
    if (latched_tab == 0) {
        const term_top = panel.rect.top + 30.0;
        const term_rect = skia.Rect.xywh(panel.rect.left, term_top, panel.rect.right - panel.rect.left, body_h);
        _ = uic.vterm("workbench_vterm", 0, 0, &state.vterm, state.font_mono);
        if (uic.rightClicked(term_rect)) {
            state.openContextMenu(.terminal, state.activePaneIndex(), null, true);
        }
    } else if (latched_tab == 1) {
        var prob_scroll = uic.scrollPanel("bottom_problems_scroll", .{
            .padding = ui.Padding.xy(14, 6),
            .gap = 3,
        });
        defer prob_scroll.end();

        if (diags.len == 0) {
            uic.label("No problems detected.", null);
        } else {
            const vr = uic.computeVirtualRange(diags.len, 25.0, 2);
            if (vr.top_spacer_h > 0) uic.spacer(vr.top_spacer_h);
            for (diags[vr.first..vr.end], vr.first..) |d, didx| {
                var d_id = uic.scopedId(didx);
                defer d_id.end();

                const icon_str = switch (d.severity) {
                    .err => "E",
                    .warn => "W",
                    .info => "i",
                };
                const icon_col = switch (d.severity) {
                    .err => skia.Color.rgb(248, 81, 73),
                    .warn => skia.Color.rgb(245, 158, 11),
                    .info => skia.Color.rgb(56, 189, 248),
                };
                const label_str = uic.fmt("{s}:{d}  {s}", .{ active_file_name, d.line, d.message });
                const p_res = uic.listItemEx(.{
                    .label = label_str,
                    .icon_text = icon_str,
                    .icon_color = icon_col,
                    .height = 22.0,
                    .mono_label = true,
                });
                if (p_res.clicked) {
                    active_buf.jumpToLine(d.line);
                    state.doc.cursor_line = @intCast(d.line);
                    uic.focused_id = state.activeEditorWidgetId();
                } else if (p_res.right_clicked) {
                    state.context_menu_line = d.line;
                    state.context_menu_label.set(d.message);
                    state.openContextMenu(.problem_item, state.activePaneIndex(), file_idx, false);
                }
            }
            if (vr.bottom_spacer_h > 0) uic.spacer(vr.bottom_spacer_h);
        }
    } else if (latched_tab == 3 and has_debug_console) {
        state.plugins.renderActiveBottomPanel(state, body_h);
    } else {
        // Output Console: Channel filtering, live task execution status, copy/clear controls, and monospace log stream
        const filter_slice = state.output_channel_filter.slice();
        const is_all = (filter_slice.len == 0 or std.ascii.eqlIgnoreCase(filter_slice, "ALL"));
        const is_tasks = std.ascii.eqlIgnoreCase(filter_slice, "Tasks");
        const is_git = std.ascii.eqlIgnoreCase(filter_slice, "Git");
        const is_editor = std.ascii.eqlIgnoreCase(filter_slice, "Editor");
        const is_notice = std.ascii.eqlIgnoreCase(filter_slice, "Notice");

        {
            var out_header = uic.row(.{
                .h = .pixels(26),
                .padding = ui.Padding.xy(12, 2),
                .gap = 6,
            });
            defer out_header.end();

            uic.label("Channel:", uic.theme.text_muted);

            if (uic.chip("ALL##out_ch_all", .{ .active = is_all, .h = 20 })) {
                state.output_channel_filter.set("ALL");
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
            if (uic.chip("Tasks##out_ch_tasks", .{ .active = is_tasks, .h = 20 })) {
                state.output_channel_filter.set("Tasks");
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
            if (uic.chip("Git##out_ch_git", .{ .active = is_git, .h = 20 })) {
                state.output_channel_filter.set("Git");
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
            if (uic.chip("Editor##out_ch_editor", .{ .active = is_editor, .h = 20 })) {
                state.output_channel_filter.set("Editor");
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
            if (uic.chip("Notice##out_ch_notice", .{ .active = is_notice, .h = 20 })) {
                state.output_channel_filter.set("Notice");
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }

            if (state.task_runner.is_running) {
                const cmd_txt = state.task_runner.command_line.slice();
                const run_label = if (cmd_txt.len > 24)
                    uic.fmt("● Running: {s}...##run_task_lbl", .{cmd_txt[0..24]})
                else
                    uic.fmt("● Running: {s}##run_task_lbl", .{cmd_txt});
                uic.label(run_label, skia.Color.rgb(251, 191, 36));

                if (uic.btn("Stop Task##stop_task_btn", .{ .w = .pixels(76), .h = 20 })) {
                    state.task_runner.terminate();
                    state.appendOutput("Tasks", "[Tasks] Stopped by user.");
                    if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
                }
            }

            if (uic.btn("Copy Output##copy_out_btn", .{ .w = .pixels(86), .h = 20 })) {
                if (uic.platform_ctx) |pctx| {
                    var copy_buf = std.ArrayListUnmanaged(u8).empty;
                    defer copy_buf.deinit(uic.arena);
                    for (0..state.output_line_count) |i| {
                        const line = &state.output_lines[i];
                        if (is_all or std.ascii.eqlIgnoreCase(line.channel.slice(), filter_slice)) {
                            copy_buf.appendSlice(uic.arena, "[") catch break;
                            copy_buf.appendSlice(uic.arena, line.channel.slice()) catch break;
                            copy_buf.appendSlice(uic.arena, "] ") catch break;
                            copy_buf.appendSlice(uic.arena, line.text.slice()) catch break;
                            copy_buf.append(uic.arena, '\n') catch break;
                        }
                    }
                    if (copy_buf.items.len > 0) {
                        _ = pctx.setClipboardText(copy_buf.items);
                        state.setStatusNotice("Output copied to clipboard.");
                    }
                }
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }

            if (uic.btn("Clear Output##clear_out_btn", .{ .w = .pixels(86), .h = 20 })) {
                state.clearOutput();
                if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
            }
        }

        const scroll_state: *ui.ScrollState = if (uic.platform_ctx != null)
            uic.useState(ui.ScrollState, "bottom_output_scroll", .{})
        else
            &uic.fallback_scroll_state;

        if (state.output_scroll_to_bottom) {
            state.output_scroll_to_bottom = false;
            scroll_state.scroll_y = @max(0.0, scroll_state.content_height - scroll_state.viewport_height);
        }

        var out_scroll = uic.scrollPanel("bottom_output_scroll", .{
            .padding = ui.Padding.xy(14, 4),
            .gap = 2,
            .allow_h_scroll = true,
        });
        defer out_scroll.end();

        var matching_indices = std.ArrayListUnmanaged(usize).empty;
        for (0..state.output_line_count) |i| {
            const line = &state.output_lines[i];
            if (is_all or std.ascii.eqlIgnoreCase(line.channel.slice(), filter_slice)) {
                matching_indices.append(uic.arena, i) catch break;
            }
        }

        if (matching_indices.items.len == 0) {
            uic.label("No output logged yet.", uic.theme.text_muted);
        } else {
            const vr = uic.computeVirtualRange(matching_indices.items.len, 22.0, 3);
            if (vr.top_spacer_h > 0) uic.spacer(vr.top_spacer_h);
            for (vr.first..vr.end) |m_idx| {
                var row_scope = uic.scopedId(m_idx);
                defer row_scope.end();

                const line_idx = matching_indices.items[m_idx];
                const line = &state.output_lines[line_idx];
                const ch = if (line.channel.len > 0) line.channel.slice() else "Editor";
                const text_slice = line.text.slice();

                const badge_col: u32 = if (std.ascii.eqlIgnoreCase(ch, "Tasks"))
                    skia.Color.rgb(56, 189, 248) // cyan
                else if (std.ascii.eqlIgnoreCase(ch, "Git"))
                    skia.Color.rgb(192, 132, 252) // purple
                else if (std.ascii.eqlIgnoreCase(ch, "Notice"))
                    skia.Color.rgb(96, 165, 250) // blue
                else
                    skia.Color.rgb(156, 163, 175); // gray

                const text_col: ?u32 = if (std.mem.startsWith(u8, text_slice, "[Done]") or
                    std.mem.indexOf(u8, text_slice, "Finished") != null or
                    std.mem.indexOf(u8, text_slice, "successfully") != null)
                    skia.Color.rgb(74, 222, 128) // green
                else if (std.mem.startsWith(u8, text_slice, "[Failed]") or
                    std.mem.indexOf(u8, text_slice, "error:") != null or
                    std.mem.indexOf(u8, text_slice, "Error:") != null)
                    skia.Color.rgb(248, 113, 113) // red
                else if (std.mem.indexOf(u8, text_slice, "warning:") != null or
                    std.mem.indexOf(u8, text_slice, "Warning:") != null)
                    skia.Color.rgb(251, 191, 36) // amber
                else if (std.mem.startsWith(u8, text_slice, ">>>"))
                    skia.Color.rgb(125, 211, 252) // sky blue
                else
                    null;

                var line_row = uic.row(.{
                    .h = .pixels(20),
                    .gap = 8,
                });
                defer line_row.end();

                const badge_str = uic.fmt("[{s}]", .{ch});
                uic.monoLabel(badge_str, badge_col);
                uic.monoLabel(text_slice, text_col);
            }
            if (vr.bottom_spacer_h > 0) uic.spacer(vr.bottom_spacer_h);
        }
    }
}
