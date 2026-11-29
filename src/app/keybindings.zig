//! VS Code-Compatible Keybinding System (`keybindings.zig`).
//!
//! Provides:
//!   - Parsing and formatting of VS Code key combinations and chord sequences (`KeyChord`).
//!   - VS Code command string identifier mapping (`workbench.action.tasks.build`, `workbench.action.showCommands`, etc.).
//!   - Evaluation of `when` context clauses (`!terminalFocus`, `editorTextFocus`, `!findWidgetVisible`).
//!   - User keybinding customization via JSON (`~/.lightning/keybindings.json` and `.vscode/keybindings.json`).
//!   - Stateful two-step chord dispatching (`Cmd+K Cmd+S`) with user-facing status strip notices.

const std = @import("std");
const ui = @import("ui");
const platform = @import("platform");
const state_mod = @import("state.zig");
const commands_mod = @import("commands.zig");

const EditorState = state_mod.EditorState;
const CommandId = commands_mod.CommandId;
const KeyChord = ui.KeyChord;
const KeyCode = platform.KeyCode;

pub const WhenClause = enum {
    always,
    editor_text_focus,
    not_terminal_focus,
    terminal_focus,
    not_find_bar_visible,
    find_bar_visible,

    pub fn parse(str: []const u8) WhenClause {
        const s = std.mem.trim(u8, str, " \t\r\n");
        if (s.len == 0) return .always;
        if (std.ascii.eqlIgnoreCase(s, "editortextfocus")) return .editor_text_focus;
        if (std.ascii.eqlIgnoreCase(s, "!terminalfocus") or std.ascii.eqlIgnoreCase(s, "!terminalfocused")) return .not_terminal_focus;
        if (std.ascii.eqlIgnoreCase(s, "terminalfocus") or std.ascii.eqlIgnoreCase(s, "terminalfocused")) return .terminal_focus;
        if (std.ascii.eqlIgnoreCase(s, "!findwidgetvisible") or std.ascii.eqlIgnoreCase(s, "!findbarvisible")) return .not_find_bar_visible;
        if (std.ascii.eqlIgnoreCase(s, "findwidgetvisible") or std.ascii.eqlIgnoreCase(s, "findbarvisible")) return .find_bar_visible;
        return .always;
    }

    pub fn label(self: WhenClause) []const u8 {
        return switch (self) {
            .always => "",
            .editor_text_focus => "editorTextFocus",
            .not_terminal_focus => "!terminalFocus",
            .terminal_focus => "terminalFocus",
            .not_find_bar_visible => "!findWidgetVisible",
            .find_bar_visible => "findWidgetVisible",
        };
    }

    pub fn matches(self: WhenClause, state: *const EditorState) bool {
        return switch (self) {
            .always => true,
            .editor_text_focus => !state.isTerminalFocused(),
            .not_terminal_focus => !state.isTerminalFocused(),
            .terminal_focus => state.isTerminalFocused(),
            .not_find_bar_visible => !state.doc.show_find_bar,
            .find_bar_visible => state.doc.show_find_bar,
        };
    }
};

pub const Keybinding = ui.KeybindingEntry(CommandId, WhenClause);

/// Maps `id` to the canonical VS Code dotted command string.
pub fn commandToVSCodeId(id: CommandId) []const u8 {
    return switch (id) {
        .run_build_task => "workbench.action.tasks.build",
        .run_task => "workbench.action.tasks.runTask",
        .command_palette => "workbench.action.showCommands",
        .quick_open => "workbench.action.quickOpen",
        .save_file => "workbench.action.files.save",
        .save_file_as => "workbench.action.files.saveAs",
        .save_all_files => "workbench.action.files.saveAll",
        .revert_file => "workbench.action.files.revert",
        .close_active_tab => "workbench.action.closeActiveEditor",
        .close_active_split => "workbench.action.closeActiveSplit",
        .split_right => "workbench.action.splitEditorRight",
        .split_down => "workbench.action.splitEditorDown",
        .move_tab_next_split => "workbench.action.moveEditorToNextGroup",
        .focus_group_1 => "workbench.action.focusFirstEditorGroup",
        .focus_group_2 => "workbench.action.focusSecondEditorGroup",
        .toggle_sidebar => "workbench.action.toggleSidebarVisibility",
        .toggle_terminal_panel => "workbench.action.terminal.toggleTerminal",
        .new_terminal_buffer => "workbench.action.terminal.new",
        .new_terminal_side => "workbench.action.terminal.newSide",
        .toggle_output_panel => "workbench.action.output.toggleOutput",
        .toggle_waveform_panel => "workbench.action.toggleWaveform",
        .toggle_minimap => "workbench.action.toggleMinimap",
        .toggle_word_wrap => "workbench.action.toggleWordWrap",
        .toggle_dirty_overlay => "workbench.action.toggleDirtyOverlay",
        .find_in_file => "actions.find",
        .find_in_workspace => "workbench.action.findInFiles",
        .goto_symbol_mode => "workbench.action.gotoSymbol",
        .goto_line_mode => "workbench.action.gotoLine",
        .goto_definition => "editor.action.revealDefinition",
        .goto_definition_side => "editor.action.revealDefinitionAside",
        .goto_bracket => "editor.action.jumpToBracket",
        .navigate_back => "workbench.action.navigateBack",
        .open_scratch_buffer => "workbench.action.openScratchBuffer",
        .open_workspace_folder => "workbench.action.openWorkspace",
        .open_workspace_in_new_window => "workbench.action.files.openFolderInNewWindow",
        .new_window => "workbench.action.newWindow",
        .close_window => "workbench.action.closeWindow",
        .refresh_workspace => "workbench.action.reloadWindow",
        .open_keybindings => "workbench.action.openGlobalKeybindings",
        .open_keybindings_json => "workbench.action.openGlobalKeybindingsFile",
        .open_user_plugins_folder => "workbench.action.plugins.openFolder",
        .reload_all_plugins => "workbench.action.plugins.reloadAll",
        .debug_open_panel => "workbench.view.debug",
        .debug_toggle_console => "workbench.debug.action.toggleRepl",
        .debug_start_continue => "workbench.action.debug.start",
        .debug_step_over => "workbench.action.debug.stepOver",
        .debug_step_into => "workbench.action.debug.stepInto",
        .debug_step_out => "workbench.action.debug.stepOut",
        .debug_restart => "workbench.action.debug.restart",
        .debug_stop => "workbench.action.debug.stop",
        .debug_toggle_breakpoint => "editor.debug.action.toggleBreakpoint",
        .debug_reset_halt => "debug.resetHalt",
        .debug_flash_firmware => "debug.flashFirmware",
        .debug_preview_demo_local => "debug.previewDemoLocal",
        .debug_preview_demo_embedded => "debug.previewDemoEmbedded",
        .supercomplete_toggle => "supercomplete.toggle",
        .supercomplete_trigger => "supercomplete.trigger",
        .supercomplete_restart => "supercomplete.restart",
        .agy_toggle_panel => "agent.togglePanel",
        .agy_focus_prompt => "agent.focusPrompt",
        .agy_send_selection_or_file => "agent.sendSelection",
        .agy_fix_diagnostics => "agent.fixDiagnostics",
        .agy_interrupt_turn => "agent.interrupt",
        .agy_reset_conversation => "agent.reset",
        .agy_load_conversation => "agent.loadConversation",
        .agy_cycle_mode => "agent.cycleMode",
        .agy_cycle_effort => "agent.cycleEffort",
        .agy_handoff_tui => "agent.handoffTerminal",
        .agy_preview_demo_transcript => "agent.previewDemoTranscript",
        .agy_preview_demo_question => "agent.previewDemoQuestion",
        .agent_switch_provider => "agent.switchProvider",
        .new_agent_buffer => "agent.newBuffer",
        .new_agent_side => "agent.newSide",
        .new_codex_agent_buffer => "agent.newCodexBuffer",
        .new_codex_agent_side => "agent.newCodexSide",
        .open_markdown_preview => "markdown.showPreview",
        .open_markdown_preview_side => "markdown.showPreviewToSide",
        .create_bound_markdown_preview => "markdown.showBoundPreview",
        .create_bound_markdown_preview_side => "markdown.showBoundPreviewToSide",
        .open_waveform_preview => "waveform.openPreview",
        .open_waveform_preview_side => "waveform.openPreviewToSide",
        .open_pdf_preview => "pdf.openPreview",
        .open_pdf_preview_side => "pdf.openPreviewToSide",
        .open_git_diff_preview => "git.openDiff",
        .open_git_diff_preview_side => "git.openDiffToSide",
        .open_vcs_graph_preview => "vcs.openGraph",
        .open_vcs_graph_preview_side => "vcs.openGraphToSide",
        .open_app_preview => "app.openPreview",
        .open_app_preview_side => "app.openPreviewToSide",
        .select_app_preview_dylib => "app.selectPreviewDylib",
        .reload_app_preview => "app.reloadPreview",
        .reinitialize_app_preview => "app.reinitializePreview",
    };
}

/// Resolves a VS Code command identifier or friendly alias to a `CommandId`.
pub fn vsCodeIdToCommand(str: []const u8) ?CommandId {
    const s = std.mem.trim(u8, str, " \t\r\n");
    if (s.len == 0) return null;

    // Check exact matches against commandToVSCodeId
    inline for (std.enums.values(CommandId)) |cid| {
        if (std.ascii.eqlIgnoreCase(s, commandToVSCodeId(cid))) {
            return cid;
        }
    }

    // Common VS Code aliases
    if (std.ascii.eqlIgnoreCase(s, "tasks.build") or std.ascii.eqlIgnoreCase(s, "build") or std.ascii.eqlIgnoreCase(s, "run_build_task")) {
        return .run_build_task;
    }
    if (std.ascii.eqlIgnoreCase(s, "tasks.runtask") or std.ascii.eqlIgnoreCase(s, "tasks.run") or std.ascii.eqlIgnoreCase(s, "run_task")) {
        return .run_task;
    }
    if (std.ascii.eqlIgnoreCase(s, "showcommands") or std.ascii.eqlIgnoreCase(s, "command_palette")) {
        return .command_palette;
    }
    if (std.ascii.eqlIgnoreCase(s, "quickopen") or std.ascii.eqlIgnoreCase(s, "quick_open")) {
        return .quick_open;
    }
    if (std.ascii.eqlIgnoreCase(s, "files.save") or std.ascii.eqlIgnoreCase(s, "save") or std.ascii.eqlIgnoreCase(s, "save_file")) {
        return .save_file;
    }
    if (std.ascii.eqlIgnoreCase(s, "files.saveas") or std.ascii.eqlIgnoreCase(s, "save_as")) {
        return .save_file_as;
    }
    if (std.ascii.eqlIgnoreCase(s, "find") or std.ascii.eqlIgnoreCase(s, "find_in_file")) {
        return .find_in_file;
    }
    if (std.ascii.eqlIgnoreCase(s, "findinworkspace") or std.ascii.eqlIgnoreCase(s, "find_in_workspace")) {
        return .find_in_workspace;
    }
    if (std.ascii.eqlIgnoreCase(s, "keybindings") or std.ascii.eqlIgnoreCase(s, "open_keybindings")) {
        return .open_keybindings;
    }
    if (std.ascii.eqlIgnoreCase(s, "keybindings.json") or std.ascii.eqlIgnoreCase(s, "open_keybindings_json")) {
        return .open_keybindings_json;
    }
    if (std.ascii.eqlIgnoreCase(s, "newwindow") or std.ascii.eqlIgnoreCase(s, "new_window")) {
        return .new_window;
    }
    if (std.ascii.eqlIgnoreCase(s, "openfolderinnewwindow") or std.ascii.eqlIgnoreCase(s, "open_workspace_in_new_window")) {
        return .open_workspace_in_new_window;
    }
    if (std.ascii.eqlIgnoreCase(s, "closewindow") or std.ascii.eqlIgnoreCase(s, "close_window")) {
        return .close_window;
    }

    // Check enum tag names
    inline for (std.enums.values(CommandId)) |cid| {
        if (std.ascii.eqlIgnoreCase(s, @tagName(cid))) {
            return cid;
        }
    }

    return null;
}

pub const KeybindingManager = struct {
    table: ui.KeybindingTable(CommandId, WhenClause) = .{},

    /// Populates default keybindings from `commands_mod.COMMANDS` as the single source of truth.
    pub fn initDefaults(self: *KeybindingManager, alloc: std.mem.Allocator) !void {
        self.table.clear();
        for (commands_mod.COMMANDS) |cmd| {
            const chord: KeyChord = if (cmd.chord) |ch|
                ch
            else if (cmd.shortcut) |sc|
                KeyChord.single(sc)
            else
                continue;
            try self.table.addDefault(alloc, .{
                .command_id = cmd.id,
                .chord = chord,
                .when = cmd.when,
            });
        }
    }

    pub fn deinit(self: *KeybindingManager, alloc: std.mem.Allocator) void {
        self.table.deinit(alloc);
    }

    pub fn hasBindings(self: *const KeybindingManager) bool {
        return self.table.hasBindings();
    }

    /// Loads custom keybindings from a VS Code-formatted JSON/JSONC array string.
    pub fn loadFromJson(self: *KeybindingManager, alloc: std.mem.Allocator, json_text: []const u8) usize {
        return self.table.loadFromJsonc(alloc, json_text, vsCodeIdToCommand, WhenClause.parse);
    }

    /// Adds or updates a keybinding entry. Custom keybindings take precedence over defaults.
    pub fn addOrOverride(self: *KeybindingManager, alloc: std.mem.Allocator, kb: Keybinding) !void {
        try self.table.addOrOverride(alloc, kb);
    }

    pub fn resolveUserKeybindingsPathFromRootZ(root: []const u8, flat_in_root: bool, out_buf: *[400]u8) ?[:0]const u8 {
        const clean_root = std.mem.trimEnd(u8, root, "/\\");
        if (clean_root.len == 0) return null;
        const rel = if (flat_in_root) "keybindings.json" else ".lightning/keybindings.json";
        if (std.fmt.bufPrint(out_buf[0 .. out_buf.len - 1], "{s}/{s}", .{ clean_root, rel })) |p| {
            out_buf[p.len] = 0;
            return out_buf[0..p.len :0];
        } else |_| {}
        return null;
    }

    pub fn resolveUserKeybindingsPathZ(out_buf: *[400]u8) ?[:0]const u8 {
        if (comptime (platform.is_ios or platform.is_android or platform.is_wasm)) {
            return resolveUserKeybindingsPathFromRootZ(platform.bundle.getDocumentsRoot(), true, out_buf);
        }
        if (platform.fs_util.getenv("HOME")) |home_z| {
            const home = std.mem.span(home_z);
            return resolveUserKeybindingsPathFromRootZ(home, false, out_buf);
        }
        return null;
    }

    /// Attempts to load custom keybindings from `.vscode/keybindings.json` in the workspace root,
    /// or from `<Documents>/keybindings.json` on mobile / `~/.lightning/keybindings.json` on desktop.
    pub fn loadFromDisk(self: *KeybindingManager, alloc: std.mem.Allocator, workspace_root: []const u8) void {
        var path_buf: [400]u8 = undefined;

        if (workspace_root.len > 0) {
            if (std.fmt.bufPrint(&path_buf, "{s}/.vscode/keybindings.json\x00", .{workspace_root})) |p| {
                const p_z: [*:0]const u8 = @ptrCast(p.ptr);
                _ = self.table.loadFromFileZ(alloc, p_z, vsCodeIdToCommand, WhenClause.parse);
            } else |_| {}
        }

        if (resolveUserKeybindingsPathZ(&path_buf)) |p| {
            _ = self.table.loadFromFileZ(alloc, p.ptr, vsCodeIdToCommand, WhenClause.parse);
        }
    }

    /// Formats the current keybinding table as a JSON document matching VS Code `keybindings.json`.
    pub fn exportToJson(self: *const KeybindingManager, alloc: std.mem.Allocator) ![]u8 {
        return self.table.exportToJson(alloc, commandToVSCodeId, WhenClause.label);
    }

    /// Finds the active keybinding for a given command.
    pub fn findBindingForCommand(self: *const KeybindingManager, cmd: CommandId) ?Keybinding {
        return self.table.findBindingForCommand(cmd);
    }

    /// Formats the active canonical shortcut for a command into `buf`.
    pub fn formatShortcutForCommand(self: *const KeybindingManager, cmd: CommandId, buf: []u8) ?[]const u8 {
        return self.table.formatShortcutForCommand(cmd, buf);
    }

    /// Formats the active platform-localized shortcut (`Cmd` on macOS, `Ctrl` elsewhere) for a command into `buf`.
    pub fn formatPlatformShortcutForCommand(self: *const KeybindingManager, cmd: CommandId, buf: []u8) ?[]const u8 {
        return self.table.formatPlatformShortcutForCommand(cmd, buf);
    }

    fn evalEntryWhen(state: *EditorState, entry: Keybinding) bool {
        return entry.when.matches(state);
    }

    /// Dispatches active key events against registered keybindings and pending two-step chords.
    pub fn dispatch(self: *KeybindingManager, state: *EditorState, active_bottom_tab: ?*u8) bool {
        switch (self.table.pollDispatch(&state.ui_ctx, state.isTerminalFocused(), state, evalEntryWhen)) {
            .none => return false,
            .chord_cancelled => {
                state.setStatusNotice("Chord cancelled.");
                return true;
            },
            .pending_chord => |sc| {
                var sc_buf: [32]u8 = undefined;
                const sc_str = sc.formatPlatform(&sc_buf);
                var notice_buf: [96]u8 = undefined;
                const notice_msg = std.fmt.bufPrint(&notice_buf, "({s}) was pressed. Waiting for second key of chord...", .{sc_str}) catch "Waiting for second key of chord...";
                state.setStatusNotice(notice_msg);
                return true;
            },
            .command => |cmd_id| {
                commands_mod.execute(state, cmd_id, false, active_bottom_tab);
                return true;
            },
        }
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "keybindings: initDefaults, commandToVSCodeId, and loadFromJson" {
    var mgr = KeybindingManager{};
    try mgr.initDefaults(std.testing.allocator);
    defer mgr.deinit(std.testing.allocator);

    // Verify build task is registered by default with Shift+Cmd+B
    const build_kb = mgr.findBindingForCommand(.run_build_task).?;
    try std.testing.expectEqual(KeyCode.key_b, build_kb.chord.first.key);
    try std.testing.expect(build_kb.chord.first.cmd);
    try std.testing.expect(build_kb.chord.first.shift);

    var disp_buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("Shift+Cmd+B", build_kb.formatDisplay(&disp_buf));
    try std.testing.expectEqualStrings("workbench.action.tasks.build", commandToVSCodeId(.run_build_task));

    // Custom user keybinding override via JSON
    const user_json =
        \\[
        \\  {
        \\    "key": "cmd+b",
        \\    "command": "workbench.action.tasks.build"
        \\  },
        \\  {
        \\    "key": "cmd+w",
        \\    "command": "-workbench.action.closeActiveEditor"
        \\  }
        \\]
    ;
    const loaded = mgr.loadFromJson(std.testing.allocator, user_json);
    try std.testing.expectEqual(@as(usize, 2), loaded);

    // Overridden build command now formats as "Cmd+B"
    const custom_build = mgr.findBindingForCommand(.run_build_task).?;
    try std.testing.expectEqualStrings("Cmd+B", custom_build.formatDisplay(&disp_buf));

    // Close active editor is now unbound
    const unbound_w = mgr.findBindingForCommand(.close_active_tab);
    try std.testing.expect(unbound_w == null);

    // Export to JSON roundtrip
    const exported_json = try mgr.exportToJson(std.testing.allocator);
    defer std.testing.allocator.free(exported_json);
    try std.testing.expect(std.mem.indexOf(u8, exported_json, "workbench.action.tasks.build") != null);
}

test "keybindings: resolveUserKeybindingsPathFromRootZ resolves flat mobile Documents vs desktop .lightning" {
    var path_buf: [400]u8 = undefined;
    const mobile_path = KeybindingManager.resolveUserKeybindingsPathFromRootZ("/var/mobile/Containers/Data/Application/1234/Documents/", true, &path_buf).?;
    try std.testing.expectEqualStrings("/var/mobile/Containers/Data/Application/1234/Documents/keybindings.json", mobile_path);
    try std.testing.expect(std.mem.indexOf(u8, mobile_path, "/.") == null);

    const desktop_path = KeybindingManager.resolveUserKeybindingsPathFromRootZ("/Users/testuser/", false, &path_buf).?;
    try std.testing.expectEqualStrings("/Users/testuser/.lightning/keybindings.json", desktop_path);
}
