//! Editor application state, disk I/O, live symbol outline & diagnostics scanner,
//! and workspace files (`libeditor_app.dylib`).

const std = @import("std");
const skia = @import("skia");
const ui = @import("ui");
const platform = @import("platform");
const PlatformContext = platform.PlatformContext;
pub const agy_client = @import("agy_client.zig");
pub const supercomplete_mod = @import("supercomplete.zig");
pub const git_client = @import("git_client.zig");
pub const analysis = @import("analysis.zig");
pub const workspace_defaults = @import("workspace_defaults.zig");
pub const workspace_fs = @import("workspace_fs.zig");
pub const plugin_manager = @import("plugin_manager.zig");
pub const hot_reload_stash = @import("hot_reload_stash.zig");
pub const workspace_search = @import("workspace_search.zig");
pub const keybindings_mod = @import("keybindings.zig");
pub const tasks_mod = @import("tasks.zig");
pub const commands_mod = @import("commands.zig");
pub const goto_definition = @import("goto_definition.zig");

pub const STATE_VERSION: u64 = 0x2026_1022_B002;

const getcwd = workspace_fs.getcwd;
const getenv = workspace_fs.getenv;
pub const posix_dir = workspace_fs.posix_dir;

pub const MaxWorkspaceFiles: usize = 2048;
pub const MaxScannedWorkspaceFiles: usize = MaxWorkspaceFiles - 64;
pub const MaxWorkspaceFolders: usize = 512;
pub const MaxCollapsedFolders: usize = 512;
pub const GitFileStatus = git_client.GitFileStatus;
pub const GitCommitEntry = git_client.GitCommitEntry;

pub const MaxEditorPanes: usize = 6;
pub const MaxRightPanes: usize = 4;
pub const MaxTotalPanes: usize = MaxEditorPanes + MaxRightPanes;
pub const MaxSplitNodes: usize = 2 * MaxEditorPanes - 1;
pub const MaxTabsPerPane: usize = 8;
pub const MaxOpenBuffers: usize = 24;
pub const MaxTerminalBuffers: usize = 8;
pub const MaxAgentBuffers: usize = 8;
pub const MaxOutputLines: usize = 2048;

pub const OutputLine = struct {
    channel: platform.InlineString(24) = .{},
    text: platform.InlineString(256) = .{},
};

pub const JumpHistoryEntry = struct {
    path: platform.InlineString(256) = .{},
    line_1based: u32 = 1,
    col_1based: u32 = 1,
    pane_idx: u8 = 0,
};

pub const AgySlashSpec = struct {
    cmd: []const u8,
    args_hint: []const u8,
    description: []const u8,
};

pub const AGY_SLASH_COMMANDS = [_]AgySlashSpec{
    .{ .cmd = "/provider", .args_hint = "[agy|codex]", .description = "Switch or toggle agent provider (Antigravity / Codex)" },
    .{ .cmd = "/codex", .args_hint = "[prompt]", .description = "Switch to OpenAI Codex provider and optionally send prompt" },
    .{ .cmd = "/agy", .args_hint = "[prompt]", .description = "Switch to Antigravity provider and optionally send prompt" },
    .{ .cmd = "/explain", .args_hint = "[topic or @file]", .description = "Explain active selection, file, or symbol" },
    .{ .cmd = "/fix", .args_hint = "[details]", .description = "Fix diagnostics or errors in active file" },
    .{ .cmd = "/review", .args_hint = "[@file]", .description = "Review active code or file for bugs and edge cases" },
    .{ .cmd = "/plan", .args_hint = "[goal]", .description = "Switch to Planning mode and optionally send prompt" },
    .{ .cmd = "/fast", .args_hint = "[prompt]", .description = "Switch to Fast (accept-edits) mode" },
    .{ .cmd = "/auto", .args_hint = "[prompt]", .description = "Switch to Auto mode" },
    .{ .cmd = "/new", .args_hint = "", .description = "Start a new conversation" },
    .{ .cmd = "/clear", .args_hint = "", .description = "Clear current conversation" },
    .{ .cmd = "/history", .args_hint = "", .description = "Open conversation history picker" },
    .{ .cmd = "/handoff", .args_hint = "", .description = "Open conversation in interactive terminal (TUI)" },
    .{ .cmd = "/install", .args_hint = "[codex|agy|all]", .description = "Download upstream agent CLI binary on demand" },
};
pub const AGENT_SLASH_COMMANDS = AGY_SLASH_COMMANDS;

pub const PANE_EDITOR_IDS = [MaxTotalPanes][]const u8{
    "workbench_code_editor_0",
    "workbench_code_editor_1",
    "workbench_code_editor_2",
    "workbench_code_editor_3",
    "workbench_code_editor_4",
    "workbench_code_editor_5",
    "workbench_code_editor_6",
    "workbench_code_editor_7",
    "workbench_code_editor_8",
    "workbench_code_editor_9",
};

pub const PANE_TAB_SCROLL_IDS = [MaxTotalPanes][]const u8{
    "pane_tabs_scroll_0",
    "pane_tabs_scroll_1",
    "pane_tabs_scroll_2",
    "pane_tabs_scroll_3",
    "pane_tabs_scroll_4",
    "pane_tabs_scroll_5",
    "pane_tabs_scroll_6",
    "pane_tabs_scroll_7",
    "pane_tabs_scroll_8",
    "pane_tabs_scroll_9",
};

pub const SplitNode = ui.SplitNode;
pub const SplitDropZone = ui.DockDropZone;

/// Represents a single editor group / split pane holding an ordered list of open file tabs.
pub const EditorPaneGroup = ui.PaneTabGroup(MaxTabsPerPane);

/// Global structured editor preferences & workspace state (persisted across hot-reloads via JSON snapshot).
pub const EditorDocument = struct {
    show_sidebar: bool = false,
    active_sidebar_view: u8 = 0,
    show_bottom_panel: bool = false,
    bottom_panel_tab: u8 = 0, // 0 = Terminal, 1 = Problems, 2 = Output, 3 = Debug Console
    show_agent_panel: bool = false,
    agy_include_context: bool = true,
    default_agent_provider: agy_client.AgentProvider = .antigravity,
    supercomplete_enabled: bool = true,
    show_minimap: bool = true,
    show_dirty_overlay: bool = false,
    show_find_bar: bool = false,
    show_command_palette: bool = false,
    word_wrap_md_preview: bool = true,
    cursor_line: u32 = 1,
    cursor_col: u32 = 1,
    sidebar_width: f32 = 236.0,
    agent_panel_width: f32 = 340.0,
    bottom_panel_height: f32 = 185.0,
    sec_open_editors: bool = false,
    sec_files: bool = true,
    sec_outline: bool = true,
    outline_group_fn: bool = false,
    outline_group_types: bool = false,
    folder_default_expanded: bool = false,
    collapsed_folder_hashes: [MaxCollapsedFolders]u64 = @splat(0),
    collapsed_folder_count: u16 = 0,
    folder_src: bool = false,
    folder_src_app: bool = false,
    folder_src_app_views: bool = false,
    folder_src_ui: bool = false,
    folder_src_platform: bool = false,
    folder_src_platform_macos: bool = false,
    folder_src_skia: bool = false,
    folder_src_skia_c: bool = false,
    folder_examples: bool = false,
    sec_vc_staged: bool = true,
    sec_vc_changes: bool = true,
    sec_vc_commits: bool = true,
    vc_tree_mode: bool = true,
    vc_staged_src: bool = true,
    vc_changes_src: bool = true,
    vc_changes_app: bool = true,
    vc_changes_views: bool = true,
    vc_changes_ui: bool = true,
    vc_changes_platform: bool = true,
    commit_expanded: [git_client.MaxCommits]bool = @splat(false),
    md_preview_source_idx: u16 = 0,
    waveform_preview_source_idx: u16 = 0,
    pdf_preview_source_idx: u16 = 0,
    git_diff_source_idx: u16 = 0,
    git_diff_staged: bool = false,
    disabled_plugin_hashes: [plugin_manager.MaxPlugins]u64 = @splat(0),
    disabled_plugin_count: u8 = 0,
    workspace_root_buf: [256]u8 = @splat(0),
    workspace_root_len: u8 = 0,
    open_buffers: [MaxOpenBuffers]u16 = @splat(0),
    open_buffer_count: u8 = 0,
    split_tree: ui.SplitTree(MaxEditorPanes) = .{},
    panes: [MaxEditorPanes]EditorPaneGroup = @splat(.{}),
    right_panel_active: bool = false,
    right_split_tree: ui.SplitTree(MaxRightPanes) = .{},
    right_panes: [MaxRightPanes]EditorPaneGroup = @splat(.{}),
};

pub const SampleFile = workspace_defaults.SampleFile;
pub const WORKSPACE_FILES = workspace_defaults.WORKSPACE_FILES;

pub const DynamicFileStorage = struct {
    path_buf: [256:0]u8 = @splat(0),
    path_len: u16 = 0,
    folder: platform.InlineString(256) = .{},
    custom_name: platform.InlineString(64) = .{},
    name_offset: u16 = 0,
    seen_on_disk: bool = false,
    cached_disk_size: ?usize = null,
};

/// Pointer-free flattened tree row entry for O(1) memoized & virtualized File Browser rendering.
pub const ExplorerFlatNode = struct {
    is_folder: bool = false,
    from_folder_list: bool = false,
    depth: u16 = 0,
    path_len: u16 = 0,
    badge_len: u8 = 0,
    badge_buf: [9]u8 = @splat(0),
    item_idx: u32 = 0,
    rec_file_count: u32 = 0,

    pub fn badgeSlice(self: *const ExplorerFlatNode) []const u8 {
        return self.badge_buf[0..@min(@as(usize, self.badge_len), self.badge_buf.len)];
    }
};

pub const SymbolItem = analysis.SymbolItem;
pub const DiagnosticSeverity = analysis.DiagnosticSeverity;
pub const DiagnosticItem = analysis.DiagnosticItem;

pub const ContextMenuTarget = enum(u8) {
    none,
    code_editor,
    pdf_viewer,
    terminal,
    explorer_file,
    explorer_folder,
    outline_symbol,
    search_match,
    git_change,
    git_commit,
    plugin_item,
    problem_item,
    agent_message,
    titlebar_pill,
    pane_modeline,
    titlebar_file_menu,
    titlebar_edit_menu,
    titlebar_view_menu,
};

pub const BufferCapacity: usize = 4096;
pub const MaxRecentWorkspaces: usize = 10;
pub const MaxDiskFileBytes: usize = 512 * 1024;
pub const HotReloadStashCapacity = hot_reload_stash.HotReloadStashCapacity;
pub const MaxWorkspaceSearchMatches = workspace_search.MaxWorkspaceSearchMatches;
pub const WorkspaceSearchMatch = workspace_search.WorkspaceSearchMatch;
pub const WorkspaceSearchResult = workspace_search.WorkspaceSearchResult;
pub const MaxSpecialBuffers = hot_reload_stash.MaxSpecialBuffers;
pub const HotReloadPaneGroup = hot_reload_stash.HotReloadPaneGroup;
pub const HotReloadSpecialKind = hot_reload_stash.HotReloadSpecialKind;
pub const HotReloadSpecialEntry = hot_reload_stash.HotReloadSpecialEntry;
pub const HotReloadStashMeta = hot_reload_stash.HotReloadStashMeta;
pub const HotReloadBufferEntry = hot_reload_stash.HotReloadBufferEntry;

pub const EditorState = struct {
    frame_arena: std.heap.ArenaAllocator,
    fonts: ui.FontSet = undefined,
    paint: skia.Paint = undefined,
    font_title: skia.Font = undefined,
    font_body: skia.Font = undefined,
    font_mono: skia.Font = undefined,
    font_code: skia.Font = undefined,
    ui_ctx: ui.Context = undefined,
    reconciler: ui.Reconciler = .{},

    doc: EditorDocument = .{},
    file_storage: []DynamicFileStorage = &.{},
    file_storage_list: std.ArrayListUnmanaged(DynamicFileStorage) = .empty,
    files: []SampleFile = &.{},
    files_list: std.ArrayListUnmanaged(SampleFile) = .empty,
    file_path_index: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    file_count: usize = 0,
    folder_storage: []platform.InlineString(256) = &.{},
    folder_list: std.ArrayListUnmanaged(platform.InlineString(256)) = .empty,
    folder_path_index: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    folder_count: usize = 0,
    buffers: []ui.CodeEditorBuffer(BufferCapacity) = &.{},
    buffers_backing: []ui.CodeEditorBuffer(BufferCapacity) = &.{},
    buffer_initialized: []bool = &.{},
    buffer_initialized_list: std.ArrayListUnmanaged(bool) = .empty,
    saved_versions: []u32 = &.{},
    saved_versions_list: std.ArrayListUnmanaged(u32) = .empty,
    loaded_from_disk: []bool = &.{},
    loaded_from_disk_list: std.ArrayListUnmanaged(bool) = .empty,
    disk_mtime_hashes: []u64 = &.{},
    disk_mtime_hashes_list: std.ArrayListUnmanaged(u64) = .empty,
    buffer_word_wrap: []u8 = &.{},
    buffer_word_wrap_list: std.ArrayListUnmanaged(u8) = .empty,
    scratch_word_wrap: bool = false,
    scratch_buf: ui.CodeEditorBuffer(BufferCapacity) = .{},
    scratch_saved_version: u32 = 1,
    has_opened_workspace: bool = false,
    recent_workspaces: [MaxRecentWorkspaces]platform.InlineString(256) = @splat(.{}),
    recent_workspace_count: u8 = 0,
    recent_workspaces_loaded: bool = false,
    buffers_initialized: bool = false,
    prev_reload_count: u32 = 0,
    last_watch_poll_ms: i64 = 0,
    last_watch_sig: u64 = 0,
    last_git_watch_sig: u64 = 0,

    // Interactive Find Bar (`Cmd+F`), Workspace Search, Command Palette (`Cmd+P`), Save As, & Git Commit inputs
    find_query: platform.InlineString(256) = .{},
    workspace_search: platform.InlineString(256) = .{},
    plugin_search: platform.InlineString(128) = .{},
    waveform_custom_vcd: platform.InlineString(4096) = .{},
    pdf_custom_path: platform.InlineString(256) = .{},
    pdf_custom_bytes: platform.InlineString(4096) = .{},
    pdf_views: [MaxTotalPanes]ui.PdfViewState = @splat(.{}),
    md_preview_views: [MaxTotalPanes]ui.MarkdownViewState = @splat(.{}),
    image_views: [MaxTotalPanes]ui.ImageViewState = @splat(.{}),
    audio_views: [MaxTotalPanes]ui.AudioPlayerState = @splat(.{}),
    video_views: [MaxTotalPanes]ui.VideoPlayerState = @splat(.{}),
    git_diff_custom_text: platform.InlineString(16384) = .{},
    git_diff_custom_path: platform.InlineString(128) = .{},
    git_diff_title: platform.InlineString(128) = .{},
    git_diff_commit: platform.InlineString(16) = .{},
    git_diff_views: [MaxTotalPanes]ui.DiffViewState = @splat(.{}),
    last_non_agent_file_by_pane: [MaxTotalPanes]?usize = @splat(null),
    vcs_graph_data: ui.VcsGraphData = .{},
    vcs_graph_views: [MaxTotalPanes]ui.VcsGraphViewState = @splat(.{}),
    app_views: [MaxTotalPanes]ui.AppSimulatorState = @splat(.{}),
    app_custom_path: platform.InlineString(256) = .{},
    palette_query: platform.InlineString(256) = .{},
    palette_selected_idx: usize = 0,
    save_as_path: platform.InlineString(256) = .{},
    show_save_as_prompt: bool = false,
    save_as_create_empty: bool = false,
    new_folder_path: platform.InlineString(256) = .{},
    show_new_folder_prompt: bool = false,
    open_workspace_path: platform.InlineString(256) = .{},
    show_open_workspace_prompt: bool = false,
    pending_native_folder_pick: bool = false,
    pending_native_new_window_folder_pick: bool = false,
    pending_native_image_pick: bool = false,
    pending_native_image_slot: ?u16 = null,
    open_workspace_in_new_window_mode: bool = false,
    open_workspace_selected_idx: usize = 0,
    commit_msg: platform.InlineString(2048) = .{},
    show_stage_all_prompt: bool = false,
    git_file_statuses: []GitFileStatus = &.{},
    git_file_statuses_list: std.ArrayListUnmanaged(GitFileStatus) = .empty,
    git_commits: []GitCommitEntry = &.{},
    git_commits_list: std.ArrayListUnmanaged(GitCommitEntry) = .empty,
    git_commit_count: usize = 0,
    git_has_more_commits: bool = false,
    git_branch: platform.InlineString(64) = .{},

    // Status notification & PTY-backed VTerm instances (bottom panel + dedicated terminal buffers)
    status_notice: platform.InlineString(96) = .{},
    output_lines: []OutputLine = &.{},
    output_line_count: usize = 0,
    output_channel_filter: platform.InlineString(24) = .{},
    output_scroll_to_bottom: bool = false,
    task_runner: tasks_mod.TaskRunner = .{},
    vterm: ui.VTerm = .{},
    term_vterms: []ui.VTerm = &.{},
    term_vterms_list: std.ArrayListUnmanaged(ui.VTerm) = .empty,
    term_slot_used: []bool = &.{},
    term_slot_used_list: std.ArrayListUnmanaged(bool) = .empty,
    next_term_number: u16 = 1,

    // Antigravity (`agy`) bidirectional Local Socket Agent sessions (side panel + dedicated `*agent-N*` buffers)
    agy: agy_client.AgySession = agy_client.AgySession.init(),
    agy_prompt: platform.InlineString(8192) = .{},
    hub_poller: agy_client.HubDiscoveryPoller = .{},
    agent_pkg_installer: platform.agent_pkg.AgentPkgInstaller = .{},
    debug_force_install_banner: bool = false,
    agent_sessions: []agy_client.AgySession = &.{},
    agent_sessions_list: std.ArrayListUnmanaged(agy_client.AgySession) = .empty,
    agent_prompts: []platform.InlineString(8192) = &.{},
    agent_prompts_list: std.ArrayListUnmanaged(platform.InlineString(8192)) = .empty,
    agent_slot_used: []bool = &.{},
    agent_slot_used_list: std.ArrayListUnmanaged(bool) = .empty,
    next_agent_number: u16 = 1,
    context_menu_agent_slot: ?u16 = null,

    // Antigravity Supercomplete inline ghost-text engine (ConnectRPC over HTTP/1.1)
    supercomplete: supercomplete_mod.SupercompleteClient = supercomplete_mod.SupercompleteClient.init(),

    // Non-blocking asynchronous Git status & commit history pollers (`O_NONBLOCK` pipe state machine)
    git_poller: git_client.GitStatusPoller = .{},
    git_log_page_poller: git_client.GitCommitPagePoller = .{},
    git_commit_files_poller: git_client.GitCommitFilesPoller = .{},
    git_diff_poller: git_client.GitDiffPoller = .{},
    git_action_poller: git_client.GitActionPoller = .{},
    vcs_graph_poller: platform.SubprocessPoller(65536) = .{},

    // Native Zig `.dylib` Plugin Manager (hot-reloads `zig-out/plugins/*.dylib` and dispatches hooks)
    plugins: plugin_manager.PluginManager = .{},

    // VS Code-compatible keybinding system and active chord dispatch
    keybindings: keybindings_mod.KeybindingManager = .{},

    // Live tab drag-and-drop reorganization tracking via `ui.TabDragState`
    tab_drag: ui.TabDragState = .{},
    pane_rects: [MaxTotalPanes]skia.c.sk_rect_t = @splat(.{ .left = 0, .top = 0, .right = 0, .bottom = 0 }),

    // Floating right-click context menu state across the workbench
    context_menu: ui.ContextMenuState = .{},
    context_menu_target: ContextMenuTarget = .none,
    context_menu_pane: usize = 0,
    context_menu_file: ?usize = null,
    context_menu_line: usize = 1,
    context_menu_index: usize = 0,
    context_menu_is_bottom_term: bool = false,
    context_menu_is_staged: bool = false,
    context_menu_folder: platform.InlineString(128) = .{},
    context_menu_label: platform.InlineString(128) = .{},
    pending_md_heading: platform.InlineString(128) = .{},

    // Version-memoized symbol outline & diagnostics caches (O(1) on frames without buffer edits)
    cached_symbols: [128]SymbolItem = undefined,
    cached_symbol_names: [128]platform.InlineString(64) = @splat(.{}),
    cached_symbol_kinds: [128]platform.InlineString(12) = @splat(.{}),
    cached_symbol_count: usize = 0,
    cached_symbol_file: usize = std.math.maxInt(usize),
    cached_symbol_version: u32 = 0,

    cached_diags: [16]DiagnosticItem = undefined,
    cached_diag_count: usize = 0,
    cached_diag_file: usize = std.math.maxInt(usize),
    cached_diag_version: u32 = 0,

    // Memoized Workspace Search cache (O(1) on steady frames; avoids re-scanning workspace files on every input/paint pass)
    cached_search_query: platform.InlineString(256) = .{},
    cached_search_matches: [MaxWorkspaceSearchMatches]WorkspaceSearchMatch = @splat(.{}),
    cached_search_match_count: usize = 0,
    cached_search_sig: u64 = 0,

    // Memoized Explorer File Tree cache (O(1) on steady/scroll frames; rebuilt only when workspace files/folders or folder expansion changes)
    cached_tree_nodes_list: std.ArrayListUnmanaged(ExplorerFlatNode) = .empty,
    cached_tree_sig: u64 = 0,
    last_explorer_active_sig: u64 = 0,
    cached_non_special_file_count: usize = 0,
    workspace_tree_gen: u64 = 1,
    scanned_files_in_pass: usize = 0,
    cached_waveform_source_tree_gen: u64 = 0,
    cached_waveform_source_doc_idx: u16 = 0,
    cached_waveform_source_result: ?usize = null,

    // Incremental non-blocking workspace directory indexer state
    ws_scan_active: bool = false,
    ws_scan_cursor: usize = 0,
    ws_scan_collect_files: bool = true,
    ws_scan_prune_unseen: bool = false,
    ws_scan_show_notice: bool = false,
    ws_scan_is_initial_open: bool = false,
    ws_scan_ui_epoch: u64 = 1,
    ws_scan_last_ui_sync_ms: i64 = 0,

    // 16-entry bounded Go-to-Definition jump history ring (`Ctrl+-` Navigate Back)
    jump_history: [16]JumpHistoryEntry = @splat(.{}),
    jump_history_len: u8 = 0,

    pub fn syncDynamicSlices(self: *EditorState) void {
        self.file_storage = self.file_storage_list.items;
        self.files = self.files_list.items;
        self.folder_storage = self.folder_list.items;
        self.buffers = self.buffers_backing[0..@min(self.files_list.items.len, self.buffers_backing.len)];
        self.buffer_initialized = self.buffer_initialized_list.items;
        self.saved_versions = self.saved_versions_list.items;
        self.loaded_from_disk = self.loaded_from_disk_list.items;
        self.disk_mtime_hashes = self.disk_mtime_hashes_list.items;
        self.buffer_word_wrap = self.buffer_word_wrap_list.items;
        self.git_file_statuses = self.git_file_statuses_list.items;
        self.git_commits = self.git_commits_list.items;
        self.git_commit_count = self.git_commits_list.items.len;
        self.term_vterms = self.term_vterms_list.items;
        self.term_slot_used = self.term_slot_used_list.items;
        self.agent_sessions = self.agent_sessions_list.items;
        self.agent_prompts = self.agent_prompts_list.items;
        self.agent_slot_used = self.agent_slot_used_list.items;
    }

    pub fn syncGitCommitsSlice(self: *EditorState) void {
        self.git_commits = self.git_commits_list.items;
        self.git_commit_count = self.git_commits_list.items.len;
    }

    pub fn clearGitCommits(self: *EditorState) void {
        const alloc = std.heap.c_allocator;
        for (self.git_commits_list.items) |*c| {
            c.deinit(alloc);
        }
        self.git_commits_list.clearRetainingCapacity();
        self.git_has_more_commits = false;
        self.syncGitCommitsSlice();
    }

    pub fn mergeRefreshedGitCommits(
        self: *EditorState,
        new_page: *std.ArrayListUnmanaged(GitCommitEntry),
        new_has_more: bool,
    ) void {
        const alloc = std.heap.c_allocator;

        // 1. Transfer loaded/loading file lists onto matching hashes in the fresh page
        for (new_page.items) |*nc| {
            if (nc.files_loaded) continue;
            const h = nc.hash();
            if (h.len == 0) continue;
            for (self.git_commits_list.items) |*oc| {
                if (std.mem.eql(u8, oc.hash(), h)) {
                    if (oc.files_loaded) {
                        nc.files_list.deinit(alloc);
                        nc.files_list = oc.files_list;
                        oc.files_list = .empty;
                        nc.files_changed = oc.files_changed;
                        nc.files_loaded = true;
                        nc.files_loading = oc.files_loading;
                    } else if (oc.files_loading) {
                        nc.files_loading = true;
                    }
                    break;
                }
            }
        }

        // 2. Content-addressed DAG tail-stitching: preserve previously lazy-loaded commits beyond page 1
        var merged_has_more = new_has_more;
        if (new_has_more and new_page.items.len > 0) {
            const tail_hash = new_page.items[new_page.items.len - 1].hash();
            if (tail_hash.len > 0) {
                for (self.git_commits_list.items, 0..) |*oc, match_idx| {
                    if (std.mem.eql(u8, oc.hash(), tail_hash)) {
                        if (match_idx + 1 < self.git_commits_list.items.len) {
                            for (self.git_commits_list.items[match_idx + 1 ..]) |*tail_oc| {
                                var dup = false;
                                for (new_page.items) |*existing_nc| {
                                    if (std.mem.eql(u8, existing_nc.hash(), tail_oc.hash())) {
                                        dup = true;
                                        break;
                                    }
                                }
                                if (!dup) {
                                    new_page.append(alloc, tail_oc.*) catch break;
                                    tail_oc.files_list = .empty;
                                }
                            }
                            merged_has_more = self.git_has_more_commits;
                        }
                        break;
                    }
                }
            }
        }

        for (self.git_commits_list.items) |*oc| {
            oc.deinit(alloc);
        }
        self.git_commits_list.deinit(alloc);
        self.git_commits_list = new_page.*;
        new_page.* = .empty;
        self.git_has_more_commits = merged_has_more;
        self.syncGitCommitsSlice();
    }

    pub fn appendGitCommitPage(
        self: *EditorState,
        page: *std.ArrayListUnmanaged(GitCommitEntry),
        page_has_more: bool,
    ) void {
        const alloc = std.heap.c_allocator;
        for (page.items) |*pc| {
            const h = pc.hash();
            var dup = false;
            if (h.len > 0) {
                for (self.git_commits_list.items) |*existing| {
                    if (std.mem.eql(u8, existing.hash(), h)) {
                        dup = true;
                        break;
                    }
                }
            }
            if (dup) {
                pc.deinit(alloc);
            } else {
                self.git_commits_list.append(alloc, pc.*) catch {
                    pc.deinit(alloc);
                    continue;
                };
                pc.files_list = .empty;
            }
        }
        page.deinit(alloc);
        page.* = .empty;
        self.git_has_more_commits = page_has_more;
        self.syncGitCommitsSlice();
    }

    pub fn requestMoreGitCommits(self: *EditorState) bool {
        if (!self.git_has_more_commits or self.git_log_page_poller.isBusy()) return false;
        const eff_ws = if (self.has_opened_workspace) self.workspaceRoot() else "";
        self.git_log_page_poller.setWorkingDir(eff_ws);
        const started = self.git_log_page_poller.requestPage(self.git_commit_count, git_client.CommitPageSize);
        if (started) {
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
        }
        return started;
    }

    pub fn requestGitCommitFiles(self: *EditorState, commit_hash: []const u8) bool {
        if (!git_client.GitCommitFilesPoller.isValidCommitHex(commit_hash)) return false;
        var target: ?*GitCommitEntry = null;
        for (self.git_commits_list.items) |*c| {
            if (std.mem.eql(u8, c.hash(), commit_hash)) {
                target = c;
                break;
            }
        }
        const commit = target orelse return false;
        if (commit.files_loaded or commit.files_loading) return true;
        const eff_ws = if (self.has_opened_workspace) self.workspaceRoot() else "";
        self.git_commit_files_poller.setWorkingDir(eff_ws);
        if (!self.git_commit_files_poller.enqueue(commit_hash)) return false;
        commit.files_loading = true;
        if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
        self.ui_ctx.invalidateWindow();
        return true;
    }

    pub fn ensureFileSlot(self: *EditorState, idx: usize) void {
        const alloc = std.heap.c_allocator;
        if (idx >= self.buffers_backing.len) {
            var new_cap: usize = if (self.buffers_backing.len == 0) 256 else self.buffers_backing.len * 2;
            while (new_cap <= idx) {
                new_cap *= 2;
            }
            if (alloc.alloc(ui.CodeEditorBuffer(BufferCapacity), new_cap)) |new_bufs| {
                const copy_n = @min(self.file_count, @min(self.buffer_initialized_list.items.len, self.buffers_backing.len));
                for (0..copy_n) |b_i| {
                    if (self.buffer_initialized_list.items[b_i]) {
                        new_bufs[b_i] = self.buffers_backing[b_i];
                    }
                }
                if (self.buffers_backing.len > 0) {
                    alloc.free(self.buffers_backing);
                }
                self.buffers_backing = new_bufs;
            } else |_| {}
        }
        const old_storage_ptr = self.file_storage_list.items.ptr;
        while (self.files_list.items.len <= idx) {
            self.file_storage_list.append(alloc, .{}) catch break;
            self.files_list.append(alloc, .{ .name = "", .path = "", .folder = ".", .initial_source = "" }) catch break;
            self.buffer_initialized_list.append(alloc, false) catch break;
            self.saved_versions_list.append(alloc, 1) catch break;
            self.loaded_from_disk_list.append(alloc, false) catch break;
            self.disk_mtime_hashes_list.append(alloc, 0) catch break;
            self.buffer_word_wrap_list.append(alloc, 0) catch break;
            self.git_file_statuses_list.append(alloc, .{}) catch break;
        }
        self.syncDynamicSlices();
        if (self.file_storage_list.items.ptr != old_storage_ptr and self.file_count > 0) {
            self.rebindDynamicFileSlices();
        }
    }

    pub fn ensureFolderSlot(self: *EditorState, idx: usize) void {
        const alloc = std.heap.c_allocator;
        while (self.folder_list.items.len <= idx) {
            self.folder_list.append(alloc, .{}) catch break;
        }
        self.folder_storage = self.folder_list.items;
    }

    pub fn ensureTerminalSlot(self: *EditorState, t_slot: usize) usize {
        const alloc = std.heap.c_allocator;
        while (self.term_vterms_list.items.len <= t_slot) {
            self.term_vterms_list.ensureUnusedCapacity(alloc, 1) catch break;
            self.term_slot_used_list.ensureUnusedCapacity(alloc, 1) catch break;
            const vt_ptr = self.term_vterms_list.addOneAssumeCapacity();
            vt_ptr.* = .{};
            self.term_slot_used_list.appendAssumeCapacity(false);
        }
        self.term_vterms = self.term_vterms_list.items;
        self.term_slot_used = self.term_slot_used_list.items;
        return if (self.term_vterms.len > 0) @min(t_slot, self.term_vterms.len - 1) else 0;
    }

    pub fn allocTerminalSlot(self: *EditorState) usize {
        for (self.term_slot_used, 0..) |used, i| {
            if (!used) return i;
        }
        const new_slot = self.term_vterms_list.items.len;
        return self.ensureTerminalSlot(new_slot);
    }

    pub fn ensureAgentSlot(self: *EditorState, a_slot: usize) usize {
        const alloc = std.heap.c_allocator;
        while (self.agent_sessions_list.items.len <= a_slot) {
            self.agent_sessions_list.ensureUnusedCapacity(alloc, 1) catch break;
            self.agent_prompts_list.ensureUnusedCapacity(alloc, 1) catch break;
            self.agent_slot_used_list.ensureUnusedCapacity(alloc, 1) catch break;
            const sess_ptr = self.agent_sessions_list.addOneAssumeCapacity();
            sess_ptr.initInPlace(.antigravity);
            sess_ptr.async_hub_managed = true;
            const pr_ptr = self.agent_prompts_list.addOneAssumeCapacity();
            pr_ptr.* = .{};
            self.agent_slot_used_list.appendAssumeCapacity(false);
        }
        self.agent_sessions = self.agent_sessions_list.items;
        self.agent_prompts = self.agent_prompts_list.items;
        self.agent_slot_used = self.agent_slot_used_list.items;
        return if (self.agent_sessions.len > 0) @min(a_slot, self.agent_sessions.len - 1) else 0;
    }

    pub fn allocAgentSlot(self: *EditorState) usize {
        for (self.agent_slot_used, 0..) |used, i| {
            if (!used) return i;
        }
        const new_slot = self.agent_sessions_list.items.len;
        return self.ensureAgentSlot(new_slot);
    }

    pub fn ensureBufferSlotInit(self: *EditorState, idx: usize) *ui.CodeEditorBuffer(BufferCapacity) {
        self.ensureFileSlot(idx);
        if (!self.buffer_initialized[idx]) {
            self.buffers[idx] = .{};
            self.buffer_initialized[idx] = true;
        }
        return &self.buffers[idx];
    }

    pub fn initEmpty(self: *EditorState) void {
        self.file_count = 0;
        self.folder_count = 0;
        self.file_path_index.clearRetainingCapacity();
        self.folder_path_index.clearRetainingCapacity();
        self.output_line_count = 0;
        self.syncDynamicSlices();
        for (0..self.buffer_initialized.len) |i| {
            if (self.buffer_initialized[i]) {
                self.buffers[i].deinit();
                self.buffer_initialized[i] = false;
            }
        }
        @memset(self.saved_versions, 1);
        @memset(self.loaded_from_disk, false);
        @memset(self.disk_mtime_hashes, 0);
        @memset(self.buffer_word_wrap, 0);
        for (self.file_storage) |*st| st.* = .{};
        for (self.folder_storage) |*fs| fs.* = .{};
        for (self.git_file_statuses) |*g| g.* = .{};
        self.output_line_count = 0;
        self.output_channel_filter = .{};
        self.output_scroll_to_bottom = false;
        self.task_runner.resetInPlace();
        self.vterm.resetInPlace();
        for (self.term_vterms, 0..) |*vt, i| {
            vt.resetInPlace();
            self.term_slot_used[i] = false;
        }
        self.agy.async_hub_managed = true;
        self.supercomplete.async_hub_managed = true;
        for (self.agent_sessions, 0..) |*as, i| {
            as.resetInPlace(.antigravity);
            as.async_hub_managed = true;
            self.agent_prompts[i].clear();
            self.agent_slot_used[i] = false;
        }
        self.next_agent_number = 1;
        self.context_menu_agent_slot = null;
        self.pending_native_image_pick = false;
        self.pending_native_image_slot = null;
        self.jump_history_len = 0;
        self.ws_scan_active = false;
        self.ws_scan_cursor = 0;
        self.ws_scan_is_initial_open = false;
    }

    pub fn initResources(self: *EditorState, ctx: *PlatformContext) void {
        self.fonts = ui.FontSet.init(ctx, .{
            .h1 = 22.0,
            .h2 = 17.5,
            .h3 = 14.5,
            .title = 14.0,
            .body = 12.5,
            .mono = 11.5,
            .code = 13.0,
        });
        self.paint = self.fonts.paint;
        self.font_title = self.fonts.title;
        self.font_body = self.fonts.body;
        self.font_mono = self.fonts.mono;
        self.font_code = self.fonts.code;

        self.ui_ctx = self.fonts.initContext(self.frame_arena.allocator(), ctx);
        self.ui_ctx.theme = .{};

        if (!self.buffers_initialized) {
            self.initEmpty();
            const req_ws = if (ctx.initialWorkspace().len > 0) ctx.initialWorkspace() else ctx.activeWorkspace();
            if (req_ws.len > 0 and req_ws.len < 500) {
                var req_z: [512:0]u8 = @splat(0);
                @memcpy(req_z[0..req_ws.len], req_ws);
                req_z[req_ws.len] = 0;
                var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
                const resolved_z: [*:0]const u8 = posix_dir.realpath(&req_z, &resolved_buf) orelse &req_z;
                const resolved_slice = std.mem.sliceTo(resolved_z, 0);
                if (resolved_slice.len > 0 and resolved_slice.len < self.doc.workspace_root_buf.len and isDirectoryOnDisk(resolved_z)) {
                    @memcpy(self.doc.workspace_root_buf[0..resolved_slice.len], resolved_slice);
                    self.doc.workspace_root_buf[resolved_slice.len] = 0;
                    self.doc.workspace_root_len = @intCast(resolved_slice.len);
                    self.has_opened_workspace = true;
                    self.recordRecentWorkspace(self.workspaceRoot());
                    ctx.start_empty_workspace = false;
                    ctx.setActiveWorkspace(self.workspaceRoot());
                } else {
                    self.doc.workspace_root_buf[0] = 0;
                    self.doc.workspace_root_len = 0;
                    self.has_opened_workspace = false;
                    ctx.setActiveWorkspace("");
                }
            } else if (ctx.start_empty_workspace) {
                self.doc.workspace_root_buf[0] = 0;
                self.doc.workspace_root_len = 0;
                self.has_opened_workspace = false;
                self.doc.show_sidebar = true;
                ctx.setActiveWorkspace("");
            } else {
                self.syncWorkspaceRootFromCwd();
                ctx.setActiveWorkspace(if (self.has_opened_workspace) self.workspaceRoot() else "");
            }
            const eff_ws = if (self.has_opened_workspace) self.workspaceRoot() else "";
            self.vterm.setWorkingDir(eff_ws);
            self.git_poller.setWorkingDir(eff_ws);
            self.git_log_page_poller.setWorkingDir(eff_ws);
            self.git_commit_files_poller.setWorkingDir(eff_ws);
            self.git_diff_poller.setWorkingDir(eff_ws);
            self.git_action_poller.setWorkingDir(eff_ws);
            self.vcs_graph_poller.setWorkingDir(eff_ws);
            if (self.has_opened_workspace) {
                _ = git_client.readBranchHeadFast(eff_ws, &self.git_branch);
            }
            self.scratch_buf.resetWithSlice("");
            self.scratch_saved_version = self.scratch_buf.edit_version;
            if (ctx.is_touch_mode) {
                self.ensureMobileWorkspaceSeededOnDisk();
            }
            self.buffers_initialized = true;
            self.refreshWorkspaceFiles(false);
            self.agy.syncWorkspaceRoot(eff_ws);
            self.ui_ctx.focused_id = ui.id("workbench_code_editor_0");
            if (ctx.is_touch_mode and self.openBufferCount() == 0 and self.fileCount() > 0) {
                self.openFile(0);
                self.doc.outline_group_fn = true;
                self.doc.outline_group_types = true;
                if (ctx.width >= 900.0) {
                    self.doc.show_sidebar = true;
                }
            }
            self.agy.async_hub_managed = true;
            self.supercomplete.async_hub_managed = true;
            const now_ms: i64 = @intCast(platform.profiler.nowNs() / std.time.ns_per_ms);
            self.supercomplete.last_attach_attempt_ms = now_ms;
            if (agy_client.discoverRunningHubDaemonFiles(
                &self.supercomplete.ls_port,
                &self.supercomplete.alt_port,
                &self.supercomplete.csrf_buf,
                &self.supercomplete.csrf_len,
            )) {
                self.agy.ls_port = self.supercomplete.ls_port;
                self.agy.alt_port = self.supercomplete.alt_port;
                self.agy.csrf_buf = self.supercomplete.csrf_buf;
                self.agy.csrf_len = self.supercomplete.csrf_len;
                self.agy.setStatus("Connected to Hub");
                self.syncAgyHubState();
            } else if (!@import("builtin").is_test and self.doc.show_agent_panel) {
                self.agy.last_connect_attempt_ms = now_ms;
                _ = self.hub_poller.request(now_ms, true);
            }
            self.keybindings.initDefaults(std.heap.c_allocator) catch {};
            self.keybindings.loadFromDisk(std.heap.c_allocator, eff_ws);
            if (!@import("builtin").is_test) {
                _ = self.plugins.scanAndReloadPlugins(self, true);
                self.last_watch_poll_ms = now_ms;
            }
        }
    }

    pub fn deinitResources(self: *EditorState) void {
        const alloc = std.heap.c_allocator;
        self.scratch_buf.deinit();
        for (0..self.buffer_initialized.len) |i| {
            if (self.buffer_initialized[i]) {
                self.buffers[i].deinit();
                self.buffer_initialized[i] = false;
            }
        }
        for (self.term_vterms) |*tv| {
            tv.deinit();
        }
        for (self.agent_sessions) |*as| {
            as.deinit();
        }
        for (&self.app_views) |*av| {
            av.deinit();
        }
        self.file_storage_list.deinit(alloc);
        self.files_list.deinit(alloc);
        self.file_path_index.deinit(alloc);
        self.folder_list.deinit(alloc);
        self.folder_path_index.deinit(alloc);
        if (self.buffers_backing.len > 0) {
            alloc.free(self.buffers_backing);
            self.buffers_backing = &.{};
        }
        self.buffer_initialized_list.deinit(alloc);
        self.saved_versions_list.deinit(alloc);
        self.loaded_from_disk_list.deinit(alloc);
        self.disk_mtime_hashes_list.deinit(alloc);
        self.buffer_word_wrap_list.deinit(alloc);
        self.git_file_statuses_list.deinit(alloc);
        self.clearGitCommits();
        self.git_commits_list.deinit(alloc);
        self.term_vterms_list.deinit(alloc);
        self.term_slot_used_list.deinit(alloc);
        self.agent_sessions_list.deinit(alloc);
        self.agent_prompts_list.deinit(alloc);
        self.agent_slot_used_list.deinit(alloc);
        self.cached_tree_nodes_list.deinit(alloc);
        if (self.output_lines.len > 0) {
            alloc.free(self.output_lines);
            self.output_lines = &.{};
        }
        self.output_line_count = 0;
        self.syncDynamicSlices();
        self.vterm.deinit();
        self.agy.deinit();
        self.hub_poller.deinit();
        self.agent_pkg_installer.deinit();
        agy_client.shutdownIosBackgroundHub();
        self.supercomplete.deinit();
        self.task_runner.deinit();
        self.git_poller.deinit();
        self.git_log_page_poller.deinit();
        self.git_commit_files_poller.deinit();
        self.git_diff_poller.deinit();
        self.git_action_poller.deinit();
        self.vcs_graph_poller.deinit();
        self.plugins.deinit(self);
        self.keybindings.deinit(alloc);
        self.ui_ctx.deinit();
        self.fonts.deinit();
        self.frame_arena.deinit();
    }

    pub const bufferReloadKey = hot_reload_stash.bufferReloadKey;

    pub fn findBufferIndexByReloadKey(self: *const EditorState, key: []const u8) ?usize {
        return hot_reload_stash.findBufferIndexByReloadKey(self, key);
    }

    pub fn restoreSpecialBufferSlot(self: *EditorState, sp: HotReloadSpecialEntry) ?usize {
        return hot_reload_stash.restoreSpecialBufferSlot(self, sp);
    }

    pub fn onBeforeReload(self: *EditorState, pctx: *PlatformContext) void {
        hot_reload_stash.onBeforeReload(self, pctx);
    }

    pub fn onAfterReload(self: *EditorState) void {
        hot_reload_stash.onAfterReload(self);
    }

    pub const isSystemOrHomeDirectory = workspace_fs.isSystemOrHomeDirectory;

    pub fn hasOpenedWorkspace(self: *const EditorState) bool {
        return self.has_opened_workspace;
    }

    /// Returns the workspace root to advertise to external AI agents (e.g. Agy).
    /// When no folder is explicitly opened, falls back to the directory of the active
    /// or first file-backed buffer instead of returning "." (process CWD).
    pub fn effectiveAgentWorkspaceRoot(self: *const EditorState) []const u8 {
        if (self.has_opened_workspace) {
            return self.workspaceRoot();
        }
        const files = self.workspaceFiles();
        if (self.activeFileIndex()) |idx| {
            if (idx < files.len and files[idx].kind() == .file) {
                const p = files[idx].path;
                if (workspace_fs.isAbsolutePath(p)) {
                    if (std.fs.path.dirname(p)) |dir| return dir;
                }
            }
        }
        for (files) |f| {
            if (f.kind() == .file and workspace_fs.isAbsolutePath(f.path)) {
                if (std.fs.path.dirname(f.path)) |dir| return dir;
            }
        }
        return "";
    }

    pub fn syncWorkspaceRootFromCwd(self: *EditorState) void {
        var cwd_buf: [512]u8 = undefined;
        if (getcwd(&cwd_buf, cwd_buf.len) != null) {
            const s = std.mem.sliceTo(cwd_buf[0..], 0);
            if (isSystemOrHomeDirectory(s)) {
                self.doc.workspace_root_buf[0] = 0;
                self.doc.workspace_root_len = 0;
                self.has_opened_workspace = false;
                return;
            }
            const n = @min(s.len, self.doc.workspace_root_buf.len - 1);
            @memcpy(self.doc.workspace_root_buf[0..n], s[0..n]);
            self.doc.workspace_root_buf[n] = 0;
            self.doc.workspace_root_len = @intCast(n);
            self.has_opened_workspace = true;
            self.recordRecentWorkspace(self.workspaceRoot());
        }
    }

    pub fn recentWorkspacesFilePathZ(out_buf: *[512:0]u8) ?[:0]u8 {
        const docs = platform.bundle.getDocumentsRoot();
        const clean = std.mem.trimEnd(u8, docs, "/");
        if (clean.len == 0) return null;
        const written = std.fmt.bufPrint(out_buf[0 .. out_buf.len - 1], "{s}/recent_workspaces.json", .{clean}) catch return null;
        out_buf[written.len] = 0;
        return out_buf[0..written.len :0];
    }

    pub fn recentWorkspaceCount(self: *const EditorState) usize {
        return @min(@as(usize, self.recent_workspace_count), MaxRecentWorkspaces);
    }

    pub fn recentWorkspaceAt(self: *const EditorState, idx: usize) []const u8 {
        if (idx >= self.recentWorkspaceCount()) return "";
        return self.recent_workspaces[idx].slice();
    }

    pub fn ensureRecentWorkspacesLoaded(self: *EditorState) void {
        if (self.recent_workspaces_loaded) return;
        self.recent_workspaces_loaded = true;
        if (@import("builtin").is_test) return;
        var path_buf: [512:0]u8 = @splat(0);
        const path_z = recentWorkspacesFilePathZ(&path_buf) orelse return;
        self.loadRecentWorkspacesFromFile(path_z.ptr);
    }

    pub fn loadRecentWorkspacesFromFile(self: *EditorState, path_z: [*:0]const u8) void {
        self.recent_workspaces_loaded = true;
        self.recent_workspace_count = 0;
        for (&self.recent_workspaces) |*slot| slot.clear();

        const fp = std.c.fopen(path_z, "rb") orelse return;
        defer _ = std.c.fclose(fp);

        var file_buf: [16384]u8 = undefined;
        const n_read = std.c.fread(&file_buf, 1, file_buf.len, fp);
        if (n_read == 0) return;

        var parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, file_buf[0..n_read], .{}) catch return;
        defer parsed.deinit();

        const items = switch (parsed.value) {
            .array => |arr| arr.items,
            else => return,
        };

        for (items) |item| {
            const raw = switch (item) {
                .string => |s| s,
                else => continue,
            };
            const clean = normalizeRecentWorkspacePath(raw) orelse continue;
            if (self.findRecentWorkspaceIndex(clean) != null) continue;
            if (self.recent_workspace_count >= MaxRecentWorkspaces) break;
            self.recent_workspaces[self.recent_workspace_count].set(clean);
            self.recent_workspace_count += 1;
        }
    }

    pub fn saveRecentWorkspacesToFile(self: *const EditorState, path_z: [*:0]const u8) bool {
        var slices: [MaxRecentWorkspaces][]const u8 = undefined;
        const count = self.recentWorkspaceCount();
        for (0..count) |i| {
            slices[i] = self.recent_workspaces[i].slice();
        }
        var out: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        defer out.deinit();
        std.json.Stringify.value(slices[0..count], .{}, &out.writer) catch return false;
        return platform.fs_util.writeRawFileZ(path_z, out.written());
    }

    fn persistRecentWorkspaces(self: *const EditorState) void {
        if (@import("builtin").is_test) return;
        var path_buf: [512:0]u8 = @splat(0);
        const path_z = recentWorkspacesFilePathZ(&path_buf) orelse return;
        _ = self.saveRecentWorkspacesToFile(path_z.ptr);
    }

    fn normalizeRecentWorkspacePath(raw_path: []const u8) ?[]const u8 {
        const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, ".")) return null;
        const clean = if (trimmed.len > 1) std.mem.trimEnd(u8, trimmed, "/") else trimmed;
        if (clean.len == 0 or clean.len >= 256) return null;
        return clean;
    }

    fn findRecentWorkspaceIndex(self: *const EditorState, path: []const u8) ?usize {
        const count = self.recentWorkspaceCount();
        for (0..count) |i| {
            if (std.mem.eql(u8, self.recent_workspaces[i].slice(), path)) return i;
        }
        return null;
    }

    pub fn recordRecentWorkspace(self: *EditorState, raw_path: []const u8) void {
        self.ensureRecentWorkspacesLoaded();
        const clean = normalizeRecentWorkspacePath(raw_path) orelse return;

        if (self.findRecentWorkspaceIndex(clean)) |existing_idx| {
            if (existing_idx == 0) {
                self.persistRecentWorkspaces();
                return;
            }
            var i: usize = existing_idx;
            while (i > 0) : (i -= 1) {
                self.recent_workspaces[i] = self.recent_workspaces[i - 1];
            }
            self.recent_workspaces[0].set(clean);
            self.persistRecentWorkspaces();
            return;
        }

        const count = self.recentWorkspaceCount();
        const new_count = @min(count + 1, MaxRecentWorkspaces);
        var i: usize = new_count - 1;
        while (i > 0) : (i -= 1) {
            self.recent_workspaces[i] = self.recent_workspaces[i - 1];
        }
        self.recent_workspaces[0].set(clean);
        self.recent_workspace_count = @intCast(new_count);
        self.persistRecentWorkspaces();
    }

    pub fn removeRecentWorkspace(self: *EditorState, idx: usize) void {
        self.ensureRecentWorkspacesLoaded();
        const count = self.recentWorkspaceCount();
        if (idx >= count) return;
        var i: usize = idx;
        while (i + 1 < count) : (i += 1) {
            self.recent_workspaces[i] = self.recent_workspaces[i + 1];
        }
        self.recent_workspaces[count - 1].clear();
        self.recent_workspace_count = @intCast(count - 1);
        self.persistRecentWorkspaces();
    }

    pub fn workspaceRoot(self: *const EditorState) []const u8 {
        if (self.doc.workspace_root_len > 0) {
            return self.doc.workspace_root_buf[0..self.doc.workspace_root_len];
        }
        return ".";
    }

    pub fn resolveWorkspacePathZ(self: *const EditorState, rel_path: []const u8, out_buf: *[512:0]u8) ?[:0]u8 {
        return workspace_fs.resolvePathInWorkspaceZ(self.workspaceRoot(), rel_path, out_buf);
    }

    pub fn resolveWorkspacePathArena(self: *EditorState, rel_path: []const u8) []const u8 {
        if (rel_path.len == 0 or workspace_fs.isAbsolutePath(rel_path)) return rel_path;
        if (!self.has_opened_workspace or self.doc.workspace_root_len == 0) return rel_path;
        var buf: [512:0]u8 = @splat(0);
        const resolved = self.resolveWorkspacePathZ(rel_path, &buf) orelse return rel_path;
        return self.ui_ctx.arena.dupe(u8, resolved) catch rel_path;
    }

    pub fn defaultOpenDialogSeedPath(self: *const EditorState, out_buf: *[256]u8) []const u8 {
        if (self.has_opened_workspace and self.doc.workspace_root_len > 0) {
            return self.workspaceRoot();
        }
        if (comptime (platform.is_ios or platform.is_android or platform.is_wasm)) {
            const docs = platform.bundle.getDocumentsRoot();
            if (docs.len > 0 and docs.len <= out_buf.len) {
                @memcpy(out_buf[0..docs.len], docs);
                return out_buf[0..docs.len];
            }
            return docs;
        }
        if (getenv("HOME")) |home_z| {
            const home = std.mem.sliceTo(home_z, 0);
            if (home.len > 0 and home.len + 10 < out_buf.len) {
                var proj_z: [512:0]u8 = @splat(0);
                if (std.fmt.bufPrint(proj_z[0 .. proj_z.len - 1], "{s}/Projects", .{home})) |proj| {
                    proj_z[proj.len] = 0;
                    if (isDirectoryOnDisk(&proj_z)) {
                        const n = @min(proj.len, out_buf.len);
                        @memcpy(out_buf[0..n], proj[0..n]);
                        return out_buf[0..n];
                    }
                } else |_| {}
                const n = @min(home.len, out_buf.len);
                @memcpy(out_buf[0..n], home[0..n]);
                return out_buf[0..n];
            }
        }
        return ".";
    }

    pub fn createNewWindow(self: *EditorState, raw_workspace_path: []const u8) bool {
        const trimmed = std.mem.trim(u8, raw_workspace_path, " \t\r\n\"'");
        if (trimmed.len == 0) {
            const ok = self.ui_ctx.createNewWindow("");
            if (ok) {
                self.setStatusNotice("Opened new window");
            } else {
                self.setStatusNotice("New window unsupported in this host");
            }
            self.ui_ctx.invalidateWindow();
            return ok;
        }
        if (trimmed.len >= 500) {
            self.setStatusNotice("Open in New Window failed: path too long");
            return false;
        }

        var expanded_buf: [512:0]u8 = @splat(0);
        if (std.mem.startsWith(u8, trimmed, "~/") or std.mem.eql(u8, trimmed, "~")) {
            const home = platform.bundle.getUserHomeOrDocumentsRoot();
            if (home.len > 0) {
                const rest = if (trimmed.len > 1) trimmed[1..] else "";
                if (std.fmt.bufPrint(expanded_buf[0..510], "{s}{s}", .{ home, rest })) |s| {
                    expanded_buf[s.len] = 0;
                } else |_| {
                    return false;
                }
            } else {
                @memcpy(expanded_buf[0..trimmed.len], trimmed);
                expanded_buf[trimmed.len] = 0;
            }
        } else if (!workspace_fs.isAbsolutePath(trimmed) and self.doc.workspace_root_len > 0) {
            if (self.resolveWorkspacePathZ(trimmed, &expanded_buf) == null) return false;
        } else {
            @memcpy(expanded_buf[0..trimmed.len], trimmed);
            expanded_buf[trimmed.len] = 0;
        }

        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved_z: [*:0]const u8 = posix_dir.realpath(&expanded_buf, &resolved_buf) orelse &expanded_buf;
        var resolved_slice: []const u8 = std.mem.sliceTo(resolved_z, 0);
        if (resolved_slice.len == 0 or resolved_slice.len >= 255) {
            self.setStatusNotice("Open in New Window failed: path too long");
            return false;
        }

        var dir_buf: [256]u8 = undefined;
        if (!isDirectoryOnDisk(resolved_z)) {
            if (regularFileSizeOnDisk(resolved_z) != null) {
                @memcpy(dir_buf[0..resolved_slice.len], resolved_slice);
                const file_slice = dir_buf[0..resolved_slice.len];
                resolved_slice = findProjectRootForFile(file_slice) orelse
                    (std.fs.path.dirname(file_slice) orelse {
                        self.setStatusNotice("Open in New Window failed: invalid directory");
                        return false;
                    });
            } else {
                self.setStatusNotice("Open in New Window failed: directory does not exist");
                return false;
            }
        }

        const ok = self.ui_ctx.createNewWindow(resolved_slice);
        if (ok) {
            const ws_base = std.fs.path.basename(resolved_slice);
            var msg_buf: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(
                &msg_buf,
                "Opened '{s}' in new window",
                .{if (ws_base.len > 0) ws_base else resolved_slice},
            ) catch "Opened workspace in new window";
            self.setStatusNotice(msg);
        } else {
            self.setStatusNotice("New window unsupported in this host");
        }
        self.ui_ctx.invalidateWindow();
        return ok;
    }

    pub fn closeWindow(self: *EditorState) void {
        _ = self.saveAllDirtyFiles();
        self.ui_ctx.closeWindow();
    }

    pub fn workspaceName(self: *const EditorState) []const u8 {
        if (!self.has_opened_workspace) return "No Folder Opened";
        const root = self.workspaceRoot();
        const base = std.fs.path.basename(root);
        return if (base.len > 0 and !std.mem.eql(u8, base, ".")) base else "workspace";
    }

    pub fn openWorkspacePath(self: *const EditorState) []const u8 {
        return self.open_workspace_path.slice();
    }

    pub fn openWorkspacePrompt(self: *EditorState) void {
        self.show_save_as_prompt = false;
        self.save_as_create_empty = false;
        self.show_new_folder_prompt = false;
        self.doc.show_command_palette = false;
        self.show_stage_all_prompt = false;
        self.open_workspace_in_new_window_mode = false;
        self.context_menu.close();

        if (self.ui_ctx.platform_ctx) |pctx| {
            if (pctx.host_pick_folder != null) {
                self.show_open_workspace_prompt = false;
                self.pending_native_folder_pick = true;
                pctx.needs_continuous_redraw = true;
                self.ui_ctx.invalidateWindow();
                return;
            }
        }

        self.show_open_workspace_prompt = true;
        self.open_workspace_selected_idx = 0;
        if (self.open_workspace_path.isEmpty() or !self.has_opened_workspace) {
            var seed_buf: [256]u8 = undefined;
            self.open_workspace_path.set(self.defaultOpenDialogSeedPath(&seed_buf));
        }
        self.ui_ctx.focusAndSelectAll(ui.scopedIdPath(&.{ "vscode_workbench", "editor_pane" }, "##open_workspace_input"));
        self.ui_ctx.invalidateWindow();
    }

    pub fn openWorkspaceInNewWindowPrompt(self: *EditorState) void {
        self.show_save_as_prompt = false;
        self.save_as_create_empty = false;
        self.show_new_folder_prompt = false;
        self.doc.show_command_palette = false;
        self.show_stage_all_prompt = false;
        self.context_menu.close();

        if (self.ui_ctx.platform_ctx) |pctx| {
            if (pctx.host_pick_folder != null) {
                self.show_open_workspace_prompt = false;
                self.open_workspace_in_new_window_mode = false;
                self.pending_native_new_window_folder_pick = true;
                pctx.needs_continuous_redraw = true;
                self.ui_ctx.invalidateWindow();
                return;
            }
        }

        self.show_open_workspace_prompt = true;
        self.open_workspace_in_new_window_mode = true;
        self.open_workspace_selected_idx = 0;
        if (self.open_workspace_path.isEmpty() or !self.has_opened_workspace) {
            var seed_buf: [256]u8 = undefined;
            self.open_workspace_path.set(self.defaultOpenDialogSeedPath(&seed_buf));
        }
        self.ui_ctx.focusAndSelectAll(ui.scopedIdPath(&.{ "vscode_workbench", "editor_pane" }, "##open_workspace_input"));
        self.ui_ctx.invalidateWindow();
    }

    pub fn openWorkspaceFromPrompt(self: *EditorState) bool {
        return self.openWorkspaceDirectory(self.openWorkspacePath());
    }

    /// Switches the active editor workspace to `raw_path` (supporting absolute paths, `~/...`,
    /// or relative directory paths), saving any dirty buffers first, updating workspace root state,
    /// re-indexing all workspace files and folders, and opening the primary project entry file.
    pub fn openWorkspaceDirectory(self: *EditorState, raw_path: []const u8) bool {
        const trimmed = std.mem.trim(u8, raw_path, " \t\r\n\"'");
        if (trimmed.len == 0 or trimmed.len >= 248) {
            self.setStatusNotice("Open Workspace failed: enter a directory path");
            return false;
        }

        var expanded_buf: [512:0]u8 = @splat(0);
        if (std.mem.startsWith(u8, trimmed, "~/") or std.mem.eql(u8, trimmed, "~")) {
            const home = platform.bundle.getUserHomeOrDocumentsRoot();
            if (home.len > 0) {
                const rest = if (trimmed.len > 1) trimmed[1..] else "";
                if (std.fmt.bufPrint(expanded_buf[0..510], "{s}{s}", .{ home, rest })) |s| {
                    expanded_buf[s.len] = 0;
                } else |_| {}
            } else {
                @memcpy(expanded_buf[0..trimmed.len], trimmed);
                expanded_buf[trimmed.len] = 0;
            }
        } else if (!workspace_fs.isAbsolutePath(trimmed) and self.doc.workspace_root_len > 0) {
            if (self.resolveWorkspacePathZ(trimmed, &expanded_buf) == null) {
                self.setStatusNotice("Open Workspace failed: path too long");
                return false;
            }
        } else {
            @memcpy(expanded_buf[0..trimmed.len], trimmed);
            expanded_buf[trimmed.len] = 0;
        }

        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved_z: [*:0]const u8 = posix_dir.realpath(&expanded_buf, &resolved_buf) orelse &expanded_buf;
        const resolved_slice = std.mem.sliceTo(resolved_z, 0);
        if (resolved_slice.len == 0 or resolved_slice.len >= 255) {
            self.setStatusNotice("Open Workspace failed: path too long");
            return false;
        }

        // If the user selected a file inside a workspace (rather than the folder itself),
        // resolve its enclosing workspace root (or parent directory) and open that file.
        if (!isDirectoryOnDisk(resolved_z)) {
            if (regularFileSizeOnDisk(resolved_z) != null) {
                var target_file_buf: [256]u8 = undefined;
                @memcpy(target_file_buf[0..resolved_slice.len], resolved_slice);
                const target_file = target_file_buf[0..resolved_slice.len];

                const cur_root = self.workspaceRoot();
                const inside_current = cur_root.len > 1 and
                    std.mem.startsWith(u8, target_file, cur_root) and
                    target_file.len > cur_root.len and
                    target_file[cur_root.len] == '/';
                if (!inside_current) {
                    const parent_dir = findProjectRootForFile(target_file) orelse
                        (std.fs.path.dirname(target_file) orelse return false);
                    if (!self.openWorkspaceDirectory(parent_dir)) return false;
                }
                self.show_open_workspace_prompt = false;
                self.open_workspace_in_new_window_mode = false;
                _ = self.openLinkOrFileUrl(target_file);
                return true;
            }
            self.setStatusNotice("Open Workspace failed: directory does not exist");
            return false;
        }

        // Save any modified buffers in the outgoing workspace before switching
        _ = self.saveAllDirtyFiles();

        self.has_opened_workspace = true;
        const n = @min(resolved_slice.len, self.doc.workspace_root_buf.len - 1);
        @memcpy(self.doc.workspace_root_buf[0..n], resolved_slice[0..n]);
        self.doc.workspace_root_buf[n] = 0;
        self.doc.workspace_root_len = @intCast(n);
        self.recordRecentWorkspace(self.workspaceRoot());
        if (self.ui_ctx.platform_ctx) |pctx| {
            pctx.start_empty_workspace = false;
            pctx.setActiveWorkspace(self.workspaceRoot());
        }
        self.vterm.setWorkingDir(self.workspaceRoot());
        self.git_poller.deinit();
        self.git_log_page_poller.deinit();
        self.git_commit_files_poller.deinit();
        self.git_diff_poller.deinit();
        self.git_action_poller.deinit();
        self.vcs_graph_poller.deinit();
        self.git_poller.setWorkingDir(self.workspaceRoot());
        self.git_log_page_poller.setWorkingDir(self.workspaceRoot());
        self.git_commit_files_poller.setWorkingDir(self.workspaceRoot());
        self.git_diff_poller.setWorkingDir(self.workspaceRoot());
        self.git_action_poller.setWorkingDir(self.workspaceRoot());
        self.vcs_graph_poller.setWorkingDir(self.workspaceRoot());
        self.git_branch.clear();
        _ = git_client.readBranchHeadFast(self.workspaceRoot(), &self.git_branch);

        // Tear down existing workspace buffers and reset file/folder/pane tables
        for (0..self.file_count) |i| {
            if (self.files[i].is_terminal) {
                const t_slot = self.files[i].terminal_slot;
                if (t_slot < self.term_vterms.len) {
                    self.term_vterms[t_slot].resetInPlace();
                    self.term_slot_used[t_slot] = false;
                }
            }
            if (self.files[i].is_agent) {
                const a_slot = self.files[i].agent_slot;
                if (a_slot < self.agent_sessions.len) {
                    self.agent_sessions[a_slot].resetInPlace(.antigravity);
                    self.agent_prompts[a_slot].clear();
                    self.agent_slot_used[a_slot] = false;
                }
            }
            if (self.buffer_initialized[i]) {
                self.buffers[i].deinit();
                self.buffer_initialized[i] = false;
            }
            self.saved_versions[i] = 1;
            self.loaded_from_disk[i] = false;
            self.disk_mtime_hashes[i] = 0;
        }
        for (self.file_count..self.buffer_initialized.len) |i| {
            if (self.buffer_initialized[i]) {
                self.buffers[i].deinit();
                self.buffer_initialized[i] = false;
            }
        }
        for (0..self.term_slot_used.len) |t_i| {
            if (self.term_slot_used[t_i]) {
                self.term_vterms[t_i].resetInPlace();
                self.term_slot_used[t_i] = false;
            }
        }
        self.next_term_number = 1;
        for (0..self.agent_slot_used.len) |a_i| {
            if (self.agent_slot_used[a_i]) {
                self.agent_sessions[a_i].resetInPlace(.antigravity);
                self.agent_prompts[a_i].clear();
                self.agent_slot_used[a_i] = false;
            }
        }
        self.next_agent_number = 1;
        self.file_count = 0;
        self.folder_count = 0;
        self.file_path_index.clearRetainingCapacity();
        self.folder_path_index.clearRetainingCapacity();
        self.doc.open_buffer_count = 0;
        self.doc.open_buffers = @splat(0);
        self.doc.split_tree = .{};
        self.doc.panes = @splat(.{});
        self.doc.right_panel_active = false;
        self.doc.right_split_tree = .{};
        self.doc.right_panes = @splat(.{});
        self.doc.collapsed_folder_hashes = @splat(0);
        self.doc.collapsed_folder_count = 0;
        self.doc.folder_default_expanded = false;
        @memset(self.git_file_statuses, .{});
        self.clearGitCommits();
        self.cached_symbol_file = std.math.maxInt(usize);
        self.cached_diag_file = std.math.maxInt(usize);
        self.cached_search_sig = 0;
        self.last_watch_sig = 0;
        self.last_git_watch_sig = 0;
        self.ws_scan_active = false;
        self.ws_scan_cursor = 0;
        self.ws_scan_is_initial_open = false;
        self.ws_scan_ui_epoch +%= 1;

        self.refreshWorkspaceFiles(false);
        self.agy.syncWorkspaceRoot(self.workspaceRoot());
        self.syncAgyHubState();
        self.keybindings.initDefaults(std.heap.c_allocator) catch {};
        self.keybindings.loadFromDisk(std.heap.c_allocator, self.workspaceRoot());

        // Open the first non-special text/document file in the newly opened workspace (falling back to any non-special file)
        var opened_initial = false;
        for (self.workspaceFiles(), 0..) |wf, idx| {
            if (!wf.isSpecial() and !isBinaryExtension(wf.path)) {
                self.openFile(idx);
                opened_initial = true;
                break;
            }
        }
        if (!opened_initial and !self.ws_scan_active) {
            for (self.workspaceFiles(), 0..) |wf, idx| {
                if (!wf.isSpecial()) {
                    self.openFile(idx);
                    break;
                }
            }
        }

        // If the integrated bottom terminal has a live shell, WasmShell, or embedded Zsh, switch its working directory too
        if (self.vterm.master_fd >= 0 or self.vterm.wasm_shell_active or self.vterm.native_zsh != null) {
            var cd_buf: [320]u8 = undefined;
            const line_end = if (comptime (@import("builtin").os.tag == .windows)) "\r\n" else "\n";
            if (std.fmt.bufPrint(&cd_buf, "cd \"{s}\"{s}", .{ self.workspaceRoot(), line_end })) |cd_cmd| {
                self.vterm.writeInput(cd_cmd);
            } else |_| {}
        }

        self.show_open_workspace_prompt = false;
        self.open_workspace_in_new_window_mode = false;
        self.doc.show_command_palette = false;
        self.open_workspace_path.set(self.workspaceRoot());

        var msg_buf: [96]u8 = undefined;
        const msg = if (self.ws_scan_active) blk: {
            self.ws_scan_is_initial_open = true;
            break :blk std.fmt.bufPrint(
                &msg_buf,
                "Indexing '{s}'... ({d} files)",
                .{ self.workspaceName(), self.nonSpecialFileCount() },
            ) catch "Indexing workspace...";
        } else std.fmt.bufPrint(
            &msg_buf,
            "Opened workspace '{s}' ({d} files)",
            .{ self.workspaceName(), self.nonSpecialFileCount() },
        ) catch "Opened workspace";
        self.setStatusNotice(msg);
        self.ui_ctx.focused_id = self.activeEditorWidgetId();
        self.ui_ctx.invalidateWindow();
        return true;
    }

    fn bindCachedSymbolSlices(self: *EditorState) []const SymbolItem {
        for (0..self.cached_symbol_count) |i| {
            self.cached_symbols[i].kind = self.cached_symbol_kinds[i].slice();
            self.cached_symbols[i].name = self.cached_symbol_names[i].slice();
        }
        return self.cached_symbols[0..self.cached_symbol_count];
    }

    fn copyExtractedSymbolsToCache(self: *EditorState, count: usize) void {
        self.cached_symbol_count = count;
        for (0..count) |i| {
            self.cached_symbol_kinds[i].set(self.cached_symbols[i].kind);
            self.cached_symbol_names[i].set(self.cached_symbols[i].name);
        }
    }

    /// Returns the symbol outline for `file_idx`, memoized by `(file_idx, buf.edit_version)` so
    /// frames without edits do zero source scanning.
    pub fn symbolsForFile(self: *EditorState, file_idx: usize) []const SymbolItem {
        const wfs = self.workspaceFiles();
        if (wfs.len == 0) return &.{};
        const raw_clamped = file_idx % wfs.len;
        if (wfs[raw_clamped].is_markdown_preview and self.isScratchMarkdownPreview(raw_clamped)) {
            const buf = &self.scratch_buf;
            if (self.cached_symbol_file != 0xFFFF or self.cached_symbol_version != buf.edit_version) {
                const count = analysis.extractSymbols(buf.slice(), .markdown, &self.cached_symbols);
                self.copyExtractedSymbolsToCache(count);
                self.cached_symbol_file = 0xFFFF;
                self.cached_symbol_version = buf.edit_version;
            }
            return self.bindCachedSymbolSlices();
        }
        const clamped = if (wfs[raw_clamped].is_markdown_preview)
            self.markdownPreviewSourceIndexForBuffer(raw_clamped)
        else if (wfs[raw_clamped].is_waveform_preview)
            self.waveformPreviewSourceIndex()
        else if (wfs[raw_clamped].is_pdf_preview)
            self.pdfPreviewSourceIndex()
        else if (wfs[raw_clamped].is_git_diff_preview)
            self.gitDiffPreviewSourceIndex()
        else
            raw_clamped;
        self.ensureFileLoaded(clamped);
        const buf = &self.buffers[clamped];
        if (self.cached_symbol_file != clamped or self.cached_symbol_version != buf.edit_version) {
            const count = analysis.extractSymbols(buf.slice(), wfs[clamped].language, &self.cached_symbols);
            self.copyExtractedSymbolsToCache(count);
            self.cached_symbol_file = clamped;
            self.cached_symbol_version = buf.edit_version;
        }
        return self.bindCachedSymbolSlices();
    }

    /// Returns diagnostics for `file_idx`, memoized by `(file_idx, buf.edit_version)` so
    /// frames without edits do zero source scanning.
    pub fn diagnosticsForFile(self: *EditorState, file_idx: usize) []const DiagnosticItem {
        const wfs = self.workspaceFiles();
        if (wfs.len == 0) return &.{};
        const clamped = file_idx % wfs.len;
        self.ensureFileLoaded(clamped);
        const buf = &self.buffers[clamped];
        if (self.cached_diag_file != clamped or self.cached_diag_version != buf.edit_version) {
            self.cached_diag_count = analysis.scanDiagnosticsSource(buf.slice(), wfs[clamped].language, clamped, &self.cached_diags);
            self.cached_diag_file = clamped;
            self.cached_diag_version = buf.edit_version;
        }
        return self.cached_diags[0..self.cached_diag_count];
    }

    pub fn workspaceSearchMatches(self: *EditorState) []const WorkspaceSearchMatch {
        return workspace_search.workspaceSearchMatches(self);
    }

    pub fn performWorkspaceSearch(self: *EditorState) []const WorkspaceSearchMatch {
        return workspace_search.performWorkspaceSearch(self);
    }

    pub fn openWorkspaceSearchResult(self: *EditorState, match: WorkspaceSearchMatch) void {
        workspace_search.openWorkspaceSearchResult(self, match);
    }

    pub fn replaceInWorkspace(self: *EditorState, query: []const u8, replacement: []const u8) usize {
        return workspace_search.replaceInWorkspace(self, query, replacement);
    }

    // ========================================================================
    // Dynamic Workspace Directory Scanner & `.gitignore`-Aware Watcher
    // ========================================================================

    pub fn workspaceFiles(self: *const EditorState) []const SampleFile {
        return self.files[0..self.file_count];
    }

    pub fn workspaceFolders(self: *const EditorState) []const platform.InlineString(256) {
        return self.folder_storage[0..self.folder_count];
    }

    pub fn fileCount(self: *const EditorState) usize {
        return self.file_count;
    }

    pub fn nonSpecialFileCount(self: *const EditorState) usize {
        var count: usize = 0;
        for (self.workspaceFiles()) |wf| {
            if (!wf.isSpecial()) count += 1;
        }
        return count;
    }

    /// Returns the byte length of buffer `f_idx` in memory, or its cached on-disk byte size when unloaded
    /// (avoiding repeated per-frame `stat()` syscalls in the `OPEN BUFFERS` sidebar).
    pub fn fileByteSize(self: *EditorState, f_idx: usize) usize {
        if (f_idx >= self.file_count) return 0;
        const file = self.files[f_idx];
        if (self.loaded_from_disk[f_idx] or file.isSpecial() or self.isFileDirty(f_idx)) {
            if (!self.buffer_initialized[f_idx]) return 0;
            return self.buffers[f_idx].slice().len;
        }
        if (self.file_storage[f_idx].cached_disk_size) |sz| {
            return sz;
        }
        var path_buf: [512:0]u8 = @splat(0);
        const queried = if (self.resolveWorkspacePathZ(file.path, &path_buf)) |pz|
            regularFileSizeOnDisk(pz.ptr) orelse 0
        else
            0;
        self.file_storage[f_idx].cached_disk_size = queried;
        return queried;
    }

    pub fn hashWorkspaceRelPath(rel_path: []const u8) u64 {
        return std.hash.Wyhash.hash(0x5753_5041_5448_0001, rel_path);
    }

    pub fn rebuildFilePathIndex(self: *EditorState) void {
        const alloc = std.heap.c_allocator;
        self.file_path_index.clearRetainingCapacity();
        for (self.files[0..self.file_count], 0..) |wf, idx| {
            if (wf.isSpecial() or wf.path.len == 0) continue;
            _ = self.file_path_index.getOrPutValue(alloc, hashWorkspaceRelPath(wf.path), @intCast(idx)) catch {};
        }
    }

    pub fn findWorkspaceFileIndexByPath(self: *const EditorState, rel_path: []const u8) ?usize {
        if (self.file_path_index.get(hashWorkspaceRelPath(rel_path))) |cached_u32| {
            const idx: usize = @intCast(cached_u32);
            if (idx < self.file_count and !self.files[idx].isSpecial() and std.mem.eql(u8, self.files[idx].path, rel_path)) {
                return idx;
            }
        }
        for (self.workspaceFiles(), 0..) |wf, idx| {
            if (!wf.isSpecial() and std.mem.eql(u8, wf.path, rel_path)) return idx;
        }
        return null;
    }

    /// Allocates and returns a dynamic slot in `self.files` for new buffers
    /// (`*terminal-N*`, `*agent-N*`, previews, or newly opened files), growing the backing lists on demand.
    pub fn ensureFreeDynamicFileSlot(self: *EditorState) ?usize {
        const idx = self.file_count;
        self.ensureFileSlot(idx);
        return if (idx < self.files.len) idx else null;
    }

    pub fn markdownPreviewBufferIndex(self: *EditorState) usize {
        const wfs = self.workspaceFiles();
        for (wfs, 0..) |wf, idx| {
            if (wf.is_markdown_preview and !wf.is_bound_markdown_preview) return idx;
        }
        if (self.ensureFreeDynamicFileSlot()) |idx| {
            self.storeDynamicFileSlot(idx, "*Markdown Preview*", .markdown, true, false, "");
            self.file_count += 1;
            return idx;
        }
        return if (self.file_count > 0) self.file_count - 1 else 0;
    }

    pub fn waveformPreviewBufferIndex(self: *EditorState) usize {
        const wfs = self.workspaceFiles();
        for (wfs, 0..) |wf, idx| {
            if (wf.is_waveform_preview) return idx;
        }
        if (self.ensureFreeDynamicFileSlot()) |idx| {
            self.storeDynamicFileSlot(idx, "sim_trace.vcd", .systemverilog, false, true, "");
            self.files[idx].name = "*Waveform Preview*";
            self.file_count += 1;
            return idx;
        }
        return if (self.file_count > 0) self.file_count - 1 else 0;
    }

    pub fn pdfPreviewBufferIndex(self: *EditorState) usize {
        const wfs = self.workspaceFiles();
        for (wfs, 0..) |wf, idx| {
            if (wf.is_pdf_preview) return idx;
        }
        if (self.ensureFreeDynamicFileSlot()) |idx| {
            self.storeDynamicFileSlot(idx, "datasheet_rv32.pdf", .markdown, false, false, "");
            self.files[idx].is_pdf_preview = true;
            self.files[idx].name = "*PDF Preview*";
            self.file_storage[idx].folder.set("*special*");
            self.files[idx].folder = self.file_storage[idx].folder.slice();
            self.file_count += 1;
            return idx;
        }
        return if (self.file_count > 0) self.file_count - 1 else 0;
    }

    pub fn gitDiffPreviewBufferIndex(self: *EditorState) usize {
        const wfs = self.workspaceFiles();
        for (wfs, 0..) |wf, idx| {
            if (wf.is_git_diff_preview) return idx;
        }
        if (self.ensureFreeDynamicFileSlot()) |idx| {
            self.storeDynamicFileSlot(idx, "*Git Diff*", .zig, false, false, "");
            self.files[idx].is_git_diff_preview = true;
            self.file_count += 1;
            return idx;
        }
        return if (self.file_count > 0) self.file_count - 1 else 0;
    }

    pub fn vcsGraphPreviewBufferIndex(self: *EditorState) usize {
        const wfs = self.workspaceFiles();
        for (wfs, 0..) |wf, idx| {
            if (wf.is_vcs_graph_preview) return idx;
        }
        if (self.ensureFreeDynamicFileSlot()) |idx| {
            self.storeDynamicFileSlot(idx, "*VCS Graph*", .markdown, false, false, "");
            self.files[idx].is_vcs_graph_preview = true;
            self.files[idx].name = "*VCS Graph*";
            self.file_storage[idx].folder.set("*special*");
            self.files[idx].folder = self.file_storage[idx].folder.slice();
            self.file_count += 1;
            return idx;
        }
        return if (self.file_count > 0) self.file_count - 1 else 0;
    }

    pub fn debugSpecialBufferIndex(self: *EditorState, kind_raw: u8) usize {
        const wfs = self.workspaceFiles();
        for (wfs, 0..) |wf, idx| {
            switch (kind_raw) {
                0 => if (wf.is_debug_disasm) return idx,
                1 => if (wf.is_debug_mem_hex) return idx,
                2 => if (wf.is_debug_svd) return idx,
                3 => if (wf.is_debug_freertos) return idx,
                else => {},
            }
        }
        const buf_name: [:0]const u8 = switch (kind_raw) {
            0 => "*disassembly*",
            1 => "*memory-hex*",
            2 => "*svd*",
            3 => "*freertos*",
            else => "*disassembly*",
        };
        if (self.ensureFreeDynamicFileSlot()) |idx| {
            self.storeDynamicFileSlot(idx, buf_name, .plain, false, false, "");
            switch (kind_raw) {
                0 => self.files[idx].is_debug_disasm = true,
                1 => self.files[idx].is_debug_mem_hex = true,
                2 => self.files[idx].is_debug_svd = true,
                3 => self.files[idx].is_debug_freertos = true,
                else => self.files[idx].is_debug_disasm = true,
            }
            self.files[idx].name = buf_name;
            self.file_storage[idx].folder.set("*special*");
            self.files[idx].folder = self.file_storage[idx].folder.slice();
            self.file_count += 1;
            return idx;
        }
        return if (self.file_count > 0) self.file_count - 1 else 0;
    }

    pub fn openDebugSpecialBuffer(self: *EditorState, kind_raw: u8, split_to_side: bool) void {
        const buf_idx = self.debugSpecialBufferIndex(kind_raw);
        self.ensureBufferInOpenList(buf_idx);
        if (self.paneCount() > 1) {
            self.openFileInPane(self.activePaneIndex(), buf_idx);
        } else if (split_to_side) {
            self.splitPaneDirection(self.activePaneIndex(), false, false, buf_idx, null);
        } else {
            self.openFile(buf_idx);
        }
        const notice: []const u8 = switch (kind_raw) {
            0 => "Opened *disassembly*",
            1 => "Opened *memory-hex*",
            2 => "Opened *svd*",
            3 => "Opened *freertos*",
            else => "Opened debug buffer",
        };
        self.setStatusNotice(notice);
        self.ui_ctx.invalidateWindow();
        if (self.ui_ctx.platform_ctx) |pctx| {
            pctx.needs_continuous_redraw = true;
        }
    }

    pub const detectLanguageForPath = workspace_fs.detectLanguageForPath;
    pub const shouldIgnoreScannedPath = workspace_fs.shouldIgnoreScannedPath;
    pub const isSupportedWorkspaceFile = workspace_fs.isSupportedWorkspaceFile;
    pub const unwrapICloudPlaceholder = workspace_fs.unwrapICloudPlaceholder;
    pub const getICloudPlaceholderPath = workspace_fs.getICloudPlaceholderPath;
    pub const writeSliceToDiskAtomic = workspace_fs.writeSliceToDiskAtomic;
    pub const regularFileSizeOnDisk = workspace_fs.regularFileSizeOnDisk;
    pub const fileMtimeSec = workspace_fs.fileMtimeSec;
    pub const findProjectRootForFile = workspace_fs.findProjectRootForFile;
    pub const isBinaryExtension = workspace_fs.isBinaryExtension;
    pub const isBinaryContent = workspace_fs.isBinaryContent;
    pub const isBinaryFileOnDisk = workspace_fs.isBinaryFileOnDisk;
    pub const fileExistsOnDisk = workspace_fs.fileExistsOnDisk;
    pub const resolvePathInWorkspaceZ = workspace_fs.resolvePathInWorkspaceZ;
    pub const fileExistsInWorkspace = workspace_fs.fileExistsInWorkspace;
    pub const isBinaryFileInWorkspace = workspace_fs.isBinaryFileInWorkspace;
    pub const mkdirRecursiveInWorkspace = workspace_fs.mkdirRecursiveInWorkspace;
    pub const removeDirectoryRecursiveInWorkspace = workspace_fs.removeDirectoryRecursiveInWorkspace;
    pub const isDatalessFileOnDisk = workspace_fs.isDatalessFileOnDisk;
    pub const triggerAsyncICloudDownload = workspace_fs.triggerAsyncICloudDownload;

    pub fn storeDynamicFileSlot(
        self: *EditorState,
        slot: usize,
        rel_path: []const u8,
        lang: ui.CodeLanguage,
        is_preview: bool,
        is_waveform: bool,
        initial_source: []const u8,
    ) void {
        self.ensureFileSlot(slot);
        if (is_preview or is_waveform or initial_source.len > 0) {
            _ = self.ensureBufferSlotInit(slot);
        }
        var st = &self.file_storage[slot];
        st.* = .{};
        const p_len = @min(rel_path.len, st.path_buf.len - 1);
        @memcpy(st.path_buf[0..p_len], rel_path[0..p_len]);
        st.path_buf[p_len] = 0;
        st.path_len = @intCast(p_len);

        if (is_preview or is_waveform) {
            st.folder.set("*special*");
            st.name_offset = 0;
        } else if (std.mem.lastIndexOfScalar(u8, st.path_buf[0..p_len], '/')) |slash_idx| {
            st.folder.set(st.path_buf[0..slash_idx]);
            st.name_offset = @intCast(@min(p_len, slash_idx + 1));
        } else {
            st.folder.set(".");
            st.name_offset = 0;
        }

        self.files[slot] = .{
            .name = if (is_preview)
                "*Markdown Preview*"
            else if (is_waveform)
                "*Waveform Preview*"
            else
                st.path_buf[st.name_offset..p_len],
            .path = st.path_buf[0..p_len :0],
            .folder = st.folder.slice(),
            .language = lang,
            .is_markdown_preview = is_preview,
            .is_waveform_preview = is_waveform,
            .initial_source = initial_source,
        };
        if (!is_preview and !is_waveform and p_len > 0) {
            _ = self.file_path_index.getOrPutValue(std.heap.c_allocator, hashWorkspaceRelPath(st.path_buf[0..p_len]), @intCast(slot)) catch {};
        }
    }

    fn rebindDynamicFileSlices(self: *EditorState) void {
        const limit = @min(self.file_count, self.files.len);
        for (0..limit) |slot| {
            const st = &self.file_storage[slot];
            const p_len: usize = st.path_len;
            const is_prev = self.files[slot].is_markdown_preview;
            const is_bound_prev = self.files[slot].is_bound_markdown_preview;
            const is_wave = self.files[slot].is_waveform_preview;
            const is_pdf = self.files[slot].is_pdf_preview;
            const is_diff = self.files[slot].is_git_diff_preview;
            const is_graph = self.files[slot].is_vcs_graph_preview;
            const is_term = self.files[slot].is_terminal;
            const is_agt = self.files[slot].is_agent;
            if (is_prev or is_wave or is_pdf or is_diff or is_graph or is_term or is_agt) {
                st.folder.set("*special*");
            }
            self.files[slot].name = if (is_bound_prev and st.custom_name.len > 0)
                st.custom_name.slice()
            else if (is_prev)
                "*Markdown Preview*"
            else if (is_wave)
                "*Waveform Preview*"
            else if (is_pdf)
                "*PDF Preview*"
            else if (is_diff)
                "*Git Diff*"
            else if (is_graph)
                "*VCS Graph*"
            else if (is_term or is_agt)
                st.path_buf[0..p_len]
            else
                st.path_buf[st.name_offset..p_len];
            self.files[slot].path = st.path_buf[0..p_len :0];
            self.files[slot].folder = st.folder.slice();
        }
    }

    fn removeWorkspaceFileSlot(self: *EditorState, remove_idx: usize) void {
        if (remove_idx >= self.file_count or self.file_count <= 1) return;
        if (self.files[remove_idx].is_terminal) {
            const t_slot = self.files[remove_idx].terminal_slot;
            if (t_slot < self.term_vterms.len) {
                self.term_vterms[t_slot].resetInPlace();
                self.term_slot_used[t_slot] = false;
            }
        }
        if (self.files[remove_idx].is_agent) {
            const a_slot = self.files[remove_idx].agent_slot;
            if (a_slot < self.agent_sessions.len) {
                self.agent_sessions[a_slot].resetInPlace(.antigravity);
                self.agent_prompts[a_slot].clear();
                self.agent_slot_used[a_slot] = false;
            }
        }
        self.killBufferWithoutRemovingSlot(remove_idx);
        if (self.buffer_initialized[remove_idx]) {
            self.buffers[remove_idx].deinit();
            self.buffer_initialized[remove_idx] = false;
        }

        var i = remove_idx;
        while (i + 1 < self.file_count) : (i += 1) {
            self.file_storage[i] = self.file_storage[i + 1];
            self.files[i] = self.files[i + 1];
            if (self.buffer_initialized[i + 1]) {
                self.buffers[i] = self.buffers[i + 1];
            }
            self.buffer_initialized[i] = self.buffer_initialized[i + 1];
            self.saved_versions[i] = self.saved_versions[i + 1];
            self.loaded_from_disk[i] = self.loaded_from_disk[i + 1];
            self.disk_mtime_hashes[i] = self.disk_mtime_hashes[i + 1];
            self.buffer_word_wrap[i] = self.buffer_word_wrap[i + 1];
            self.git_file_statuses[i] = self.git_file_statuses[i + 1];
        }
        self.buffer_initialized[self.file_count - 1] = false;
        self.disk_mtime_hashes[self.file_count - 1] = 0;
        self.buffer_word_wrap[self.file_count - 1] = 0;
        self.git_file_statuses[self.file_count - 1] = .{};
        self.file_count -= 1;
        self.workspace_tree_gen +%= 1;
        self.rebindDynamicFileSlices();
        self.rebuildFilePathIndex();

        // Adjust any open buffer / pane tab indices above `remove_idx`
        const open_n = self.openBufferCount();
        for (0..open_n) |b_i| {
            if (self.doc.open_buffers[b_i] > remove_idx) {
                self.doc.open_buffers[b_i] -= 1;
            }
        }
        for (0..MaxEditorPanes) |p_i| {
            const t_n = @min(@as(usize, self.doc.panes[p_i].tab_count), MaxTabsPerPane);
            for (0..t_n) |t_i| {
                if (self.doc.panes[p_i].tabs[t_i] > remove_idx) {
                    self.doc.panes[p_i].tabs[t_i] -= 1;
                }
            }
        }
        if (self.doc.md_preview_source_idx > remove_idx) {
            self.doc.md_preview_source_idx -= 1;
        }
        if (self.doc.waveform_preview_source_idx > remove_idx) {
            self.doc.waveform_preview_source_idx -= 1;
        }
        if (self.doc.pdf_preview_source_idx > remove_idx) {
            self.doc.pdf_preview_source_idx -= 1;
        }
        if (self.doc.git_diff_source_idx > remove_idx) {
            self.doc.git_diff_source_idx -= 1;
        }
        for (0..self.file_count) |f_i| {
            if (self.files[f_i].is_bound_markdown_preview and
                self.files[f_i].md_preview_source_idx != 0xFFFF and
                self.files[f_i].md_preview_source_idx > remove_idx)
            {
                self.files[f_i].md_preview_source_idx -= 1;
            }
        }
    }

    pub fn registerDiscoveredWorkspaceFile(self: *EditorState, rel_path: []const u8) void {
        if (rel_path.len == 0 or rel_path.len >= 254) return;

        const path_hash = hashWorkspaceRelPath(rel_path);
        var existing_opt: ?usize = null;
        if (self.file_path_index.get(path_hash)) |cached_u32| {
            const cached_idx: usize = @intCast(cached_u32);
            if (cached_idx < self.file_count and !self.files[cached_idx].isSpecial() and std.mem.eql(u8, self.files[cached_idx].path, rel_path)) {
                existing_opt = cached_idx;
            } else {
                for (self.files[0..self.file_count], 0..) |*wf, idx| {
                    if (!wf.isSpecial() and std.mem.eql(u8, wf.path, rel_path)) {
                        existing_opt = idx;
                        break;
                    }
                }
            }
        } else if (self.file_count > 0 and self.file_path_index.count() == 0) {
            for (self.files[0..self.file_count], 0..) |*wf, idx| {
                if (!wf.isSpecial() and std.mem.eql(u8, wf.path, rel_path)) {
                    existing_opt = idx;
                    break;
                }
            }
        }

        if (shouldIgnoreScannedPath(rel_path)) return;
        self.scanned_files_in_pass += 1;

        if (existing_opt) |idx| {
            self.file_storage[idx].seen_on_disk = true;
            if (!self.isFileDirty(idx) and (self.isBufferOpen(idx) or self.bufferVisibleInPane(idx) != null)) {
                _ = self.reloadFileFromDiskIfChanged(idx);
            }
        } else {
            const new_idx = self.file_count;
            const lang = detectLanguageForPath(rel_path);
            self.storeDynamicFileSlot(new_idx, rel_path, lang, false, false, "");
            self.saved_versions[new_idx] = 1;
            self.loaded_from_disk[new_idx] = false;
            self.disk_mtime_hashes[new_idx] = 0;
            self.git_file_statuses[new_idx] = .{};
            self.file_storage[new_idx].seen_on_disk = true;
            self.file_count += 1;
            self.workspace_tree_gen +%= 1;
        }
    }

    /// Scans the workspace directory tree in breadth-first alphabetical order so shallow project
    /// files (root files, `src/`, `examples/`, `scripts/`, `Testing/`) are always indexed first,
    /// growing `self.files_list` and `self.folder_list` dynamically on demand.
    pub fn refreshWorkspaceFiles(self: *EditorState, show_notice: bool) void {
        if (self.doc.workspace_root_len > 0) {
            var ws_check_z: [256:0]u8 = @splat(0);
            const wlen: usize = @min(@as(usize, self.doc.workspace_root_len), 255);
            @memcpy(ws_check_z[0..wlen], self.doc.workspace_root_buf[0..wlen]);
            ws_check_z[wlen] = 0;
            self.has_opened_workspace = isDirectoryOnDisk(&ws_check_z);
        } else if (!self.has_opened_workspace and !self.buffers_initialized) {
            const start_empty = if (self.ui_ctx.platform_ctx) |pctx| pctx.start_empty_workspace else false;
            if (!start_empty) {
                self.syncWorkspaceRootFromCwd();
            }
        }
        if (!self.has_opened_workspace) {
            var dst: usize = 0;
            for (0..self.file_count) |src| {
                if (self.files[src].isSpecial()) {
                    if (dst != src) {
                        self.file_storage[dst] = self.file_storage[src];
                        self.files[dst] = self.files[src];
                        if (self.buffer_initialized[src]) {
                            self.buffers[dst] = self.buffers[src];
                        }
                        self.buffer_initialized[dst] = self.buffer_initialized[src];
                        self.saved_versions[dst] = self.saved_versions[src];
                        self.loaded_from_disk[dst] = self.loaded_from_disk[src];
                        self.disk_mtime_hashes[dst] = self.disk_mtime_hashes[src];
                        self.buffer_word_wrap[dst] = self.buffer_word_wrap[src];
                        self.git_file_statuses[dst] = self.git_file_statuses[src];
                        self.buffer_initialized[src] = false;
                    }
                    dst += 1;
                } else if (self.buffer_initialized[src]) {
                    self.buffers[src].deinit();
                    self.buffer_initialized[src] = false;
                }
            }
            self.file_count = dst;
            self.rebindDynamicFileSlices();
            self.rebuildFilePathIndex();
            self.folder_count = 0;
            self.folder_path_index.clearRetainingCapacity();
            self.git_poller.deinit();
            self.git_log_page_poller.deinit();
            self.git_commit_files_poller.deinit();
            self.git_diff_poller.deinit();
            self.git_action_poller.deinit();
            self.vcs_graph_poller.deinit();
            self.git_branch.clear();
            self.clearGitCommits();
            self.ws_scan_active = false;
            self.ws_scan_cursor = 0;
            self.ws_scan_is_initial_open = false;
            self.ws_scan_ui_epoch +%= 1;
            return;
        }
        const allow_touch_seeds = if (self.ui_ctx.platform_ctx) |pctx| pctx.is_touch_mode else false;
        const ws_root = self.workspaceRoot();
        if (self.file_count == 0) {
            for (WORKSPACE_FILES) |seed| {
                if (!seed.isSpecial() and !allow_touch_seeds and !fileExistsInWorkspace(ws_root, seed.path)) continue;
                const idx = self.file_count;
                self.storeDynamicFileSlot(idx, seed.path, seed.language, seed.is_markdown_preview, seed.is_waveform_preview, seed.initial_source);
                if (seed.is_pdf_preview) {
                    self.files[idx].is_pdf_preview = true;
                    self.files[idx].name = "*PDF Preview*";
                    self.file_storage[idx].folder.set("*special*");
                    self.files[idx].folder = self.file_storage[idx].folder.slice();
                }
                if (seed.is_git_diff_preview) {
                    self.files[idx].is_git_diff_preview = true;
                    self.files[idx].name = "*Git Diff*";
                    self.file_storage[idx].folder.set("*special*");
                    self.files[idx].folder = self.file_storage[idx].folder.slice();
                }
                if (seed.is_vcs_graph_preview) {
                    self.files[idx].is_vcs_graph_preview = true;
                    self.files[idx].name = "*VCS Graph*";
                    self.file_storage[idx].folder.set("*special*");
                    self.files[idx].folder = self.file_storage[idx].folder.slice();
                }
                if (seed.is_app_preview) {
                    self.files[idx].is_app_preview = true;
                    self.files[idx].name = "*App Preview*";
                    self.file_storage[idx].folder.set("*special*");
                    self.files[idx].folder = self.file_storage[idx].folder.slice();
                }
                self.file_count = idx + 1;
                self.loadFileFromDiskOrFallback(idx);
            }
        } else {
            self.rebindDynamicFileSlices();
        }

        for (0..self.file_count) |i| {
            self.file_storage[i].seen_on_disk = false;
        }

        // Walk the workspace directory tree on disk in breadth-first sorted order so both empty
        // directories and source files up to depth 16 are discovered deterministically.
        self.beginWorkspaceScan(true, true, show_notice);
        if (@import("builtin").is_test or self.ui_ctx.platform_ctx == null) {
            _ = self.advanceWorkspaceScan(std.math.maxInt(u64));
            self.finishWorkspaceScan();
        } else {
            if (self.advanceWorkspaceScan(2_500_000)) {
                self.finishWorkspaceScan();
            } else {
                self.ws_scan_active = true;
                self.ws_scan_ui_epoch +%= 1;
                self.ws_scan_last_ui_sync_ms = @intCast(platform.profiler.nowNs() / std.time.ns_per_ms);
                if (self.ui_ctx.platform_ctx) |pctx| {
                    pctx.needs_continuous_redraw = true;
                }
            }
        }
    }

    pub const shouldIgnoreDirectoryName = workspace_fs.shouldIgnoreDirectoryName;
    pub const shouldIgnoreDirName = workspace_fs.shouldIgnoreDirName;
    pub const isDirectoryOnDisk = workspace_fs.isDirectoryOnDisk;
    pub const asciiLessThanIgnoreCaseSlice = workspace_fs.asciiLessThanIgnoreCaseSlice;

    fn scanSingleDirectoryLevel(
        self: *EditorState,
        rel_dir: []const u8,
        depth: usize,
        collect_files: bool,
    ) void {
        if (depth > 16) return;

        var dir_z: [512:0]u8 = @splat(0);
        const resolved_dir = self.resolveWorkspacePathZ(rel_dir, &dir_z) orelse return;

        const dirp = posix_dir.opendir(resolved_dir.ptr) orelse return;
        defer _ = posix_dir.closedir(dirp);

        const alloc = std.heap.c_allocator;
        var file_names: std.ArrayListUnmanaged(platform.InlineString(256)) = .empty;
        defer file_names.deinit(alloc);
        var dir_names: std.ArrayListUnmanaged(platform.InlineString(256)) = .empty;
        defer dir_names.deinit(alloc);

        while (posix_dir.readdir(dirp)) |ent| {
            const namlen: usize = @min(@as(usize, ent.d_namlen), ent.d_name.len);
            const name = ent.d_name[0..namlen];
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            // Skip symbolic links so we never traverse links to external volumes (e.g. /Volumes/...)
            if (ent.d_type == posix_dir.DT_LNK) continue;
            if (!collect_files and ent.d_type == posix_dir.DT_REG) continue;

            const effective_name = unwrapICloudPlaceholder(name) orelse name;

            var child_buf: [256:0]u8 = @splat(0);
            const child_slice = if (rel_dir.len == 0)
                std.fmt.bufPrint(child_buf[0..254], "{s}", .{effective_name}) catch continue
            else
                std.fmt.bufPrint(child_buf[0..254], "{s}/{s}", .{ rel_dir, effective_name }) catch continue;
            child_buf[child_slice.len] = 0;

            const is_dir = if (ent.d_type == posix_dir.DT_DIR)
                true
            else if (ent.d_type == 0) blk: {
                var full_child_z: [512:0]u8 = @splat(0);
                const fc = self.resolveWorkspacePathZ(child_slice, &full_child_z) orelse break :blk false;
                break :blk isDirectoryOnDisk(fc.ptr);
            } else false;

            if (is_dir) {
                if (shouldIgnoreDirectoryName(name)) continue;
                if (name.len < 256) {
                    var dn: platform.InlineString(256) = .{};
                    dn.set(name);
                    dir_names.append(alloc, dn) catch {};
                }
            } else if (collect_files) {
                if (effective_name.len < 256) {
                    var fn_item: platform.InlineString(256) = .{};
                    fn_item.set(effective_name);
                    file_names.append(alloc, fn_item) catch {};
                }
            }
        }

        // 1. Sort and register all immediate files in `rel_dir` FIRST so shallow files are prioritized
        if (collect_files and file_names.items.len > 0) {
            if (file_names.items.len > 1) {
                const InlineStrSort = struct {
                    pub fn lessThan(_: void, a: platform.InlineString(256), b: platform.InlineString(256)) bool {
                        return asciiLessThanIgnoreCaseSlice(a.slice(), b.slice());
                    }
                };
                std.mem.sort(platform.InlineString(256), file_names.items, {}, InlineStrSort.lessThan);
            }
            const unexpanded_deep_dir = (depth > 1 and !self.isFolderExpanded(rel_dir));
            for (file_names.items, 0..) |*fn_entry, fn_i| {
                if (fn_i > 0 and fn_entry.eql(file_names.items[fn_i - 1].slice())) continue;
                if (unexpanded_deep_dir and self.scanned_files_in_pass >= 4096) break;
                var child_buf: [256:0]u8 = @splat(0);
                const child_slice = if (rel_dir.len == 0)
                    std.fmt.bufPrint(child_buf[0..254], "{s}", .{fn_entry.slice()}) catch continue
                else
                    std.fmt.bufPrint(child_buf[0..254], "{s}/{s}", .{ rel_dir, fn_entry.slice() }) catch continue;
                self.registerDiscoveredWorkspaceFile(child_slice);
            }
        }

        // 2. Sort and queue immediate subdirectories into `self.folder_storage` for breadth-first traversal
        if (depth < 16 and dir_names.items.len > 0) {
            if (dir_names.items.len > 1) {
                var i: usize = 1;
                while (i < dir_names.items.len) : (i += 1) {
                    const cur = dir_names.items[i];
                    var j: usize = i;
                    while (j > 0 and asciiLessThanIgnoreCaseSlice(cur.slice(), dir_names.items[j - 1].slice())) : (j -= 1) {
                        dir_names.items[j] = dir_names.items[j - 1];
                    }
                    dir_names.items[j] = cur;
                }
            }
            for (dir_names.items) |*dn_entry| {
                var child_buf: [256:0]u8 = @splat(0);
                const child_slice = if (rel_dir.len == 0)
                    std.fmt.bufPrint(child_buf[0..254], "{s}", .{dn_entry.slice()}) catch continue
                else
                    std.fmt.bufPrint(child_buf[0..254], "{s}/{s}", .{ rel_dir, dn_entry.slice() }) catch continue;

                const child_hash = hashWorkspaceRelPath(child_slice);
                var exists = false;
                if (self.folder_path_index.get(child_hash)) |cached_u32| {
                    const cached_idx: usize = @intCast(cached_u32);
                    if (cached_idx < self.folder_count and self.folder_storage[cached_idx].eql(child_slice)) {
                        exists = true;
                    } else {
                        for (self.folder_storage[0..self.folder_count]) |*existing| {
                            if (existing.eql(child_slice)) {
                                exists = true;
                                break;
                            }
                        }
                    }
                } else if (self.folder_count > self.folder_path_index.count()) {
                    for (self.folder_storage[0..self.folder_count]) |*existing| {
                        if (existing.eql(child_slice)) {
                            exists = true;
                            break;
                        }
                    }
                }
                if (!exists) {
                    const f_idx = self.folder_count;
                    self.ensureFolderSlot(f_idx);
                    if (f_idx < self.folder_storage.len) {
                        self.folder_storage[f_idx].set(child_slice);
                        self.folder_count = f_idx + 1;
                        _ = self.folder_path_index.getOrPutValue(alloc, child_hash, @intCast(f_idx)) catch {};
                    }
                }
            }
        }
    }

    /// Starts a breadth-first workspace directory scan, immediately scanning the root level.
    pub fn beginWorkspaceScan(self: *EditorState, collect_files: bool, prune_unseen: bool, show_notice: bool) void {
        self.folder_count = 0;
        self.folder_path_index.clearRetainingCapacity();
        self.scanned_files_in_pass = 0;
        self.ws_scan_cursor = 0;
        self.ws_scan_collect_files = collect_files;
        self.ws_scan_prune_unseen = prune_unseen;
        self.ws_scan_show_notice = show_notice;
        self.workspace_tree_gen +%= 1;
        self.ws_scan_ui_epoch +%= 1;
        self.scanSingleDirectoryLevel("", 0, collect_files);
    }

    /// Advances the active breadth-first directory queue within `budget_ns` (`maxInt(u64)` runs synchronously).
    /// Returns `true` when all queued directories have been scanned.
    pub fn advanceWorkspaceScan(self: *EditorState, budget_ns: u64) bool {
        const infinite = (budget_ns == std.math.maxInt(u64));
        const t0: u64 = if (infinite) 0 else platform.profiler.nowNs();
        while (self.ws_scan_cursor < self.folder_count) {
            const q_idx = self.ws_scan_cursor;
            self.ws_scan_cursor += 1;
            var dir_buf: [256]u8 = undefined;
            const dslice = self.folder_storage[q_idx].slice();
            const dlen = @min(dslice.len, dir_buf.len);
            @memcpy(dir_buf[0..dlen], dslice[0..dlen]);
            const depth = 1 + std.mem.count(u8, dir_buf[0..dlen], "/");
            // Always scan expanded directories, shallow directories (depth <= 1), and all project
            // directories while total indexed files < 4096; unexpanded deep vendor/archive folders
            // in massive workspaces (e.g. Desktop) are scanned lazily on expand (`setFolderExpanded`).
            if (!(self.ws_scan_collect_files and self.scanned_files_in_pass >= 4096 and depth > 1 and !self.isFolderExpanded(dir_buf[0..dlen]))) {
                self.scanSingleDirectoryLevel(dir_buf[0..dlen], depth, self.ws_scan_collect_files);
            }
            if (!infinite and (platform.profiler.nowNs() - t0) >= budget_ns) {
                break;
            }
        }
        return self.ws_scan_cursor >= self.folder_count;
    }

    /// Finalizes a workspace scan: prunes deleted files, syncs git/watch signatures, and updates initial file/notice.
    pub fn finishWorkspaceScan(self: *EditorState) void {
        self.ws_scan_active = false;
        self.ws_scan_ui_epoch +%= 1;
        self.workspace_tree_gen +%= 1;

        const ws_root = self.workspaceRoot();
        const allow_touch_seeds = if (self.ui_ctx.platform_ctx) |pctx| pctx.is_touch_mode else false;

        if (self.ws_scan_prune_unseen and self.has_opened_workspace) {
            var any_seen = false;
            for (0..self.file_count) |i| {
                if (self.file_storage[i].seen_on_disk) {
                    any_seen = true;
                    break;
                }
            }
            if (any_seen) {
                var idx: usize = self.file_count;
                while (idx > 0) {
                    idx -= 1;
                    const wf = self.files[idx];
                    if (wf.isSpecial()) continue;
                    if (!self.file_storage[idx].seen_on_disk and !fileExistsInWorkspace(ws_root, wf.path)) {
                        self.removeWorkspaceFileSlot(idx);
                    }
                }
            } else if (!allow_touch_seeds) {
                var idx: usize = self.file_count;
                while (idx > 0) {
                    idx -= 1;
                    const wf = self.files[idx];
                    if (wf.isSpecial()) continue;
                    if (!fileExistsInWorkspace(ws_root, wf.path)) {
                        self.removeWorkspaceFileSlot(idx);
                    }
                }
            }
            _ = self.reloadModifiedOpenFiles();
            self.refreshGitStatus();
            self.syncWatchSignatures();
        }

        if (self.ws_scan_is_initial_open) {
            self.ws_scan_is_initial_open = false;
            if (self.has_opened_workspace and self.openBufferCount() == 0 and !self.isScratchDirty()) {
                var opened_initial = false;
                for (self.workspaceFiles(), 0..) |wf, idx| {
                    if (!wf.isSpecial() and !isBinaryExtension(wf.path)) {
                        self.openFile(idx);
                        opened_initial = true;
                        break;
                    }
                }
                if (!opened_initial) {
                    for (self.workspaceFiles(), 0..) |wf, idx| {
                        if (!wf.isSpecial()) {
                            self.openFile(idx);
                            break;
                        }
                    }
                }
            }
            var msg_buf: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(
                &msg_buf,
                "Opened workspace '{s}' ({d} files)",
                .{ self.workspaceName(), self.nonSpecialFileCount() },
            ) catch "Opened workspace";
            self.setStatusNotice(msg);
        } else if (self.ws_scan_show_notice) {
            self.ws_scan_show_notice = false;
            var msg_buf: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(
                &msg_buf,
                "Refreshed workspace ({d} files)",
                .{self.nonSpecialFileCount()},
            ) catch "Refreshed workspace files";
            self.setStatusNotice(msg);
        }
    }

    pub fn scanWorkspaceDirectories(self: *EditorState, collect_files: bool) void {
        self.ws_scan_active = false;
        self.beginWorkspaceScan(collect_files, false, false);
        _ = self.advanceWorkspaceScan(std.math.maxInt(u64));
    }

    pub const statMtimeHash = workspace_fs.statMtimeHash;

    pub fn computeWorkspaceTreeWatchSignature(self: *const EditorState) u64 {
        const base_watched_paths = [_][]const u8{
            ".",
            ".gitignore",
        };
        var sig: u64 = 0x9E37_79B9_7F4A_7C15;
        for (base_watched_paths, 0..) |wp, idx| {
            var wp_z: [512:0]u8 = @splat(0);
            const h = if (self.resolveWorkspacePathZ(wp, &wp_z)) |rz| statMtimeHash(rz.ptr) else 0;
            sig = (sig ^ (h +% (@as(u64, @intCast(idx)) *% 0x517C_C1B7_2722_0A95))) *% 0xBF58_476D_1CE4_E5B9;
        }
        // Stat up to 16 expanded workspace directories so newly created or deleted files in visible folders trigger a refresh without heavy syscall overhead on external volumes
        var watched_dirs: usize = 0;
        for (self.folder_storage[0..self.folder_count], 0..) |*dir_entry, idx| {
            if (watched_dirs >= 16) break;
            const dslice = dir_entry.slice();
            if (!self.isFolderExpanded(dslice)) continue;
            if (dslice.len > 0 and dslice.len < 254) {
                var dir_z: [512:0]u8 = @splat(0);
                const dh = if (self.resolveWorkspacePathZ(dslice, &dir_z)) |rz| statMtimeHash(rz.ptr) else 0;
                sig = (sig ^ (dh +% (@as(u64, @intCast(idx + 8)) *% 0x517C_C1B7_2722_0A95))) *% 0xBF58_476D_1CE4_E5B9;
                watched_dirs += 1;
            }
        }
        // Stat any open buffer files so external edits/deletions of open files are detected immediately
        var watched_files_buf: [256]usize = undefined;
        const watched_files = self.collectWatchedOpenFileIndices(&watched_files_buf);
        const ws_root = self.workspaceRoot();
        for (watched_files) |f_idx| {
            var file_z: [512:0]u8 = @splat(0);
            var fh: u64 = if (self.resolveWorkspacePathZ(self.files[f_idx].path, &file_z)) |rz|
                statMtimeHash(rz.ptr)
            else
                0;
            if (fh == 0 and fileExistsInWorkspace(ws_root, self.files[f_idx].path)) {
                fh = 0xA5A5_5A5A_F0F0_0F0F;
            }
            sig = (sig ^ (fh +% (@as(u64, @intCast(f_idx + 192)) *% 0x94D0_49BB_1331_11EB))) *% 0xBF58_476D_1CE4_E5B9;
        }
        return sig;
    }

    pub fn computeGitMetadataWatchSignature(self: *const EditorState) u64 {
        const git_watched_paths = [_][]const u8{
            ".git/index",
            ".git/HEAD",
            ".git/logs/HEAD",
            ".git/COMMIT_EDITMSG",
        };
        var sig: u64 = 0xD1B5_4A32_D192_ED03;
        for (git_watched_paths, 0..) |wp, idx| {
            var wp_z: [512:0]u8 = @splat(0);
            const h = if (self.resolveWorkspacePathZ(wp, &wp_z)) |rz| statMtimeHash(rz.ptr) else 0;
            sig = (sig ^ (h +% (@as(u64, @intCast(idx + 2)) *% 0x517C_C1B7_2722_0A95))) *% 0xBF58_476D_1CE4_E5B9;
        }
        return sig;
    }

    pub fn computeWorkspaceWatchSignature(self: *const EditorState) u64 {
        return self.computeWorkspaceTreeWatchSignature();
    }

    pub fn syncWatchSignatures(self: *EditorState) void {
        self.last_watch_sig = self.computeWorkspaceTreeWatchSignature();
        self.last_git_watch_sig = self.computeGitMetadataWatchSignature();
    }

    /// Collects all unique non-special file indices that are currently open in `open_buffers`,
    /// visible in any split pane, or referenced by an open Markdown preview buffer, sorted in
    /// ascending order in `O(open_buffers)` rather than scanning all `0..file_count` workspace files.
    fn collectWatchedOpenFileIndices(self: *const EditorState, out_buf: *[256]usize) []const usize {
        var count: usize = 0;
        const wfs = self.workspaceFiles();
        const Helper = struct {
            fn addUniqueSorted(buf: *[256]usize, cnt: *usize, idx: usize) void {
                for (0..cnt.*) |i| {
                    if (buf[i] == idx) return;
                    if (buf[i] > idx) {
                        if (cnt.* < buf.len) {
                            var j = cnt.*;
                            while (j > i) : (j -= 1) {
                                buf[j] = buf[j - 1];
                            }
                            buf[i] = idx;
                            cnt.* += 1;
                        }
                        return;
                    }
                }
                if (cnt.* < buf.len) {
                    buf[cnt.*] = idx;
                    cnt.* += 1;
                }
            }
            fn addCandidate(s: *const EditorState, files: []const SampleFile, buf: *[256]usize, cnt: *usize, raw_idx: usize) void {
                if (raw_idx >= files.len) return;
                const wf = &files[raw_idx];
                if (wf.is_markdown_preview) {
                    if (s.findMarkdownPreviewSourceIndexForBuffer(raw_idx)) |src_idx| {
                        if (src_idx < files.len and !files[src_idx].isSpecial()) {
                            addUniqueSorted(buf, cnt, src_idx);
                        }
                    }
                } else if (!wf.isSpecial()) {
                    addUniqueSorted(buf, cnt, raw_idx);
                }
            }
        };

        const open_n = self.openBufferCount();
        for (0..open_n) |b_i| {
            Helper.addCandidate(self, wfs, out_buf, &count, self.doc.open_buffers[b_i]);
        }
        for (0..MaxEditorPanes) |pane_i| {
            const t_n = @min(@as(usize, self.doc.panes[pane_i].tab_count), MaxTabsPerPane);
            for (0..t_n) |t_i| {
                Helper.addCandidate(self, wfs, out_buf, &count, self.doc.panes[pane_i].tabs[t_i]);
            }
        }
        return out_buf[0..count];
    }

    pub fn isAnyGitPollerBusy(self: *const EditorState) bool {
        return self.git_poller.isBusy() or
            self.git_log_page_poller.isBusy() or
            self.git_commit_files_poller.isBusy() or
            self.git_diff_poller.isBusy() or
            self.git_action_poller.isBusy() or
            self.vcs_graph_poller.isBusy() or
            self.plugins.plugin_poller_busy;
    }

    pub fn isGitDiffPreviewOpen(self: *const EditorState) bool {
        for (self.workspaceFiles(), 0..) |wf, i| {
            if (wf.is_git_diff_preview and (self.isBufferOpen(i) or self.bufferVisibleInPane(i) != null)) {
                return true;
            }
        }
        return false;
    }

    pub fn isVcsGraphPreviewOpen(self: *const EditorState) bool {
        for (self.workspaceFiles(), 0..) |wf, i| {
            if (wf.is_vcs_graph_preview and (self.isBufferOpen(i) or self.bufferVisibleInPane(i) != null)) {
                return true;
            }
        }
        return false;
    }

    fn pollGitSubsystems(self: *EditorState) bool {
        var git_updated = false;
        while (self.git_action_poller.poll()) |done| {
            if (done.reload_disk_after) {
                _ = self.reloadModifiedOpenFiles();
            }
            if (done.kind == .commit) {
                if (done.succeeded) {
                    _ = git_client.readBranchHeadFast(self.workspaceRoot(), &self.git_branch);
                    const br = self.git_branch.slice();
                    if (br.len > 0) {
                        var msg_buf: [96]u8 = undefined;
                        const msg = std.fmt.bufPrint(&msg_buf, "Committed changes on {s}", .{br}) catch "Committed changes";
                        self.setStatusNotice(msg);
                    } else {
                        self.setStatusNotice("Committed changes");
                    }
                } else if (done.error_summary.len > 0) {
                    var msg_buf: [144]u8 = undefined;
                    const msg = std.fmt.bufPrint(&msg_buf, "Git commit failed: {s}", .{done.error_summary.slice()}) catch "Git commit failed";
                    self.setStatusNotice(msg);
                } else {
                    self.setStatusNotice("Git commit failed");
                }
            } else if (!done.succeeded and done.error_summary.len > 0) {
                self.setStatusNotice(done.error_summary.slice());
            }
            if (!self.git_action_poller.isBusy()) {
                self.refreshGitStatus();
                if (self.isGitDiffPreviewOpen()) self.refreshActiveGitDiffContent();
                if (self.isVcsGraphPreviewOpen()) self.refreshActiveVcsGraphContent();
            }
            git_updated = true;
        }
        if (self.git_diff_poller.poll()) |payload| {
            self.git_diff_custom_text.set(payload);
            self.ui_ctx.last_diff_data = null;
            self.ui_ctx.last_diff_source_ptr = null;
            self.ui_ctx.last_diff_source_len = 0;
            git_updated = true;
        }
        if (self.vcs_graph_poller.poll()) |payload| {
            const sep = "---ZVCS_SEP---";
            var active_br: []const u8 = "main";
            var json_part = payload;
            if (std.mem.indexOf(u8, payload, sep)) |sep_idx| {
                const st_slice = payload[0..sep_idx];
                json_part = std.mem.trim(u8, payload[sep_idx + sep.len ..], " \t\r\n");
                if (std.mem.indexOf(u8, st_slice, "branch: ")) |br_pos| {
                    const rest = st_slice[br_pos + 8 ..];
                    const end_nl = std.mem.indexOfAny(u8, rest, " \r\n(") orelse rest.len;
                    const br = std.mem.trim(u8, rest[0..end_nl], " \t\r\n");
                    if (br.len > 0) active_br = br;
                }
            }
            if (json_part.len > 0) {
                ui.parseZigVcsJsonLog(json_part, active_br, &self.vcs_graph_data);
            } else {
                self.buildVcsGraphFromGitCommits();
            }
            git_updated = true;
        }
        {
            var refreshed_commits: std.ArrayListUnmanaged(GitCommitEntry) = .empty;
            var refreshed_has_more = false;
            if (self.git_poller.poll(
                std.heap.c_allocator,
                self.workspaceFiles(),
                &self.git_branch,
                self.git_file_statuses[0..self.file_count],
                &refreshed_commits,
                &refreshed_has_more,
            )) {
                self.mergeRefreshedGitCommits(&refreshed_commits, refreshed_has_more);
                // Re-snapshot watch signature after `git status` finishes so `.git/index` stat-cache updates
                // from our own git status poller do not trigger a redundant `refreshWorkspaceFiles` loop.
                self.syncWatchSignatures();
                git_updated = true;
            }
        }
        {
            var page_commits: std.ArrayListUnmanaged(GitCommitEntry) = .empty;
            var page_has_more = false;
            if (self.git_log_page_poller.poll(std.heap.c_allocator, &page_commits, &page_has_more)) {
                self.appendGitCommitPage(&page_commits, page_has_more);
                git_updated = true;
            }
        }
        if (self.git_commit_files_poller.poll(std.heap.c_allocator, self.git_commits_list.items)) {
            git_updated = true;
        }
        return git_updated;
    }

    /// Lightweight filesystem watcher polled during input frames (~800ms interval).
    /// Uses fast `stat` and file-existence checks on workspace directories, `.gitignore`, and tracked
    /// files, triggering `refreshWorkspaceFiles(false)` automatically when files are added, deleted, or ignored.
    pub fn pollWorkspaceWatch(self: *EditorState) void {
        if (self.ui_ctx.platform_ctx) |pctx| pctx.setWatchdogSubphase("poll:native_dialog");
        defer if (self.ui_ctx.platform_ctx) |pctx| pctx.setWatchdogSubphase("");
        if (self.ui_ctx.pass != .input or self.ui_ctx.in_settle_pass) return;
        if (self.pending_native_folder_pick) {
            self.pending_native_folder_pick = false;
            var picked_buf: [512]u8 = undefined;
            if (self.ui_ctx.pickFolderDialog(&picked_buf)) |picked| {
                _ = self.openWorkspaceDirectory(picked);
            }
        }
        if (self.pending_native_new_window_folder_pick) {
            self.pending_native_new_window_folder_pick = false;
            var picked_buf: [512]u8 = undefined;
            if (self.ui_ctx.pickFolderDialog(&picked_buf)) |picked| {
                _ = self.createNewWindow(picked);
            }
        }
        if (self.pending_native_image_pick) {
            self.pending_native_image_pick = false;
            const target_slot = self.pending_native_image_slot;
            self.pending_native_image_slot = null;
            const target_sess: *agy_client.AgySession = if (target_slot) |slot|
                (if (slot < self.agent_sessions.len) &self.agent_sessions[slot] else &self.agy)
            else
                &self.agy;
            if (self.ui_ctx.platform_ctx != null) {
                var picked_buf: [512]u8 = undefined;
                if (self.ui_ctx.pickFileDialog(&picked_buf)) |picked| {
                    _ = self.attachImageFileToAgySession(target_sess, picked);
                } else {
                    self.setStatusNotice("Image attachment cancelled");
                }
            }
        }
        if (self.file_count > 0 and self.files[0].path.ptr != @as([*:0]const u8, @ptrCast(&self.file_storage[0].path_buf))) {
            self.rebindDynamicFileSlices();
        }

        const now_ms: i64 = @intCast(platform.profiler.nowNs() / std.time.ns_per_ms);
        const is_scrolling = (self.ui_ctx.scroll_dy != 0 or self.ui_ctx.scroll_dx != 0);

        // Poll active agent sessions (Antigravity local socket & Codex JSON-RPC stdio pipes) across the side panel and all active `*agent-N*` buffers
        if (self.ui_ctx.platform_ctx) |pctx| pctx.setWatchdogSubphase("poll:agy");
        var any_agy_changed = false;
        var any_agy_provider = (self.agy.provider == .antigravity) or (self.supercomplete.pending_trigger_ms > 0);
        for (0..self.agent_slot_used.len) |a_i| {
            if (self.agent_slot_used[a_i] and self.agent_sessions[a_i].provider == .antigravity) {
                any_agy_provider = true;
                break;
            }
        }
        if (self.agent_pkg_installer.poll()) |inst_res| {
            self.setStatusNotice(inst_res.summary.slice());
            if (inst_res.ok) {
                self.agy.last_connect_attempt_ms = 0;
                self.agy.hub_spawn_attempted = false;
                for (0..self.agent_slot_used.len) |a_i| {
                    if (!self.agent_slot_used[a_i]) continue;
                    self.agent_sessions[a_i].last_connect_attempt_ms = 0;
                    self.agent_sessions[a_i].hub_spawn_attempted = false;
                }
            }
            any_agy_changed = true;
        }
        if (self.agent_pkg_installer.isBusy()) {
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
        }

        if (self.hub_poller.poll()) |res| {
            if (res.found) {
                if (self.agy.provider == .antigravity) {
                    self.agy.ls_port = res.ls_port;
                    self.agy.alt_port = res.alt_port;
                    self.agy.csrf_buf = res.csrf_buf;
                    self.agy.csrf_len = res.csrf_len;
                    self.agy.last_connect_attempt_ms = 0;
                    self.agy.setStatus("Connected to Hub");
                }
                self.supercomplete.ls_port = res.ls_port;
                self.supercomplete.alt_port = res.alt_port;
                self.supercomplete.csrf_buf = res.csrf_buf;
                self.supercomplete.csrf_len = res.csrf_len;
                for (0..self.agent_slot_used.len) |a_i| {
                    if (self.agent_slot_used[a_i] and self.agent_sessions[a_i].provider == .antigravity) {
                        self.agent_sessions[a_i].ls_port = res.ls_port;
                        self.agent_sessions[a_i].alt_port = res.alt_port;
                        self.agent_sessions[a_i].csrf_buf = res.csrf_buf;
                        self.agent_sessions[a_i].csrf_len = res.csrf_len;
                        self.agent_sessions[a_i].last_connect_attempt_ms = 0;
                        self.agent_sessions[a_i].setStatus("Connected to Hub");
                    }
                }
                self.syncAgyHubState();
                any_agy_changed = true;
            } else if (res.spawned_hub) {
                if (self.agy.provider == .antigravity) {
                    self.agy.hub_spawn_attempted = true;
                    self.agy.active_poll_frames = @max(self.agy.active_poll_frames, 240);
                    self.agy.setStatus("Starting Antigravity Hub...");
                }
                any_agy_changed = true;
            }
        }
        self.syncAgyHubState();
        const any_agent_ui_active = self.isAnyAgentUiActive();
        if (!@import("builtin").is_test and
            any_agy_provider and
            !self.supercomplete.isConnected() and
            (!(self.agy.provider == .antigravity and self.agy.isProcessAlive())) and
            (any_agent_ui_active or self.supercomplete.pending_trigger_ms > 0 or self.agy.active_poll_frames > 0) and
            self.hub_poller.canRequest(now_ms, self.agy.hub_spawn_attempted))
        {
            _ = self.hub_poller.request(now_ms, !self.agy.hub_spawn_attempted);
        }
        if (!@import("builtin").is_test and any_agent_ui_active and !self.anyModelsAttemptedFor(self.agy.provider)) {
            if (self.agy.provider == .antigravity) {
                self.agy.ensureModelsLoaded();
            }
        }
        if (self.agy.pollWithHint(now_ms, is_scrolling)) {
            any_agy_changed = true;
        }
        var any_agy_active = self.hub_poller.isBusy() or
            (self.agy.is_running_turn and !self.agy.pending_question.active) or
            self.agy.hasInFlightIo() or
            self.agy.active_poll_frames > 0 or
            self.agy.scroll_to_bottom_frames > 0;
        var any_turn_completed = self.agy.turn_completed_flag;
        if (self.agy.turn_completed_flag) self.agy.turn_completed_flag = false;

        for (0..self.agent_slot_used.len) |a_i| {
            if (!self.agent_slot_used[a_i]) continue;
            var sess = &self.agent_sessions[a_i];
            if (sess.pollWithHint(now_ms, is_scrolling)) {
                any_agy_changed = true;
            }
            if ((sess.is_running_turn and !sess.pending_question.active) or
                sess.hasInFlightIo() or
                sess.active_poll_frames > 0 or
                sess.scroll_to_bottom_frames > 0)
            {
                any_agy_active = true;
            }
            if (sess.turn_completed_flag) {
                sess.turn_completed_flag = false;
                any_turn_completed = true;
            }
        }
        self.syncAgyHubState();

        if (any_agy_changed) {
            if (self.ui_ctx.reconciler != null) self.ui_ctx.notifyStateChanged() else self.ui_ctx.invalidateWindow();
        }
        if (any_agy_active) {
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
        }
        if (any_turn_completed) {
            if (self.has_opened_workspace) {
                self.refreshWorkspaceFiles(false);
                self.agy.syncWorkspaceRoot(self.workspaceRoot());
                self.syncAgyHubState();
            }
            if (self.ui_ctx.reconciler != null) self.ui_ctx.notifyStateChanged() else self.ui_ctx.invalidateWindow();
        }

        // Poll active task execution context incrementally
        if (self.ui_ctx.platform_ctx) |pctx| pctx.setWatchdogSubphase("poll:tasks");
        self.task_runner.poll(self);
        if (self.task_runner.is_running) {
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
        }

        // Poll background WasmShell & embedded Zsh workers (hidden bottom terminal & background *terminal-N* tabs)
        var any_wasm_job_done = false;
        if (self.vterm.wasm_shell_active or self.vterm.native_zsh != null) {
            const bottom_term_hidden = !self.doc.show_bottom_panel or self.doc.bottom_panel_tab != 0;
            if (bottom_term_hidden) {
                _ = self.vterm.poll();
            }
            if ((self.vterm.wasm_shell_active and self.vterm.wasm_shell.isBusy()) or
                (self.vterm.native_zsh != null and self.vterm.native_zsh.?.hasActiveJob()))
            {
                if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            }
            if (self.vterm.wasm_shell_active and self.vterm.wasm_shell.takeCompletedFlag()) {
                any_wasm_job_done = true;
            }
        }
        const wfs_terms = self.workspaceFiles();
        const p_count_terms = self.paneCount();
        for (self.term_vterms, 0..) |*tvt, ti| {
            if (ti >= self.term_slot_used.len or !self.term_slot_used[ti]) continue;
            if (!tvt.wasm_shell_active and tvt.native_zsh == null) continue;
            var is_visible = false;
            for (0..p_count_terms) |p_idx| {
                if (self.paneActiveFile(p_idx)) |pf_idx| {
                    if (pf_idx < wfs_terms.len and wfs_terms[pf_idx].is_terminal and wfs_terms[pf_idx].terminal_slot == ti) {
                        is_visible = true;
                        break;
                    }
                }
            }
            if (!is_visible) {
                _ = tvt.poll();
            }
            if ((tvt.wasm_shell_active and tvt.wasm_shell.isBusy()) or
                (tvt.native_zsh != null and tvt.native_zsh.?.hasActiveJob()))
            {
                if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            }
            if (tvt.wasm_shell_active and tvt.wasm_shell.takeCompletedFlag()) {
                any_wasm_job_done = true;
            }
        }
        if (any_wasm_job_done) {
            if (self.has_opened_workspace) {
                self.refreshWorkspaceFiles(false);
            }
            if (self.ui_ctx.reconciler != null) self.ui_ctx.notifyStateChanged() else self.ui_ctx.invalidateWindow();
        }

        // Poll non-blocking Git status / commit log / diff / action pipes every input frame
        // (including when !has_opened_workspace if a poller was started explicitly in tests).
        if (self.has_opened_workspace or self.isAnyGitPollerBusy()) {
            if (self.ui_ctx.platform_ctx) |pctx| pctx.setWatchdogSubphase("poll:git");
            if (self.pollGitSubsystems()) {
                if (self.ui_ctx.reconciler != null) self.ui_ctx.notifyStateChanged() else self.ui_ctx.invalidateWindow();
            }
            if (self.isAnyGitPollerBusy()) {
                if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            }
        }

        // When no workspace directory is opened, do not watch or poll filesystem/git
        if (!self.has_opened_workspace) {
            if (self.plugins.plugin_poller_busy) {
                self.plugins.pollPluginsInputPass(self);
            }
            return;
        }

        // Poll Antigravity Supercomplete only when a debounced trigger or active socket stream is in flight
        if (self.ui_ctx.platform_ctx) |pctx| pctx.setWatchdogSubphase("poll:supercomplete");
        self.supercomplete.enabled = self.doc.supercomplete_enabled;
        if (self.supercomplete.enabled and (self.supercomplete.pending_trigger_ms > 0 or self.supercomplete.sock_fd >= 0 or self.supercomplete.active_poll_frames > 0)) {
            if (self.activeFileIndex()) |f_idx| {
                const wf = self.workspaceFiles()[f_idx];
                if (!wf.isSpecial()) {
                    self.ensureFileLoaded(f_idx);
                    const buf = &self.buffers[f_idx];
                    const lc = buf.offsetToLineCol(buf.cursor);
                    var uri_buf: [384]u8 = undefined;
                    const ws_root = self.workspaceRoot();
                    const uri_prefix = if (ws_root.len > 0 and ws_root[0] == '/') "file://" else "file:///";
                    const abs_uri = std.fmt.bufPrint(&uri_buf, "{s}{s}/{s}", .{ uri_prefix, ws_root, wf.path }) catch "file:///workspace/file";
                    const lang_id = switch (wf.language) {
                        .zig => "zig",
                        .cpp => "cpp",
                        .java => "java",
                        .go => "go",
                        .systemverilog => "systemverilog",
                        .rust => "rust",
                        .python => "python",
                        .typescript => "typescript",
                        .vhdl => "vhdl",
                        .chisel => "scala",
                        .devicetree => "devicetree",
                        .markdown => "markdown",
                        .json => "json",
                        .bash => "shellscript",
                        .plain => "plaintext",
                    };
                    if (self.supercomplete.poll(
                        now_ms,
                        f_idx,
                        abs_uri,
                        lang_id,
                        buf.slice(),
                        buf.cursor,
                        lc.line,
                        lc.col,
                        buf.edit_version,
                    )) {
                        if (self.ui_ctx.reconciler != null) self.ui_ctx.notifyStateChanged() else self.ui_ctx.invalidateWindow();
                    }
                }
            } else {
                const buf = &self.scratch_buf;
                const lc = buf.offsetToLineCol(buf.cursor);
                var scratch_uri_buf: [384]u8 = undefined;
                const ws_root = self.workspaceRoot();
                const uri_prefix = if (ws_root.len > 0 and ws_root[0] == '/') "file://" else "file:///";
                const scratch_uri = std.fmt.bufPrint(&scratch_uri_buf, "{s}{s}/scratch.md", .{ uri_prefix, ws_root }) catch "file:///workspace/scratch.md";
                if (self.supercomplete.poll(
                    now_ms,
                    999,
                    scratch_uri,
                    "markdown",
                    buf.slice(),
                    buf.cursor,
                    lc.line,
                    lc.col,
                    buf.edit_version,
                )) {
                    if (self.ui_ctx.reconciler != null) self.ui_ctx.notifyStateChanged() else self.ui_ctx.invalidateWindow();
                }
            }
            if (self.supercomplete.sock_fd >= 0 or self.supercomplete.pending_trigger_ms > 0 or self.supercomplete.active_poll_frames > 0) {
                if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            }
        }

        // Poll dynamically loaded `.dylib` plugins (hot-reload check + non-blocking I/O pollers)
        if (self.ui_ctx.platform_ctx) |pctx| pctx.setWatchdogSubphase("poll:plugins");
        self.plugins.pollPluginsInputPass(self);

        // Advance active incremental workspace indexing in ~1.2ms slices without blocking frames
        if (self.ws_scan_active) {
            if (!is_scrolling) {
                if (self.advanceWorkspaceScan(1_200_000)) {
                    self.finishWorkspaceScan();
                    if (self.ui_ctx.reconciler != null) self.ui_ctx.notifyStateChanged() else self.ui_ctx.invalidateWindow();
                } else if (now_ms - self.ws_scan_last_ui_sync_ms >= 180 or self.ws_scan_last_ui_sync_ms == 0) {
                    self.ws_scan_last_ui_sync_ms = now_ms;
                    self.ws_scan_ui_epoch +%= 1;
                    if (self.ws_scan_is_initial_open or self.ws_scan_show_notice) {
                        var prog_buf: [96]u8 = undefined;
                        const pmsg = std.fmt.bufPrint(
                            &prog_buf,
                            "Indexing '{s}'... ({d} files)",
                            .{ self.workspaceName(), self.nonSpecialFileCount() },
                        ) catch "Indexing workspace...";
                        self.setStatusNotice(pmsg);
                    }
                    if (self.ui_ctx.reconciler != null) self.ui_ctx.notifyStateChanged() else self.ui_ctx.invalidateWindow();
                }
            }
            if (self.ws_scan_active) {
                if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            }
            return;
        }

        // Defer synchronous filesystem/directory sweeps while the user is actively scrolling a buffer
        if (is_scrolling) return;

        const watch_interval_ms: i64 = if (any_agy_active) 4000 else 2000;
        if (self.last_watch_poll_ms != 0 and now_ms - self.last_watch_poll_ms < watch_interval_ms) return;
        self.last_watch_poll_ms = now_ms;

        if (self.ui_ctx.platform_ctx) |pctx| pctx.setWatchdogSubphase("poll:fs_watch");
        const reloaded = self.reloadModifiedOpenFiles();
        const sig = self.computeWorkspaceWatchSignature();
        const git_sig = self.computeGitMetadataWatchSignature();
        if (self.last_watch_sig == 0) {
            self.last_watch_sig = sig;
            self.last_git_watch_sig = git_sig;
            if (reloaded > 0) {
                self.refreshGitStatus();
                if (self.ui_ctx.reconciler != null) self.ui_ctx.notifyStateChanged() else self.ui_ctx.invalidateWindow();
            }
            return;
        }
        if (sig != self.last_watch_sig) {
            self.last_watch_sig = sig;
            self.last_git_watch_sig = git_sig;
            self.refreshWorkspaceFiles(false);
            self.agy.syncWorkspaceRoot(self.workspaceRoot());
            if (self.ui_ctx.reconciler != null) self.ui_ctx.notifyStateChanged() else self.ui_ctx.invalidateWindow();
        } else {
            const git_changed = (self.last_git_watch_sig != 0 and git_sig != self.last_git_watch_sig);
            self.last_git_watch_sig = git_sig;
            if (git_changed or reloaded > 0) {
                self.refreshGitStatus();
                if (self.ui_ctx.reconciler != null) self.ui_ctx.notifyStateChanged() else self.ui_ctx.invalidateWindow();
            }
        }
    }

    /// Populates `ctx.breadcrumbs` with a zero-allocation snapshot of active file, buffer metrics,
    /// split-pane topology, and UI flags for post-mortem stall & crash analysis.
    pub fn syncCrashBreadcrumbs(self: *const EditorState, ctx: *PlatformContext) void {
        const bc = &ctx.breadcrumbs;
        if (self.activeFileIndex()) |idx| {
            if (idx < self.fileCount() and idx < self.buffers.len) {
                ctx.setBreadcrumbActiveFile(self.files[idx].path);
                if (idx < self.buffer_initialized.len and self.buffer_initialized[idx]) {
                    const buf = &self.buffers[idx];
                    bc.active_buffer_bytes = @intCast(@min(buf.len, std.math.maxInt(u32)));
                    bc.active_buffer_lines = @intCast(@min(buf.lineCount(), std.math.maxInt(u32)));
                    bc.active_cursor_offset = @intCast(@min(buf.cursor, std.math.maxInt(u32)));
                } else {
                    bc.active_buffer_bytes = 0;
                    bc.active_buffer_lines = 0;
                    bc.active_cursor_offset = 0;
                }
            }
        } else {
            ctx.setBreadcrumbActiveFile("*scratch*");
            bc.active_buffer_bytes = @intCast(@min(self.scratch_buf.len, std.math.maxInt(u32)));
            bc.active_buffer_lines = @intCast(@min(self.scratch_buf.lineCount(), std.math.maxInt(u32)));
            bc.active_cursor_offset = @intCast(@min(self.scratch_buf.cursor, std.math.maxInt(u32)));
        }

        var dirty_count: u16 = if (self.isScratchDirty()) 1 else 0;
        const limit = @min(self.fileCount(), self.buffers.len);
        for (0..limit) |idx| {
            if (self.isFileDirty(idx)) dirty_count +|= 1;
        }
        bc.dirty_buffer_count = dirty_count;
        bc.open_file_count = self.doc.open_buffer_count;
        bc.workspace_file_count = @intCast(@min(self.fileCount(), std.math.maxInt(u32)));
        bc.active_pane = @intCast(@min(self.doc.split_tree.activePaneIndex(), std.math.maxInt(u8)));
        bc.pane_count = self.doc.split_tree.pane_count;
        bc.active_sidebar_view = self.doc.active_sidebar_view;

        var flags: u16 = 0;
        if (self.doc.show_sidebar) flags |= platform.app_api.CrashBreadcrumbs.FlagShowSidebar;
        if (self.doc.show_bottom_panel) flags |= platform.app_api.CrashBreadcrumbs.FlagShowBottomPanel;
        if (self.doc.show_agent_panel) flags |= platform.app_api.CrashBreadcrumbs.FlagShowAgentPanel;
        if (self.doc.show_minimap) flags |= platform.app_api.CrashBreadcrumbs.FlagShowMinimap;
        if (self.doc.show_command_palette) flags |= platform.app_api.CrashBreadcrumbs.FlagShowCommandPalette;
        if (self.context_menu.open) flags |= platform.app_api.CrashBreadcrumbs.FlagContextMenuOpen;
        if (self.agy.is_running_turn or self.agy.sock_fd >= 0) flags |= platform.app_api.CrashBreadcrumbs.FlagAgyActive;
        if (self.isAnyGitPollerBusy()) flags |= platform.app_api.CrashBreadcrumbs.FlagGitBusy;
        if (self.task_runner.is_running) flags |= platform.app_api.CrashBreadcrumbs.FlagTaskRunning;
        if (self.supercomplete.sock_fd >= 0 or self.supercomplete.pending_trigger_ms > 0) {
            flags |= platform.app_api.CrashBreadcrumbs.FlagSupercompleteActive;
        }
        bc.app_flags = flags;
    }

    /// Writes unsaved dirty buffers into `recovery_dir` using zero heap allocations
    /// so it can run safely from the watchdog `SIGUSR1` handler on a stalled frame.
    pub fn dumpCrashRecovery(self: *const EditorState, recovery_dir: []const u8) usize {
        if (recovery_dir.len == 0 or recovery_dir.len >= 320) return 0;
        var dir_z: [512:0]u8 = @splat(0);
        @memcpy(dir_z[0..recovery_dir.len], recovery_dir);
        dir_z[recovery_dir.len] = 0;
        _ = platform.fs_util.mkdir(&dir_z, 0o755);

        var written: usize = 0;
        const clean_dir = std.mem.trimEnd(u8, recovery_dir, "/\\");
        const max_files = @min(@min(self.fileCount(), self.buffers.len), 4096);
        for (0..max_files) |idx| {
            if (!self.isFileDirty(idx)) continue;
            if (self.files[idx].isSpecial()) continue;

            var name_buf: [256]u8 = undefined;
            var name_len: usize = 0;
            for (self.files[idx].path) |ch| {
                if (ch == '/' or ch == '\\') {
                    if (name_len + 2 > name_buf.len) break;
                    name_buf[name_len] = '_';
                    name_buf[name_len + 1] = '_';
                    name_len += 2;
                } else {
                    if (name_len + 1 > name_buf.len) break;
                    name_buf[name_len] = if (ch == ':') '_' else ch;
                    name_len += 1;
                }
            }
            if (name_len == 0) continue;

            var path_z: [640:0]u8 = @splat(0);
            const full_path = std.fmt.bufPrint(
                path_z[0 .. path_z.len - 1],
                "{s}/{s}",
                .{ clean_dir, name_buf[0..name_len] },
            ) catch continue;
            path_z[full_path.len] = 0;
            if (platform.fs_util.writeRawFileZ(&path_z, self.buffers[idx].slice())) {
                written += 1;
            }
        }

        if (self.isScratchDirty()) {
            var scratch_z: [640:0]u8 = @splat(0);
            if (std.fmt.bufPrint(scratch_z[0 .. scratch_z.len - 1], "{s}/__scratch__.md", .{clean_dir})) |sp| {
                scratch_z[sp.len] = 0;
                if (platform.fs_util.writeRawFileZ(&scratch_z, self.scratch_buf.slice())) {
                    written += 1;
                }
            } else |_| {}
        }
        return written;
    }

    // ========================================================================
    // Multi-Tab & Recursive Binary Split Tree Management
    // ========================================================================

    pub fn isRightPaneSlot(pane_slot: usize) bool {
        return pane_slot >= MaxEditorPanes and pane_slot < MaxTotalPanes;
    }

    pub fn paneCount(self: *const EditorState) usize {
        return std.math.clamp(@as(usize, self.doc.split_tree.pane_count), 1, MaxEditorPanes);
    }

    pub fn rightPaneCount(self: *const EditorState) usize {
        return std.math.clamp(@as(usize, self.doc.right_split_tree.pane_count), 1, MaxRightPanes);
    }

    pub fn activePaneIndex(self: *const EditorState) usize {
        return self.doc.split_tree.activePaneIndex();
    }

    pub fn activeRightPaneSlot(self: *const EditorState) usize {
        return MaxEditorPanes + self.doc.right_split_tree.activePaneIndex();
    }

    pub fn effectiveActivePaneSlot(self: *const EditorState) usize {
        if (self.doc.show_agent_panel and self.doc.right_panel_active) {
            return self.activeRightPaneSlot();
        }
        return self.activePaneIndex();
    }

    pub fn setActivePaneSlot(self: *EditorState, pane_slot: usize) void {
        const prev_slot = self.effectiveActivePaneSlot();
        if (isRightPaneSlot(pane_slot)) {
            const rel = @min(pane_slot - MaxEditorPanes, self.rightPaneCount() - 1);
            self.doc.right_panel_active = true;
            self.doc.right_split_tree.active_pane = @intCast(rel);
        } else {
            const clamped = @min(pane_slot, self.paneCount() - 1);
            self.doc.right_panel_active = false;
            self.doc.split_tree.active_pane = @intCast(clamped);
        }
        if (self.effectiveActivePaneSlot() != prev_slot) {
            self.ui_ctx.requestNextFrame();
        }
    }

    pub fn paneGroupPtr(self: *EditorState, pane_slot: usize) ?*EditorPaneGroup {
        if (isRightPaneSlot(pane_slot)) {
            return &self.doc.right_panes[pane_slot - MaxEditorPanes];
        }
        if (pane_slot < MaxEditorPanes) {
            return &self.doc.panes[pane_slot];
        }
        return null;
    }

    pub fn paneGroupConst(self: *const EditorState, pane_slot: usize) ?*const EditorPaneGroup {
        if (isRightPaneSlot(pane_slot)) {
            return &self.doc.right_panes[pane_slot - MaxEditorPanes];
        }
        if (pane_slot < MaxEditorPanes) {
            return &self.doc.panes[pane_slot];
        }
        return null;
    }

    pub fn editorWidgetIdForPane(pane_idx: usize) ui.WidgetId {
        const clamped = @min(pane_idx, MaxTotalPanes - 1);
        return ui.id(PANE_EDITOR_IDS[clamped]);
    }

    pub fn activeEditorWidgetId(self: *const EditorState) ui.WidgetId {
        return editorWidgetIdForPane(self.effectiveActivePaneSlot());
    }

    /// Returns `true` when keyboard focus is inside the bottom-panel `VTerm` (`workbench_vterm`)
    /// or inside a split editor pane whose active buffer is a `*terminal-N*` buffer.
    pub fn isTerminalFocused(self: *const EditorState) bool {
        const fid = self.ui_ctx.focused_id;
        if (fid == ui.id("workbench_vterm")) return true;
        const p_count = self.paneCount();
        const wfs = self.workspaceFiles();
        for (0..p_count) |p_idx| {
            if (fid == editorWidgetIdForPane(p_idx)) {
                if (self.paneActiveFile(p_idx)) |f_idx| {
                    if (f_idx < wfs.len and wfs[f_idx].is_terminal) return true;
                }
            }
        }
        if (self.doc.show_agent_panel) {
            const rp_count = self.rightPaneCount();
            for (0..rp_count) |r_idx| {
                const slot = MaxEditorPanes + r_idx;
                if (fid == editorWidgetIdForPane(slot)) {
                    if (self.paneActiveFile(slot)) |f_idx| {
                        if (f_idx < wfs.len and wfs[f_idx].is_terminal) return true;
                    }
                }
            }
        }
        return false;
    }

    pub fn ensureValidSplitTree(self: *EditorState) void {
        self.doc.split_tree.ensureValid();
        self.doc.right_split_tree.ensureValid();
    }

    pub fn paneActiveFile(self: *const EditorState, pane_idx: usize) ?usize {
        const pg = self.paneGroupConst(pane_idx) orelse return null;
        return pg.activeItem(self.fileCount());
    }

    pub fn activeFileIndex(self: *const EditorState) ?usize {
        return self.paneActiveFile(self.effectiveActivePaneSlot());
    }

    pub fn isBufferWordWrap(self: *const EditorState, file_idx_opt: ?usize) bool {
        if (file_idx_opt) |f_idx| {
            if (f_idx < self.files.len) {
                const override = self.buffer_word_wrap[f_idx];
                if (override == 1) return false;
                if (override == 2) return true;
                return self.files[f_idx].language == .markdown;
            }
        }
        return self.scratch_word_wrap;
    }

    pub fn toggleBufferWordWrap(self: *EditorState, file_idx_opt: ?usize) bool {
        const cur = self.isBufferWordWrap(file_idx_opt);
        const new_val = !cur;
        if (file_idx_opt) |f_idx| {
            if (f_idx < self.files.len) {
                self.buffer_word_wrap[f_idx] = if (new_val) 2 else 1;
            }
        } else {
            self.scratch_word_wrap = new_val;
        }
        return new_val;
    }

    pub fn activeEditorBuffer(self: *EditorState) *ui.CodeEditorBuffer(BufferCapacity) {
        if (self.activeFileIndex()) |f_idx| {
            const clamped = f_idx % self.fileCount();
            self.ensureFileLoaded(clamped);
            return &self.buffers[clamped];
        }
        return &self.scratch_buf;
    }

    pub fn openBufferCount(self: *const EditorState) usize {
        return @min(@as(usize, self.doc.open_buffer_count), @min(MaxOpenBuffers, self.fileCount()));
    }

    pub fn isBufferOpen(self: *const EditorState, file_idx: usize) bool {
        const count = self.openBufferCount();
        const total = self.fileCount();
        for (0..count) |i| {
            if (@as(usize, self.doc.open_buffers[i]) % total == file_idx) return true;
        }
        return false;
    }

    /// Returns the 1-based window index (`1..pane_count`) if `file_idx` is currently displayed in any split pane.
    pub fn bufferVisibleInPane(self: *const EditorState, file_idx: usize) ?usize {
        const p_count = self.paneCount();
        for (0..p_count) |p_idx| {
            if (self.paneActiveFile(p_idx)) |f| {
                if (f == file_idx) return p_idx;
            }
        }
        return null;
    }

    pub fn ensureBufferInOpenList(self: *EditorState, file_idx_raw: usize) void {
        const total = self.fileCount();
        if (total == 0) return;
        const file_idx: u16 = @intCast(file_idx_raw % total);
        self.ensureFileLoaded(file_idx);
        const count = self.openBufferCount();
        for (0..count) |i| {
            if (self.doc.open_buffers[i] == file_idx) return;
        }
        if (count < @min(MaxOpenBuffers, total)) {
            self.doc.open_buffers[count] = file_idx;
            self.doc.open_buffer_count = @intCast(count + 1);
        } else if (count > 0) {
            self.doc.open_buffers[count - 1] = file_idx;
        }
    }

    /// Kills/closes `file_idx` from the global open buffers list and switches any split window
    /// displaying `file_idx` to the next open buffer.
    pub fn killBuffer(self: *EditorState, file_idx_raw: usize) void {
        const total = self.fileCount();
        if (total == 0) return;
        const file_idx = file_idx_raw % total;
        if (file_idx < self.file_count and (self.files[file_idx].is_terminal or self.files[file_idx].is_agent or self.files[file_idx].is_bound_markdown_preview) and self.file_count > 1) {
            self.removeWorkspaceFileSlot(file_idx);
            return;
        }
        self.killBufferWithoutRemovingSlot(file_idx);
    }

    fn killBufferWithoutRemovingSlot(self: *EditorState, file_idx_raw: usize) void {
        const file_idx: u16 = @intCast(file_idx_raw % self.fileCount());
        const count = self.openBufferCount();
        var found_slot: ?usize = null;
        for (0..count) |i| {
            if (self.doc.open_buffers[i] == file_idx) {
                found_slot = i;
                break;
            }
        }

        if (found_slot) |slot| {
            var i = slot;
            while (i + 1 < count) : (i += 1) {
                self.doc.open_buffers[i] = self.doc.open_buffers[i + 1];
            }
            self.doc.open_buffer_count = @intCast(count - 1);
        }

        const new_count = self.openBufferCount();
        const p_count = self.paneCount();
        for (0..p_count) |p_idx| {
            if (self.paneActiveFile(p_idx) == @as(usize, file_idx)) {
                if (new_count > 0) {
                    const replacement_slot = if (found_slot) |s| @min(s, new_count - 1) else 0;
                    const next_file = self.doc.open_buffers[replacement_slot];
                    self.doc.panes[p_idx].setSingleItem(next_file);
                } else {
                    self.doc.panes[p_idx].clear();
                }
            }
        }

        if (self.activeFileIndex()) |f_idx| {
            self.syncCursorTelemetry(f_idx);
        }
        self.ui_ctx.focused_id = self.activeEditorWidgetId();
        self.ui_ctx.requestNextFrame();
    }

    /// Switches the buffer shown in the currently focused split window (`openFile`).
    pub fn openFile(self: *EditorState, file_idx: usize) void {
        self.openFileInPane(self.effectiveActivePaneSlot(), file_idx);
    }

    /// Switches `pane_idx_raw` (center or right-panel slot) to display `file_idx_raw`.
    pub fn openFileInPane(self: *EditorState, pane_idx_raw: usize, file_idx_raw: usize) void {
        self.ensureValidSplitTree();
        const total = self.fileCount();
        if (total == 0) return;
        const pane_idx: usize = if (isRightPaneSlot(pane_idx_raw))
            MaxEditorPanes + @min(pane_idx_raw - MaxEditorPanes, self.rightPaneCount() - 1)
        else
            @min(pane_idx_raw, self.paneCount() - 1);
        const file_idx: u16 = @intCast(file_idx_raw % total);
        self.setActivePaneSlot(pane_idx);

        const wf = self.workspaceFiles()[file_idx];
        if (wf.language == .markdown and !wf.is_markdown_preview) {
            self.doc.md_preview_source_idx = file_idx;
        }
        if (isWaveformCandidatePath(wf.path) and !wf.is_waveform_preview) {
            self.doc.waveform_preview_source_idx = file_idx;
            if (std.mem.endsWith(u8, wf.path, ".vcd")) {
                self.waveform_custom_vcd.clear();
            }
        }
        if (isPdfCandidatePath(wf.path) and !wf.is_pdf_preview) {
            self.doc.pdf_preview_source_idx = file_idx;
            self.pdf_custom_path.set(wf.path);
            self.pdf_custom_bytes.clear();
        }

        const was_open = self.isBufferOpen(file_idx) or self.bufferVisibleInPane(file_idx) != null;
        self.ensureBufferInOpenList(file_idx);

        if (self.paneGroupPtr(pane_idx)) |pg| {
            pg.setSingleItem(file_idx);
        }
        if (!was_open and self.loaded_from_disk[file_idx] and !self.isFileDirty(file_idx)) {
            _ = self.reloadFileFromDiskIfChanged(file_idx);
        }

        self.syncCursorTelemetry(file_idx);
        self.plugins.notifyBufferOpen(self, file_idx);
        self.ui_ctx.focused_id = self.activeEditorWidgetId();
        self.ui_ctx.requestNextFrame();
    }

    /// Creates a new interactive PTY-backed `*terminal-N*` buffer either in the active split window
    /// (`split_to_side == false`) or in a new horizontal split window to the right (`split_to_side == true`).
    pub fn createTerminalBuffer(self: *EditorState, split_to_side: bool) void {
        if (self.file_count == 0) {
            self.refreshWorkspaceFiles(false);
            self.agy.syncWorkspaceRoot(if (self.has_opened_workspace) self.workspaceRoot() else "");
        }

        const new_idx = self.ensureFreeDynamicFileSlot() orelse return;
        const t_slot = self.allocTerminalSlot();
        self.term_vterms[t_slot].resetInPlace();
        self.term_vterms[t_slot].setWorkingDir(if (self.has_opened_workspace) self.workspaceRoot() else "");
        self.term_slot_used[t_slot] = true;

        var name_buf: [32]u8 = undefined;
        const term_name = std.fmt.bufPrint(&name_buf, "*terminal-{d}*", .{self.next_term_number}) catch "*terminal*";
        self.next_term_number +%= 1;
        if (self.next_term_number == 0) self.next_term_number = 1;

        self.storeDynamicFileSlot(new_idx, term_name, .bash, false, false, "");
        self.files[new_idx].is_terminal = true;
        self.files[new_idx].terminal_slot = @intCast(t_slot);
        self.file_storage[new_idx].folder.set("*special*");
        self.files[new_idx].folder = self.file_storage[new_idx].folder.slice();
        self.files[new_idx].name = self.file_storage[new_idx].path_buf[0..self.file_storage[new_idx].path_len];
        const term_buf = self.ensureBufferSlotInit(new_idx);
        term_buf.resetWithSlice("");
        self.saved_versions[new_idx] = term_buf.edit_version;
        self.loaded_from_disk[new_idx] = false;
        self.disk_mtime_hashes[new_idx] = 0;
        if (new_idx >= self.file_count) self.file_count = new_idx + 1;

        self.ensureBufferInOpenList(new_idx);
        if (split_to_side) {
            self.splitPaneDirection(self.effectiveActivePaneSlot(), false, false, new_idx, null);
        } else {
            self.openFile(new_idx);
        }

        var msg_buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Created {s}", .{term_name}) catch "Created terminal buffer";
        self.setStatusNotice(msg);
    }

    /// Creates a new interactive `*agent-N*` buffer using `self.doc.default_agent_provider`
    /// either in the active split window (`split_to_side == false`) or in a new horizontal split window
    /// to the right (`split_to_side == true`).
    pub fn createAgentBuffer(self: *EditorState, split_to_side: bool) void {
        self.createAgentBufferWithProvider(split_to_side, null);
    }

    pub fn createAgentBufferWithProvider(
        self: *EditorState,
        split_to_side: bool,
        provider_opt: ?agy_client.AgentProvider,
    ) void {
        if (self.file_count == 0) {
            self.refreshWorkspaceFiles(false);
            self.agy.syncWorkspaceRoot(if (self.has_opened_workspace) self.workspaceRoot() else "");
            self.syncAgyHubState();
        }

        const target_provider = provider_opt orelse self.doc.default_agent_provider;
        const new_idx = self.ensureFreeDynamicFileSlot() orelse return;
        const a_slot = self.allocAgentSlot();
        self.agent_sessions[a_slot].resetInPlace(target_provider);
        self.agent_sessions[a_slot].async_hub_managed = true;
        self.agent_sessions[a_slot].mode = self.agy.mode;
        if (self.agy.provider == target_provider) {
            self.agent_sessions[a_slot].effort = self.agy.effort;
            self.agent_sessions[a_slot].selected_model_idx = self.agy.selected_model_idx;
            self.agent_sessions[a_slot].shareHubStateFrom(&self.agy);
        }
        self.agent_prompts[a_slot].clear();
        self.agent_slot_used[a_slot] = true;
        self.syncAgyHubState();

        var name_buf: [32]u8 = undefined;
        const agent_name = std.fmt.bufPrint(&name_buf, "*agent-{d}*", .{self.next_agent_number}) catch "*agent*";
        self.next_agent_number +%= 1;
        if (self.next_agent_number == 0) self.next_agent_number = 1;

        self.storeDynamicFileSlot(new_idx, agent_name, .markdown, false, false, "");
        self.files[new_idx].is_agent = true;
        self.files[new_idx].agent_slot = @intCast(a_slot);
        self.file_storage[new_idx].folder.set("*special*");
        self.files[new_idx].folder = self.file_storage[new_idx].folder.slice();
        self.files[new_idx].name = self.file_storage[new_idx].path_buf[0..self.file_storage[new_idx].path_len];
        const agent_buf = self.ensureBufferSlotInit(new_idx);
        agent_buf.resetWithSlice("");
        self.saved_versions[new_idx] = agent_buf.edit_version;
        self.loaded_from_disk[new_idx] = false;
        self.disk_mtime_hashes[new_idx] = 0;
        if (new_idx >= self.file_count) self.file_count = new_idx + 1;

        self.ensureBufferInOpenList(new_idx);
        if (split_to_side) {
            self.splitPaneDirection(self.effectiveActivePaneSlot(), false, false, new_idx, null);
        } else {
            self.openFile(new_idx);
        }

        var msg_buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Created {s}", .{agent_name}) catch "Created agent buffer";
        self.setStatusNotice(msg);
    }

    /// Finds an existing open `*agent-N*` buffer pane slot (preferring active pane, then right panel, then center).
    pub fn findAgentPaneSlot(self: *const EditorState) ?usize {
        const wfs = self.workspaceFiles();
        const eff = self.effectiveActivePaneSlot();
        if (self.paneActiveFile(eff)) |f_idx| {
            if (f_idx < wfs.len and wfs[f_idx].is_agent) return eff;
        }
        if (self.doc.show_agent_panel) {
            const rp_count = self.rightPaneCount();
            for (0..rp_count) |r_idx| {
                const slot = MaxEditorPanes + r_idx;
                if (self.paneActiveFile(slot)) |f_idx| {
                    if (f_idx < wfs.len and wfs[f_idx].is_agent) return slot;
                }
            }
        }
        const p_count = self.paneCount();
        for (0..p_count) |p_idx| {
            if (self.paneActiveFile(p_idx)) |f_idx| {
                if (f_idx < wfs.len and wfs[f_idx].is_agent) return p_idx;
            }
        }
        return null;
    }

    /// Toggles the agent buffer in the current split: if currently viewing an agent buffer,
    /// switches back to the previously open non-agent buffer in that split (or first non-agent tab);
    /// otherwise records the current buffer and opens/creates the agent buffer in the current split.
    pub fn toggleAgentInCurrentSplit(self: *EditorState) void {
        const cur_pane = self.effectiveActivePaneSlot();
        const wfs = self.workspaceFiles();
        if (self.paneActiveFile(cur_pane)) |f_idx| {
            if (f_idx < wfs.len and wfs[f_idx].is_agent) {
                if (self.last_non_agent_file_by_pane[cur_pane]) |prev_idx| {
                    if (prev_idx < wfs.len and !wfs[prev_idx].is_agent) {
                        self.openFileInPane(prev_idx, cur_pane);
                        self.ui_ctx.focused_id = editorWidgetIdForPane(cur_pane);
                        return;
                    }
                }
                if (self.paneGroupConst(cur_pane)) |pg| {
                    for (pg.tabs[0..pg.count()]) |tab_idx| {
                        if (tab_idx < wfs.len and !wfs[tab_idx].is_agent) {
                            self.openFileInPane(tab_idx, cur_pane);
                            self.ui_ctx.focused_id = editorWidgetIdForPane(cur_pane);
                            return;
                        }
                    }
                }
                if (self.paneGroupPtr(cur_pane)) |pg_mut| {
                    pg_mut.tab_count = 0;
                    pg_mut.active_tab = 0;
                }
                self.ui_ctx.focused_id = editorWidgetIdForPane(cur_pane);
                return;
            }
            self.last_non_agent_file_by_pane[cur_pane] = f_idx;
        } else {
            self.last_non_agent_file_by_pane[cur_pane] = null;
        }
        _ = self.openOrCreateAgentInCurrentSplit();
    }

    /// Opens an existing `*agent-N*` buffer in the current split (or creates `*agent-1*` if none exists),
    /// without opening or modifying the right side panel.
    pub fn openOrCreateAgentInCurrentSplit(self: *EditorState) struct { file_idx: usize, slot: usize, pane_slot: usize } {
        const cur_pane = self.effectiveActivePaneSlot();
        const wfs = self.workspaceFiles();
        if (self.paneActiveFile(cur_pane)) |f_idx| {
            if (f_idx < wfs.len and wfs[f_idx].is_agent) {
                const a_slot = self.ensureAgentSlot(wfs[f_idx].agent_slot);
                self.ui_ctx.focused_id = editorWidgetIdForPane(cur_pane);
                return .{ .file_idx = f_idx, .slot = a_slot, .pane_slot = cur_pane };
            }
        }
        for (wfs, 0..) |wf, f_idx| {
            if (wf.is_agent) {
                const a_slot = self.ensureAgentSlot(wf.agent_slot);
                self.openFile(f_idx);
                const p_slot = self.effectiveActivePaneSlot();
                self.ui_ctx.focused_id = editorWidgetIdForPane(p_slot);
                return .{ .file_idx = f_idx, .slot = a_slot, .pane_slot = p_slot };
            }
        }
        self.createAgentBuffer(false);
        const p_slot = self.effectiveActivePaneSlot();
        const f_idx = self.paneActiveFile(p_slot) orelse self.activeFileIndex() orelse 0;
        const a_slot = if (f_idx < self.workspaceFiles().len and self.workspaceFiles()[f_idx].is_agent)
            self.ensureAgentSlot(self.workspaceFiles()[f_idx].agent_slot)
        else
            0;
        return .{ .file_idx = f_idx, .slot = a_slot, .pane_slot = p_slot };
    }

    /// Shows the right side panel and ensures an `*agent-N*` buffer is open and focused in it.
    /// Returns the `file_idx` and `agent_slot` of that buffer.
    pub fn ensureAgentBufferInRightPanel(self: *EditorState) struct { file_idx: usize, slot: usize, pane_slot: usize } {
        self.doc.show_agent_panel = true;
        self.doc.right_panel_active = true;
        const wfs = self.workspaceFiles();
        const rp_count = self.rightPaneCount();
        for (0..rp_count) |r_idx| {
            const p_slot = MaxEditorPanes + r_idx;
            if (self.paneActiveFile(p_slot)) |f_idx| {
                if (f_idx < wfs.len and wfs[f_idx].is_agent) {
                    const a_slot = self.ensureAgentSlot(wfs[f_idx].agent_slot);
                    self.setActivePaneSlot(p_slot);
                    self.ui_ctx.focused_id = editorWidgetIdForPane(p_slot);
                    return .{ .file_idx = f_idx, .slot = a_slot, .pane_slot = p_slot };
                }
            }
        }
        const target_slot = self.activeRightPaneSlot();
        self.createAgentBuffer(false);
        const f_idx = self.paneActiveFile(target_slot) orelse self.activeFileIndex() orelse 0;
        const a_slot = if (f_idx < self.workspaceFiles().len and self.workspaceFiles()[f_idx].is_agent)
            self.ensureAgentSlot(self.workspaceFiles()[f_idx].agent_slot)
        else
            0;
        return .{ .file_idx = f_idx, .slot = a_slot, .pane_slot = self.effectiveActivePaneSlot() };
    }

    /// Creates/opens the `*Markdown Preview*` buffer either in the active split window (`split_to_side == false`)
    /// or in a new horizontal split window to the right (`split_to_side == true`).
    pub fn openMarkdownPreviewBuffer(self: *EditorState, split_to_side: bool) void {
        if (self.activeFileIndex()) |cur_idx| {
            const cur_wf = self.workspaceFiles()[cur_idx];
            if (cur_wf.language == .markdown and !cur_wf.is_markdown_preview) {
                self.doc.md_preview_source_idx = @intCast(cur_idx);
            }
        }
        const preview_idx = self.markdownPreviewBufferIndex();
        self.ensureBufferInOpenList(preview_idx);
        if (split_to_side) {
            self.splitPaneDirection(self.activePaneIndex(), false, false, preview_idx, null);
        } else {
            self.openFile(preview_idx);
        }
        self.setStatusNotice("Opened *Markdown Preview* buffer");
    }

    /// Creates/opens a Markdown preview buffer that is permanently tied to the currently open buffer
    /// (unlike the global `*Markdown Preview*`, which switches whenever a different Markdown file is opened).
    pub fn createBoundMarkdownPreviewBuffer(self: *EditorState, split_to_side: bool) void {
        if (self.file_count == 0) {
            self.refreshWorkspaceFiles(false);
            self.agy.syncWorkspaceRoot(if (self.has_opened_workspace) self.workspaceRoot() else "");
        }

        const wfs = self.workspaceFiles();
        const target_idx_opt: ?usize = if (self.activeFileIndex()) |cur_idx| blk: {
            if (cur_idx >= wfs.len) break :blk null;
            const cur_wf = wfs[cur_idx];
            if (cur_wf.is_markdown_preview) {
                if (self.isScratchMarkdownPreview(cur_idx)) break :blk null;
                break :blk self.findMarkdownPreviewSourceIndexForBuffer(cur_idx);
            }
            if (cur_wf.is_git_diff_preview) break :blk self.findGitDiffPreviewSourceIndex();
            if (cur_wf.is_waveform_preview) break :blk self.findWaveformPreviewSourceIndex();
            if (cur_wf.is_pdf_preview) break :blk self.findPdfPreviewSourceIndex();
            if (cur_wf.isSpecial()) break :blk self.findMarkdownPreviewSourceIndex();
            break :blk cur_idx;
        } else null;

        const target_path: []const u8 = if (target_idx_opt) |t_idx| self.files[t_idx].path else "*scratch*";
        const target_name: []const u8 = if (target_idx_opt) |t_idx| self.files[t_idx].name else "*scratch*";
        const bound_src_val: u16 = if (target_idx_opt) |t_idx| @intCast(t_idx) else 0xFFFF;

        var existing_preview_idx: ?usize = null;
        for (self.files[0..self.file_count], 0..) |wf, idx| {
            if (wf.is_markdown_preview and wf.is_bound_markdown_preview) {
                if (target_idx_opt != null) {
                    if (wf.md_preview_source_idx == bound_src_val or std.mem.eql(u8, wf.path, target_path)) {
                        existing_preview_idx = idx;
                        break;
                    }
                } else if (wf.md_preview_source_idx == 0xFFFF or std.mem.eql(u8, wf.path, "*scratch*")) {
                    existing_preview_idx = idx;
                    break;
                }
            }
        }

        const preview_idx: usize = if (existing_preview_idx) |ex_idx| blk: {
            self.files[ex_idx].md_preview_source_idx = bound_src_val;
            break :blk ex_idx;
        } else if (self.ensureFreeDynamicFileSlot()) |new_idx| blk: {
            var name_buf: [64]u8 = undefined;
            var preview_name = std.fmt.bufPrint(&name_buf, "*Markdown Preview: {s}*", .{target_name}) catch "*Markdown Preview (Pinned)*";
            for (self.files[0..self.file_count]) |wf| {
                if (wf.isSpecial() and std.mem.eql(u8, wf.name, preview_name)) {
                    preview_name = std.fmt.bufPrint(&name_buf, "*Markdown Preview: {s}*", .{target_path}) catch "*Markdown Preview (Pinned)*";
                    break;
                }
            }
            self.storeDynamicFileSlot(new_idx, target_path, .markdown, true, false, "");
            self.files[new_idx].is_markdown_preview = true;
            self.files[new_idx].is_bound_markdown_preview = true;
            self.files[new_idx].md_preview_source_idx = bound_src_val;
            self.file_storage[new_idx].folder.set("*special*");
            self.file_storage[new_idx].custom_name.set(preview_name);
            self.files[new_idx].folder = self.file_storage[new_idx].folder.slice();
            self.files[new_idx].name = self.file_storage[new_idx].custom_name.slice();
            const p_buf = self.ensureBufferSlotInit(new_idx);
            p_buf.resetWithSlice("");
            self.saved_versions[new_idx] = p_buf.edit_version;
            self.loaded_from_disk[new_idx] = false;
            self.disk_mtime_hashes[new_idx] = 0;
            self.git_file_statuses[new_idx] = .{};
            self.file_count += 1;
            break :blk new_idx;
        } else self.markdownPreviewBufferIndex();

        self.ensureBufferInOpenList(preview_idx);
        if (split_to_side) {
            self.splitPaneDirection(self.activePaneIndex(), false, false, preview_idx, null);
        } else {
            self.openFile(preview_idx);
        }
        var msg_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Opened {s} (tied to {s})", .{ self.files[preview_idx].name, target_name }) catch "Opened tied Markdown preview buffer";
        self.setStatusNotice(msg);
    }

    pub fn isScratchMarkdownPreview(self: *const EditorState, preview_file_idx: usize) bool {
        const wfs = self.workspaceFiles();
        if (preview_file_idx >= wfs.len) return false;
        const wf = wfs[preview_file_idx];
        return wf.is_markdown_preview and wf.is_bound_markdown_preview and
            (wf.md_preview_source_idx == 0xFFFF or std.mem.eql(u8, wf.path, "*scratch*"));
    }

    pub fn findMarkdownPreviewSourceIndexForBuffer(self: *const EditorState, preview_file_idx: usize) ?usize {
        const wfs = self.workspaceFiles();
        if (wfs.len == 0) return null;
        if (preview_file_idx < wfs.len) {
            const wf = wfs[preview_file_idx];
            if (wf.is_markdown_preview and wf.is_bound_markdown_preview) {
                if (wf.md_preview_source_idx == 0xFFFF or std.mem.eql(u8, wf.path, "*scratch*")) {
                    return null;
                }
                const bound_idx: usize = wf.md_preview_source_idx;
                if (bound_idx < wfs.len and !wfs[bound_idx].isSpecial() and std.mem.eql(u8, wfs[bound_idx].path, wf.path)) {
                    return bound_idx;
                }
                if (self.findWorkspaceFileIndexByPath(wf.path)) |by_path| {
                    return by_path;
                }
                if (bound_idx < wfs.len and !wfs[bound_idx].isSpecial()) {
                    return bound_idx;
                }
            }
        }
        return self.findMarkdownPreviewSourceIndex();
    }

    pub fn markdownPreviewSourceIndexForBuffer(self: *const EditorState, preview_file_idx: usize) usize {
        return self.findMarkdownPreviewSourceIndexForBuffer(preview_file_idx) orelse 0;
    }

    pub fn markdownPreviewSourceName(self: *const EditorState, preview_file_idx: usize) []const u8 {
        if (self.isScratchMarkdownPreview(preview_file_idx)) return "*scratch*";
        const wfs = self.workspaceFiles();
        if (wfs.len == 0) return "*scratch*";
        const src_idx = self.markdownPreviewSourceIndexForBuffer(preview_file_idx);
        return wfs[src_idx % wfs.len].name;
    }

    pub fn markdownPreviewSourcePath(self: *const EditorState, preview_file_idx: usize) []const u8 {
        if (self.isScratchMarkdownPreview(preview_file_idx)) return "*scratch*";
        const wfs = self.workspaceFiles();
        if (wfs.len == 0) return "*scratch*";
        const src_idx = self.markdownPreviewSourceIndexForBuffer(preview_file_idx);
        return wfs[src_idx % wfs.len].path;
    }

    pub fn isFileReferencedByOpenPreview(self: *const EditorState, file_idx: usize) bool {
        var watched_buf: [256]usize = undefined;
        const wfs = self.workspaceFiles();
        const open_n = self.openBufferCount();
        for (0..open_n) |b_i| {
            const p_idx: usize = self.doc.open_buffers[b_i];
            if (p_idx < wfs.len and wfs[p_idx].is_markdown_preview) {
                if (self.findMarkdownPreviewSourceIndexForBuffer(p_idx)) |src_idx| {
                    if (src_idx == file_idx) return true;
                }
            }
        }
        for (0..MaxEditorPanes) |pane_i| {
            const t_n = @min(@as(usize, self.doc.panes[pane_i].tab_count), MaxTabsPerPane);
            for (0..t_n) |t_i| {
                const p_idx: usize = self.doc.panes[pane_i].tabs[t_i];
                if (p_idx < wfs.len and wfs[p_idx].is_markdown_preview) {
                    if (self.findMarkdownPreviewSourceIndexForBuffer(p_idx)) |src_idx| {
                        if (src_idx == file_idx) return true;
                    }
                }
            }
        }
        _ = &watched_buf;
        return false;
    }

    pub fn findMarkdownPreviewSourceIndex(self: *const EditorState) ?usize {
        const wfs = self.workspaceFiles();
        if (wfs.len == 0) return null;
        const idx: usize = @as(usize, self.doc.md_preview_source_idx) % wfs.len;
        if (wfs[idx].language == .markdown and !wfs[idx].is_markdown_preview) {
            return idx;
        }
        for (wfs, 0..) |*wf, i| {
            if (wf.language == .markdown and !wf.isSpecial()) {
                return i;
            }
        }
        if (self.activeFileIndex()) |active_idx| {
            if (active_idx < wfs.len and !wfs[active_idx].is_markdown_preview) {
                return active_idx;
            }
        }
        return null;
    }

    pub fn markdownPreviewSourceIndex(self: *const EditorState) usize {
        return self.findMarkdownPreviewSourceIndex() orelse 0;
    }

    pub const isWaveformCandidatePath = workspace_fs.isWaveformCandidatePath;

    /// Creates/opens the `*Waveform Preview*` buffer either in the active split window (`split_to_side == false`)
    /// or in a new horizontal split window to the right (`split_to_side == true`).
    pub fn openWaveformPreviewBuffer(self: *EditorState, split_to_side: bool) void {
        if (self.activeFileIndex()) |cur_idx| {
            const cur_wf = self.workspaceFiles()[cur_idx];
            if (isWaveformCandidatePath(cur_wf.path) and !cur_wf.is_waveform_preview) {
                self.doc.waveform_preview_source_idx = @intCast(cur_idx);
                if (std.mem.endsWith(u8, cur_wf.path, ".vcd")) {
                    self.waveform_custom_vcd.clear();
                }
            }
        }
        const preview_idx = self.waveformPreviewBufferIndex();
        self.ensureBufferInOpenList(preview_idx);
        if (split_to_side) {
            self.splitPaneDirection(self.activePaneIndex(), false, false, preview_idx, null);
        } else {
            self.openFile(preview_idx);
        }
        self.setStatusNotice("Opened *Waveform Preview* buffer");
    }

    /// Opens `*Waveform Preview*` with an explicit VCD trace payload (e.g., from a simulator plugin).
    pub fn openWaveformPreviewWithSource(self: *EditorState, vcd_source: []const u8, split_to_side: bool) void {
        if (vcd_source.len > 0) {
            self.waveform_custom_vcd.set(vcd_source);
        }
        self.openWaveformPreviewBuffer(split_to_side);
    }

    pub fn findWaveformPreviewSourceIndex(self: *const EditorState) ?usize {
        const wfs = self.workspaceFiles();
        if (wfs.len == 0) return null;
        const idx: usize = @as(usize, self.doc.waveform_preview_source_idx) % wfs.len;
        if (isWaveformCandidatePath(wfs[idx].path) and !wfs[idx].is_waveform_preview) {
            return idx;
        }
        if (self.cached_waveform_source_tree_gen == self.workspace_tree_gen and
            self.cached_waveform_source_doc_idx == self.doc.waveform_preview_source_idx)
        {
            return self.cached_waveform_source_result;
        }
        var found: ?usize = null;
        for (wfs, 0..) |*wf, i| {
            if (std.mem.endsWith(u8, wf.path, ".vcd") and !wf.is_waveform_preview) {
                found = i;
                break;
            }
        }
        if (found == null) {
            for (wfs, 0..) |*wf, i| {
                if (isWaveformCandidatePath(wf.path) and !wf.is_waveform_preview) {
                    found = i;
                    break;
                }
            }
        }
        const mut_self: *EditorState = @constCast(self);
        mut_self.cached_waveform_source_tree_gen = self.workspace_tree_gen;
        mut_self.cached_waveform_source_doc_idx = self.doc.waveform_preview_source_idx;
        mut_self.cached_waveform_source_result = found;
        return found;
    }

    pub fn waveformPreviewSourceIndex(self: *const EditorState) usize {
        return self.findWaveformPreviewSourceIndex() orelse 0;
    }

    pub const isVcdCandidatePath = workspace_fs.isVcdCandidatePath;
    pub const isPdfCandidatePath = workspace_fs.isPdfCandidatePath;
    pub const isImageCandidatePath = workspace_fs.isImageCandidatePath;
    pub const isAudioCandidatePath = workspace_fs.isAudioCandidatePath;
    pub const isVideoCandidatePath = workspace_fs.isVideoCandidatePath;
    pub const isMediaCandidatePath = workspace_fs.isMediaCandidatePath;

    pub fn isAppCandidatePath(path: []const u8) bool {
        return std.mem.endsWith(u8, path, ".dylib") or
            std.mem.endsWith(u8, path, ".so") or
            std.mem.endsWith(u8, path, ".dll");
    }

    /// Creates/opens the `*App Preview*` simulator buffer either in the active split window (`split_to_side == false`)
    /// or in a new horizontal split window to the right (`split_to_side == true`).
    pub fn openAppPreviewBuffer(self: *EditorState, split_to_side: bool) void {
        const preview_idx = self.appPreviewBufferIndex();
        self.ensureBufferInOpenList(preview_idx);
        if (split_to_side) {
            self.splitPaneDirection(self.activePaneIndex(), false, false, preview_idx, null);
        } else {
            self.openFile(preview_idx);
        }
        self.setStatusNotice("Opened *App Preview* simulator buffer");
    }

    /// Opens `*App Preview*` with an explicit dylib path.
    pub fn openAppPreviewWithDylib(self: *EditorState, dylib_path: []const u8, split_to_side: bool) void {
        if (dylib_path.len > 0) {
            self.app_custom_path.set(dylib_path);
            const slot = @min(self.activePaneIndex(), MaxEditorPanes - 1);
            self.app_views[slot].setDylibPath(dylib_path);
        }
        self.openAppPreviewBuffer(split_to_side);
    }

    pub fn appPreviewBufferIndex(self: *EditorState) usize {
        const wfs = self.workspaceFiles();
        for (wfs, 0..) |wf, idx| {
            if (wf.is_app_preview) return idx;
        }
        return self.ensureAppPreviewBufferSlot();
    }

    pub fn ensureAppPreviewBufferSlot(self: *EditorState) usize {
        for (self.files[0..self.file_count], 0..) |*wf, idx| {
            if (wf.is_app_preview) return idx;
        }
        if (self.ensureFreeDynamicFileSlot()) |slot| {
            self.storeDynamicFileSlot(slot, "*App Preview*", .zig, false, false, "");
            self.files[slot].is_app_preview = true;
            self.files[slot].name = "*App Preview*";
            self.file_storage[slot].folder.set("*special*");
            self.files[slot].folder = self.file_storage[slot].folder.slice();
            self.file_count += 1;
            return slot;
        }
        return if (self.file_count > 0) self.file_count - 1 else 0;
    }

    /// Creates/opens the `*PDF Preview*` buffer either in the active split window (`split_to_side == false`)
    /// or in a new horizontal split window to the right (`split_to_side == true`).
    pub fn openPdfPreviewBuffer(self: *EditorState, split_to_side: bool) void {
        if (self.activeFileIndex()) |cur_idx| {
            const cur_wf = self.workspaceFiles()[cur_idx];
            if (isPdfCandidatePath(cur_wf.path) and !cur_wf.is_pdf_preview) {
                self.doc.pdf_preview_source_idx = @intCast(cur_idx);
                self.pdf_custom_path.set(cur_wf.path);
                self.pdf_custom_bytes.clear();
            }
        }
        const preview_idx = self.pdfPreviewBufferIndex();
        self.ensureBufferInOpenList(preview_idx);
        if (split_to_side) {
            self.splitPaneDirection(self.activePaneIndex(), false, false, preview_idx, null);
        } else {
            self.openFile(preview_idx);
        }
        self.setStatusNotice("Opened *PDF Preview* buffer");
    }

    /// Opens `*PDF Preview*` with an explicit file path or in-memory PDF payload (e.g., from `pdf_reader` plugin).
    pub fn openPdfPreviewWithSource(self: *EditorState, file_path: []const u8, raw_bytes: []const u8, split_to_side: bool) void {
        if (file_path.len > 0) {
            self.pdf_custom_path.set(file_path);
            if (self.findWorkspaceFileIndexByPath(file_path)) |f_idx| {
                self.doc.pdf_preview_source_idx = @intCast(f_idx);
            }
        }
        if (raw_bytes.len > 0) {
            self.pdf_custom_bytes.set(raw_bytes);
        } else if (file_path.len > 0) {
            self.pdf_custom_bytes.clear();
        }
        self.openPdfPreviewBuffer(split_to_side);
    }

    pub fn findPdfPreviewSourceIndex(self: *const EditorState) ?usize {
        const wfs = self.workspaceFiles();
        if (wfs.len == 0) return null;
        const idx: usize = @as(usize, self.doc.pdf_preview_source_idx) % wfs.len;
        if (isPdfCandidatePath(wfs[idx].path) and !wfs[idx].is_pdf_preview) {
            return idx;
        }
        for (wfs, 0..) |*wf, i| {
            if (isPdfCandidatePath(wf.path) and !wf.is_pdf_preview) return i;
        }
        return null;
    }

    pub fn pdfPreviewSourceIndex(self: *const EditorState) usize {
        return self.findPdfPreviewSourceIndex() orelse 0;
    }

    pub const PdfPaneSource = struct {
        file_idx: usize,
        eff_path: []const u8,
        eff_bytes: []const u8,
        is_direct_pdf: bool,
    };

    /// Returns the resolved PDF file/bytes source if `pane_idx` is currently displaying a PDF
    /// (`*PDF Preview*` or a `.pdf` workspace file), or `null` if the pane is showing another buffer type.
    pub fn resolvePdfSourceForPane(self: *EditorState, pane_idx: usize) ?PdfPaneSource {
        const file_idx = self.paneActiveFile(pane_idx) orelse return null;
        const wfs = self.workspaceFiles();
        if (file_idx >= wfs.len) return null;
        const active_file = wfs[file_idx];
        if (!active_file.is_pdf_preview and !isPdfCandidatePath(active_file.path)) return null;

        const is_direct_pdf = !active_file.is_pdf_preview and isPdfCandidatePath(active_file.path);
        const src_idx = if (is_direct_pdf) file_idx else self.pdfPreviewSourceIndex();
        self.ensureFileLoaded(src_idx);
        const src_wf = self.workspaceFiles()[src_idx];
        const src_slice = self.buffers[src_idx].slice();
        const is_pdf_file = isPdfCandidatePath(src_wf.path) or std.mem.startsWith(u8, src_slice, "%PDF-");

        const custom_path = self.pdf_custom_path.slice();
        const custom_bytes = self.pdf_custom_bytes.slice();
        const raw_eff_path = if (is_direct_pdf)
            active_file.path
        else if (custom_path.len > 0)
            custom_path
        else if (is_pdf_file)
            src_wf.path
        else
            "";
        const eff_path = if (raw_eff_path.len > 0) self.resolveWorkspacePathArena(raw_eff_path) else "";
        const eff_bytes = if (is_direct_pdf)
            src_slice
        else if (custom_bytes.len > 0)
            custom_bytes
        else if (raw_eff_path.len > 0)
            src_slice
        else
            ui.SAMPLE_PDF_DOC;

        return .{
            .file_idx = file_idx,
            .eff_path = eff_path,
            .eff_bytes = eff_bytes,
            .is_direct_pdf = is_direct_pdf,
        };
    }

    pub fn pdfViewStateForPane(
        self: *EditorState,
        pane_idx: usize,
        file_idx: usize,
        is_direct_pdf: bool,
    ) *ui.PdfViewState {
        const pdf_slot = @min(pane_idx, MaxEditorPanes - 1);
        if (is_direct_pdf and self.ui_ctx.platform_ctx != null) {
            return self.ui_ctx.useState(
                ui.PdfViewState,
                self.ui_ctx.fmt("workbench_pdf_state_{d}_{d}", .{ pane_idx, file_idx }),
                .{},
            );
        }
        return &self.pdf_views[pdf_slot];
    }

    pub fn findGitDiffPreviewSourceIndex(self: *const EditorState) ?usize {
        const wfs = self.workspaceFiles();
        if (wfs.len == 0) return null;
        const idx: usize = @as(usize, self.doc.git_diff_source_idx) % wfs.len;
        if (!wfs[idx].isSpecial()) return idx;
        for (wfs, 0..) |*wf, i| {
            if (!wf.isSpecial()) return i;
        }
        return null;
    }

    pub fn gitDiffPreviewSourceIndex(self: *const EditorState) usize {
        return self.findGitDiffPreviewSourceIndex() orelse 0;
    }

    pub fn refreshActiveGitDiffContent(self: *EditorState) void {
        const src_idx = self.gitDiffPreviewSourceIndex();
        const wfs = self.workspaceFiles();
        const commit_sha = self.git_diff_commit.slice();
        const custom_path = self.git_diff_custom_path.slice();
        const rel_path = if (custom_path.len > 0)
            custom_path
        else if (commit_sha.len > 0)
            ""
        else if (src_idx < wfs.len and !wfs[src_idx].isSpecial())
            wfs[src_idx].path
        else
            "";

        var title_buf: [128]u8 = undefined;
        const title_str = if (commit_sha.len > 0 and rel_path.len > 0)
            std.fmt.bufPrint(&title_buf, "{s} @ {s}", .{ rel_path, commit_sha }) catch rel_path
        else if (commit_sha.len > 0)
            std.fmt.bufPrint(&title_buf, "commit {s}", .{commit_sha}) catch commit_sha
        else if (rel_path.len > 0)
            rel_path
        else
            "Workspace Diff";
        const target_changed = !std.mem.eql(u8, self.git_diff_title.slice(), title_str);
        self.git_diff_title.set(title_str);
        if (target_changed) {
            self.git_diff_custom_text.clear();
            for (&self.git_diff_views) |*dv| {
                dv.scroll_y = 0;
                dv.scroll_x = 0;
                dv.current_hunk = 0;
                dv.selected_row = 0;
            }
        }
        self.ui_ctx.last_diff_data = null;
        self.ui_ctx.last_diff_source_ptr = null;
        self.ui_ctx.last_diff_source_len = 0;

        var is_untracked = false;
        if (rel_path.len > 0) {
            if (self.findWorkspaceFileIndexByPath(rel_path)) |f_idx| {
                if (f_idx < self.git_file_statuses.len) {
                    is_untracked = self.git_file_statuses[f_idx].untracked and !self.git_file_statuses[f_idx].staged;
                }
            }
        }

        const ws_root = self.workspaceRoot();
        const eff_ws = if (self.has_opened_workspace) ws_root else "";
        const has_zvcs_db = fileExistsInWorkspace(ws_root, ".vcs/db.vcs");
        self.git_diff_poller.requestDiff(
            eff_ws,
            rel_path,
            commit_sha,
            self.doc.git_diff_staged,
            is_untracked,
            has_zvcs_db,
        );
        if (self.git_diff_poller.isBusy()) {
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
        }
    }

    pub fn findPaneWithBuffer(self: *const EditorState, target_file_idx: usize) ?usize {
        const p_cnt = self.paneCount();
        for (0..p_cnt) |p_i| {
            if (self.paneActiveFile(p_i)) |f_i| {
                if (f_i == target_file_idx) return p_i;
            }
        }
        return null;
    }

    pub fn selectCommitInVcsGraph(self: *EditorState, commit_sha: []const u8) void {
        if (commit_sha.len < 2 or commit_sha[0] != 'c') return;
        const cid = std.fmt.parseInt(u32, commit_sha[1..], 10) catch return;
        for (self.vcs_graph_data.commits[0..self.vcs_graph_data.commit_count], 0..) |cm, idx| {
            if (cm.id == cid) {
                for (&self.vcs_graph_views) |*gv| {
                    gv.selected_idx = idx;
                    gv.setExpanded(idx, true);
                }
                self.ui_ctx.invalidateWindow();
                if (self.ui_ctx.platform_ctx) |pctx| {
                    pctx.needs_continuous_redraw = true;
                }
                break;
            }
        }
    }

    /// Creates/opens the `*Git Diff*` buffer either in the active split window (`split_to_side == false`)
    /// or in a new horizontal split window to the right (`split_to_side == true`).
    pub fn openGitDiffPreviewBuffer(self: *EditorState, split_to_side: bool) void {
        if (self.activeFileIndex()) |cur_idx| {
            const cur_wf = self.workspaceFiles()[cur_idx];
            if (!cur_wf.isSpecial()) {
                self.doc.git_diff_source_idx = @intCast(cur_idx);
                self.doc.git_diff_staged = self.isFileStaged(cur_idx) and !self.isFileUnstagedChange(cur_idx);
                self.git_diff_commit.clear();
                self.git_diff_custom_path.clear();
            }
        }
        self.refreshActiveGitDiffContent();
        for (&self.git_diff_views) |*dv| {
            dv.mode = if (split_to_side) .split else .unified;
        }
        const preview_idx = self.gitDiffPreviewBufferIndex();
        self.ensureBufferInOpenList(preview_idx);
        if (self.findPaneWithBuffer(preview_idx) == null) {
            if (split_to_side) {
                if (self.paneCount() > 1) {
                    const target_pane = (self.activePaneIndex() + 1) % self.paneCount();
                    self.openFileInPane(target_pane, preview_idx);
                } else {
                    self.splitPaneDirection(self.activePaneIndex(), false, false, preview_idx, null);
                }
            } else {
                self.openFile(preview_idx);
            }
        }
        self.setStatusNotice(if (split_to_side) "Opened *Git Diff* (Split View)" else "Opened *Git Diff* buffer");
        self.ui_ctx.invalidateWindow();
        if (self.ui_ctx.platform_ctx) |pctx| {
            pctx.needs_continuous_redraw = true;
        }
    }

    /// Opens `*Git Diff*` for a specific workspace path, staged/unstaged state, or commit SHA.
    pub fn openGitDiffForFile(
        self: *EditorState,
        rel_path: []const u8,
        commit_sha: []const u8,
        staged: bool,
        split_to_side: bool,
    ) void {
        self.git_diff_custom_path.set(rel_path);
        if (rel_path.len > 0) {
            if (self.findWorkspaceFileIndexByPath(rel_path)) |f_idx| {
                self.doc.git_diff_source_idx = @intCast(f_idx);
            }
        } else if (commit_sha.len == 0) {
            if (self.activeFileIndex()) |cur_idx| {
                if (!self.workspaceFiles()[cur_idx].isSpecial()) {
                    self.doc.git_diff_source_idx = @intCast(cur_idx);
                }
            }
        }
        self.doc.git_diff_staged = staged;
        self.git_diff_commit.set(commit_sha);
        if (commit_sha.len > 0) {
            self.selectCommitInVcsGraph(commit_sha);
        }
        self.refreshActiveGitDiffContent();
        for (&self.git_diff_views) |*dv| {
            dv.mode = if (split_to_side) .split else .unified;
        }

        const preview_idx = self.gitDiffPreviewBufferIndex();
        self.ensureBufferInOpenList(preview_idx);
        if (self.findPaneWithBuffer(preview_idx) == null) {
            if (split_to_side) {
                if (self.paneCount() > 1) {
                    const target_pane = (self.activePaneIndex() + 1) % self.paneCount();
                    self.openFileInPane(target_pane, preview_idx);
                } else {
                    self.splitPaneDirection(self.activePaneIndex(), false, false, preview_idx, null);
                }
            } else {
                self.openFile(preview_idx);
            }
        }
        self.setStatusNotice(if (split_to_side) "Opened *Git Diff* (Split View)" else "Opened *Git Diff* buffer");
        self.ui_ctx.invalidateWindow();
        if (self.ui_ctx.platform_ctx) |pctx| {
            pctx.needs_continuous_redraw = true;
        }
    }

    fn buildVcsGraphFromGitCommits(self: *EditorState) void {
        self.vcs_graph_data = .{};
        self.vcs_graph_data.is_zvcs = false;
        const br = self.git_branch.slice();
        self.vcs_graph_data.setBranch(if (br.len > 0) br else "main");

        const max_git = @min(self.git_commit_count, ui.vcs_graph_viewer_mod.MaxGraphCommits);
        for (0..max_git) |i| {
            const gc = &self.git_commits[i];
            var entry: ui.VcsGraphCommit = .{};
            entry.id = @intCast(max_git - i);
            entry.parent1 = if (i + 1 < max_git) @intCast(max_git - (i + 1)) else null;
            entry.is_head = (i == 0);
            entry.setHash(gc.hash());
            entry.setAuthor(gc.rel_time_str.slice());
            entry.setSubject(gc.subject());
            if (i == 0 and br.len > 0) {
                entry.setBranch(br);
            }
            const f_cnt = @min(gc.fileCount(), ui.vcs_graph_viewer_mod.MaxCommitFiles);
            for (0..f_cnt) |f_i| {
                const cf = gc.files_list.items[f_i];
                entry.files[f_i] = .{ .status = cf.status };
                entry.files[f_i].setPath(cf.path.slice());
            }
            entry.file_count = @intCast(f_cnt);
            self.vcs_graph_data.commits[i] = entry;
            self.vcs_graph_data.commit_count += 1;
        }
        ui.vcs_graph_viewer_mod.assignSwimlanes(&self.vcs_graph_data);
    }

    pub fn refreshActiveVcsGraphContent(self: *EditorState) void {
        const ws_root = self.workspaceRoot();
        const has_zvcs_db = fileExistsInWorkspace(ws_root, ".vcs/db.vcs");
        if (!has_zvcs_db) {
            self.buildVcsGraphFromGitCommits();
            return;
        }

        const eff_ws = if (self.has_opened_workspace) ws_root else "";
        self.vcs_graph_poller.setWorkingDir(eff_ws);
        const cmd = if (@import("builtin").os.tag == .windows)
            "(zig-out\\bin\\zig_vcs status -s || zig_vcs status -s) 2>NUL & echo ---ZVCS_SEP--- & (zig-out\\bin\\zig_vcs log --json -n 128 || zig_vcs log --json -n 128) 2>NUL"
        else
            "(./zig-out/bin/zig_vcs status -s || zig_vcs status -s) 2>/dev/null; printf '\\n---ZVCS_SEP---\\n'; (./zig-out/bin/zig_vcs log --json -n 128 || zig_vcs log --json -n 128) 2>/dev/null";
        self.vcs_graph_poller.request(cmd);
        if (self.vcs_graph_poller.isBusy()) {
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
        }
    }

    /// Creates/opens the hardware-accelerated Skia vector `*VCS Graph*` buffer either in the active
    /// split window (`split_to_side == false`) or in a new horizontal split window to the right (`split_to_side == true`).
    pub fn openVcsGraphPreviewBuffer(self: *EditorState, split_to_side: bool) void {
        self.refreshActiveVcsGraphContent();
        const preview_idx = self.vcsGraphPreviewBufferIndex();
        self.ensureBufferInOpenList(preview_idx);
        if (split_to_side) {
            self.splitPaneDirection(self.activePaneIndex(), false, false, preview_idx, null);
        } else {
            self.openFile(preview_idx);
        }
        self.setStatusNotice("Opened *VCS Graph* vector buffer");
        self.ui_ctx.invalidateWindow();
    }

    pub fn pluginIdHash(id: []const u8) u64 {
        return std.hash.Fnv1a_64.hash(id);
    }

    pub fn isPluginEnabledInDoc(self: *const EditorState, id: []const u8) bool {
        const h = pluginIdHash(id);
        const count = @min(@as(usize, self.doc.disabled_plugin_count), self.doc.disabled_plugin_hashes.len);
        for (self.doc.disabled_plugin_hashes[0..count]) |dh| {
            if (dh == h) return false;
        }
        return true;
    }

    pub fn setPluginEnabledInDoc(self: *EditorState, id: []const u8, enabled: bool) void {
        const h = pluginIdHash(id);
        var count: usize = @min(@as(usize, self.doc.disabled_plugin_count), self.doc.disabled_plugin_hashes.len);
        if (enabled) {
            var i: usize = 0;
            while (i < count) {
                if (self.doc.disabled_plugin_hashes[i] == h) {
                    var j = i;
                    while (j + 1 < count) : (j += 1) {
                        self.doc.disabled_plugin_hashes[j] = self.doc.disabled_plugin_hashes[j + 1];
                    }
                    self.doc.disabled_plugin_hashes[count - 1] = 0;
                    count -= 1;
                } else {
                    i += 1;
                }
            }
            self.doc.disabled_plugin_count = @intCast(count);
        } else {
            for (self.doc.disabled_plugin_hashes[0..count]) |dh| {
                if (dh == h) return;
            }
            if (count < self.doc.disabled_plugin_hashes.len) {
                self.doc.disabled_plugin_hashes[count] = h;
                self.doc.disabled_plugin_count = @intCast(count + 1);
            }
        }
    }

    /// Cycles the buffer displayed in `pane_idx_raw` forward (`delta > 0`) or backward (`delta < 0`)
    /// through the open buffers list (like Emacs mode-line left-click / right-click on the buffer name).
    pub fn cyclePaneBuffer(self: *EditorState, pane_idx_raw: usize, delta: isize) void {
        self.ensureValidSplitTree();
        const pane_idx: usize = if (isRightPaneSlot(pane_idx_raw))
            MaxEditorPanes + @min(pane_idx_raw - MaxEditorPanes, self.rightPaneCount() - 1)
        else
            @min(pane_idx_raw, self.paneCount() - 1);
        self.setActivePaneSlot(pane_idx);

        const open_count = self.openBufferCount();
        if (open_count == 0) return;

        const cur_file = self.paneActiveFile(pane_idx) orelse self.doc.open_buffers[0];
        const total = self.fileCount();
        const pg = self.paneGroupPtr(pane_idx) orelse return;

        if (open_count > 1 and self.paneActiveFile(pane_idx) != null) {
            var cur_slot: usize = 0;
            for (0..open_count) |i| {
                if (@as(usize, self.doc.open_buffers[i]) % total == cur_file) {
                    cur_slot = i;
                    break;
                }
            }
            const next_slot: usize = if (delta >= 0)
                (cur_slot + 1) % open_count
            else
                (cur_slot + open_count - 1) % open_count;
            const next_file: u16 = self.doc.open_buffers[next_slot] % @as(u16, @intCast(total));
            pg.setSingleItem(next_file);
            self.syncCursorTelemetry(next_file);
        } else {
            const next_file: u16 = self.doc.open_buffers[0] % @as(u16, @intCast(total));
            pg.setSingleItem(next_file);
            self.syncCursorTelemetry(next_file);
        }
        self.ui_ctx.focused_id = self.activeEditorWidgetId();
        self.ui_ctx.requestNextFrame();
    }

    /// Closes tab `tab_idx` in `pane_idx` (center or right panel). Collapses the split pane automatically if empty and >1 pane in its dock.
    pub fn closeTabInPane(self: *EditorState, pane_idx: usize, tab_idx: usize) void {
        self.ensureValidSplitTree();
        const is_right = isRightPaneSlot(pane_idx);
        if (is_right) {
            if (pane_idx - MaxEditorPanes >= self.rightPaneCount()) return;
        } else {
            if (pane_idx >= self.paneCount()) return;
        }
        const pane = self.paneGroupPtr(pane_idx) orelse return;
        if (!pane.removeTabSlot(tab_idx)) return;

        const dock_panes = if (is_right) self.rightPaneCount() else self.paneCount();
        if (pane.tab_count == 0 and dock_panes > 1) {
            self.closeSplitPane(pane_idx);
            return;
        }

        if (self.activeFileIndex()) |f_idx| {
            self.syncCursorTelemetry(f_idx);
        }
        self.ui_ctx.focused_id = self.activeEditorWidgetId();
        self.ui_ctx.requestNextFrame();
    }

    /// Closes the active split window if >1 pane in its dock (`C-x 0`), or kills the active buffer (`Cmd+W`).
    pub fn closeActiveTab(self: *EditorState) void {
        const p_idx = self.effectiveActivePaneSlot();
        const is_right = isRightPaneSlot(p_idx);
        const dock_panes = if (is_right) self.rightPaneCount() else self.paneCount();
        if (dock_panes > 1) {
            self.closeSplitPane(p_idx);
        } else if (self.paneActiveFile(p_idx)) |f_idx| {
            if (is_right) {
                self.closeTabInPane(p_idx, self.paneGroupConst(p_idx).?.activeSlot() orelse 0);
            } else {
                self.killBuffer(f_idx);
            }
        } else if (is_right) {
            self.doc.show_agent_panel = false;
            self.doc.right_panel_active = false;
            self.ui_ctx.focused_id = self.activeEditorWidgetId();
        }
    }

    /// Splits `target_pane_raw` (center or right panel) either horizontally (`vertical == false`) or vertically (`vertical == true`)
    /// via `ui.SplitTree.splitLeaf`.
    pub fn splitPaneDirection(
        self: *EditorState,
        target_pane_raw: usize,
        vertical: bool,
        place_new_first: bool,
        explicit_file: ?usize,
        remove_tab_from_target: ?usize,
    ) void {
        self.ensureValidSplitTree();
        const is_right = isRightPaneSlot(target_pane_raw);
        const rel_target = if (is_right)
            @min(target_pane_raw - MaxEditorPanes, self.rightPaneCount() - 1)
        else
            @min(target_pane_raw, self.paneCount() - 1);
        const target_pane = if (is_right) MaxEditorPanes + rel_target else rel_target;
        const src_pane_ptr = self.paneGroupPtr(target_pane) orelse return;
        const default_tab_slot: ?usize = if (explicit_file == null and src_pane_ptr.tab_count > 1)
            @min(@as(usize, src_pane_ptr.active_tab), @as(usize, src_pane_ptr.tab_count - 1))
        else
            remove_tab_from_target;

        const opt_file = explicit_file orelse self.paneActiveFile(target_pane);

        const new_rel_opt = if (is_right)
            self.doc.right_split_tree.splitLeaf(rel_target, vertical, place_new_first)
        else
            self.doc.split_tree.splitLeaf(rel_target, vertical, place_new_first);
        const new_rel = new_rel_opt orelse {
            if (opt_file) |raw_file| {
                self.openFileInPane(target_pane, raw_file);
            }
            return;
        };
        const new_pane_idx = if (is_right) MaxEditorPanes + new_rel else new_rel;

        if (default_tab_slot) |rem_slot| {
            if (src_pane_ptr.tab_count > 1) {
                _ = src_pane_ptr.removeTabSlot(rem_slot);
            }
        }

        const dst_pane_ptr = self.paneGroupPtr(new_pane_idx) orelse return;
        if (opt_file) |raw_file| {
            if (self.fileCount() > 0) {
                const file_idx: u16 = @intCast(raw_file % self.fileCount());
                dst_pane_ptr.* = .{};
                dst_pane_ptr.setSingleItem(file_idx);
                if (self.buffer_initialized[file_idx] and explicit_file == null) {
                    self.buffers[file_idx].copyScrollStateBetweenPanes(target_pane, new_pane_idx);
                }
                self.syncCursorTelemetry(file_idx);
            } else {
                dst_pane_ptr.* = .{};
            }
        } else {
            dst_pane_ptr.* = .{};
            self.scratch_buf.copyScrollStateBetweenPanes(target_pane, new_pane_idx);
        }

        self.setActivePaneSlot(new_pane_idx);
        self.ui_ctx.focused_id = self.activeEditorWidgetId();
    }

    /// Splits `pane_idx` horizontally (left/right).
    pub fn splitPaneHorizontal(self: *EditorState, pane_idx: usize) void {
        self.splitPaneDirection(pane_idx, false, false, null, null);
    }

    /// Splits `pane_idx` vertically (top/bottom).
    pub fn splitPaneVertical(self: *EditorState, pane_idx: usize) void {
        self.splitPaneDirection(pane_idx, true, false, null, null);
    }

    /// Splits the currently active editor pane horizontally (`Cmd+\`).
    pub fn splitEditorRight(self: *EditorState) void {
        self.splitPaneHorizontal(self.effectiveActivePaneSlot());
    }

    /// Splits the currently active editor pane vertically (`Shift+Cmd+\`).
    pub fn splitEditorDown(self: *EditorState) void {
        self.splitPaneVertical(self.effectiveActivePaneSlot());
    }

    /// Closes split pane `close_pane_idx` (center or right panel) via `ui.SplitTree.removeLeaf` and shifts panes.
    pub fn closeSplitPane(self: *EditorState, close_pane_idx: usize) void {
        const is_right = isRightPaneSlot(close_pane_idx);
        if (is_right) {
            const old_count = self.rightPaneCount();
            const rel = close_pane_idx - MaxEditorPanes;
            if (!self.doc.right_split_tree.removeLeaf(rel)) return;

            var r_i: usize = rel;
            while (r_i + 1 < old_count) : (r_i += 1) {
                const dst_slot = MaxEditorPanes + r_i;
                const src_slot = dst_slot + 1;
                self.doc.right_panes[r_i] = self.doc.right_panes[r_i + 1];
                self.git_diff_views[dst_slot] = self.git_diff_views[src_slot];
                self.pdf_views[dst_slot] = self.pdf_views[src_slot];
                self.image_views[dst_slot] = self.image_views[src_slot];
                self.audio_views[dst_slot] = self.audio_views[src_slot];
                self.video_views[dst_slot] = self.video_views[src_slot];
                self.scratch_buf.copyScrollStateBetweenPanes(src_slot, dst_slot);
                for (0..self.file_count) |f_i| {
                    if (self.buffer_initialized[f_i]) {
                        self.buffers[f_i].copyScrollStateBetweenPanes(src_slot, dst_slot);
                    }
                }
            }
            self.doc.right_panel_active = true;
        } else {
            const old_pane_count = self.paneCount();
            if (!self.doc.split_tree.removeLeaf(close_pane_idx)) return;

            var i: usize = close_pane_idx;
            while (i + 1 < old_pane_count) : (i += 1) {
                self.doc.panes[i] = self.doc.panes[i + 1];
                self.git_diff_views[i] = self.git_diff_views[i + 1];
                self.pdf_views[i] = self.pdf_views[i + 1];
                self.image_views[i] = self.image_views[i + 1];
                self.audio_views[i] = self.audio_views[i + 1];
                self.video_views[i] = self.video_views[i + 1];
                self.scratch_buf.copyScrollStateBetweenPanes(i + 1, i);
                for (0..self.file_count) |f_i| {
                    if (self.buffer_initialized[f_i]) {
                        self.buffers[f_i].copyScrollStateBetweenPanes(i + 1, i);
                    }
                }
            }
            self.doc.right_panel_active = false;
        }

        if (self.activeFileIndex()) |f_idx| {
            self.syncCursorTelemetry(f_idx);
        }
        self.ui_ctx.focused_id = self.activeEditorWidgetId();
        self.ui_ctx.requestNextFrame();
    }

    pub fn focusPane(self: *EditorState, pane_idx: usize) void {
        if (isRightPaneSlot(pane_idx)) {
            if (pane_idx - MaxEditorPanes < self.rightPaneCount()) {
                self.setActivePaneSlot(pane_idx);
                if (self.activeFileIndex()) |f_idx| {
                    self.syncCursorTelemetry(f_idx);
                }
                self.ui_ctx.focused_id = self.activeEditorWidgetId();
            }
        } else if (pane_idx < self.paneCount()) {
            self.setActivePaneSlot(pane_idx);
            if (self.activeFileIndex()) |f_idx| {
                self.syncCursorTelemetry(f_idx);
            }
            self.ui_ctx.focused_id = self.activeEditorWidgetId();
        }
    }

    /// Swaps two tabs inside `pane_idx` (used for live drag-to-reorder tabs).
    pub fn swapTabsInPane(self: *EditorState, pane_idx: usize, idx_a: usize, idx_b: usize) void {
        if (pane_idx >= self.paneCount()) return;
        _ = self.doc.panes[pane_idx].swapTabs(idx_a, idx_b);
    }

    /// Moves a tab from `src_pane` (`src_tab_idx`) to `dst_pane` (collapsing `src_pane` if it had only 1 tab).
    pub fn moveTabBetweenPanes(self: *EditorState, src_pane: usize, src_tab_idx: usize, dst_pane: usize) void {
        self.ensureValidSplitTree();
        const p_count = self.paneCount();
        if (src_pane == dst_pane or src_pane >= p_count or dst_pane >= p_count) return;
        const pane = &self.doc.panes[src_pane];
        const count: usize = @min(@as(usize, pane.tab_count), MaxTabsPerPane);
        if (src_tab_idx >= count) return;

        const file_idx = pane.tabs[src_tab_idx];
        const src_had_multiple = (pane.tab_count > 1);
        self.openFileInPane(dst_pane, file_idx);

        if (self.paneCount() > 1) {
            self.closeTabInPane(src_pane, src_tab_idx);
            if (src_had_multiple and self.paneCount() > 1) {
                const adj_dst = if (!src_had_multiple and src_pane < dst_pane) dst_pane - 1 else dst_pane;
                self.doc.split_tree.active_pane = @intCast(@min(adj_dst, self.paneCount() - 1));
            }
            self.syncCursorTelemetry(file_idx);
            self.ui_ctx.focused_id = self.activeEditorWidgetId();
        }
    }

    /// Handles dropping a dragged tab (`src_pane`, `src_tab_idx`) onto `target_pane` in `zone`.
    pub fn dropTabOnPane(
        self: *EditorState,
        src_pane: usize,
        src_tab_idx: usize,
        target_pane: usize,
        zone: SplitDropZone,
    ) void {
        self.ensureValidSplitTree();
        const p_count = self.paneCount();
        if (src_pane >= p_count or target_pane >= p_count) return;
        const src_p = &self.doc.panes[src_pane];
        const count: usize = @min(@as(usize, src_p.tab_count), MaxTabsPerPane);
        if (src_tab_idx >= count) return;

        if (zone == .center) {
            if (src_pane != target_pane) {
                self.moveTabBetweenPanes(src_pane, src_tab_idx, target_pane);
            }
            return;
        }

        const vertical = (zone == .top or zone == .bottom);
        const place_new_first = (zone == .left or zone == .top);
        const file_idx = src_p.tabs[src_tab_idx];

        if (src_pane == target_pane) {
            const rem_slot: ?usize = if (src_p.tab_count > 1) src_tab_idx else null;
            self.splitPaneDirection(target_pane, vertical, place_new_first, file_idx, rem_slot);
            return;
        }

        if (src_p.tab_count <= 1 and p_count > 1) {
            const adj_target = if (src_pane < target_pane) target_pane - 1 else target_pane;
            self.closeSplitPane(src_pane);
            self.splitPaneDirection(adj_target, vertical, place_new_first, file_idx, null);
        } else {
            _ = src_p.removeTabSlot(src_tab_idx);
            self.splitPaneDirection(target_pane, vertical, place_new_first, file_idx, null);
        }
    }

    /// Moves the currently active tab to the next split pane (or splits right if only 1 pane is open).
    pub fn moveActiveTabToOtherSplit(self: *EditorState) void {
        self.ensureValidSplitTree();
        const cur_pane = self.activePaneIndex();
        const pane = &self.doc.panes[cur_pane];
        const active_t = pane.activeSlot() orelse return;

        const p_count = self.paneCount();
        if (p_count < 2) {
            self.dropTabOnPane(cur_pane, active_t, cur_pane, .right);
        } else {
            const target_pane: usize = (cur_pane + 1) % p_count;
            self.moveTabBetweenPanes(cur_pane, active_t, target_pane);
        }
    }

    pub fn syncCursorTelemetry(self: *EditorState, file_idx: usize) void {
        const clamped = file_idx % self.fileCount();
        self.ensureFileLoaded(clamped);
        const lc = self.buffers[clamped].cursorLineCol();
        self.doc.cursor_line = @intCast(lc.line);
        self.doc.cursor_col = @intCast(lc.col);
    }

    // ========================================================================
    // Disk File Loading, Saving & Dirty State
    // ========================================================================

    pub fn ensureFileLoaded(self: *EditorState, idx: usize) void {
        if (idx >= self.file_count) return;
        _ = self.ensureBufferSlotInit(idx);
        if (!self.loaded_from_disk[idx] and !self.isFileDirty(idx) and !self.files[idx].isSpecial()) {
            if (self.disk_mtime_hashes[idx] != 0) {
                var p_buf: [512:0]u8 = @splat(0);
                if (self.resolveWorkspacePathZ(self.files[idx].path, &p_buf)) |pz| {
                    if (isDatalessFileOnDisk(pz.ptr)) return;
                }
            }
            self.loadFileFromDiskOrFallback(idx);
        }
    }

    pub fn loadFileFromDiskOrFallback(self: *EditorState, idx: usize) void {
        const buf = self.ensureBufferSlotInit(idx);
        const file = self.workspaceFiles()[idx];
        if (file.is_markdown_preview or file.is_waveform_preview or file.is_pdf_preview or file.is_git_diff_preview or file.is_vcs_graph_preview) {
            buf.resetWithSlice(file.initial_source);
            self.saved_versions[idx] = buf.edit_version;
            self.loaded_from_disk[idx] = false;
            self.disk_mtime_hashes[idx] = 0;
            return;
        }
        const was_loaded = self.loaded_from_disk[idx];
        var prev_cursor_line: usize = 0;
        var prev_cursor_col: usize = 0;
        var prev_anchor_line: usize = 0;
        var prev_anchor_col: usize = 0;
        if (was_loaded) {
            const clc = buf.offsetToLineCol(buf.cursor);
            prev_cursor_line = clc.line;
            prev_cursor_col = clc.col;
            const alc = buf.offsetToLineCol(buf.selection_anchor);
            prev_anchor_line = alc.line;
            prev_anchor_col = alc.col;
        }
        const prev_len = buf.len;
        const prev_content_hash: u64 = if (was_loaded) std.hash.Wyhash.hash(0, buf.slice()) else 0;

        var disk_path_buf: [512:0]u8 = @splat(0);
        const disk_path_opt = self.resolveWorkspacePathZ(file.path, &disk_path_buf);
        const disk_path_slice: []const u8 = disk_path_opt orelse file.path;
        const disk_path_z: [*:0]const u8 = if (disk_path_opt) |dp| dp.ptr else file.path.ptr;

        if (regularFileSizeOnDisk(disk_path_z)) |disk_size| {
            // Guard against macOS FileProvider / iCloud Drive `SF_DATALESS` files so synchronous
            // `fopen`/`fread` never stalls the 120 FPS UI thread waiting on network download.
            if (isDatalessFileOnDisk(disk_path_z)) {
                if (was_loaded) {
                    self.disk_mtime_hashes[idx] = statMtimeHash(disk_path_z);
                    return;
                }
                triggerAsyncICloudDownload(disk_path_z);
                buf.resetWithSlice(file.initial_source);
                self.saved_versions[idx] = buf.edit_version;
                self.loaded_from_disk[idx] = false;
                self.disk_mtime_hashes[idx] = statMtimeHash(disk_path_z);
                self.setStatusNotice("Downloading file from iCloud Drive in background...");
                return;
            }
            // For `.pdf`, raster image, audio, and video files larger than 32 KB on disk, native viewers stream directly
            // from `disk_path_slice`, avoiding reading megabytes of binary bytes into a text `CodeEditorBuffer`.
            if ((isPdfCandidatePath(file.path) or isImageCandidatePath(file.path) or isAudioCandidatePath(file.path) or isVideoCandidatePath(file.path)) and disk_size > 32 * 1024) {
                buf.resetWithSlice("");
                self.saved_versions[idx] = buf.edit_version;
                self.loaded_from_disk[idx] = true;
                self.disk_mtime_hashes[idx] = statMtimeHash(disk_path_z);
                return;
            }
            if (std.c.fopen(disk_path_z, "rb")) |fp| {
                defer _ = std.c.fclose(fp);
                const file_size: usize = @min(disk_size, MaxDiskFileBytes);
                _ = buf.ensureCapacity(file_size);
                const read_cap = @min(file_size, buf.capacity());
                const dst = buf.dataPtr();
                var total_read: usize = 0;
                while (total_read < read_cap) {
                    const n = std.c.fread(dst + total_read, 1, read_cap - total_read, fp);
                    if (n == 0) break;
                    total_read += n;
                }
                const new_mtime_hash = statMtimeHash(disk_path_z);
                if (was_loaded and total_read == prev_len and std.hash.Wyhash.hash(0, dst[0..total_read]) == prev_content_hash) {
                    buf.len = total_read;
                    self.disk_mtime_hashes[idx] = new_mtime_hash;
                    return;
                }
                buf.len = total_read;
                buf.preferred_col = null;
                buf.scroll_to_cursor_pending = false;
                buf.scroll_align_top = false;
                buf.dragging_text = false;
                buf.undo_len = 0;
                buf.undo_pos = 0;
                buf.undo_checkpoint_pending = false;
                buf.typing_coalesce_active = false;
                buf.edit_version +%= 1;
                if (buf.edit_version == 0) buf.edit_version = 1;
                buf.rebuildLineIndex();
                if (was_loaded) {
                    const c_range = buf.lineRangeByIndex(prev_cursor_line);
                    const c_raw = @min(c_range.start + prev_cursor_col, c_range.end);
                    buf.cursor = ui.code_editor_mod.snapToGraphemeBoundary(buf.slice(), c_raw);
                    const a_range = buf.lineRangeByIndex(prev_anchor_line);
                    const a_raw = @min(a_range.start + prev_anchor_col, a_range.end);
                    buf.selection_anchor = ui.code_editor_mod.snapToGraphemeBoundary(buf.slice(), a_raw);
                } else {
                    buf.cursor = 0;
                    buf.selection_anchor = 0;
                    buf.scroll_state = .{};
                    buf.split_scroll_states = @splat(.{});
                }
                self.saved_versions[idx] = buf.edit_version;
                self.loaded_from_disk[idx] = true;
                self.disk_mtime_hashes[idx] = new_mtime_hash;
                return;
            } else {
                // Direct open failed; check if this was an evicted iCloud placeholder
                var ph_buf: [512:0]u8 = @splat(0);
                if (getICloudPlaceholderPath(disk_path_slice, &ph_buf)) |ph_z| {
                    if (platform.fs_util.pathExistsOnDisk(ph_z)) {
                        self.setStatusNotice("File is stored in iCloud Drive. Download in Finder to edit.");
                    }
                }
                if (was_loaded) return;
            }
        } else if (was_loaded) {
            return;
        }
        buf.resetWithSlice(file.initial_source);
        self.saved_versions[idx] = buf.edit_version;
        self.loaded_from_disk[idx] = false;
        self.disk_mtime_hashes[idx] = 0;
    }

    /// Reloads workspace file `idx` from disk if it is unmodified in the editor and its on-disk
    /// metadata (`statMtimeHash`) or contents have changed since it was loaded or saved.
    /// Returns `true` if the buffer was reloaded with new content.
    pub fn reloadFileFromDiskIfChanged(self: *EditorState, idx: usize) bool {
        if (idx >= self.file_count) return false;
        const file = self.workspaceFiles()[idx];
        if (file.isSpecial() or self.isFileDirty(idx)) return false;

        var disk_path_buf: [512:0]u8 = @splat(0);
        const disk_path_z = (self.resolveWorkspacePathZ(file.path, &disk_path_buf) orelse return false).ptr;

        if (isDatalessFileOnDisk(disk_path_z)) {
            if (self.loaded_from_disk[idx]) {
                self.disk_mtime_hashes[idx] = statMtimeHash(disk_path_z);
            }
            return false;
        }

        if (!self.loaded_from_disk[idx]) {
            if (self.bufferVisibleInPane(idx) == null) return false;
            if (!fileExistsInWorkspace(self.workspaceRoot(), file.path)) return false;
            self.loadFileFromDiskOrFallback(idx);
            return self.loaded_from_disk[idx];
        }

        const cur_hash = statMtimeHash(disk_path_z);
        if (cur_hash == 0 or cur_hash == self.disk_mtime_hashes[idx]) return false;

        const disk_size = regularFileSizeOnDisk(disk_path_z) orelse return false;
        if ((isPdfCandidatePath(file.path) or isImageCandidatePath(file.path) or isAudioCandidatePath(file.path) or isVideoCandidatePath(file.path)) and disk_size > 32 * 1024) {
            const buf = self.ensureBufferSlotInit(idx);
            buf.edit_version +%= 1;
            if (buf.edit_version == 0) buf.edit_version = 1;
            self.saved_versions[idx] = buf.edit_version;
            self.disk_mtime_hashes[idx] = cur_hash;
            return true;
        }

        const buf = self.ensureBufferSlotInit(idx);
        const prev_ver = buf.edit_version;
        self.loadFileFromDiskOrFallback(idx);
        return buf.edit_version != prev_ver;
    }

    /// Checks all open unmodified workspace files against disk and reloads any whose
    /// on-disk contents have changed. Returns the number of buffers reloaded.
    pub fn reloadModifiedOpenFiles(self: *EditorState) usize {
        var reloaded: usize = 0;
        var watched_files_buf: [256]usize = undefined;
        const watched_files = self.collectWatchedOpenFileIndices(&watched_files_buf);
        for (watched_files) |idx| {
            if (self.isFileDirty(idx)) continue;
            if (self.reloadFileFromDiskIfChanged(idx)) {
                reloaded += 1;
            }
        }
        if (reloaded > 0) {
            self.cached_search_sig = 0;
            if (self.activeFileIndex()) |active_idx| {
                self.syncCursorTelemetry(active_idx);
            }
            if (self.git_diff_commit.len == 0) {
                for (self.workspaceFiles(), 0..) |*wf, i| {
                    if (wf.is_git_diff_preview and (self.isBufferOpen(i) or self.bufferVisibleInPane(i) != null)) {
                        self.refreshActiveGitDiffContent();
                        break;
                    }
                }
            }
            self.ui_ctx.invalidateWindow();
        }
        return reloaded;
    }

    pub fn saveFileToDisk(self: *EditorState, idx: usize) bool {
        const file = self.workspaceFiles()[idx];
        if (file.is_markdown_preview) {
            if (self.isScratchMarkdownPreview(idx)) {
                self.openSaveAsPrompt();
                return false;
            }
            if (self.findMarkdownPreviewSourceIndexForBuffer(idx)) |src_idx| {
                return self.saveFileToDisk(src_idx);
            }
            return false;
        }
        if (file.is_waveform_preview) {
            return self.saveFileToDisk(self.waveformPreviewSourceIndex());
        }
        if (file.is_pdf_preview or isPdfCandidatePath(file.path)) {
            self.setStatusNotice("PDF documents are read-only in PDF Viewer");
            return false;
        }
        if (isImageCandidatePath(file.path)) {
            self.setStatusNotice("Image files are read-only in Image Viewer");
            return false;
        }
        if (isAudioCandidatePath(file.path)) {
            self.setStatusNotice("Audio files are read-only in Audio Player");
            return false;
        }
        if (isVideoCandidatePath(file.path)) {
            self.setStatusNotice("Video files are read-only in Video Player");
            return false;
        }
        if (isBinaryExtension(file.path) or isBinaryFileInWorkspace(self.workspaceRoot(), file.path)) {
            self.setStatusNotice("Binary files are read-only");
            return false;
        }
        if (file.is_git_diff_preview) {
            return self.saveFileToDisk(self.gitDiffPreviewSourceIndex());
        }
        if (file.is_vcs_graph_preview) {
            self.setStatusNotice("VCS Graph buffer is read-only");
            return false;
        }
        var disk_path_buf: [512:0]u8 = @splat(0);
        const disk_path_z = (self.resolveWorkspacePathZ(file.path, &disk_path_buf) orelse {
            self.setStatusNotice("Save failed: invalid file path");
            return false;
        }).ptr;
        const buf = self.ensureBufferSlotInit(idx);
        const slice = buf.slice();
        if (!writeSliceToDiskAtomic(disk_path_z, slice)) {
            self.setStatusNotice("Save failed: could not write file");
            return false;
        }
        self.saved_versions[idx] = buf.edit_version;
        self.loaded_from_disk[idx] = true;
        self.disk_mtime_hashes[idx] = statMtimeHash(disk_path_z);
        self.refreshGitStatus();
        self.syncWatchSignatures();
        if (self.git_diff_commit.len == 0 and self.isGitDiffPreviewOpen() and self.gitDiffPreviewSourceIndex() == idx) {
            self.refreshActiveGitDiffContent();
        }
        self.plugins.notifyBufferSave(self, idx);
        var msg_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Saved {s} ({d} B)", .{ file.path, slice.len }) catch "Saved file";
        self.setStatusNotice(msg);
        return true;
    }

    pub fn saveAllDirtyFiles(self: *EditorState) usize {
        var saved: usize = 0;
        for (0..self.fileCount()) |idx| {
            if (self.isFileDirty(idx)) {
                if (self.saveFileToDisk(idx)) saved += 1;
            }
        }
        return saved;
    }

    pub fn isFileDirty(self: *const EditorState, idx: usize) bool {
        if (!self.buffer_initialized[idx]) return false;
        if (self.buffers[idx].edit_version == self.saved_versions[idx]) return false;
        if (!self.loaded_from_disk[idx] and self.buffers[idx].len == 0) return false;
        if (idx < self.file_count and (self.files[idx].is_pdf_preview or isPdfCandidatePath(self.files[idx].path) or isImageCandidatePath(self.files[idx].path) or isAudioCandidatePath(self.files[idx].path) or isVideoCandidatePath(self.files[idx].path))) return false;
        return true;
    }

    pub fn isScratchDirty(self: *const EditorState) bool {
        return self.scratch_buf.edit_version != self.scratch_saved_version and self.scratch_buf.len > 0;
    }

    pub fn saveAsPath(self: *const EditorState) []const u8 {
        return self.save_as_path.slice();
    }

    pub fn newFolderPath(self: *const EditorState) []const u8 {
        return self.new_folder_path.slice();
    }

    pub fn openSaveAsPrompt(self: *EditorState) void {
        self.show_save_as_prompt = true;
        self.save_as_create_empty = false;
        self.show_new_folder_prompt = false;
        self.doc.show_command_palette = false;
        self.show_stage_all_prompt = false;
        if (self.save_as_path.isEmpty()) {
            if (self.activeFileIndex()) |f_idx| {
                const wf = self.workspaceFiles()[f_idx];
                if (!wf.isSpecial()) {
                    self.save_as_path.set(wf.path);
                }
            }
        }
        self.ui_ctx.focusAndSelectAll(ui.scopedIdPath(&.{ "vscode_workbench", "editor_pane" }, "##save_as_input"));
        self.ui_ctx.invalidateWindow();
    }

    pub fn openScratchInActivePane(self: *EditorState) void {
        self.ensureValidSplitTree();
        const p_idx = self.activePaneIndex();
        self.doc.panes[p_idx].clear();
        const lc = self.scratch_buf.cursorLineCol();
        self.doc.cursor_line = @intCast(lc.line);
        self.doc.cursor_col = @intCast(lc.col);
        self.ui_ctx.focused_id = self.activeEditorWidgetId();
        self.ui_ctx.requestNextFrame();
    }

    pub fn saveActiveOrScratchToNewFile(self: *EditorState) bool {
        var rel_path = std.mem.trim(u8, self.saveAsPath(), " \t\r\n\"'");
        while (std.mem.startsWith(u8, rel_path, "./")) {
            rel_path = rel_path[2..];
        }
        if (rel_path.len == 0 or rel_path.len >= 254 or rel_path[0] == '/' or std.mem.indexOfPos(u8, rel_path, 0, "..") != null) {
            self.setStatusNotice("Save failed: enter a valid relative file path");
            return false;
        }

        // Create parent directories if `rel_path` contains `/`
        if (std.mem.lastIndexOfScalar(u8, rel_path, '/')) |slash_idx| {
            const dir_part = rel_path[0..slash_idx];
            if (dir_part.len > 0 and dir_part.len < 254) {
                _ = mkdirRecursiveInWorkspace(self.workspaceRoot(), dir_part);
                self.expandFolderAndAncestors(dir_part);
            }
        }

        var path_z_buf: [512:0]u8 = @splat(0);
        const full_slice = self.resolveWorkspacePathZ(rel_path, &path_z_buf) orelse {
            self.setStatusNotice("Save failed: invalid file path");
            return false;
        };

        const create_empty = self.save_as_create_empty;
        const src_buf = if (self.activeFileIndex()) |f_idx| &self.buffers[f_idx] else &self.scratch_buf;
        const slice: []const u8 = if (create_empty) "" else src_buf.slice();
        const saved_cursor: usize = if (create_empty) 0 else src_buf.cursor;

        if (!writeSliceToDiskAtomic(full_slice.ptr, slice)) {
            self.setStatusNotice("Save failed: could not open path for writing");
            return false;
        }

        if (self.file_count == 0) {
            self.refreshWorkspaceFiles(false);
            self.agy.syncWorkspaceRoot(if (self.has_opened_workspace) self.workspaceRoot() else "");
        }
        var target_idx_opt: ?usize = null;
        for (self.files[0..self.file_count], 0..) |wf, idx| {
            if (!wf.isSpecial() and std.mem.eql(u8, wf.path, rel_path)) {
                target_idx_opt = idx;
                break;
            }
        }

        if (target_idx_opt == null) {
            if (self.ensureFreeDynamicFileSlot()) |new_idx| {
                const lang = detectLanguageForPath(rel_path);
                self.storeDynamicFileSlot(new_idx, rel_path, lang, false, false, "");
                self.file_count += 1;
                target_idx_opt = new_idx;
            } else {
                self.refreshWorkspaceFiles(false);
                self.agy.syncWorkspaceRoot(if (self.has_opened_workspace) self.workspaceRoot() else "");
                for (self.files[0..self.file_count], 0..) |wf, idx| {
                    if (!wf.isSpecial() and std.mem.eql(u8, wf.path, rel_path)) {
                        target_idx_opt = idx;
                        break;
                    }
                }
            }
        }

        const was_scratch = (!create_empty and self.activeFileIndex() == null);
        if (target_idx_opt) |target_idx| {
            const target_buf = self.ensureBufferSlotInit(target_idx);
            target_buf.resetWithSlice(slice);
            target_buf.cursor = @min(saved_cursor, target_buf.len);
            target_buf.selection_anchor = target_buf.cursor;
            self.saved_versions[target_idx] = target_buf.edit_version;
            self.loaded_from_disk[target_idx] = true;
            self.disk_mtime_hashes[target_idx] = statMtimeHash(full_slice.ptr);
            if (was_scratch) {
                self.scratch_buf.resetWithSlice("");
                self.scratch_saved_version = self.scratch_buf.edit_version;
            }
            self.openFile(target_idx);
        }

        self.show_save_as_prompt = false;
        self.save_as_create_empty = false;
        self.save_as_path.clear();
        self.scanWorkspaceDirectories(false);
        _ = self.reloadModifiedOpenFiles();
        self.refreshGitStatus();
        self.syncWatchSignatures();

        var msg_buf: [96]u8 = undefined;
        const msg = if (create_empty)
            std.fmt.bufPrint(&msg_buf, "Created {s}", .{rel_path}) catch "Created new file"
        else
            std.fmt.bufPrint(&msg_buf, "Saved {s} ({d} B)", .{ rel_path, slice.len }) catch "Saved new file";
        self.setStatusNotice(msg);
        self.ui_ctx.focused_id = self.activeEditorWidgetId();
        self.ui_ctx.invalidateWindow();
        return true;
    }

    /// Opens a file referenced by a `file://` URL, absolute path, or workspace-relative path,
    /// optionally jumping to a `#L<line>` or `:<line>` anchor (e.g. `file:///.../test.md#L3-L19`).
    pub fn openLinkOrFileUrl(self: *EditorState, raw_url: []const u8) bool {
        var path_part = std.mem.trim(u8, raw_url, " \t\r\n\"'`");
        if (path_part.len == 0) return false;

        if (std.mem.startsWith(u8, path_part, "file://")) {
            path_part = path_part["file://".len..];
            if (path_part.len >= 3 and path_part[0] == '/' and std.ascii.isAlphabetic(path_part[1]) and path_part[2] == ':') {
                path_part = path_part[1..];
            }
        } else if (std.mem.startsWith(u8, path_part, "http://") or std.mem.startsWith(u8, path_part, "https://")) {
            return platform.http_fetch.openExternalUrl(path_part);
        }

        var target_line: ?usize = null;
        var heading_frag: []const u8 = "";

        // 1. Parse `#L10` / `#L3-L19` / `#10` or `#heading-slug` fragment if present
        if (std.mem.indexOfScalar(u8, path_part, '#')) |hash_idx| {
            const raw_frag = std.mem.trim(u8, path_part[hash_idx + 1 ..], " \t\r\n");
            var frag = raw_frag;
            path_part = path_part[0..hash_idx];
            if (frag.len > 0 and (frag[0] == 'L' or frag[0] == 'l')) {
                frag = frag[1..];
            }
            var d_end: usize = 0;
            while (d_end < frag.len and std.ascii.isDigit(frag[d_end])) : (d_end += 1) {}
            if (d_end > 0 and (d_end == frag.len or frag[d_end] == '-' or frag[d_end] == 'L' or frag[d_end] == 'l')) {
                target_line = std.fmt.parseInt(usize, frag[0..d_end], 10) catch null;
            }
            if (target_line == null and raw_frag.len > 0) {
                heading_frag = raw_frag;
            }
        }

        // 2. Parse `:10` or `:10:4` suffix if present (skipping Windows drive letter `C:`)
        if (target_line == null) {
            const colon_search_start: usize = if (path_part.len >= 2 and std.ascii.isAlphabetic(path_part[0]) and path_part[1] == ':') 2 else 0;
            if (std.mem.indexOfScalarPos(u8, path_part, colon_search_start, ':')) |colon_idx| {
                const after = path_part[colon_idx + 1 ..];
                var d_end: usize = 0;
                while (d_end < after.len and std.ascii.isDigit(after[d_end])) : (d_end += 1) {}
                if (d_end > 0) {
                    target_line = std.fmt.parseInt(usize, after[0..d_end], 10) catch null;
                    path_part = path_part[0..colon_idx];
                }
            }
        }

        var slash_norm_buf: [512]u8 = undefined;
        if (std.mem.indexOfScalar(u8, path_part, '\\') != null and path_part.len <= slash_norm_buf.len) {
            for (path_part, 0..) |c, i| {
                slash_norm_buf[i] = if (c == '\\') '/' else c;
            }
            path_part = slash_norm_buf[0..path_part.len];
        }

        // 3. Expand leading `~/` and strip leading `./` or workspace cwd prefix if absolute path
        var home_exp_buf: [512]u8 = undefined;
        if (std.mem.startsWith(u8, path_part, "~/") or std.mem.eql(u8, path_part, "~")) {
            const home = platform.bundle.getUserHomeOrDocumentsRoot();
            if (home.len > 0) {
                const rest = if (path_part.len > 1) path_part[1..] else "";
                if (std.fmt.bufPrint(&home_exp_buf, "{s}{s}", .{ home, rest })) |s| {
                    path_part = s;
                } else |_| {}
            }
        }
        while (std.mem.startsWith(u8, path_part, "./")) {
            path_part = path_part[2..];
        }

        // If `path_part` points directly to a directory on disk, switch the active workspace to it
        if (path_part.len > 0 and path_part.len < 250 and !std.mem.eql(u8, path_part, ".")) {
            var dir_check_z: [512:0]u8 = @splat(0);
            if (self.resolveWorkspacePathZ(path_part, &dir_check_z)) |dcz| {
                if (isDirectoryOnDisk(dcz.ptr)) {
                    return self.openWorkspaceDirectory(dcz);
                }
            }
        }

        var cwd_buf: [512]u8 = undefined;
        var rel_candidate = path_part;
        const is_abs = workspace_fs.isAbsolutePath(path_part);
        if (is_abs) {
            const ws_raw_opt: ?[]const u8 = if (self.doc.workspace_root_len > 0)
                self.workspaceRoot()
            else if (getcwd(&cwd_buf, cwd_buf.len)) |cz|
                std.mem.sliceTo(cz, 0)
            else
                null;
            if (ws_raw_opt) |ws_raw| {
                var ws_norm_buf: [512]u8 = undefined;
                const wlen = @min(ws_raw.len, ws_norm_buf.len);
                for (ws_raw[0..wlen], 0..) |c, i| {
                    ws_norm_buf[i] = if (c == '\\') '/' else c;
                }
                const ws_slice = ws_norm_buf[0..wlen];
                if (std.mem.startsWith(u8, path_part, ws_slice)) {
                    var rem = path_part[ws_slice.len..];
                    while (std.mem.startsWith(u8, rem, "/")) {
                        rem = rem[1..];
                    }
                    if (rem.len > 0) {
                        rel_candidate = rem;
                    }
                }
            }
        }

        if (self.file_count == 0) {
            self.refreshWorkspaceFiles(false);
            self.agy.syncWorkspaceRoot(if (self.has_opened_workspace) self.workspaceRoot() else "");
        }

        const wfs = self.workspaceFiles();
        var match_idx: ?usize = null;
        const active_opt = self.activeFileIndex();
        const active_src_idx: ?usize = if (active_opt) |af|
            (if (wfs[af].is_markdown_preview) self.findMarkdownPreviewSourceIndexForBuffer(af) else af)
        else
            null;

        // Pure in-document fragment link (e.g. `#Variables` or `#L20`)
        if (path_part.len == 0) {
            match_idx = active_src_idx;
        }

        // Exact relative path match first
        if (match_idx == null) {
            for (wfs, 0..) |wf, idx| {
                if (wf.isSpecial()) continue;
                if (std.mem.eql(u8, wf.path, rel_candidate) or std.mem.eql(u8, wf.path, path_part)) {
                    match_idx = idx;
                    break;
                }
            }
        }

        // Resolve relative to the current active file's directory (e.g. `langref/01-introduction.md` inside `docs/README.md`)
        var joined_rel_buf: [256]u8 = undefined;
        var joined_rel: []const u8 = "";
        if (match_idx == null and rel_candidate.len > 0) {
            if (active_src_idx) |src_i| {
                const cur_folder = wfs[src_i].folder;
                if (!std.mem.eql(u8, cur_folder, ".") and cur_folder.len > 0) {
                    joined_rel = std.fmt.bufPrint(&joined_rel_buf, "{s}/{s}", .{ cur_folder, rel_candidate }) catch "";
                    if (joined_rel.len > 0) {
                        for (wfs, 0..) |wf, idx| {
                            if (wf.isSpecial()) continue;
                            if (std.mem.eql(u8, wf.path, joined_rel)) {
                                match_idx = idx;
                                break;
                            }
                        }
                    }
                }
            }
        }

        // Fallback: suffix path match or exact filename match
        if (match_idx == null) {
            for (wfs, 0..) |wf, idx| {
                if (wf.isSpecial()) continue;
                if (std.mem.endsWith(u8, path_part, wf.path) and
                    path_part.len > wf.path.len and
                    path_part[path_part.len - wf.path.len - 1] == '/')
                {
                    match_idx = idx;
                    break;
                }
            }
        }
        if (match_idx == null) {
            const base = if (std.mem.lastIndexOfScalar(u8, rel_candidate, '/')) |s| rel_candidate[s + 1 ..] else rel_candidate;
            for (wfs, 0..) |wf, idx| {
                if (wf.isSpecial()) continue;
                if (std.mem.eql(u8, wf.name, base)) {
                    match_idx = idx;
                    break;
                }
            }
        }

        // If still not in workspace list, check if `joined_rel` or `rel_candidate` exists on disk and register it dynamically
        if (match_idx == null) {
            const disk_candidates = [_][]const u8{ joined_rel, rel_candidate };
            for (disk_candidates) |cand| {
                if (cand.len == 0 or cand.len >= 254) continue;
                if (fileExistsInWorkspace(self.workspaceRoot(), cand)) {
                    if (self.ensureFreeDynamicFileSlot()) |new_idx| {
                        const lang = detectLanguageForPath(cand);
                        self.storeDynamicFileSlot(new_idx, cand, lang, false, false, "");
                        self.file_count += 1;
                        self.loadFileFromDiskOrFallback(new_idx);
                        match_idx = new_idx;
                    }
                    break;
                }
            }
        }

        const idx = match_idx orelse return false;
        const keep_md_preview = (path_part.len == 0 and active_opt != null and wfs[active_opt.?].is_markdown_preview and active_src_idx == idx);
        if (!keep_md_preview) {
            if (active_opt != null and wfs[active_opt.?].is_markdown_preview and !wfs[active_opt.?].is_bound_markdown_preview and self.workspaceFiles()[idx].language == .markdown) {
                self.doc.md_preview_source_idx = @intCast(idx);
                self.ensureBufferInOpenList(idx);
            } else {
                self.openFile(idx);
            }
        }
        if (heading_frag.len > 0) {
            self.pending_md_heading.set(heading_frag);
            if (target_line == null) {
                target_line = ui.markdown_mod.findHeadingLine(self.buffers[idx].slice(), heading_frag);
            }
        }
        if (target_line) |ln| {
            if (ln > 0) {
                self.buffers[idx].jumpToLine(ln);
                self.doc.cursor_line = @intCast(ln);
                self.doc.cursor_col = 1;
            }
        }
        self.ui_ctx.focused_id = self.activeEditorWidgetId();
        self.ui_ctx.invalidateWindow();
        return true;
    }

    pub fn isFileModifiedInGit(self: *const EditorState, idx: usize) bool {
        if (idx >= self.fileCount()) return false;
        return self.isFileDirty(idx) or self.git_file_statuses[idx].unstaged or self.git_file_statuses[idx].untracked;
    }

    pub fn isFileStaged(self: *const EditorState, idx: usize) bool {
        if (idx >= self.fileCount()) return false;
        return self.git_file_statuses[idx].staged;
    }

    pub fn isFileUnstagedChange(self: *const EditorState, idx: usize) bool {
        return self.isFileModifiedInGit(idx);
    }

    pub fn stagedFileCount(self: *const EditorState) usize {
        var count: usize = 0;
        for (0..self.fileCount()) |idx| {
            if (self.isFileStaged(idx)) count += 1;
        }
        return count;
    }

    pub fn unstagedChangeCount(self: *const EditorState) usize {
        var count: usize = 0;
        for (0..self.fileCount()) |idx| {
            if (self.isFileUnstagedChange(idx)) count += 1;
        }
        return count;
    }

    pub fn dirtyFileCount(self: *const EditorState) usize {
        var count: usize = 0;
        for (0..self.fileCount()) |idx| {
            if (self.isFileModifiedInGit(idx) or self.isFileStaged(idx)) count += 1;
        }
        return count;
    }

    fn applyOptimisticStagePath(self: *EditorState, rel_path: []const u8, staged: bool) void {
        if (self.findWorkspaceFileIndexByPath(rel_path)) |idx| {
            if (idx < self.git_file_statuses.len) {
                var st = &self.git_file_statuses[idx];
                if (staged) {
                    st.staged = true;
                    if (st.staged_char == ' ' or st.staged_char == 0) {
                        st.staged_char = if (st.untracked) 'A' else if (st.unstaged_char != ' ' and st.unstaged_char != 0) st.unstaged_char else 'M';
                    }
                    st.unstaged = false;
                    st.untracked = false;
                    st.unstaged_char = ' ';
                } else {
                    if (st.staged_char == 'A') {
                        st.untracked = true;
                        st.unstaged = false;
                        st.unstaged_char = '?';
                    } else if (st.staged) {
                        st.unstaged = true;
                        st.unstaged_char = if (st.staged_char != ' ' and st.staged_char != 0) st.staged_char else 'M';
                    }
                    st.staged = false;
                    st.staged_char = ' ';
                }
            }
        }
    }

    pub fn enqueueGitStagePath(self: *EditorState, rel_path: []const u8) bool {
        if (rel_path.len == 0) return false;
        if (self.findWorkspaceFileIndexByPath(rel_path)) |idx| {
            if (self.isFileDirty(idx)) {
                _ = self.saveFileToDisk(idx);
            }
        }
        const eff_ws = if (self.has_opened_workspace) self.workspaceRoot() else "";
        self.git_action_poller.setWorkingDir(eff_ws);
        var item = git_client.QueuedGitAction{ .kind = .stage_path };
        item.arg.set(rel_path);
        const ok = self.git_action_poller.enqueue(item);
        if (ok) {
            self.applyOptimisticStagePath(rel_path, true);
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
        }
        return ok;
    }

    pub fn enqueueGitUnstagePath(self: *EditorState, rel_path: []const u8) bool {
        if (rel_path.len == 0) return false;
        const eff_ws = if (self.has_opened_workspace) self.workspaceRoot() else "";
        self.git_action_poller.setWorkingDir(eff_ws);
        var item = git_client.QueuedGitAction{ .kind = .unstage_path };
        item.arg.set(rel_path);
        const ok = self.git_action_poller.enqueue(item);
        if (ok) {
            self.applyOptimisticStagePath(rel_path, false);
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
        }
        return ok;
    }

    pub fn enqueueGitStageAll(self: *EditorState) bool {
        for (0..self.fileCount()) |idx| {
            if (self.isFileDirty(idx)) {
                _ = self.saveFileToDisk(idx);
            }
        }
        const eff_ws = if (self.has_opened_workspace) self.workspaceRoot() else "";
        self.git_action_poller.setWorkingDir(eff_ws);
        const ok = self.git_action_poller.enqueue(.{ .kind = .stage_all });
        if (ok) {
            for (0..self.fileCount()) |idx| {
                if (idx < self.git_file_statuses.len) {
                    var st = &self.git_file_statuses[idx];
                    if (st.unstaged or st.untracked) {
                        st.staged = true;
                        if (st.staged_char == ' ' or st.staged_char == 0) {
                            st.staged_char = if (st.untracked) 'A' else if (st.unstaged_char != ' ' and st.unstaged_char != 0) st.unstaged_char else 'M';
                        }
                        st.unstaged = false;
                        st.untracked = false;
                        st.unstaged_char = ' ';
                    }
                }
            }
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
        }
        return ok;
    }

    pub fn enqueueGitUnstageAll(self: *EditorState) bool {
        const eff_ws = if (self.has_opened_workspace) self.workspaceRoot() else "";
        self.git_action_poller.setWorkingDir(eff_ws);
        const ok = self.git_action_poller.enqueue(.{ .kind = .unstage_all });
        if (ok) {
            for (0..self.fileCount()) |idx| {
                if (idx < self.git_file_statuses.len) {
                    var st = &self.git_file_statuses[idx];
                    if (st.staged) {
                        if (st.staged_char == 'A') {
                            st.untracked = true;
                            st.unstaged = false;
                            st.unstaged_char = '?';
                        } else {
                            st.unstaged = true;
                            st.unstaged_char = if (st.staged_char != ' ' and st.staged_char != 0) st.staged_char else 'M';
                        }
                        st.staged = false;
                        st.staged_char = ' ';
                    }
                }
            }
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
        }
        return ok;
    }

    pub fn enqueueGitDiscardPath(self: *EditorState, rel_path: []const u8) bool {
        if (rel_path.len == 0) return false;
        const eff_ws = if (self.has_opened_workspace) self.workspaceRoot() else "";
        self.git_action_poller.setWorkingDir(eff_ws);
        var item = git_client.QueuedGitAction{
            .kind = .discard_path,
            .reload_disk_after = true,
        };
        item.arg.set(rel_path);
        const ok = self.git_action_poller.enqueue(item);
        if (ok) {
            if (self.findWorkspaceFileIndexByPath(rel_path)) |idx| {
                if (idx < self.git_file_statuses.len) {
                    self.git_file_statuses[idx].unstaged = false;
                    self.git_file_statuses[idx].unstaged_char = ' ';
                }
            }
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
        }
        return ok;
    }

    pub fn enqueueGitCommit(self: *EditorState, msg: []const u8, stage_all_first: bool) bool {
        const trimmed = std.mem.trim(u8, msg, " \t\r\n");
        if (trimmed.len == 0) return false;
        for (0..self.fileCount()) |idx| {
            if ((stage_all_first or self.isFileStaged(idx)) and self.isFileDirty(idx)) {
                _ = self.saveFileToDisk(idx);
            }
        }
        const eff_ws = if (self.has_opened_workspace) self.workspaceRoot() else "";
        self.git_action_poller.setWorkingDir(eff_ws);
        var item = git_client.QueuedGitAction{
            .kind = .commit,
            .stage_all_first = stage_all_first,
        };
        item.arg.set(trimmed);
        const ok = self.git_action_poller.enqueue(item);
        if (ok) {
            for (0..self.fileCount()) |idx| {
                if (idx < self.git_file_statuses.len) {
                    if (stage_all_first) {
                        self.git_file_statuses[idx] = .{};
                    } else {
                        self.git_file_statuses[idx].staged = false;
                        self.git_file_statuses[idx].staged_char = ' ';
                    }
                }
            }
            self.setStatusNotice("Committing changes...");
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
        }
        return ok;
    }

    pub fn stageFile(self: *EditorState, idx: usize) void {
        if (idx >= self.fileCount()) return;
        if (self.enqueueGitStagePath(self.workspaceFiles()[idx].path)) {
            self.setStatusNotice("Staging file for commit...");
        }
    }

    pub fn unstageFile(self: *EditorState, idx: usize) void {
        if (idx >= self.fileCount()) return;
        if (self.enqueueGitUnstagePath(self.workspaceFiles()[idx].path)) {
            self.setStatusNotice("Unstaging file...");
        }
    }

    pub fn stageAllChanges(self: *EditorState) void {
        if (self.enqueueGitStageAll()) {
            self.setStatusNotice("Staging all modified files...");
        }
    }

    pub fn unstageAllChanges(self: *EditorState) void {
        if (self.enqueueGitUnstageAll()) {
            self.setStatusNotice("Unstaging all files...");
        }
    }

    pub fn discardFileChanges(self: *EditorState, idx: usize) void {
        if (idx >= self.fileCount()) return;
        if (self.enqueueGitDiscardPath(self.workspaceFiles()[idx].path)) {
            self.setStatusNotice("Discarding changes...");
        }
    }

    pub fn commitMessage(self: *const EditorState) []const u8 {
        return self.commit_msg.slice();
    }

    pub fn requestCommit(self: *EditorState) void {
        if (self.stagedFileCount() > 0) {
            _ = self.commitStagedChanges();
            self.ui_ctx.focused_id = self.activeEditorWidgetId();
        } else if (self.unstagedChangeCount() > 0) {
            self.show_stage_all_prompt = true;
            self.ui_ctx.invalidateWindow();
        } else {
            self.setStatusNotice("No changes to commit");
        }
    }

    pub fn commitStagedChanges(self: *EditorState) bool {
        const has_staged = self.stagedFileCount() > 0;
        if (!has_staged and self.unstagedChangeCount() == 0) {
            self.setStatusNotice("No changes to commit");
            return false;
        }
        const msg_raw = std.mem.trim(u8, self.commitMessage(), " \t\r\n");
        const full_msg = if (msg_raw.len > 0) msg_raw else "Update workspace files";
        if (!self.enqueueGitCommit(full_msg, !has_staged)) {
            self.setStatusNotice("Git commit failed");
            return false;
        }
        self.commit_msg.clear();
        self.doc.commit_expanded[0] = true;
        return true;
    }

    pub fn refreshGitStatus(self: *EditorState) void {
        const eff_ws = if (self.has_opened_workspace) self.workspaceRoot() else "";
        _ = git_client.readBranchHeadFast(eff_ws, &self.git_branch);
        self.git_poller.setWorkingDir(eff_ws);
        self.git_log_page_poller.setWorkingDir(eff_ws);
        self.git_commit_files_poller.setWorkingDir(eff_ws);
        self.git_diff_poller.setWorkingDir(eff_ws);
        self.git_action_poller.setWorkingDir(eff_ws);
        self.vcs_graph_poller.setWorkingDir(eff_ws);
        self.git_poller.requestRefresh();
        if (self.git_poller.isBusy()) {
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
        }
    }

    pub fn refreshGitStatusSync(self: *EditorState) void {
        self.refreshGitStatus();
    }

    pub fn findQuery(self: *const EditorState) []const u8 {
        return self.find_query.slice();
    }

    pub fn workspaceSearchQuery(self: *const EditorState) []const u8 {
        return workspace_search.workspaceSearchQuery(self);
    }

    pub fn paletteQuery(self: *const EditorState) []const u8 {
        return self.palette_query.slice();
    }

    pub fn setPaletteQuery(self: *EditorState, prefix: []const u8) void {
        self.palette_query.set(prefix);
        self.palette_selected_idx = 0;
    }

    pub fn openPaletteWithPrefix(self: *EditorState, prefix: []const u8) void {
        self.doc.show_command_palette = true;
        self.setPaletteQuery(prefix);
    }

    /// Returns the single-line selected text slice from the active code editor buffer (if non-empty and free of newlines).
    pub fn activeSingleLineSelection(self: *const EditorState) ?[]const u8 {
        const active_buf = if (self.activeFileIndex()) |f_idx| blk: {
            const wf = self.workspaceFiles()[f_idx];
            if (wf.isSpecial()) return null;
            break :blk &self.buffers[f_idx];
        } else &self.scratch_buf;

        if (!active_buf.hasSelection()) return null;
        const sel = active_buf.selectionRange();
        const text = active_buf.slice();
        if (sel.end <= sel.start or sel.end > text.len) return null;
        const sel_slice = text[sel.start..sel.end];
        if (std.mem.indexOfScalar(u8, sel_slice, '\n') != null or
            std.mem.indexOfScalar(u8, sel_slice, '\r') != null)
        {
            return null;
        }
        return sel_slice;
    }

    /// Opens the Find Bar (`Cmd+F`), pre-populating `find_query` from the active buffer's
    /// single-line selection (if any), and focuses `##find_bar_input` with all text selected.
    pub fn openFindBar(self: *EditorState) void {
        self.doc.show_command_palette = false;
        self.doc.show_find_bar = true;

        if (self.activeSingleLineSelection()) |sel_slice| {
            if (sel_slice.len <= self.find_query.buf.len) {
                self.find_query.set(sel_slice);
            }
        }

        const find_wid = if (self.ui_ctx.id_stack_len > 0)
            self.ui_ctx.resolveIdAndLabel("##find_bar_input").wid
        else
            ui.scopedIdPath(&.{ "vscode_workbench", "editor_pane" }, "##find_bar_input");
        self.ui_ctx.focusAndSelectAll(find_wid);
        self.ui_ctx.invalidateWindow();
    }

    /// Opens the Workspace Search sidebar (`Shift+Cmd+F`), pre-populating `workspace_search` from the
    /// active buffer's single-line selection (if any), and focuses `##workspace_search_input` with all text selected.
    pub fn openWorkspaceSearch(self: *EditorState) void {
        workspace_search.openWorkspaceSearch(self);
    }

    /// Opens the Debugger plugin sidebar (`lldb_debug.debugger` / `builtin.lldb_debug`) when available.
    pub fn openDebugSidebar(self: *EditorState) void {
        plugin_manager.PluginManager.openDebugSidebar(self);
    }

    /// Opens the bottom panel switched to the `Debug Console` plugin tab (`3`).
    pub fn openDebugConsole(self: *EditorState) void {
        plugin_manager.PluginManager.openDebugConsole(self);
    }

    // ========================================================================
    // Antigravity (`agy`) Contextual Prompts (§6) & TUI Handoff (§5.4)
    // ========================================================================

    /// Synchronizes shared provider catalogs (`antigravity` hub ports/CSRF/models/conversations and
    /// `codex` models/conversations) and active workspace root across `self.agy` and all active
    /// `*agent-N*` buffer sessions without cross-contaminating different providers.
    pub fn syncAgyHubState(self: *EditorState) void {
        self.agy.async_hub_managed = true;
        self.supercomplete.async_hub_managed = true;
        if (self.agy.provider == .antigravity and
            (self.agy.ls_port == 0 or self.agy.csrf_len == 0) and
            self.supercomplete.isConnected())
        {
            self.agy.ls_port = self.supercomplete.ls_port;
            self.agy.alt_port = self.supercomplete.alt_port;
            self.agy.csrf_buf = self.supercomplete.csrf_buf;
            self.agy.csrf_len = self.supercomplete.csrf_len;
            if (std.mem.eql(u8, self.agy.statusText(), "Idle · Local Socket") or
                std.mem.eql(u8, self.agy.statusText(), "Waiting for Antigravity Hub...") or
                std.mem.eql(u8, self.agy.statusText(), "Starting Antigravity Hub..."))
            {
                self.agy.setStatus("Connected to Hub");
            }
        }

        const eff_ws = if (self.has_opened_workspace) self.workspaceRoot() else "";
        self.agy.syncWorkspaceRoot(eff_ws);

        // Partition synchronization strictly by `AgentProvider`
        const providers = [_]agy_client.AgentProvider{ .antigravity, .codex };
        for (providers) |prov| {
            var hub_src: ?*const agy_client.AgySession = if (self.agy.provider == prov and self.agy.ls_port != 0 and self.agy.csrf_len > 0)
                &self.agy
            else
                null;
            var model_src: ?*const agy_client.AgySession = if (self.agy.provider == prov and self.agy.models_fetched)
                &self.agy
            else
                null;
            var conv_src: ?*const agy_client.AgySession = if (self.agy.provider == prov and self.agy.conversations_fetched)
                &self.agy
            else
                null;
            var any_models_att = (self.agy.provider == prov and self.agy.models_attempted);
            var any_convs_att = (self.agy.provider == prov and self.agy.conversations_attempted);

            for (0..self.agent_slot_used.len) |i| {
                if (!self.agent_slot_used[i]) continue;
                const sess = &self.agent_sessions[i];
                if (sess.provider != prov) continue;
                if (prov == .antigravity and hub_src == null and sess.ls_port != 0 and sess.csrf_len > 0) {
                    hub_src = sess;
                }
                if (sess.models_fetched) {
                    if (model_src == null or sess.model_count > model_src.?.model_count) {
                        model_src = sess;
                    }
                }
                if (sess.conversations_fetched) {
                    if (conv_src == null or sess.conversation_count > conv_src.?.conversation_count) {
                        conv_src = sess;
                    }
                }
                if (sess.models_attempted) any_models_att = true;
                if (sess.conversations_attempted) any_convs_att = true;
            }

            if (prov == .antigravity) {
                if (hub_src == null and self.supercomplete.isConnected()) {
                    for (0..self.agent_slot_used.len) |i| {
                        if (!self.agent_slot_used[i]) continue;
                        const sess = &self.agent_sessions[i];
                        if (sess.provider == .antigravity and (sess.ls_port == 0 or sess.csrf_len == 0)) {
                            sess.ls_port = self.supercomplete.ls_port;
                            sess.alt_port = self.supercomplete.alt_port;
                            sess.csrf_buf = self.supercomplete.csrf_buf;
                            sess.csrf_len = self.supercomplete.csrf_len;
                        }
                    }
                } else if (hub_src) |hs| {
                    if (!self.supercomplete.isConnected() or self.supercomplete.ls_port != hs.ls_port or self.supercomplete.alt_port != hs.alt_port) {
                        self.supercomplete.ls_port = hs.ls_port;
                        self.supercomplete.alt_port = hs.alt_port;
                        self.supercomplete.csrf_buf = hs.csrf_buf;
                        self.supercomplete.csrf_len = hs.csrf_len;
                    }
                }
            }

            if (self.agy.provider == prov) {
                if (hub_src) |hs| {
                    if (hs != &self.agy) self.agy.shareHubStateFrom(hs);
                }
                if (model_src) |ms| {
                    if (ms != &self.agy) self.agy.shareHubStateFrom(ms);
                }
                if (conv_src) |cs| {
                    if (cs != &self.agy) self.agy.shareHubStateFrom(cs);
                }
                if (any_models_att) self.agy.models_attempted = true;
                if (any_convs_att) self.agy.conversations_attempted = true;
            }

            for (0..self.agent_sessions.len) |i| {
                self.agent_sessions[i].async_hub_managed = true;
                self.agent_sessions[i].syncWorkspaceRoot(eff_ws);
                if (self.agent_sessions[i].provider != prov) continue;
                if (hub_src) |hs| {
                    if (hs != &self.agent_sessions[i]) self.agent_sessions[i].shareHubStateFrom(hs);
                }
                if (model_src) |ms| {
                    if (ms != &self.agent_sessions[i]) self.agent_sessions[i].shareHubStateFrom(ms);
                }
                if (conv_src) |cs| {
                    if (cs != &self.agent_sessions[i]) self.agent_sessions[i].shareHubStateFrom(cs);
                }
                if (any_models_att) self.agent_sessions[i].models_attempted = true;
                if (any_convs_att) self.agent_sessions[i].conversations_attempted = true;
            }
        }
    }

    pub fn anyModelsAttemptedFor(self: *const EditorState, provider: agy_client.AgentProvider) bool {
        if (self.agy.provider == provider and self.agy.models_attempted) return true;
        for (0..self.agent_slot_used.len) |i| {
            if (self.agent_slot_used[i] and self.agent_sessions[i].provider == provider and self.agent_sessions[i].models_attempted) {
                return true;
            }
        }
        return false;
    }

    pub fn anyConversationsAttemptedFor(self: *const EditorState, provider: agy_client.AgentProvider) bool {
        if (self.agy.provider == provider and self.agy.conversations_attempted) return true;
        for (0..self.agent_slot_used.len) |i| {
            if (self.agent_slot_used[i] and self.agent_sessions[i].provider == provider and self.agent_sessions[i].conversations_attempted) {
                return true;
            }
        }
        return false;
    }

    pub fn anyAgyModelsAttempted(self: *const EditorState) bool {
        return self.anyModelsAttemptedFor(.antigravity);
    }

    pub fn anyAgyConversationsAttempted(self: *const EditorState) bool {
        return self.anyConversationsAttemptedFor(.antigravity);
    }

    /// Returns `true` when the Agent panel or an `*agent-N*` buffer/turn is active in the UI.
    pub fn isAnyAgentUiActive(self: *const EditorState) bool {
        if (self.doc.show_agent_panel) return true;
        if (self.agy.is_running_turn or self.agy.queued_prompt_len > 0 or self.agy.queued_attachment_count > 0) return true;
        for (0..self.agent_slot_used.len) |i| {
            if (!self.agent_slot_used[i]) continue;
            const sess = &self.agent_sessions[i];
            if (sess.is_running_turn or sess.queued_prompt_len > 0 or sess.queued_attachment_count > 0) return true;
        }
        const total = self.fileCount();
        if (total == 0) return false;
        const open_n = self.openBufferCount();
        for (0..open_n) |ob_i| {
            const f_idx = @as(usize, self.doc.open_buffers[ob_i]) % total;
            if (self.files[f_idx].is_agent) return true;
        }
        const p_count = self.paneCount();
        for (0..p_count) |p_idx| {
            if (self.paneActiveFile(p_idx)) |f_idx| {
                if (f_idx < self.files.len and self.files[f_idx].is_agent) return true;
            }
        }
        return false;
    }

    pub fn switchAgentSessionProvider(
        self: *EditorState,
        session: *agy_client.AgySession,
        new_provider: agy_client.AgentProvider,
    ) void {
        session.setProvider(new_provider);
        self.doc.default_agent_provider = new_provider;
        if (self.has_opened_workspace) {
            session.syncWorkspaceRoot(self.workspaceRoot());
        }
        self.syncAgyHubState();
        if (!self.anyModelsAttemptedFor(new_provider)) {
            session.ensureModelsLoaded();
        }
        if (!self.anyConversationsAttemptedFor(new_provider)) {
            session.ensureConversationsLoaded();
        }
        self.syncAgyHubState();
        var msg_buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Agent provider: {s}", .{new_provider.displayName()}) catch "Switched agent provider";
        self.setStatusNotice(msg);
        if (self.ui_ctx.platform_ctx) |pctx| {
            if (session.hasInFlightIo()) pctx.needs_continuous_redraw = true;
        }
        self.ui_ctx.invalidateWindow();
    }

    pub fn refreshAllAgyConversations(self: *EditorState) void {
        self.agy.conversations_fetched = false;
        self.agy.conversations_attempted = false;
        self.agy.conversation_count = 0;
        for (0..self.agent_sessions.len) |i| {
            self.agent_sessions[i].conversations_fetched = false;
            self.agent_sessions[i].conversations_attempted = false;
            self.agent_sessions[i].conversation_count = 0;
        }
        if (!self.agy.isBusy()) {
            self.agy.refreshConversations();
            self.syncAgyHubState();
            return;
        }
        for (0..self.agent_slot_used.len) |i| {
            if (self.agent_slot_used[i] and !self.agent_sessions[i].isBusy()) {
                self.agent_sessions[i].refreshConversations();
                self.syncAgyHubState();
                return;
            }
        }
    }

    /// Returns the `AgySession` for the currently active `*agent-N*` buffer if the focused pane
    /// is displaying an agent buffer; otherwise returns `&self.agy` (the right-side Agent Panel).
    pub fn activeAgySession(self: *EditorState) *agy_client.AgySession {
        if (self.activeFileIndex()) |f_idx| {
            const wf = self.workspaceFiles()[f_idx];
            if (wf.is_agent) {
                const slot = self.ensureAgentSlot(wf.agent_slot);
                return &self.agent_sessions[slot];
            }
        }
        return &self.agy;
    }

    pub fn activeAgyPrompt(self: *EditorState) *platform.InlineString(8192) {
        if (self.activeFileIndex()) |f_idx| {
            const wf = self.workspaceFiles()[f_idx];
            if (wf.is_agent) {
                const slot = self.ensureAgentSlot(wf.agent_slot);
                return &self.agent_prompts[slot];
            }
        }
        return &self.agy_prompt;
    }

    pub fn contextMenuAgySession(self: *EditorState) *agy_client.AgySession {
        if (self.context_menu_agent_slot) |slot| {
            if (slot < self.agent_sessions.len) return &self.agent_sessions[slot];
        }
        return &self.agy;
    }

    /// Resolves the best non-special source file index to attach as `@file` context for an agent prompt.
    /// Checks the active pane first, then any visible split pane, and finally the open buffers list.
    pub fn contextFileIndexForAgent(self: *const EditorState) ?usize {
        if (self.activeFileIndex()) |f_idx| {
            const wf = self.workspaceFiles()[f_idx];
            if (!wf.isSpecial()) return f_idx;
        }
        const p_count = self.paneCount();
        for (0..p_count) |p_idx| {
            if (self.paneActiveFile(p_idx)) |f_idx| {
                const wf = self.workspaceFiles()[f_idx];
                if (!wf.isSpecial()) return f_idx;
            }
        }
        const open_n = self.openBufferCount();
        for (0..open_n) |i| {
            const f_idx: usize = self.doc.open_buffers[i];
            if (f_idx < self.fileCount()) {
                const wf = self.workspaceFiles()[f_idx];
                if (!wf.isSpecial()) return f_idx;
            }
        }
        return null;
    }

    pub fn agyPrompt(self: *const EditorState) []const u8 {
        return self.agy_prompt.slice();
    }

    fn langFenceTag(lang: ui.CodeLanguage) []const u8 {
        return switch (lang) {
            .zig => "zig",
            .cpp => "cpp",
            .java => "java",
            .go => "go",
            .systemverilog => "systemverilog",
            .rust => "rust",
            .python => "python",
            .typescript => "ts",
            .vhdl => "vhdl",
            .chisel => "scala",
            .devicetree => "dts",
            .markdown => "markdown",
            .json => "json",
            .bash => "sh",
            .plain => "",
        };
    }

    const MentionedFileSpec = struct {
        file_idx: usize,
        start_line: ?usize = null,
        end_line: ?usize = null,
    };

    fn isMentionBoundaryBefore(s: []const u8, idx: usize) bool {
        if (idx == 0) return true;
        return switch (s[idx - 1]) {
            ' ', '\t', '\n', '\r', '(', '[', '{', ',', '"', '\'' => true,
            else => false,
        };
    }

    fn parseMentionLineRange(tok: []const u8) struct { file_part: []const u8, start_line: ?usize, end_line: ?usize } {
        const search_start: usize = if (tok.len >= 2 and std.ascii.isAlphabetic(tok[0]) and tok[1] == ':') 2 else 0;
        const colon_idx = std.mem.lastIndexOfScalar(u8, tok, ':') orelse return .{
            .file_part = tok,
            .start_line = null,
            .end_line = null,
        };
        if (colon_idx <= search_start) {
            return .{ .file_part = tok, .start_line = null, .end_line = null };
        }
        const range_str = tok[colon_idx + 1 ..];
        if (range_str.len == 0) {
            return .{ .file_part = tok, .start_line = null, .end_line = null };
        }
        if (std.mem.indexOfScalar(u8, range_str, '-')) |dash_idx| {
            const s_str = range_str[0..dash_idx];
            const e_str = range_str[dash_idx + 1 ..];
            const s_ln = std.fmt.parseInt(usize, s_str, 10) catch return .{ .file_part = tok, .start_line = null, .end_line = null };
            const e_ln = std.fmt.parseInt(usize, e_str, 10) catch return .{ .file_part = tok, .start_line = null, .end_line = null };
            if (s_ln > 0 and e_ln > 0) {
                return .{
                    .file_part = tok[0..colon_idx],
                    .start_line = @min(s_ln, e_ln),
                    .end_line = @max(s_ln, e_ln),
                };
            }
        } else {
            const single_ln = std.fmt.parseInt(usize, range_str, 10) catch return .{ .file_part = tok, .start_line = null, .end_line = null };
            if (single_ln > 0) {
                return .{
                    .file_part = tok[0..colon_idx],
                    .start_line = single_ln,
                    .end_line = single_ln,
                };
            }
        }
        return .{ .file_part = tok, .start_line = null, .end_line = null };
    }

    fn matchWorkspaceFileForMention(self: *const EditorState, raw_file: []const u8) ?usize {
        var clean = std.mem.trim(u8, raw_file, " \t\r\n\"'");
        var norm_buf: [256]u8 = undefined;
        if (std.mem.indexOfScalar(u8, clean, '\\') != null and clean.len <= norm_buf.len) {
            for (clean, 0..) |c, i| {
                norm_buf[i] = if (c == '\\') '/' else c;
            }
            clean = norm_buf[0..clean.len];
        }
        while (std.mem.startsWith(u8, clean, "./")) {
            clean = clean[2..];
        }
        if (clean.len == 0) return null;

        const wfs = self.workspaceFiles();
        for (wfs, 0..) |wf, idx| {
            if (wf.isSpecial()) continue;
            if (std.mem.eql(u8, wf.path, clean)) return idx;
        }

        if (std.mem.indexOfScalar(u8, clean, '/') != null) {
            var suffix_matches: usize = 0;
            var suffix_idx: ?usize = null;
            for (wfs, 0..) |wf, idx| {
                if (wf.isSpecial()) continue;
                if (wf.path.len > clean.len and
                    std.mem.endsWith(u8, wf.path, clean) and
                    wf.path[wf.path.len - clean.len - 1] == '/')
                {
                    suffix_matches += 1;
                    suffix_idx = idx;
                }
            }
            if (suffix_matches == 1) return suffix_idx;
            return null;
        }

        var base_matches: usize = 0;
        var base_idx: ?usize = null;
        for (wfs, 0..) |wf, idx| {
            if (wf.isSpecial()) continue;
            if (std.mem.eql(u8, wf.name, clean)) {
                base_matches += 1;
                base_idx = idx;
            }
        }
        if (base_matches == 1) return base_idx;
        return null;
    }

    fn formatDiagnosticsMentionSection(self: *EditorState, arena: std.mem.Allocator) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        var total_diags: usize = 0;

        if (self.contextFileIndexForAgent()) |f_idx| {
            const wf = self.workspaceFiles()[f_idx];
            if (!wf.isSpecial()) {
                self.ensureFileLoaded(f_idx);
                var diags_buf: [16]DiagnosticItem = undefined;
                const d_count = scanDiagnostics(self, f_idx, &diags_buf);
                if (d_count > 0) {
                    const hdr = std.fmt.allocPrint(arena, "Diagnostics (`{s}`):\n", .{wf.path}) catch "";
                    out.appendSlice(arena, hdr) catch {};
                    for (diags_buf[0..d_count]) |d| {
                        const sev = switch (d.severity) {
                            .err => "error",
                            .warn => "warning",
                            .info => "note",
                        };
                        const entry = std.fmt.allocPrint(arena, "- Line {d} [{s}]: {s}\n", .{ d.line, sev, d.message }) catch continue;
                        out.appendSlice(arena, entry) catch continue;
                        total_diags += 1;
                    }
                }
            }
        }

        if (total_diags == 0) {
            const open_n = self.openBufferCount();
            const wfs = self.workspaceFiles();
            for (0..open_n) |i| {
                const f_idx: usize = self.doc.open_buffers[i];
                if (f_idx >= wfs.len or wfs[f_idx].isSpecial()) continue;
                self.ensureFileLoaded(f_idx);
                var diags_buf: [16]DiagnosticItem = undefined;
                const d_count = scanDiagnostics(self, f_idx, &diags_buf);
                if (d_count > 0) {
                    const hdr = std.fmt.allocPrint(arena, "Diagnostics (`{s}`):\n", .{wfs[f_idx].path}) catch "";
                    out.appendSlice(arena, hdr) catch {};
                    for (diags_buf[0..d_count]) |d| {
                        const sev = switch (d.severity) {
                            .err => "error",
                            .warn => "warning",
                            .info => "note",
                        };
                        const entry = std.fmt.allocPrint(arena, "- Line {d} [{s}]: {s}\n", .{ d.line, sev, d.message }) catch continue;
                        out.appendSlice(arena, entry) catch continue;
                        total_diags += 1;
                    }
                    break;
                }
            }
        }

        if (total_diags == 0) {
            if (self.contextFileIndexForAgent()) |f_idx| {
                const wf = self.workspaceFiles()[f_idx];
                if (!wf.isSpecial()) {
                    return std.fmt.allocPrint(arena, "Diagnostics (`{s}`): none", .{wf.path}) catch "Diagnostics: none";
                }
            }
            return "Diagnostics: none";
        }
        return std.mem.trimEnd(u8, out.items, "\n");
    }

    fn formatTerminalMentionSection(self: *EditorState, arena: std.mem.Allocator) struct { section: []const u8, used_selection: bool } {
        var target_vt: *const ui.VTerm = &self.vterm;
        var term_label: []const u8 = "*terminal*";

        if (self.activeFileIndex()) |active_idx| {
            const active_wf = self.workspaceFiles()[active_idx];
            if (active_wf.is_terminal) {
                const t_slot = self.ensureTerminalSlot(active_wf.terminal_slot);
                target_vt = &self.term_vterms[t_slot];
                term_label = active_wf.name;
            }
        } else if (self.ui_ctx.focused_id != ui.id("workbench_vterm") and !self.doc.show_bottom_panel) {
            const p_count = self.paneCount();
            const wfs = self.workspaceFiles();
            for (0..p_count) |p_idx| {
                if (self.paneActiveFile(p_idx)) |pf_idx| {
                    if (pf_idx < wfs.len and wfs[pf_idx].is_terminal) {
                        const t_slot = self.ensureTerminalSlot(wfs[pf_idx].terminal_slot);
                        target_vt = &self.term_vterms[t_slot];
                        term_label = wfs[pf_idx].name;
                        break;
                    }
                }
            }
        }

        if (target_vt.hasSelection()) {
            if (target_vt.copySelectionAlloc(arena)) |term_sel| {
                const clamped = term_sel[0..@min(term_sel.len, 12 * 1024)];
                const sec = std.fmt.allocPrint(arena, "Terminal (`{s}`):\n```sh\n{s}\n```", .{ term_label, clamped }) catch "";
                return .{ .section = sec, .used_selection = true };
            }
        }

        const total_r = @max(@as(usize, 1), target_vt.totalVirtualRows());
        const cols = @min(target_vt.cols, ui.vterm_mod.MaxCols);
        var last_non_empty: ?usize = null;
        var r_idx: usize = total_r;
        while (r_idx > 0) {
            r_idx -= 1;
            const cells = target_vt.getVirtualRowCells(r_idx);
            var end_col: usize = cols;
            while (end_col > 0 and (cells[end_col - 1].ch == ' ' or cells[end_col - 1].ch == 0)) : (end_col -= 1) {}
            if (end_col > 0) {
                last_non_empty = r_idx;
                break;
            }
        }

        if (last_non_empty) |last_r| {
            const start_r = (last_r + 1) -| 120;
            var snippet: std.ArrayList(u8) = .empty;
            const max_bytes: usize = 12 * 1024;
            var vr = start_r;
            while (vr <= last_r and snippet.items.len < max_bytes) : (vr += 1) {
                const cells = target_vt.getVirtualRowCells(vr);
                var end_col: usize = cols;
                while (end_col > 0 and (cells[end_col - 1].ch == ' ' or cells[end_col - 1].ch == 0)) : (end_col -= 1) {}
                if (vr > start_r) {
                    snippet.append(arena, '\n') catch break;
                }
                for (0..end_col) |c| {
                    if (snippet.items.len >= max_bytes) break;
                    const ch = cells[c].ch;
                    snippet.append(arena, if (ch == 0) ' ' else ch) catch break;
                }
            }
            const trimmed_snip = std.mem.trim(u8, snippet.items, "\n");
            if (trimmed_snip.len > 0) {
                const sec = std.fmt.allocPrint(arena, "Terminal (`{s}`):\n```sh\n{s}\n```", .{ term_label, trimmed_snip }) catch "";
                return .{ .section = sec, .used_selection = false };
            }
        }

        const empty_sec = std.fmt.allocPrint(arena, "Terminal (`{s}`):\n```sh\n(empty)\n```", .{term_label}) catch "";
        return .{ .section = empty_sec, .used_selection = false };
    }

    fn formatSelectionMentionSection(self: *EditorState, arena: std.mem.Allocator) ?struct { section: []const u8, file_idx: ?usize, is_terminal: bool } {
        if (self.ui_ctx.focused_id == ui.id("workbench_vterm") and self.vterm.hasSelection()) {
            if (self.vterm.copySelectionAlloc(arena)) |term_sel| {
                const clamped = term_sel[0..@min(term_sel.len, 12 * 1024)];
                const sec = std.fmt.allocPrint(arena, "Terminal (`*terminal*`):\n```sh\n{s}\n```", .{clamped}) catch return null;
                return .{ .section = sec, .file_idx = null, .is_terminal = true };
            }
        }
        if (self.activeFileIndex()) |active_idx| {
            const active_wf = self.workspaceFiles()[active_idx];
            if (active_wf.is_terminal) {
                const t_slot = self.ensureTerminalSlot(active_wf.terminal_slot);
                const vt = &self.term_vterms[t_slot];
                if (vt.hasSelection()) {
                    if (vt.copySelectionAlloc(arena)) |term_sel| {
                        const clamped = term_sel[0..@min(term_sel.len, 12 * 1024)];
                        const sec = std.fmt.allocPrint(arena, "Terminal (`{s}`):\n```sh\n{s}\n```", .{ active_wf.name, clamped }) catch return null;
                        return .{ .section = sec, .file_idx = null, .is_terminal = true };
                    }
                }
            }
        }
        if (self.resolvePdfSourceForPane(self.activePaneIndex())) |pdf_src| {
            const pdf_doc = self.ui_ctx.parsePdfCached(pdf_src.eff_bytes, pdf_src.eff_path);
            const pdf_view = self.pdfViewStateForPane(self.activePaneIndex(), pdf_src.file_idx, pdf_src.is_direct_pdf);
            const label = if (pdf_src.eff_path.len > 0) pdf_src.eff_path else pdf_doc.title.slice();
            if (pdf_view.hasSelection()) {
                if (pdf_view.copySelectionWithSourceAlloc(pdf_doc, pdf_src.eff_bytes, pdf_src.eff_path, arena)) |pdf_sel| {
                    const sel = pdf_view.normalizedSelection().?;
                    const clamped = pdf_sel[0..@min(pdf_sel.len, 12 * 1024)];
                    const sec = std.fmt.allocPrint(arena, "PDF (`{s}`, page {d}-{d}):\n```text\n{s}\n```", .{ label, sel.start.page_idx + 1, sel.end.page_idx + 1, clamped }) catch return null;
                    return .{ .section = sec, .file_idx = null, .is_terminal = false };
                }
            }
        }
        if (self.contextFileIndexForAgent()) |f_idx| {
            const wf = self.workspaceFiles()[f_idx];
            if (!wf.isSpecial()) {
                self.ensureFileLoaded(f_idx);
                const buf = &self.buffers[f_idx];
                if (buf.hasSelection()) {
                    const sel_range = buf.selectionRange();
                    const start_lc = buf.offsetToLineCol(sel_range.start);
                    const end_lc = buf.offsetToLineCol(sel_range.end);
                    const sel_slice = buf.selectedSlice();
                    const clamped = sel_slice[0..@min(sel_slice.len, 12 * 1024)];
                    const fence = langFenceTag(wf.language);
                    const sec = std.fmt.allocPrint(arena, "File: `{s}` (lines {d}-{d}):\n```{s}\n{s}\n```", .{ wf.path, start_lc.line + 1, end_lc.line + 1, fence, clamped }) catch return null;
                    return .{ .section = sec, .file_idx = f_idx, .is_terminal = false };
                }
            }
        }
        return null;
    }

    pub fn formatContextualPrompt(self: *EditorState, instruction: []const u8, include_context: bool) []const u8 {
        const arena = self.frame_arena.allocator();
        var sections: std.ArrayList([]const u8) = .empty;

        var added_diags = false;
        var added_terminal = false;
        var added_selection = false;
        var selection_file_idx: ?usize = null;
        var selection_is_terminal = false;

        var mentioned: [16]MentionedFileSpec = undefined;
        var mentioned_count: usize = 0;

        var pos: usize = 0;
        while (pos < instruction.len) {
            if (instruction[pos] != '@' or !isMentionBoundaryBefore(instruction, pos)) {
                pos += 1;
                continue;
            }
            var end_pos: usize = pos + 1;
            while (end_pos < instruction.len) : (end_pos += 1) {
                const ch = instruction[end_pos];
                if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or
                    ch == '(' or ch == ')' or ch == ']' or ch == '}' or
                    ch == '"' or ch == '\'' or ch == '<' or ch == '>')
                {
                    break;
                }
            }
            if (end_pos < instruction.len and instruction[end_pos] == '(') {
                pos = end_pos + 1;
                continue;
            }
            const raw_tok = instruction[pos + 1 .. end_pos];
            const tok = std.mem.trimEnd(u8, raw_tok, ",.;:?!");
            pos = end_pos;
            if (tok.len == 0) continue;

            if (std.ascii.eqlIgnoreCase(tok, "diagnostics")) {
                if (!added_diags) {
                    added_diags = true;
                    const sec = self.formatDiagnosticsMentionSection(arena);
                    if (sec.len > 0) sections.append(arena, sec) catch {};
                }
                continue;
            }
            if (std.ascii.eqlIgnoreCase(tok, "terminal")) {
                if (!added_terminal) {
                    added_terminal = true;
                    const res = self.formatTerminalMentionSection(arena);
                    if (res.used_selection) selection_is_terminal = true;
                    if (res.section.len > 0) sections.append(arena, res.section) catch {};
                }
                continue;
            }
            if (std.ascii.eqlIgnoreCase(tok, "selection")) {
                if (!added_selection) {
                    if (self.formatSelectionMentionSection(arena)) |sel_res| {
                        added_selection = true;
                        selection_file_idx = sel_res.file_idx;
                        selection_is_terminal = sel_res.is_terminal;
                        sections.append(arena, sel_res.section) catch {};
                    }
                }
                continue;
            }

            const parsed_ref = parseMentionLineRange(tok);
            if (self.matchWorkspaceFileForMention(parsed_ref.file_part)) |f_idx| {
                var dup = false;
                for (mentioned[0..mentioned_count]) |m| {
                    if (m.file_idx == f_idx and m.start_line == parsed_ref.start_line and m.end_line == parsed_ref.end_line) {
                        dup = true;
                        break;
                    }
                }
                if (dup) continue;
                if (mentioned_count < mentioned.len) {
                    mentioned[mentioned_count] = .{
                        .file_idx = f_idx,
                        .start_line = parsed_ref.start_line,
                        .end_line = parsed_ref.end_line,
                    };
                    mentioned_count += 1;
                }

                self.ensureFileLoaded(f_idx);
                const wf = self.workspaceFiles()[f_idx];
                const buf = &self.buffers[f_idx];
                const fence = langFenceTag(wf.language);
                const max_snippet_bytes: usize = 12 * 1024;
                const full_slice = buf.slice();

                if (parsed_ref.start_line) |req_start| {
                    const total_lines = @max(@as(usize, 1), buf.lineCount());
                    const s_line = std.math.clamp(req_start, 1, total_lines);
                    const e_line = std.math.clamp(parsed_ref.end_line orelse req_start, s_line, total_lines);
                    const b_start = buf.lineRangeByIndex(s_line - 1).start;
                    const b_end = @max(b_start, buf.lineRangeByIndex(e_line - 1).end);
                    const raw_snip = full_slice[b_start..@min(b_end, full_slice.len)];
                    const clamped = raw_snip[0..@min(raw_snip.len, max_snippet_bytes)];
                    const sec = std.fmt.allocPrint(
                        arena,
                        "File: `{s}` (lines {d}-{d}):\n```{s}\n{s}\n```",
                        .{ wf.path, s_line, e_line, fence, clamped },
                    ) catch continue;
                    sections.append(arena, sec) catch {};
                } else {
                    const clamped = full_slice[0..@min(full_slice.len, max_snippet_bytes)];
                    const sec = std.fmt.allocPrint(
                        arena,
                        "File: `{s}`:\n```{s}\n{s}\n```",
                        .{ wf.path, fence, clamped },
                    ) catch continue;
                    sections.append(arena, sec) catch {};
                }
            }
        }

        if (include_context) {
            var handled_default = false;
            if (self.ui_ctx.focused_id == ui.id("workbench_vterm") and self.vterm.hasSelection()) {
                handled_default = true;
                if (!added_terminal and !selection_is_terminal) {
                    if (self.vterm.copySelectionAlloc(arena)) |term_sel| {
                        const sec = std.fmt.allocPrint(arena, "Terminal (`*terminal*`):\n```sh\n{s}\n```", .{term_sel}) catch "";
                        if (sec.len > 0) sections.append(arena, sec) catch {};
                    }
                }
            } else if (self.activeFileIndex()) |active_idx| {
                const active_wf = self.workspaceFiles()[active_idx];
                if (active_wf.is_terminal) {
                    handled_default = true;
                    if (!added_terminal and !selection_is_terminal) {
                        const t_slot = self.ensureTerminalSlot(active_wf.terminal_slot);
                        const vt = &self.term_vterms[t_slot];
                        if (vt.hasSelection()) {
                            if (vt.copySelectionAlloc(arena)) |term_sel| {
                                const sec = std.fmt.allocPrint(arena, "Terminal (`{s}`):\n```sh\n{s}\n```", .{ active_wf.name, term_sel }) catch "";
                                if (sec.len > 0) sections.append(arena, sec) catch {};
                            }
                        }
                    }
                }
            }

            if (!handled_default) {
                if (self.resolvePdfSourceForPane(self.activePaneIndex())) |pdf_src| {
                    handled_default = true;
                    const pdf_doc = self.ui_ctx.parsePdfCached(pdf_src.eff_bytes, pdf_src.eff_path);
                    const pdf_view = self.pdfViewStateForPane(self.activePaneIndex(), pdf_src.file_idx, pdf_src.is_direct_pdf);
                    const label = if (pdf_src.eff_path.len > 0) pdf_src.eff_path else pdf_doc.title.slice();
                    if (pdf_view.hasSelection()) {
                        if (!added_selection) {
                            if (pdf_view.copySelectionWithSourceAlloc(pdf_doc, pdf_src.eff_bytes, pdf_src.eff_path, arena)) |pdf_sel| {
                                const sel = pdf_view.normalizedSelection().?;
                                const sec = std.fmt.allocPrint(arena, "PDF (`{s}`, page {d}-{d}):\n```text\n{s}\n```", .{ label, sel.start.page_idx + 1, sel.end.page_idx + 1, pdf_sel }) catch "";
                                if (sec.len > 0) sections.append(arena, sec) catch {};
                            }
                        }
                    } else {
                        var page_tmp = pdf_view.*;
                        page_tmp.selectPageWithSource(pdf_doc, pdf_view.current_page, pdf_src.eff_bytes, pdf_src.eff_path);
                        if (page_tmp.copySelectionWithSourceAlloc(pdf_doc, pdf_src.eff_bytes, pdf_src.eff_path, arena)) |page_txt| {
                            const sec = std.fmt.allocPrint(arena, "PDF (`{s}`, page {d} of {d}):\n```text\n{s}\n```", .{ label, pdf_view.current_page + 1, pdf_doc.page_count, page_txt }) catch "";
                            if (sec.len > 0) sections.append(arena, sec) catch {};
                        }
                    }
                }
            }

            if (!handled_default) {
                if (self.contextFileIndexForAgent()) |f_idx| {
                    const wf = self.workspaceFiles()[f_idx];
                    if (!wf.isSpecial()) {
                        var active_file_mentioned = false;
                        for (mentioned[0..mentioned_count]) |m| {
                            if (m.file_idx == f_idx) {
                                active_file_mentioned = true;
                                break;
                            }
                        }
                        self.ensureFileLoaded(f_idx);
                        const buf = &self.buffers[f_idx];
                        if (buf.hasSelection()) {
                            const already_has_sel = (added_selection and selection_file_idx == f_idx);
                            if (!already_has_sel and !active_file_mentioned) {
                                const sel_range = buf.selectionRange();
                                const start_lc = buf.offsetToLineCol(sel_range.start);
                                const end_lc = buf.offsetToLineCol(sel_range.end);
                                const sel_slice = buf.selectedSlice();
                                const fence = langFenceTag(wf.language);
                                const sec = std.fmt.allocPrint(
                                    arena,
                                    "File: `{s}` (lines {d}-{d}):\n```{s}\n{s}\n```",
                                    .{ wf.path, start_lc.line + 1, end_lc.line + 1, fence, sel_slice },
                                ) catch "";
                                if (sec.len > 0) sections.append(arena, sec) catch {};
                            }
                        } else if (!active_file_mentioned) {
                            const sec = std.fmt.allocPrint(arena, "Target file: `{s}`", .{wf.path}) catch "";
                            if (sec.len > 0) sections.append(arena, sec) catch {};
                        }
                    }
                }
            }
        }

        if (sections.items.len == 0) return instruction;

        var combined: std.ArrayList(u8) = .empty;
        for (sections.items, 0..) |sec, idx| {
            if (idx > 0) combined.appendSlice(arena, "\n\n") catch return instruction;
            combined.appendSlice(arena, sec) catch return instruction;
        }
        combined.appendSlice(arena, "\n\n") catch return instruction;
        combined.appendSlice(arena, instruction) catch return instruction;
        return combined.items;
    }

    pub fn attachImageFileToAgySession(
        self: *EditorState,
        session: *agy_client.AgySession,
        file_path: []const u8,
    ) bool {
        var trimmed = std.mem.trim(u8, file_path, " \t\r\n\"'");
        if (std.mem.startsWith(u8, trimmed, "file://")) {
            trimmed = trimmed["file://".len..];
            if (trimmed.len >= 3 and trimmed[0] == '/' and std.ascii.isAlphabetic(trimmed[1]) and trimmed[2] == ':') {
                trimmed = trimmed[1..];
            }
        }
        if (trimmed.len == 0 or trimmed.len >= 500) return false;

        var exp_buf: [512]u8 = undefined;
        var expanded = trimmed;
        if (std.mem.startsWith(u8, trimmed, "~/") or std.mem.eql(u8, trimmed, "~")) {
            const home = platform.bundle.getUserHomeOrDocumentsRoot();
            if (home.len > 0) {
                const rest = if (trimmed.len > 1) trimmed[1..] else "";
                if (std.fmt.bufPrint(&exp_buf, "{s}{s}", .{ home, rest })) |s| {
                    expanded = s;
                } else |_| {}
            }
        }

        var path_z_buf: [512:0]u8 = @splat(0);
        const resolved_z = self.resolveWorkspacePathZ(expanded, &path_z_buf) orelse {
            self.setStatusNotice("Image path is too long");
            return false;
        };
        const resolved_path = resolved_z[0..resolved_z.len];
        if (resolved_path.len > 256) {
            self.setStatusNotice("Image path exceeds attachment limit");
            return false;
        }

        const file_size = regularFileSizeOnDisk(resolved_z.ptr) orelse {
            self.setStatusNotice("Image file not found on disk");
            return false;
        };
        if (file_size == 0 or file_size > 20 * 1024 * 1024) {
            self.setStatusNotice("Image file is empty or exceeds 20 MB");
            return false;
        }

        const mime = platform.detectImageMimeFromPath(resolved_path) orelse
            (if (std.ascii.endsWithIgnoreCase(resolved_path, ".svg")) "image/svg+xml" else {
                self.setStatusNotice("Unsupported image format (use PNG, JPEG, WebP, GIF, BMP, or SVG)");
                return false;
            });

        const dims = ui.queryImageDimensions(resolved_path, "") orelse ui.ImageDimensions{
            .width = 0,
            .height = 0,
        };
        const att_name = std.fs.path.basename(resolved_path);
        if (!session.addImageAttachmentFromFile(
            resolved_path,
            att_name,
            mime,
            dims.width,
            dims.height,
            @intCast(@min(file_size, std.math.maxInt(u32))),
        )) return false;

        var msg_buf: [128]u8 = undefined;
        const msg = if (dims.width > 0 and dims.height > 0)
            std.fmt.bufPrint(&msg_buf, "Attached image {s} ({d}×{d} px)", .{ att_name, dims.width, dims.height }) catch "Attached image to chat"
        else
            std.fmt.bufPrint(&msg_buf, "Attached image {s}", .{att_name}) catch "Attached image to chat";
        self.setStatusNotice(msg);
        self.ui_ctx.invalidateWindow();
        return true;
    }

    pub fn pickAndAttachImageToAgySession(self: *EditorState, session: *agy_client.AgySession) void {
        const pctx = self.ui_ctx.platform_ctx orelse {
            self.setStatusNotice("Use Cmd+V to paste an image");
            return;
        };
        if (!@import("builtin").is_test and self.ui_ctx.stack_len > 0 and pctx.host_pick_file != null) {
            var slot_opt: ?u16 = null;
            if (session != &self.agy) {
                for (self.agent_sessions, 0..) |*s, idx| {
                    if (s == session) {
                        slot_opt = @intCast(idx);
                        break;
                    }
                }
            }
            self.pending_native_image_pick = true;
            self.pending_native_image_slot = slot_opt;
            pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
            return;
        }
        var picked_buf: [512]u8 = undefined;
        if (pctx.pickFileDialog(&picked_buf)) |picked| {
            _ = self.attachImageFileToAgySession(session, picked);
        } else {
            self.setStatusNotice("Use Cmd+V to paste or select an image file");
        }
    }

    pub fn loadContextMenuPromptIntoComposer(self: *EditorState, text: []const u8) void {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return;
        if (self.context_menu_agent_slot) |slot| {
            if (slot < self.agent_prompts.len) {
                self.agent_prompts[slot].set(trimmed);
                var focused_pane: ?usize = null;
                const wfs = self.workspaceFiles();
                const p_count = self.paneCount();
                for (0..p_count) |p_idx| {
                    if (self.paneActiveFile(p_idx)) |f_idx| {
                        if (f_idx < wfs.len and wfs[f_idx].is_agent and wfs[f_idx].agent_slot == slot) {
                            focused_pane = p_idx;
                            break;
                        }
                    }
                }
                if (focused_pane == null and self.doc.show_agent_panel) {
                    const rp_count = self.rightPaneCount();
                    for (0..rp_count) |r_idx| {
                        const p_slot = MaxEditorPanes + r_idx;
                        if (self.paneActiveFile(p_slot)) |f_idx| {
                            if (f_idx < wfs.len and wfs[f_idx].is_agent and wfs[f_idx].agent_slot == slot) {
                                focused_pane = p_slot;
                                break;
                            }
                        }
                    }
                }
                if (focused_pane) |p_idx| {
                    self.setActivePaneSlot(p_idx);
                    self.ui_ctx.focused_id = editorWidgetIdForPane(p_idx);
                    self.setStatusNotice("Loaded prompt into composer");
                    self.ui_ctx.invalidateWindow();
                    return;
                }
            }
        }
        const res = self.openOrCreateAgentInCurrentSplit();
        self.agent_prompts[res.slot].set(trimmed);
        self.ui_ctx.focused_id = editorWidgetIdForPane(res.pane_slot);
        self.setStatusNotice("Loaded prompt into composer");
        self.ui_ctx.invalidateWindow();
    }

    pub fn executeAgySlashCommand(
        self: *EditorState,
        session: *agy_client.AgySession,
        prompt: *platform.InlineString(8192),
        agent_slot_opt: ?usize,
        raw_input: []const u8,
    ) bool {
        const trimmed = std.mem.trim(u8, raw_input, " \t\r\n");
        if (trimmed.len == 0 or trimmed[0] != '/') return false;

        var split_idx: usize = trimmed.len;
        for (trimmed, 0..) |ch, idx| {
            if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
                split_idx = idx;
                break;
            }
        }
        const cmd_tok = trimmed[0..split_idx];
        const rest = std.mem.trim(u8, trimmed[split_idx..], " \t\r\n");

        if (std.ascii.eqlIgnoreCase(cmd_tok, "/new") or std.ascii.eqlIgnoreCase(cmd_tok, "/clear")) {
            session.resetConversation();
            prompt.clear();
            self.syncAgyHubState();
            var notice_buf: [64]u8 = undefined;
            const verb = if (std.ascii.eqlIgnoreCase(cmd_tok, "/clear")) "Cleared" else "Started new";
            const msg = std.fmt.bufPrint(&notice_buf, "{s} {s} conversation", .{ verb, session.provider.displayName() }) catch "Reset conversation";
            self.setStatusNotice(msg);
            self.ui_ctx.invalidateWindow();
            return true;
        }

        if (std.ascii.eqlIgnoreCase(cmd_tok, "/provider") or
            std.ascii.eqlIgnoreCase(cmd_tok, "/codex") or
            std.ascii.eqlIgnoreCase(cmd_tok, "/agy"))
        {
            const target_prov: agy_client.AgentProvider = if (std.ascii.eqlIgnoreCase(cmd_tok, "/codex"))
                .codex
            else if (std.ascii.eqlIgnoreCase(cmd_tok, "/agy"))
                .antigravity
            else if (std.ascii.eqlIgnoreCase(rest, "codex") or std.ascii.eqlIgnoreCase(rest, "openai"))
                .codex
            else if (std.ascii.eqlIgnoreCase(rest, "agy") or std.ascii.eqlIgnoreCase(rest, "antigravity"))
                .antigravity
            else
                session.provider.next();

            self.switchAgentSessionProvider(session, target_prov);
            prompt.clear();
            if (!std.ascii.eqlIgnoreCase(cmd_tok, "/provider") and rest.len > 0) {
                if (agent_slot_opt == null) {
                    self.doc.show_agent_panel = true;
                }
                const payload = self.formatContextualPrompt(rest, self.doc.agy_include_context);
                if (session.sendUserPrompt(payload)) {
                    if (!std.mem.eql(u8, payload, rest)) {
                        session.replaceLatestPromptHistory(rest);
                    }
                    self.syncAgyHubState();
                    if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
                }
            }
            self.ui_ctx.invalidateWindow();
            return true;
        }

        if (std.ascii.eqlIgnoreCase(cmd_tok, "/history")) {
            if (agent_slot_opt == null) {
                self.doc.show_agent_panel = true;
            }
            self.syncAgyHubState();
            session.open_picker_requested = true;
            session.refreshConversations();
            prompt.clear();
            self.syncAgyHubState();
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
            return true;
        }

        if (std.ascii.eqlIgnoreCase(cmd_tok, "/handoff")) {
            prompt.clear();
            self.handoffAgySessionToTerminal(session);
            return true;
        }

        if (std.ascii.eqlIgnoreCase(cmd_tok, "/install")) {
            prompt.clear();
            _ = self.startAgentCliInstallForSession(session, rest, false);
            return true;
        }

        if (std.ascii.eqlIgnoreCase(cmd_tok, "/plan") or
            std.ascii.eqlIgnoreCase(cmd_tok, "/fast") or
            std.ascii.eqlIgnoreCase(cmd_tok, "/auto"))
        {
            if (std.ascii.eqlIgnoreCase(cmd_tok, "/plan")) {
                session.mode = .plan;
                self.setStatusNotice("Agent mode: Planning");
            } else if (std.ascii.eqlIgnoreCase(cmd_tok, "/fast")) {
                session.mode = .accept_edits;
                self.setStatusNotice("Agent mode: Fast (Accept Edits)");
            } else {
                session.mode = .auto;
                self.setStatusNotice("Agent mode: Auto");
            }

            if (rest.len == 0) {
                prompt.clear();
                self.ui_ctx.invalidateWindow();
                return true;
            }
            if (agent_slot_opt == null) {
                self.doc.show_agent_panel = true;
            }
            self.syncAgyHubState();
            const payload = self.formatContextualPrompt(rest, self.doc.agy_include_context);
            if (session.sendUserPrompt(payload)) {
                if (!std.mem.eql(u8, payload, rest)) {
                    session.replaceLatestPromptHistory(rest);
                }
                prompt.clear();
                self.syncAgyHubState();
                if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            }
            self.ui_ctx.invalidateWindow();
            return true;
        }

        const arena = self.frame_arena.allocator();
        if (std.ascii.eqlIgnoreCase(cmd_tok, "/explain")) {
            if (agent_slot_opt == null) self.doc.show_agent_panel = true;
            self.syncAgyHubState();
            const instr = if (rest.len > 0)
                (std.fmt.allocPrint(arena, "Explain {s}", .{rest}) catch rest)
            else
                "Explain this code, including its behavior, data flow, and edge cases.";
            const payload = self.formatContextualPrompt(instr, true);
            if (session.sendUserPrompt(payload)) {
                prompt.clear();
                self.syncAgyHubState();
                if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            }
            self.ui_ctx.invalidateWindow();
            return true;
        }

        if (std.ascii.eqlIgnoreCase(cmd_tok, "/review")) {
            if (agent_slot_opt == null) self.doc.show_agent_panel = true;
            self.syncAgyHubState();
            const instr = if (rest.len > 0)
                (std.fmt.allocPrint(arena, "Review {s} for bugs, edge cases, and code quality issues.", .{rest}) catch rest)
            else
                "Review this code for correctness bugs, edge cases, hot-reload safety, and code quality issues.";
            const payload = self.formatContextualPrompt(instr, true);
            if (session.sendUserPrompt(payload)) {
                prompt.clear();
                self.syncAgyHubState();
                if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            }
            self.ui_ctx.invalidateWindow();
            return true;
        }

        if (std.ascii.eqlIgnoreCase(cmd_tok, "/fix")) {
            if (agent_slot_opt == null) self.doc.show_agent_panel = true;
            self.syncAgyHubState();
            var instr_buf: std.ArrayList(u8) = .empty;
            if (rest.len > 0) {
                const hdr = std.fmt.allocPrint(arena, "Fix the following issue: {s}", .{rest}) catch rest;
                instr_buf.appendSlice(arena, hdr) catch {};
            } else {
                instr_buf.appendSlice(arena, "Fix the issues and diagnostics in the active context.") catch {};
            }
            if (self.contextFileIndexForAgent()) |f_idx| {
                const wf = self.workspaceFiles()[f_idx];
                if (!wf.isSpecial()) {
                    self.ensureFileLoaded(f_idx);
                    var diags_buf: [16]DiagnosticItem = undefined;
                    const diag_count = scanDiagnostics(self, f_idx, &diags_buf);
                    if (diag_count > 0) {
                        const d_hdr = std.fmt.allocPrint(arena, "\n\nDiagnostics in `{s}`:\n", .{wf.path}) catch "";
                        instr_buf.appendSlice(arena, d_hdr) catch {};
                        for (diags_buf[0..diag_count]) |d| {
                            const sev = switch (d.severity) {
                                .err => "error",
                                .warn => "warning",
                                .info => "note",
                            };
                            const line_entry = std.fmt.allocPrint(arena, "- Line {d} [{s}]: {s}\n", .{ d.line, sev, d.message }) catch continue;
                            instr_buf.appendSlice(arena, line_entry) catch continue;
                        }
                    }
                }
            }
            const instr = if (instr_buf.items.len > 0) instr_buf.items else "Fix diagnostics and errors in the active file.";
            const payload = self.formatContextualPrompt(instr, true);
            if (session.sendUserPrompt(payload)) {
                prompt.clear();
                self.syncAgyHubState();
                if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            }
            self.ui_ctx.invalidateWindow();
            return true;
        }

        return false;
    }

    pub fn attachClipboardImageToAgySession(
        self: *EditorState,
        session: *agy_client.AgySession,
        clip_img: platform.ClipboardImage,
    ) bool {
        const dims = ui.queryImageDimensions(clip_img.source_path, clip_img.data) orelse ui.ImageDimensions{
            .width = 0,
            .height = 0,
        };
        if (!session.addImageAttachmentFromBytes(
            clip_img.data,
            clip_img.mime_type,
            clip_img.filename,
            clip_img.source_path,
            dims.width,
            dims.height,
        )) return false;

        const att_slice = session.pendingAttachments();
        const att_name = if (att_slice.len > 0) att_slice[att_slice.len - 1].name() else "image.png";
        var msg_buf: [128]u8 = undefined;
        const msg = if (dims.width > 0 and dims.height > 0)
            std.fmt.bufPrint(&msg_buf, "Attached image {s} ({d}×{d} px)", .{ att_name, dims.width, dims.height }) catch "Attached image to chat"
        else
            std.fmt.bufPrint(&msg_buf, "Attached image {s}", .{att_name}) catch "Attached image to chat";
        self.setStatusNotice(msg);
        self.ui_ctx.invalidateWindow();
        return true;
    }

    pub fn sendAgyPromptFromSession(
        self: *EditorState,
        session: *agy_client.AgySession,
        prompt: *platform.InlineString(8192),
        agent_slot_opt: ?usize,
    ) void {
        const user_msg = prompt.trim(" \t\r\n");
        const has_attachments = (session.pendingAttachments().len > 0);
        if (user_msg.len == 0 and !has_attachments) return;

        if (user_msg.len > 0 and user_msg[0] == '/') {
            if (self.executeAgySlashCommand(session, prompt, agent_slot_opt, user_msg)) {
                return;
            }
        }

        if (agent_slot_opt == null) {
            self.doc.show_agent_panel = true;
        }
        self.syncAgyHubState();
        if (session.pending_question.active and session.pending_question.question_count > 0 and !has_attachments) {
            var q0 = &session.pending_question.questions[0];
            q0.write_in.set(user_msg);
            q0.use_write_in = true;
            if (!q0.is_multi_select) q0.selected_mask = 0;
            prompt.clear();
            self.submitAgyQuestionResponseFor(session, false);
            return;
        }
        const payload = if (user_msg.len > 0)
            self.formatContextualPrompt(user_msg, self.doc.agy_include_context)
        else
            "";
        if (session.sendUserPrompt(payload)) {
            if (user_msg.len > 0 and !std.mem.eql(u8, payload, user_msg)) {
                session.replaceLatestPromptHistory(user_msg);
            }
            prompt.clear();
            self.syncAgyHubState();
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
        }
    }

    pub fn submitAgyQuestionResponseFor(self: *EditorState, session: *agy_client.AgySession, skip_all: bool) void {
        self.syncAgyHubState();
        if (session.submitQuestionResponse(skip_all)) {
            self.syncAgyHubState();
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
        }
    }

    /// Submits (or skips) the currently active `ask_question` interaction in the active Agent session.
    pub fn submitAgyQuestionResponse(self: *EditorState, skip_all: bool) void {
        self.submitAgyQuestionResponseFor(self.activeAgySession(), skip_all);
    }

    pub fn loadAgyConversationInto(
        self: *EditorState,
        session: *agy_client.AgySession,
        cascade_id: []const u8,
        agent_slot_opt: ?usize,
    ) void {
        if (agent_slot_opt == null) {
            self.doc.show_agent_panel = true;
        }
        self.syncAgyHubState();
        if (session.loadConversation(cascade_id)) {
            self.syncAgyHubState();
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            const title = session.activeTitle();
            if (title.len > 0) {
                var msg_buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "Resumed conversation: {s}", .{title}) catch "Resumed conversation";
                self.setStatusNotice(msg);
            } else {
                var msg_buf: [64]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "Resumed {s} conversation", .{session.provider.displayName()}) catch "Resumed conversation";
                self.setStatusNotice(msg);
            }
            if (agent_slot_opt == null) {
                self.ui_ctx.focused_id = ui.scopedIdPath(&.{ "vscode_workbench", "agy_agent_panel" }, "##agy_prompt_input");
            }
            self.ui_ctx.invalidateWindow();
        }
    }

    /// Loads and resumes an existing Antigravity conversation by `cascadeId` in the active Agent session.
    pub fn loadAgyConversation(self: *EditorState, cascade_id: []const u8) void {
        if (self.activeFileIndex()) |f_idx| {
            const wf = self.workspaceFiles()[f_idx];
            if (wf.is_agent) {
                const slot = self.ensureAgentSlot(wf.agent_slot);
                self.loadAgyConversationInto(&self.agent_sessions[slot], cascade_id, slot);
                return;
            }
        }
        self.loadAgyConversationInto(&self.agy, cascade_id, null);
    }

    /// Opens an `*agent-N*` buffer (or active `*agent-N*` buffer) and pops open the Conversation History switcher.
    pub fn openAgyConversationPicker(self: *EditorState) void {
        self.syncAgyHubState();
        const target_slot = if (self.findAgentPaneSlot()) |p_slot| blk: {
            const f_idx = self.paneActiveFile(p_slot).?;
            if (isRightPaneSlot(p_slot)) self.doc.show_agent_panel = true;
            self.setActivePaneSlot(p_slot);
            self.ui_ctx.focused_id = editorWidgetIdForPane(p_slot);
            break :blk self.ensureAgentSlot(self.workspaceFiles()[f_idx].agent_slot);
        } else self.openOrCreateAgentInCurrentSplit().slot;
        var sess = &self.agent_sessions[target_slot];
        sess.open_picker_requested = true;
        sess.refreshConversations();
        self.syncAgyHubState();
        if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
        self.ui_ctx.invalidateWindow();
    }

    /// Formats and dispatches the current `agy_prompt` text to `self.agy.sendUserPrompt(...)`.
    /// When `self.doc.agy_include_context` is enabled and an active code buffer is open, automatically
    /// prepends the selected code region (§6.1) or target file reference (§6.2).
    pub fn sendAgyPromptFromInput(self: *EditorState) void {
        if (self.activeFileIndex()) |f_idx| {
            const wf = self.workspaceFiles()[f_idx];
            if (wf.is_agent) {
                const slot = self.ensureAgentSlot(wf.agent_slot);
                self.sendAgyPromptFromSession(&self.agent_sessions[slot], &self.agent_prompts[slot], slot);
                return;
            }
        }
        self.sendAgyPromptFromSession(&self.agy, &self.agy_prompt, null);
    }

    /// Sends a contextual prompt for the active selection (§6.1) or active file (§6.2), using either
    /// the typed prompt in the agent composer or `fallback_instruction`.
    pub fn sendAgySelectionOrFilePrompt(self: *EditorState, fallback_instruction: []const u8) void {
        const ctx_payload = self.formatContextualPrompt(fallback_instruction, true);
        const AgentTarget = struct { slot: usize, pane_slot: usize };
        const target: AgentTarget = if (self.findAgentPaneSlot()) |p_slot| blk: {
            const f_idx = self.paneActiveFile(p_slot).?;
            const a_slot = self.ensureAgentSlot(self.workspaceFiles()[f_idx].agent_slot);
            if (isRightPaneSlot(p_slot)) self.doc.show_agent_panel = true;
            self.setActivePaneSlot(p_slot);
            self.ui_ctx.focused_id = editorWidgetIdForPane(p_slot);
            break :blk .{ .slot = a_slot, .pane_slot = p_slot };
        } else blk: {
            const res = self.openOrCreateAgentInCurrentSplit();
            break :blk .{ .slot = res.slot, .pane_slot = res.pane_slot };
        };
        const target_sess = &self.agent_sessions[target.slot];
        const target_prompt = &self.agent_prompts[target.slot];
        self.syncAgyHubState();
        const typed = target_prompt.trim(" \t\r\n");
        const payload = if (typed.len > 0) self.formatContextualPrompt(typed, true) else ctx_payload;
        if (target_sess.sendUserPrompt(payload)) {
            target_prompt.clear();
            self.syncAgyHubState();
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
        }
    }

    /// Formats and sends diagnostics for the active buffer following `AGY_PROTOCOL.md` §6.3.
    pub fn sendAgyDiagnosticsPrompt(self: *EditorState) void {
        const f_idx = self.contextFileIndexForAgent() orelse {
            self.setStatusNotice("No active file for diagnostics prompt");
            return;
        };
        const wf = self.workspaceFiles()[f_idx];
        if (wf.isSpecial()) {
            self.setStatusNotice("Select a source file to send diagnostics");
            return;
        }

        var diags_buf: [16]DiagnosticItem = undefined;
        const diag_count = scanDiagnostics(self, f_idx, &diags_buf);
        if (diag_count == 0) {
            self.setStatusNotice("No diagnostics found in active file");
            return;
        }

        var prompt_list: std.ArrayList(u8) = .empty;
        const arena = self.frame_arena.allocator();
        const header = std.fmt.allocPrint(arena, "Fix the following diagnostics in `{s}`:\n", .{wf.path}) catch return;
        prompt_list.appendSlice(arena, header) catch return;

        for (diags_buf[0..diag_count]) |d| {
            const sev_tag = switch (d.severity) {
                .err => "error",
                .warn => "warning",
                .info => "note",
            };
            const line_entry = std.fmt.allocPrint(
                arena,
                "- Line {d} [{s}]: {s}\n",
                .{ d.line, sev_tag, d.message },
            ) catch continue;
            prompt_list.appendSlice(arena, line_entry) catch continue;
        }

        const target_slot = if (self.findAgentPaneSlot()) |p_slot| blk: {
            const pf_idx = self.paneActiveFile(p_slot).?;
            if (isRightPaneSlot(p_slot)) self.doc.show_agent_panel = true;
            self.setActivePaneSlot(p_slot);
            self.ui_ctx.focused_id = editorWidgetIdForPane(p_slot);
            break :blk self.ensureAgentSlot(self.workspaceFiles()[pf_idx].agent_slot);
        } else self.openOrCreateAgentInCurrentSplit().slot;
        const target_sess = &self.agent_sessions[target_slot];
        self.syncAgyHubState();
        if (target_sess.sendUserPrompt(prompt_list.items)) {
            self.syncAgyHubState();
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
        }
    }

    pub fn handoffAgySessionToTerminal(self: *EditorState, session: *agy_client.AgySession) void {
        if (session.isProcessAlive()) {
            session.interruptTurn();
        }

        self.createTerminalBuffer(false);
        const f_idx = self.activeFileIndex() orelse return;
        const wf = self.workspaceFiles()[f_idx];
        if (!wf.is_terminal) return;

        const t_slot = self.ensureTerminalSlot(wf.terminal_slot);
        var vt = &self.term_vterms[t_slot];
        _ = vt.spawnShell(28, 90);

        var cmd_buf: [160]u8 = undefined;
        const cid = session.conversationId();
        const cmd = switch (session.provider) {
            .antigravity => if (cid.len > 0)
                std.fmt.bufPrint(&cmd_buf, "agy --conversation {s}\n", .{cid}) catch "agy\n"
            else
                "agy\n",
            .codex => if (cid.len > 0)
                std.fmt.bufPrint(&cmd_buf, "codex resume {s}\n", .{cid}) catch "codex\n"
            else
                "codex\n",
        };
        vt.writeInput(cmd);
        self.setStatusNotice(if (session.provider == .codex)
            "Launched interactive Codex TUI in terminal buffer"
        else
            "Launched interactive agy TUI in terminal buffer");
        self.ui_ctx.invalidateWindow();
    }

    pub fn handoffAgyToTerminal(self: *EditorState) void {
        self.handoffAgySessionToTerminal(self.activeAgySession());
    }

    pub fn startAgentCliInstallForSession(
        self: *EditorState,
        session: *agy_client.AgySession,
        raw_arg: []const u8,
        force: bool,
    ) bool {
        const arg = std.mem.trim(u8, raw_arg, " \t\r\n");
        const target: platform.agent_pkg.InstallTarget = if (arg.len == 0)
            (if (session.provider == .codex) .codex else .agy)
        else if (std.ascii.eqlIgnoreCase(arg, "codex"))
            .codex
        else if (std.ascii.eqlIgnoreCase(arg, "agy") or std.ascii.eqlIgnoreCase(arg, "antigravity"))
            .agy
        else if (std.ascii.eqlIgnoreCase(arg, "all") or std.ascii.eqlIgnoreCase(arg, "both"))
            .both
        else
            (if (session.provider == .codex) .codex else .agy);

        if (self.agent_pkg_installer.startInstall(target, force)) {
            self.setStatusNotice("Downloading upstream agent CLI...");
            if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            self.ui_ctx.invalidateWindow();
            return true;
        }
        return false;
    }

    pub fn cancelAgentCliInstall(self: *EditorState) void {
        self.agent_pkg_installer.requestCancel();
        self.setStatusNotice("Canceling agent CLI download...");
        self.ui_ctx.invalidateWindow();
    }

    // ========================================================================
    // Antigravity Supercomplete Commands (`toggle`, `restart`, `trigger`)
    // ========================================================================

    pub fn toggleSupercomplete(self: *EditorState) void {
        self.doc.supercomplete_enabled = !self.doc.supercomplete_enabled;
        self.supercomplete.enabled = self.doc.supercomplete_enabled;
        if (!self.doc.supercomplete_enabled) {
            self.supercomplete.onDismissed();
            self.setStatusNotice("Antigravity Supercomplete: Disabled");
        } else {
            const now_ms: i64 = @intCast(platform.profiler.nowNs() / std.time.ns_per_ms);
            if (!self.supercomplete.isConnected()) {
                _ = self.supercomplete.attach(now_ms);
            }
            self.setStatusNotice("Antigravity Supercomplete: Enabled");
        }
        self.ui_ctx.invalidateWindow();
    }

    pub fn reconnectSupercomplete(self: *EditorState) void {
        const now_ms: i64 = @intCast(platform.profiler.nowNs() / std.time.ns_per_ms);
        const ok = self.supercomplete.attach(now_ms);
        if (ok) {
            var msg_buf: [80]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "Supercomplete: Connected (port {d})", .{self.supercomplete.ls_port}) catch "Supercomplete: Connected";
            self.setStatusNotice(msg);
        } else {
            self.setStatusNotice("Supercomplete: Waiting for Antigravity Hub");
        }
        self.ui_ctx.invalidateWindow();
    }

    pub fn triggerSupercomplete(self: *EditorState) void {
        const f_idx = self.activeFileIndex() orelse return;
        const wf = self.workspaceFiles()[f_idx];
        if (wf.isSpecial()) return;

        self.doc.supercomplete_enabled = true;
        const now_ms: i64 = @intCast(platform.profiler.nowNs() / std.time.ns_per_ms);
        if (!self.supercomplete.isConnected()) {
            _ = self.supercomplete.attach(now_ms);
        }
        self.ensureFileLoaded(f_idx);
        const buf = &self.buffers[f_idx];
        self.supercomplete.triggerExplicit(now_ms, f_idx, buf.cursor, buf.edit_version);
        if (self.ui_ctx.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
        self.setStatusNotice("Supercomplete: Triggered inline suggestion");
        self.ui_ctx.invalidateWindow();
    }

    pub fn statusNotice(self: *const EditorState) []const u8 {
        return self.status_notice.slice();
    }

    pub fn setStatusNotice(self: *EditorState, msg: []const u8) void {
        self.status_notice.set(msg);
        if (msg.len > 0) {
            self.appendOutput("Notice", msg);
        }
    }

    fn ensureOutputLinesCap(self: *EditorState, min_cap: usize) bool {
        const target = @min(min_cap, MaxOutputLines);
        if (target <= self.output_lines.len) return true;
        var new_cap = if (self.output_lines.len == 0) @max(@as(usize, 64), target) else self.output_lines.len;
        while (new_cap < target) {
            new_cap *= 2;
        }
        new_cap = @min(new_cap, MaxOutputLines);
        const alloc = std.heap.c_allocator;
        const new_buf = alloc.alloc(OutputLine, new_cap) catch return false;
        const keep = @min(self.output_line_count, self.output_lines.len);
        if (keep > 0) {
            @memcpy(new_buf[0..keep], self.output_lines[0..keep]);
        }
        for (new_buf[keep..]) |*item| item.* = .{};
        if (self.output_lines.len > 0) {
            alloc.free(self.output_lines);
        }
        self.output_lines = new_buf;
        return true;
    }

    pub fn appendOutput(self: *EditorState, channel: []const u8, text: []const u8) void {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return;
        self.output_scroll_to_bottom = true;
        if (self.output_line_count < MaxOutputLines) {
            if (!self.ensureOutputLinesCap(self.output_line_count + 1)) return;
            var entry = &self.output_lines[self.output_line_count];
            entry.* = .{};
            entry.channel.set(channel);
            entry.text.set(trimmed);
            self.output_line_count += 1;
        } else {
            if (!self.ensureOutputLinesCap(MaxOutputLines)) return;
            for (0..MaxOutputLines - 1) |i| {
                self.output_lines[i] = self.output_lines[i + 1];
            }
            var entry = &self.output_lines[MaxOutputLines - 1];
            entry.* = .{};
            entry.channel.set(channel);
            entry.text.set(trimmed);
        }
    }

    pub fn clearOutput(self: *EditorState) void {
        self.output_line_count = 0;
    }

    /// Executes the workspace build task (`Cmd+Shift+B` / `workbench.action.tasks.build`).
    pub fn runBuildTask(self: *EditorState, active_bottom_tab: ?*u8) void {
        tasks_mod.runBuildTask(self, active_bottom_tab);
    }

    /// Opens `.vscode/keybindings.json` (or `<Documents>/keybindings.json` on mobile / `~/.lightning/keybindings.json` on desktop when no workspace is open) in an editor tab.
    pub fn openKeybindingsFile(self: *EditorState) void {
        if (!self.has_opened_workspace) {
            var home_kb_buf: [400]u8 = undefined;
            if (keybindings_mod.KeybindingManager.resolveUserKeybindingsPathZ(&home_kb_buf)) |kb_slice| {
                const kb_p_z: [*:0]const u8 = kb_slice.ptr;
                if (std.c.fopen(kb_p_z, "rb")) |f| {
                    _ = std.c.fclose(f);
                } else {
                    if (std.fs.path.dirname(kb_slice)) |parent_dir| {
                        if (parent_dir.len > 0 and parent_dir.len < 320) {
                            var dir_buf: [320:0]u8 = @splat(0);
                            @memcpy(dir_buf[0..parent_dir.len], parent_dir);
                            dir_buf[parent_dir.len] = 0;
                            _ = platform.fs_util.mkdir(&dir_buf, 0o755);
                        }
                    }
                    const default_json = self.keybindings.exportToJson(std.heap.c_allocator) catch "[\n]\n";
                    defer std.heap.c_allocator.free(default_json);
                    if (std.c.fopen(kb_p_z, "wb")) |f| {
                        _ = std.c.fwrite(default_json.ptr, 1, default_json.len, f);
                        _ = std.c.fclose(f);
                    }
                }
                const is_mobile_kb = comptime (platform.is_ios or platform.is_android or platform.is_wasm);
                const opened_notice = if (is_mobile_kb) "Opened Documents/keybindings.json" else "Opened ~/.lightning/keybindings.json";
                if (self.findWorkspaceFileIndexByPath(kb_slice)) |f_idx| {
                    self.openFile(f_idx);
                    self.setStatusNotice(opened_notice);
                    return;
                }
                if (self.ensureFreeDynamicFileSlot()) |new_idx| {
                    self.storeDynamicFileSlot(new_idx, kb_slice, .json, false, false, "");
                    self.file_count += 1;
                    self.loadFileFromDiskOrFallback(new_idx);
                    self.openFile(new_idx);
                    self.setStatusNotice(opened_notice);
                    return;
                }
            }
            self.setStatusNotice("Unable to open keybindings.json");
            return;
        }

        const rel_path = ".vscode/keybindings.json";
        if (self.findWorkspaceFileIndexByPath(rel_path)) |f_idx| {
            self.openFile(f_idx);
            self.setStatusNotice("Opened .vscode/keybindings.json");
            return;
        }

        // Create .vscode/keybindings.json on disk if needed
        var full_buf: [400]u8 = undefined;
        if (std.fmt.bufPrint(&full_buf, "{s}/.vscode/keybindings.json\x00", .{self.workspaceRoot()})) |full_p| {
            const full_p_z: [*:0]const u8 = @ptrCast(full_p.ptr);
            if (std.c.fopen(full_p_z, "rb")) |f| {
                _ = std.c.fclose(f);
            } else {
                var dir_buf: [320]u8 = undefined;
                if (std.fmt.bufPrint(&dir_buf, "{s}/.vscode\x00", .{self.workspaceRoot()})) |dir_p| {
                    const dir_p_z: [*:0]const u8 = @ptrCast(dir_p.ptr);
                    _ = platform.fs_util.mkdir(dir_p_z, 0o755);
                } else |_| {}

                const default_json = self.keybindings.exportToJson(std.heap.c_allocator) catch "[\n]\n";
                defer std.heap.c_allocator.free(default_json);
                if (std.c.fopen(full_p_z, "wb")) |f| {
                    _ = std.c.fwrite(default_json.ptr, 1, default_json.len, f);
                    _ = std.c.fclose(f);
                }
            }
            self.refreshWorkspaceFiles(true);
            if (self.findWorkspaceFileIndexByPath(rel_path)) |f_idx| {
                self.openFile(f_idx);
                self.setStatusNotice("Created and opened .vscode/keybindings.json");
                return;
            }
        } else |_| {}
        self.setStatusNotice("Unable to open keybindings.json");
    }

    /// Opens the Keyboard Shortcuts overview in an editor buffer or JSON config.
    pub fn openKeybindingsView(self: *EditorState) void {
        self.openKeybindingsFile();
    }

    /// Formats the current platform-appropriate display string for `cmd`, reflecting active overrides.
    pub fn shortcutDisplayForCommand(self: *EditorState, cmd: commands_mod.CommandId, fallback: []const u8) []const u8 {
        var buf: [48]u8 = undefined;
        if (self.keybindings.formatPlatformShortcutForCommand(cmd, &buf)) |disp| {
            return self.ui_ctx.fmt("{s}", .{disp});
        }
        if (fallback.len == 0) return "";
        var fb_buf: [48]u8 = undefined;
        return self.ui_ctx.fmt("{s}", .{ui.localizeShortcutLabel(fallback, &fb_buf)});
    }

    pub const folderPathHash = workspace_fs.folderPathHash;

    pub fn isFolderExpanded(self: *const EditorState, folder_path: []const u8) bool {
        const h = folderPathHash(folder_path);
        const cnt = @min(@as(usize, self.doc.collapsed_folder_count), MaxCollapsedFolders);
        for (self.doc.collapsed_folder_hashes[0..cnt]) |entry_h| {
            if (entry_h == h) return !self.doc.folder_default_expanded;
        }
        return self.doc.folder_default_expanded;
    }

    pub fn setFolderExpanded(self: *EditorState, folder_path: []const u8, expanded: bool) void {
        const h = folderPathHash(folder_path);
        const cnt = @min(@as(usize, self.doc.collapsed_folder_count), MaxCollapsedFolders);
        const differs_from_default = (expanded != self.doc.folder_default_expanded);

        var found_idx: ?usize = null;
        for (self.doc.collapsed_folder_hashes[0..cnt], 0..) |entry_h, idx| {
            if (entry_h == h) {
                found_idx = idx;
                break;
            }
        }

        if (differs_from_default) {
            if (found_idx == null and cnt < MaxCollapsedFolders) {
                self.doc.collapsed_folder_hashes[cnt] = h;
                self.doc.collapsed_folder_count = @intCast(cnt + 1);
            }
        } else {
            if (found_idx) |rem_idx| {
                var i = rem_idx;
                while (i + 1 < cnt) : (i += 1) {
                    self.doc.collapsed_folder_hashes[i] = self.doc.collapsed_folder_hashes[i + 1];
                }
                self.doc.collapsed_folder_hashes[cnt - 1] = 0;
                self.doc.collapsed_folder_count = @intCast(cnt - 1);
            }
        }

        if (expanded and self.has_opened_workspace and folder_path.len > 0 and !std.mem.eql(u8, folder_path, ".")) {
            const depth = 1 + std.mem.count(u8, folder_path, "/");
            self.scanSingleDirectoryLevel(folder_path, depth, true);
        }
        self.workspace_tree_gen +%= 1;
        self.ws_scan_ui_epoch +%= 1;
        if (self.has_opened_workspace and self.last_watch_sig != 0) {
            self.syncWatchSignatures();
        }
        if (self.ui_ctx.pass == .input) {
            self.ui_ctx.requestNextFrame();
        }
    }

    pub fn setAllFolderNodesExpanded(self: *EditorState, expanded: bool) void {
        self.doc.folder_default_expanded = expanded;
        self.doc.collapsed_folder_hashes = @splat(0);
        self.doc.collapsed_folder_count = 0;
        self.doc.folder_src = expanded;
        self.doc.folder_src_app = expanded;
        self.doc.folder_src_app_views = expanded;
        self.doc.folder_src_ui = expanded;
        self.doc.folder_src_platform = expanded;
        self.doc.folder_src_platform_macos = expanded;
        self.doc.folder_src_skia = expanded;
        self.doc.folder_src_skia_c = expanded;
        self.doc.folder_examples = expanded;
        self.workspace_tree_gen +%= 1;
        self.ws_scan_ui_epoch +%= 1;
        if (self.has_opened_workspace and self.last_watch_sig != 0) {
            self.syncWatchSignatures();
        }
        if (self.ui_ctx.pass == .input) {
            self.ui_ctx.requestNextFrame();
        }
    }

    pub fn expandFolderAndAncestors(self: *EditorState, folder_path: []const u8) void {
        if (folder_path.len == 0 or std.mem.eql(u8, folder_path, ".")) return;
        var i: usize = 0;
        while (i <= folder_path.len) : (i += 1) {
            if (i == folder_path.len or folder_path[i] == '/') {
                if (i > 0) {
                    self.setFolderExpanded(folder_path[0..i], true);
                }
            }
        }
    }

    pub const mkdirRecursive = workspace_fs.mkdirRecursive;
    pub const removeDirectoryRecursive = workspace_fs.removeDirectoryRecursive;

    pub fn openSaveAsPromptInFolder(self: *EditorState, folder: []const u8) void {
        self.show_save_as_prompt = true;
        self.save_as_create_empty = true;
        self.show_new_folder_prompt = false;
        self.doc.show_command_palette = false;
        self.show_stage_all_prompt = false;
        self.save_as_path.clear();
        if (folder.len > 0 and !std.mem.eql(u8, folder, ".")) {
            var tmp: [256]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{s}/new_file.zig", .{folder}) catch "new_file.zig";
            self.save_as_path.set(s);
        } else {
            self.save_as_path.set("new_file.zig");
        }
        self.ui_ctx.focusAndSelectAll(ui.scopedIdPath(&.{ "vscode_workbench", "editor_pane" }, "##save_as_input"));
        self.ui_ctx.invalidateWindow();
    }

    pub fn openNewFolderPromptInFolder(self: *EditorState, folder: []const u8) void {
        self.show_new_folder_prompt = true;
        self.show_save_as_prompt = false;
        self.save_as_create_empty = false;
        self.doc.show_command_palette = false;
        self.show_stage_all_prompt = false;
        self.new_folder_path.clear();
        if (folder.len > 0 and !std.mem.eql(u8, folder, ".")) {
            var tmp: [256]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{s}/new_folder", .{folder}) catch "new_folder";
            self.new_folder_path.set(s);
        } else {
            self.new_folder_path.set("new_folder");
        }
        self.ui_ctx.focusAndSelectAll(ui.scopedIdPath(&.{ "vscode_workbench", "editor_pane" }, "##new_folder_input"));
        self.ui_ctx.invalidateWindow();
    }

    pub fn createWorkspaceDirectory(self: *EditorState, raw_path: []const u8) bool {
        var rel_path = std.mem.trim(u8, raw_path, " \t\r\n\"'");
        while (std.mem.startsWith(u8, rel_path, "./")) {
            rel_path = rel_path[2..];
        }
        while (rel_path.len > 0 and rel_path[rel_path.len - 1] == '/') {
            rel_path = rel_path[0 .. rel_path.len - 1];
        }
        if (rel_path.len == 0 or rel_path.len >= 254 or std.mem.eql(u8, rel_path, ".") or std.mem.eql(u8, rel_path, "..") or rel_path[0] == '/' or std.mem.indexOfPos(u8, rel_path, 0, "..") != null) {
            self.setStatusNotice("Create folder failed: enter a valid relative folder path");
            return false;
        }

        var path_copy_buf: [256]u8 = undefined;
        @memcpy(path_copy_buf[0..rel_path.len], rel_path);
        const clean_path = path_copy_buf[0..rel_path.len];

        if (!mkdirRecursiveInWorkspace(self.workspaceRoot(), clean_path)) {
            self.setStatusNotice("Create folder failed: could not create directory on disk");
            return false;
        }

        self.expandFolderAndAncestors(clean_path);
        self.show_new_folder_prompt = false;
        self.new_folder_path.clear();
        self.scanWorkspaceDirectories(false);
        self.syncWatchSignatures();

        var msg_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Created folder {s}", .{clean_path}) catch "Created folder";
        self.setStatusNotice(msg);
        self.ui_ctx.focused_id = self.activeEditorWidgetId();
        self.ui_ctx.invalidateWindow();
        return true;
    }

    pub fn createNewFolderFromPrompt(self: *EditorState) bool {
        return self.createWorkspaceDirectory(self.newFolderPath());
    }

    pub fn deleteWorkspaceFile(self: *EditorState, idx: usize) bool {
        if (self.file_count == 0) {
            self.refreshWorkspaceFiles(false);
            self.agy.syncWorkspaceRoot(if (self.has_opened_workspace) self.workspaceRoot() else "");
        }
        if (idx >= self.file_count or self.file_count <= 1) return false;
        const wf = self.files[idx];
        if (wf.isSpecial() or wf.path.len == 0 or wf.path.len >= 254) return false;

        var rel_copy_buf: [256]u8 = undefined;
        const p_len = wf.path.len;
        @memcpy(rel_copy_buf[0..p_len], wf.path);
        const deleted_path = rel_copy_buf[0..p_len];

        var path_z_buf: [512:0]u8 = @splat(0);
        const full_del = self.resolveWorkspacePathZ(deleted_path, &path_z_buf) orelse return false;

        _ = posix_dir.unlink(full_del.ptr);
        if (fileExistsInWorkspace(self.workspaceRoot(), deleted_path)) {
            self.setStatusNotice("Delete failed: could not remove file from disk");
            return false;
        }

        self.removeWorkspaceFileSlot(idx);
        self.scanWorkspaceDirectories(false);
        _ = self.reloadModifiedOpenFiles();
        self.refreshGitStatus();
        self.syncWatchSignatures();

        var msg_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Deleted {s}", .{deleted_path}) catch "Deleted file";
        self.setStatusNotice(msg);
        self.ui_ctx.invalidateWindow();
        return true;
    }

    pub fn deleteWorkspaceDirectory(self: *EditorState, raw_folder: []const u8) bool {
        var rel_dir = std.mem.trim(u8, raw_folder, " \t\r\n\"'");
        while (std.mem.startsWith(u8, rel_dir, "./")) {
            rel_dir = rel_dir[2..];
        }
        while (rel_dir.len > 0 and rel_dir[rel_dir.len - 1] == '/') {
            rel_dir = rel_dir[0 .. rel_dir.len - 1];
        }
        if (rel_dir.len == 0 or rel_dir.len >= 254 or std.mem.eql(u8, rel_dir, ".") or std.mem.eql(u8, rel_dir, "..") or rel_dir[0] == '/' or std.mem.indexOfPos(u8, rel_dir, 0, "..") != null) {
            self.setStatusNotice("Cannot delete workspace root directory");
            return false;
        }

        var dir_copy_buf: [256]u8 = undefined;
        @memcpy(dir_copy_buf[0..rel_dir.len], rel_dir);
        const clean_dir = dir_copy_buf[0..rel_dir.len];

        if (!removeDirectoryRecursiveInWorkspace(self.workspaceRoot(), clean_dir, 0)) {
            self.setStatusNotice("Delete folder failed: could not remove directory");
            return false;
        }

        if (self.file_count == 0) {
            self.refreshWorkspaceFiles(false);
            self.agy.syncWorkspaceRoot(if (self.has_opened_workspace) self.workspaceRoot() else "");
        }
        var idx: usize = self.file_count;
        while (idx > 0) {
            idx -= 1;
            const wf = self.files[idx];
            if (wf.isSpecial()) continue;
            const in_folder = std.mem.eql(u8, wf.folder, clean_dir) or
                (std.mem.startsWith(u8, wf.folder, clean_dir) and
                    wf.folder.len > clean_dir.len and
                    wf.folder[clean_dir.len] == '/');
            if (in_folder and self.file_count > 1) {
                self.removeWorkspaceFileSlot(idx);
            }
        }

        self.setFolderExpanded(clean_dir, self.doc.folder_default_expanded);
        self.scanWorkspaceDirectories(false);
        _ = self.reloadModifiedOpenFiles();
        self.refreshGitStatus();
        self.syncWatchSignatures();

        var msg_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Deleted folder {s}", .{clean_dir}) catch "Deleted folder";
        self.setStatusNotice(msg);
        self.ui_ctx.invalidateWindow();
        return true;
    }

    pub fn openContextMenu(
        self: *EditorState,
        target: ContextMenuTarget,
        pane_idx: usize,
        file_idx: ?usize,
        is_bottom_term: bool,
    ) void {
        self.openContextMenuAt(
            target,
            pane_idx,
            file_idx,
            is_bottom_term,
            self.ui_ctx.mouse_x,
            self.ui_ctx.mouse_y,
        );
    }

    pub fn openContextMenuAt(
        self: *EditorState,
        target: ContextMenuTarget,
        pane_idx: usize,
        file_idx: ?usize,
        is_bottom_term: bool,
        anchor_x: f32,
        anchor_y: f32,
    ) void {
        self.doc.show_command_palette = false;
        self.show_open_workspace_prompt = false;
        self.show_save_as_prompt = false;
        self.show_new_folder_prompt = false;
        self.show_stage_all_prompt = false;
        self.context_menu_target = target;
        self.context_menu_pane = pane_idx;
        self.context_menu_file = file_idx;
        self.context_menu_is_bottom_term = is_bottom_term;
        self.context_menu_is_staged = false;
        self.context_menu.openAt(
            anchor_x,
            anchor_y,
            @intFromEnum(target),
        );
        self.ui_ctx.invalidateWindow();
    }

    pub fn openCommitContextMenu(self: *EditorState, payload: []const u8) void {
        var commit_ref = payload;
        var file_path: []const u8 = "";
        if (std.mem.indexOfScalar(u8, payload, ':')) |colon| {
            commit_ref = payload[0..colon];
            file_path = payload[colon + 1 ..];
        }
        self.context_menu_label.set(commit_ref);
        self.context_menu_folder.set(file_path);

        if (self.vcs_graph_data.commit_count == 0) {
            self.refreshActiveVcsGraphContent();
        }
        var matched_idx: usize = 0;
        for (self.vcs_graph_data.commits[0..self.vcs_graph_data.commit_count], 0..) |cm, idx| {
            if (std.mem.eql(u8, cm.hashSlice(), commit_ref)) {
                matched_idx = idx;
                break;
            }
        } else {
            for (0..self.git_commit_count) |idx| {
                if (std.mem.eql(u8, self.git_commits[idx].hash(), commit_ref)) {
                    matched_idx = idx;
                    break;
                }
            }
        }
        self.context_menu_index = matched_idx;
        self.openContextMenu(.git_commit, self.activePaneIndex(), null, false);
    }

    /// Provisions starter workspace source files and sample WASI `.wasm` binaries
    /// on disk inside mobile app storage (`<app_data>/Documents/workspaces/...`).
    /// Strictly no-ops unless the current working directory resolves inside
    /// `platform.bundle.getDocumentsRoot()` so desktop runs never touch repo files.
    pub fn ensureMobileWorkspaceSeededOnDisk(self: *EditorState) void {
        _ = self;
        const docs_root = platform.bundle.getDocumentsRoot();
        var docs_real_buf: [1024]u8 = undefined;
        var docs_z: [1024:0]u8 = @splat(0);
        const dlen = @min(docs_root.len, docs_z.len - 1);
        @memcpy(docs_z[0..dlen], docs_root[0..dlen]);
        const docs_real = if (platform.fs_util.realpath(&docs_z, &docs_real_buf)) |rz|
            std.mem.sliceTo(rz, 0)
        else
            docs_root;

        var cwd_buf: [1024]u8 = undefined;
        const cwd_raw = if (posix_dir.realpath(".", &cwd_buf)) |cz|
            std.mem.sliceTo(cz, 0)
        else if (platform.fs_util.getcwd(&cwd_buf, cwd_buf.len)) |pz|
            std.mem.sliceTo(pz, 0)
        else
            return;

        var d_clean: []const u8 = docs_real;
        while (d_clean.len > 1 and d_clean[d_clean.len - 1] == '/') d_clean = d_clean[0 .. d_clean.len - 1];
        var c_clean: []const u8 = cwd_raw;
        while (c_clean.len > 1 and c_clean[c_clean.len - 1] == '/') c_clean = c_clean[0 .. c_clean.len - 1];
        const inside_docs = std.mem.eql(u8, c_clean, d_clean) or
            (std.mem.startsWith(u8, c_clean, d_clean) and c_clean.len > d_clean.len and c_clean[d_clean.len] == '/');
        if (!inside_docs) return;

        if (!platform.bundle.fileExistsZ("README.md")) {
            for (WORKSPACE_FILES) |seed| {
                if (seed.isSpecial()) continue;
                if (seed.path.len == 0 or seed.path.len >= 254) continue;
                if (std.mem.lastIndexOfScalar(u8, seed.path, '/')) |slash_idx| {
                    const dir_part = seed.path[0..slash_idx];
                    if (dir_part.len > 0) {
                        _ = mkdirRecursive(dir_part);
                    }
                }
                var pz: [256:0]u8 = @splat(0);
                @memcpy(pz[0..seed.path.len], seed.path);
                platform.bundle.writeFileZ(&pz, seed.initial_source) catch {};
            }
        }

        _ = mkdirRecursive("src");
        if (!platform.bundle.fileExistsZ("src/hello.zig")) {
            for (WORKSPACE_FILES) |seed| {
                if (std.mem.eql(u8, seed.path, "src/hello.zig")) {
                    platform.bundle.writeFileZ("src/hello.zig", seed.initial_source) catch {};
                    break;
                }
            }
        }

        _ = mkdirRecursive("bin");
        if (!platform.bundle.fileExistsZ("bin/hello.wasm")) {
            platform.bundle.writeFileZ("bin/hello.wasm", ui.wasm_shell_mod.SAMPLE_HELLO_WASM) catch {};
        }
        if (!platform.bundle.fileExistsZ("bin/fib.wasm")) {
            platform.bundle.writeFileZ("bin/fib.wasm", ui.wasm_shell_mod.SAMPLE_FIB_WASM) catch {};
        }
    }

    pub fn pushJumpHistory(self: *EditorState, pane_idx: usize, path: []const u8, line_1based: u32, col_1based: u32) void {
        if (path.len == 0 or path[0] == '*') return;
        const pane_u8: u8 = @intCast(@min(pane_idx, MaxTotalPanes - 1));
        if (self.jump_history_len > 0) {
            const top = &self.jump_history[self.jump_history_len - 1];
            if (top.path.eql(path) and top.line_1based == line_1based and top.col_1based == col_1based) return;
        }
        if (self.jump_history_len >= self.jump_history.len) {
            for (0..self.jump_history.len - 1) |i| {
                self.jump_history[i] = self.jump_history[i + 1];
            }
            self.jump_history_len = @intCast(self.jump_history.len - 1);
        }
        var entry = JumpHistoryEntry{
            .line_1based = @max(1, line_1based),
            .col_1based = @max(1, col_1based),
            .pane_idx = pane_u8,
        };
        entry.path.set(path);
        self.jump_history[self.jump_history_len] = entry;
        self.jump_history_len += 1;
    }

    pub fn navigateBack(self: *EditorState) void {
        if (self.jump_history_len == 0) {
            self.setStatusNotice("No previous jump location");
            return;
        }
        self.jump_history_len -= 1;
        const entry = self.jump_history[self.jump_history_len];
        const path = entry.path.slice();
        const f_idx_opt: ?usize = self.findWorkspaceFileIndexByPath(path) orelse blk: {
            if (!self.openLinkOrFileUrl(path)) break :blk null;
            break :blk self.findWorkspaceFileIndexByPath(path) orelse self.activeFileIndex();
        };
        const f_idx = f_idx_opt orelse {
            self.setStatusNotice("Unable to restore previous jump file");
            return;
        };
        const target_pane: usize = if (isRightPaneSlot(entry.pane_idx))
            (if (self.doc.show_agent_panel)
                MaxEditorPanes + @min(@as(usize, entry.pane_idx - MaxEditorPanes), self.rightPaneCount() - 1)
            else
                self.activePaneIndex())
        else
            @min(@as(usize, entry.pane_idx), self.paneCount() - 1);

        self.openFileInPane(target_pane, f_idx);
        self.buffers[f_idx].jumpToLineCol(entry.line_1based, entry.col_1based);
        self.doc.cursor_line = entry.line_1based;
        self.doc.cursor_col = entry.col_1based;
        self.ui_ctx.focused_id = editorWidgetIdForPane(target_pane);
        self.setStatusNotice("Navigated back");
        self.ui_ctx.invalidateWindow();
    }

    pub fn goToDefinitionInPane(
        self: *EditorState,
        pane_slot: usize,
        file_idx_opt: ?usize,
        cursor_offset: usize,
        split_to_side: bool,
    ) void {
        _ = goto_definition.goToDefinitionAt(self, pane_slot, file_idx_opt, cursor_offset, split_to_side);
    }

    pub fn goToDefinition(self: *EditorState, split_to_side: bool) void {
        const pane_slot = self.effectiveActivePaneSlot();
        const f_idx_opt = self.paneActiveFile(pane_slot);
        const cur_offset: usize = if (f_idx_opt) |fi|
            (if (self.buffer_initialized[fi]) self.buffers[fi].cursor else 0)
        else
            self.scratch_buf.cursor;
        _ = goto_definition.goToDefinitionAt(self, pane_slot, f_idx_opt, cur_offset, split_to_side);
    }

    pub fn jumpToMatchingBracketActive(self: *EditorState) void {
        const pane_slot = self.effectiveActivePaneSlot();
        const f_idx_opt = self.paneActiveFile(pane_slot);
        const lang: ui.CodeLanguage = if (f_idx_opt) |fi| self.workspaceFiles()[fi].language else .zig;
        const ed = if (f_idx_opt) |fi| blk: {
            self.ensureFileLoaded(fi);
            break :blk &self.buffers[fi];
        } else &self.scratch_buf;

        if (ed.jumpToMatchingBracket(lang)) {
            const lc = ed.offsetToLineCol(ed.cursor);
            self.doc.cursor_line = @intCast(lc.line + 1);
            self.doc.cursor_col = @intCast(lc.col + 1);
            self.ui_ctx.invalidateWindow();
        } else {
            self.setStatusNotice("No matching bracket near cursor");
        }
    }
};

// ============================================================================
// Live Symbol Outline & Diagnostics Analysis (delegated to `src/app/analysis.zig`)
// ============================================================================

pub const extractSymbols = analysis.extractSymbols;

pub fn scanDiagnostics(state: *const EditorState, active_file_idx: usize, out: []DiagnosticItem) usize {
    const wfs = state.workspaceFiles();
    const clamped_idx = active_file_idx % wfs.len;
    const source = state.buffers[clamped_idx].slice();
    const lang = wfs[clamped_idx].language;
    return analysis.scanDiagnosticsSource(source, lang, active_file_idx, out);
}

test "EditorState & EditorDocument: JSON hot-reload snapshot round-trip, split panes, tab lifecycle, and language detection" {
    // 1. Language detection across all 15 CodeLanguage modes
    try std.testing.expectEqual(ui.CodeLanguage.zig, EditorState.detectLanguageForPath("src/app/state.zig"));
    try std.testing.expectEqual(ui.CodeLanguage.cpp, EditorState.detectLanguageForPath("include/engine.hpp"));
    try std.testing.expectEqual(ui.CodeLanguage.java, EditorState.detectLanguageForPath("src/Main.java"));
    try std.testing.expectEqual(ui.CodeLanguage.go, EditorState.detectLanguageForPath("cmd/server/main.go"));
    try std.testing.expectEqual(ui.CodeLanguage.systemverilog, EditorState.detectLanguageForPath("rtl/axi_fifo.sv"));
    try std.testing.expectEqual(ui.CodeLanguage.rust, EditorState.detectLanguageForPath("crates/core/lib.rs"));
    try std.testing.expectEqual(ui.CodeLanguage.python, EditorState.detectLanguageForPath("scripts/eval.py"));
    try std.testing.expectEqual(ui.CodeLanguage.typescript, EditorState.detectLanguageForPath("web/index.tsx"));
    try std.testing.expectEqual(ui.CodeLanguage.vhdl, EditorState.detectLanguageForPath("rtl/uart.vhdl"));
    try std.testing.expectEqual(ui.CodeLanguage.chisel, EditorState.detectLanguageForPath("chisel/Core.scala"));
    try std.testing.expectEqual(ui.CodeLanguage.devicetree, EditorState.detectLanguageForPath("board/soc.dtsi"));
    try std.testing.expectEqual(ui.CodeLanguage.markdown, EditorState.detectLanguageForPath("README.md"));
    try std.testing.expectEqual(ui.CodeLanguage.json, EditorState.detectLanguageForPath("package.json"));
    try std.testing.expectEqual(ui.CodeLanguage.bash, EditorState.detectLanguageForPath(".envrc"));
    try std.testing.expectEqual(ui.CodeLanguage.plain, EditorState.detectLanguageForPath("notes.txt"));

    // 2. Initialize EditorState and test split-pane + tab lifecycle
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0 };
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

    // Open file 0, then split horizontally and open file 1 in the new pane
    state.openFile(0);
    try std.testing.expectEqual(@as(usize, 1), state.paneCount());
    try std.testing.expectEqual(@as(?usize, 0), state.activeFileIndex());

    state.splitPaneHorizontal(0);
    try std.testing.expectEqual(@as(usize, 2), state.paneCount());
    state.openFile(1);
    try std.testing.expectEqual(@as(?usize, 1), state.activeFileIndex());

    // Modify EditorDocument preferences & serialize via PlatformContext JSON snapshot
    state.doc.show_sidebar = true;
    state.doc.show_bottom_panel = true;
    state.doc.show_agent_panel = true;
    state.doc.sidebar_width = 288.0;
    try pctx.saveSnapshotJson(std.testing.allocator, state.doc);

    const restored = pctx.loadSnapshotJson(EditorDocument, std.testing.allocator) orelse return error.SnapshotRestoreFailed;
    try std.testing.expect(restored.show_sidebar);
    try std.testing.expect(restored.show_bottom_panel);
    try std.testing.expect(restored.show_agent_panel);
    try std.testing.expectEqual(@as(f32, 288.0), restored.sidebar_width);
    try std.testing.expectEqual(@as(u8, 2), restored.split_tree.pane_count);

    // Closing the active tab in pane 1 collapses back to 1 pane
    state.closeTabInPane(1, 0);
    try std.testing.expectEqual(@as(usize, 1), state.paneCount());

    // 3. Verify dynamic folder expansion state (arbitrary directory paths default to collapsed)
    try std.testing.expect(!state.isFolderExpanded("src"));
    try std.testing.expect(!state.isFolderExpanded("examples/autocomplete"));
    try std.testing.expect(!state.isFolderExpanded("plugins"));

    state.setFolderExpanded("examples/autocomplete", true);
    try std.testing.expect(state.isFolderExpanded("examples/autocomplete"));
    try std.testing.expect(!state.isFolderExpanded("examples"));

    state.setAllFolderNodesExpanded(true);
    try std.testing.expect(state.isFolderExpanded("src"));
    try std.testing.expect(state.isFolderExpanded("plugins"));

    state.setFolderExpanded("plugins", false);
    try std.testing.expect(!state.isFolderExpanded("plugins"));
    try std.testing.expect(state.isFolderExpanded("src"));

    // 4. Verify workspace directory and file scanner discovers all files and directories on disk
    try std.testing.expect(state.workspaceFolders().len > 0);
    try std.testing.expect(state.workspaceFiles().len > 150);
    try std.testing.expect(state.findWorkspaceFileIndexByPath("src/app/views/explorer.zig") != null);
    try std.testing.expect(state.findWorkspaceFileIndexByPath("src/app/commands.zig") != null);
    try std.testing.expect(state.findWorkspaceFileIndexByPath("plugins/doc_metrics.zig") != null);
    try std.testing.expect(state.findWorkspaceFileIndexByPath("examples/studio/main.zig") != null);

    // 5. Verify creating a directory, creating a file inside it, deleting the file, and deleting the directory
    const test_dir = "tmp_explorer_test_dir/sub";
    const test_file = "tmp_explorer_test_dir/sub/hello.zig";
    defer _ = state.deleteWorkspaceDirectory("tmp_explorer_test_dir");

    try std.testing.expect(state.createWorkspaceDirectory(test_dir));
    state.openSaveAsPromptInFolder(test_dir);
    state.save_as_path.set(test_file);
    try std.testing.expect(state.saveActiveOrScratchToNewFile());

    const created_idx = state.findWorkspaceFileIndexByPath(test_file) orelse return error.TestFileNotRegistered;
    try std.testing.expect(state.deleteWorkspaceFile(created_idx));
    try std.testing.expect(state.findWorkspaceFileIndexByPath(test_file) == null);
    try std.testing.expect(state.deleteWorkspaceDirectory("tmp_explorer_test_dir"));

    // 6. Verify switching workspaces at runtime using a temporary directory
    var orig_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const orig_root = if (posix_dir.realpath(".", &orig_cwd_buf)) |cz|
        std.mem.sliceTo(cz, 0)
    else
        state.doc.workspace_root_buf[0..state.doc.workspace_root_len];

    try std.testing.expect(state.createWorkspaceDirectory("tmp_ws_switch_test"));
    defer {
        _ = state.openWorkspaceDirectory(orig_root);
        _ = state.deleteWorkspaceDirectory("tmp_ws_switch_test");
    }
    state.openSaveAsPromptInFolder("tmp_ws_switch_test");
    state.save_as_path.set("tmp_ws_switch_test/main.c");
    try std.testing.expect(state.saveActiveOrScratchToNewFile());

    try std.testing.expect(state.openWorkspaceDirectory("tmp_ws_switch_test"));
    try std.testing.expectEqualStrings("tmp_ws_switch_test", state.workspaceName());
    try std.testing.expect(state.findWorkspaceFileIndexByPath("main.c") != null);

    // 7. Verify deep nested directories (>8 levels) and large workspace scanning (`~/Projects/beaglebone` if present)
    const deep_dir = "a/b/c/d/e/f/g/h/i";
    const deep_file = "a/b/c/d/e/f/g/h/i/deep_driver.h";
    try std.testing.expect(state.createWorkspaceDirectory(deep_dir));
    state.openSaveAsPromptInFolder(deep_dir);
    state.save_as_path.set(deep_file);
    try std.testing.expect(state.saveActiveOrScratchToNewFile());
    state.refreshWorkspaceFiles(false);
    try std.testing.expect(state.findWorkspaceFileIndexByPath(deep_file) != null);

    if (state.openWorkspaceDirectory("~/Projects/beaglebone")) {
        try std.testing.expect(state.nonSpecialFileCount() >= 900);
        try std.testing.expect(state.findWorkspaceFileIndexByPath("README.md") != null);
        try std.testing.expect(state.findWorkspaceFileIndexByPath("AGENTS.md") != null);
        try std.testing.expect(state.findWorkspaceFileIndexByPath("Makefile") != null);
        try std.testing.expect(state.findWorkspaceFileIndexByPath("examples/01_demo_led_btn_int/main.c") != null);
        try std.testing.expect(state.findWorkspaceFileIndexByPath("freertos/portable/GCC/BBB/drivers/include/hw/hw_lcdc.h") != null);
        try std.testing.expect(state.findWorkspaceFileIndexByPath("resources/freertos/portable/GCC/BBB/drivers/include/armv7a/am335x/bbblack.h") != null);
    }

    // Switch back to the original workspace
    try std.testing.expect(state.openWorkspaceDirectory(orig_root));
    try std.testing.expect(state.findWorkspaceFileIndexByPath("src/app/state.zig") != null);
}

test "iCloud file handling: placeholder unwrapping, atomic writes, and cloud dataless sizing" {
    // 1. Placeholder unwrapping
    try std.testing.expectEqualStrings("hw2.md", EditorState.unwrapICloudPlaceholder(".hw2.md.icloud") orelse return error.UnwrapFailed);
    try std.testing.expectEqualStrings("notes.txt", EditorState.unwrapICloudPlaceholder(".notes.txt.icloud") orelse return error.UnwrapFailed);
    try std.testing.expect(EditorState.unwrapICloudPlaceholder("hw2.md") == null);
    try std.testing.expect(EditorState.unwrapICloudPlaceholder(".icloud") == null);
    try std.testing.expect(EditorState.unwrapICloudPlaceholder("..icloud") == null);
    try std.testing.expect(EditorState.unwrapICloudPlaceholder(".DS_Store") == null);

    // 2. Placeholder path generation
    var ph_buf: [512:0]u8 = @splat(0);
    const ph1 = EditorState.getICloudPlaceholderPath("hw2.md", &ph_buf) orelse return error.PlaceholderFailed;
    try std.testing.expectEqualStrings(".hw2.md.icloud", std.mem.sliceTo(ph1, 0));

    const ph2 = EditorState.getICloudPlaceholderPath("folder/sub/notes.txt", &ph_buf) orelse return error.PlaceholderFailed;
    try std.testing.expectEqualStrings("folder/sub/.notes.txt.icloud", std.mem.sliceTo(ph2, 0));

    const ph3 = EditorState.getICloudPlaceholderPath("/Users/test/Documents/hw2.md", &ph_buf) orelse return error.PlaceholderFailed;
    try std.testing.expectEqualStrings("/Users/test/Documents/.hw2.md.icloud", std.mem.sliceTo(ph3, 0));

    try std.testing.expect(EditorState.getICloudPlaceholderPath(".already.icloud", &ph_buf) == null);

    // 3. Atomic file write & replacement
    const test_path_z: [*:0]const u8 = "tmp_icloud_atomic_test.txt";
    defer _ = posix_dir.unlink(test_path_z);
    const initial_data = "Hello from iCloud test\nLine 2";
    try std.testing.expect(EditorState.writeSliceToDiskAtomic(test_path_z, initial_data));

    // Verify file size and content
    const sz1 = EditorState.regularFileSizeOnDisk(test_path_z) orelse return error.SizeFailed;
    try std.testing.expectEqual(initial_data.len, sz1);

    // Atomic update
    const updated_data = "Updated content in atomic swap mode\nLine 2\nLine 3";
    try std.testing.expect(EditorState.writeSliceToDiskAtomic(test_path_z, updated_data));
    const sz2 = EditorState.regularFileSizeOnDisk(test_path_z) orelse return error.SizeFailed;
    try std.testing.expectEqual(updated_data.len, sz2);

    // Verify temporary file was cleaned up
    var tmp_check_buf: [512:0]u8 = @splat(0);
    const tmp_str = std.fmt.bufPrint(tmp_check_buf[0..510], ".{s}.editor_tmp", .{std.mem.sliceTo(test_path_z, 0)}) catch return error.FormatFailed;
    tmp_check_buf[tmp_str.len] = 0;
    var tmp_st: std.c.Stat = undefined;
    try std.testing.expect(std.c.stat(&tmp_check_buf, &tmp_st) != 0);

    // 4. Verify fileExistsOnDisk reads our temporary file
    try std.testing.expect(EditorState.fileExistsOnDisk(std.mem.sliceTo(test_path_z, 0)));

    // 5. Evicted placeholder detection: simulated .evicted.md.icloud file
    const evicted_ph: [*:0]const u8 = ".evicted_test.md.icloud";
    defer _ = posix_dir.unlink(evicted_ph);
    if (std.c.fopen(evicted_ph, "wb")) |fp| {
        _ = std.c.fwrite("plist_metadata", 1, 14, fp);
        _ = std.c.fclose(fp);
    }
    try std.testing.expect(EditorState.fileExistsOnDisk("evicted_test.md"));
}

test {
    _ = workspace_fs;
    _ = hot_reload_stash;
    _ = workspace_search;
    _ = goto_definition;
}

test "EditorState: automatic reload of open unmodified files when changed on disk (while preserving dirty buffers)" {
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0 };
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

    const test_rel = "tmp_auto_reload_test.zig";
    const test_path_z: [*:0]const u8 = "tmp_auto_reload_test.zig";
    defer _ = posix_dir.unlink(test_path_z);

    // 1. Create a file on disk and open it in the editor
    const v1_content = "// line 1\nconst x: u32 = 10;\n// line 3\n";
    try std.testing.expect(EditorState.writeSliceToDiskAtomic(test_path_z, v1_content));
    state.refreshWorkspaceFiles(false);

    const f_idx = state.findWorkspaceFileIndexByPath(test_rel) orelse return error.TestFileNotRegistered;
    state.openFile(f_idx);
    try std.testing.expectEqualStrings(v1_content, state.buffers[f_idx].slice());
    try std.testing.expect(!state.isFileDirty(f_idx));

    // Place cursor on line 2, col 7 (0-based line 1, col 6)
    state.buffers[f_idx].jumpToLine(2);
    state.buffers[f_idx].cursor += 6;
    state.buffers[f_idx].selection_anchor = state.buffers[f_idx].cursor;
    const before_lc = state.buffers[f_idx].offsetToLineCol(state.buffers[f_idx].cursor);
    try std.testing.expectEqual(@as(usize, 1), before_lc.line);
    try std.testing.expectEqual(@as(usize, 6), before_lc.col);

    // 2. Modify the file externally on disk while the buffer in the editor is unmodified
    const v2_content = "// line 1\nconst x: u32 = 42;\nconst y: u32 = 99;\n";
    try std.testing.expect(EditorState.writeSliceToDiskAtomic(test_path_z, v2_content));

    state.ui_ctx.pass = .input;
    state.last_watch_poll_ms = 0;
    state.pollWorkspaceWatch();

    try std.testing.expectEqualStrings(v2_content, state.buffers[f_idx].slice());
    try std.testing.expect(!state.isFileDirty(f_idx));
    const after_lc = state.buffers[f_idx].offsetToLineCol(state.buffers[f_idx].cursor);
    try std.testing.expectEqual(@as(usize, 1), after_lc.line);
    try std.testing.expectEqual(@as(usize, 6), after_lc.col);

    // 3. Make an unsaved edit in the editor (`isFileDirty == true`), then modify the file on disk:
    //    verify the user's unsaved in-memory buffer is NOT overwritten
    const dirty_in_memory = "// unsaved local edit\nconst x: u32 = 777;\n";
    state.buffers[f_idx].resetWithSlice(dirty_in_memory);
    try std.testing.expect(state.isFileDirty(f_idx));

    const v3_disk_content = "// external disk edit while buffer is dirty\n";
    try std.testing.expect(EditorState.writeSliceToDiskAtomic(test_path_z, v3_disk_content));

    state.last_watch_poll_ms = 0;
    state.pollWorkspaceWatch();
    try std.testing.expectEqualStrings(dirty_in_memory, state.buffers[f_idx].slice());
    try std.testing.expect(state.isFileDirty(f_idx));
}

test "EditorState.pollWorkspaceWatch: zero redundant open-file reloads or window invalidations while idle" {
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0 };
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

    const build_idx = state.findWorkspaceFileIndexByPath("build.zig") orelse 0;
    state.openFile(build_idx);
    try std.testing.expect(state.disk_mtime_hashes[build_idx] != 0);

    // Wait for initial async git status poller to settle and run initial frame-1 plugin discovery
    state.ui_ctx.pass = .input;
    state.pollWorkspaceWatch();
    state.git_poller.deinit();
    state.last_watch_sig = state.computeWorkspaceWatchSignature();

    // 1. Unchanged open file must return `false` from `reloadFileFromDiskIfChanged` without re-reading disk
    try std.testing.expect(!state.reloadFileFromDiskIfChanged(build_idx));
    try std.testing.expectEqual(@as(usize, 0), state.reloadModifiedOpenFiles());

    // 2. Across subsequent idle `pollWorkspaceWatch()` ticks, `dirty_rect` stays null and `needs_continuous_redraw` stays false
    state.ui_ctx.dirty_rect = null;
    state.ui_ctx.damage_list.clear();
    pctx.needs_continuous_redraw = false;
    state.last_watch_poll_ms = 1; // Force watch signature evaluation on next poll
    state.plugins.last_scan_ms = 1; // Force plugin directory mtime check on next poll
    state.pollWorkspaceWatch();
    try std.testing.expect(state.ui_ctx.dirty_rect == null);
    try std.testing.expect(!pctx.needs_continuous_redraw);

    // 3. Cached plugin search directories skip redundant `opendir` when directory mtime is unchanged
    try std.testing.expect(state.plugins.cached_search_dir_count > 0);
    state.plugins.last_scan_ms = 1;
    try std.testing.expect(!state.plugins.scanAndReloadPlugins(state, false));
}

test "EditorState: dynamic growth of workspace file slots, terminal buffers, and agent buffers without fixed capacity limits" {
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0 };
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

    // Verify EditorState struct size is compact (< 10 MB instead of > 100 MB fixed arrays)
    try std.testing.expect(@sizeOf(EditorState) < 10 * 1024 * 1024);

    // Dynamically grow workspace file slots beyond 1,200 entries and verify slice rebinding
    for (0..1200) |i| {
        var path_buf: [64]u8 = undefined;
        const rel = try std.fmt.bufPrint(&path_buf, "synthetic/dir_{d}/file_{d}.zig", .{ i / 50, i });
        state.registerDiscoveredWorkspaceFile(rel);
    }
    try std.testing.expect(state.file_count >= 1200);

    // Create 12 terminal buffers and 12 agent buffers (exceeding the old limit of 8) on top of the 1200+ file workspace
    for (0..12) |_| {
        state.createTerminalBuffer(false);
        state.createAgentBuffer(false);
    }
    try std.testing.expect(state.term_vterms.len >= 12);
    try std.testing.expect(state.agent_sessions.len >= 12);
    try std.testing.expect(state.findBufferIndexByReloadKey("*terminal-12*") != null);
    try std.testing.expect(state.findBufferIndexByReloadKey("*agent-12*") != null);
}

test "EditorState: ensureMobileWorkspaceSeededOnDisk writes starter files and wasm binaries inside app sandbox only" {
    var orig_cwd_buf: [512]u8 = undefined;
    const orig_cwd = if (platform.fs_util.getcwd(&orig_cwd_buf, orig_cwd_buf.len)) |p|
        std.mem.sliceTo(p, 0)
    else
        return;
    var orig_cwd_z: [512:0]u8 = @splat(0);
    @memcpy(orig_cwd_z[0..orig_cwd.len], orig_cwd);
    defer _ = platform.fs_util.chdir(&orig_cwd_z);

    const prev_docs = platform.bundle.getDocumentsRoot();
    var prev_docs_buf: [512]u8 = undefined;
    const prev_len = @min(prev_docs.len, prev_docs_buf.len);
    @memcpy(prev_docs_buf[0..prev_len], prev_docs[0..prev_len]);
    defer platform.bundle.setDocumentsRoot(prev_docs_buf[0..prev_len]);

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var tmp_abs_buf: [512]u8 = undefined;
    const tmp_abs_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &tmp_abs_buf);
    const tmp_abs = tmp_abs_buf[0..tmp_abs_len];

    platform.bundle.setDocumentsRoot(tmp_abs);
    const ws_dir = platform.bundle.ensureActiveMobileWorkspaceDir();
    var ws_z: [512:0]u8 = @splat(0);
    @memcpy(ws_z[0..ws_dir.len], ws_dir);
    try std.testing.expectEqual(@as(c_int, 0), platform.fs_util.chdir(&ws_z));

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1032.0, .height = 1376.0, .is_touch_mode = true };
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

    try std.testing.expect(platform.bundle.fileExistsZ("README.md"));
    try std.testing.expect(platform.bundle.fileExistsZ("bin/hello.wasm"));
    try std.testing.expect(platform.bundle.fileExistsZ("bin/fib.wasm"));
    try std.testing.expect(EditorState.fileExistsOnDisk("src/app/state.zig"));
}

test "EditorState: @mentions, /slash commands, image attachment picker, and context-menu prompt reload" {
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0 };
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

    const cards_idx = state.findWorkspaceFileIndexByPath("src/ui/cards.zig") orelse return error.MissingWorkspaceFile;
    const cmds_idx = state.findWorkspaceFileIndexByPath("src/app/commands.zig") orelse return error.MissingWorkspaceFile;

    // 1. Open commands.zig as active context file (with a selection and a diagnostic TODO)
    state.openFile(cmds_idx);
    state.ensureFileLoaded(cmds_idx);
    state.buffers[cmds_idx].resetWithSlice("const a = 1;\n// TODO: verify shortcut\nconst b = 2;\n");
    state.buffers[cmds_idx].selection_anchor = 0;
    state.buffers[cmds_idx].cursor = 12;

    // Feed terminal output into VTerm
    state.vterm.feedBytes("zig build test: ok\r\n");

    // Inline @diagnostics, @terminal, @selection, and @<file>:<start>-<end>
    const prompt_with_mentions = state.formatContextualPrompt(
        "Check @diagnostics and @terminal with @selection and @src/ui/cards.zig:1-15",
        true,
    );
    try std.testing.expect(std.mem.indexOf(u8, prompt_with_mentions, "TODO / FIXME note") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt_with_mentions, "zig build test: ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt_with_mentions, "const a = 1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt_with_mentions, "File: `src/ui/cards.zig` (lines 1-15):") != null);

    // Unique basename match & deduplication against active context file
    state.buffers[cmds_idx].selection_anchor = state.buffers[cmds_idx].cursor;
    const dedup_prompt = state.formatContextualPrompt("Review @commands.zig", true);
    try std.testing.expect(std.mem.indexOf(u8, dedup_prompt, "File: `src/app/commands.zig`:") != null);
    try std.testing.expect(std.mem.indexOf(u8, dedup_prompt, "Target file: `src/app/commands.zig`") == null);

    // 12 KB clamp for large files
    state.ensureFileLoaded(cards_idx);
    var big_buf: [16384]u8 = @splat('x');
    state.buffers[cards_idx].resetWithSlice(&big_buf);
    const big_prompt = state.formatContextualPrompt("Inspect @cards.zig", false);
    const fence_start = std.mem.indexOf(u8, big_prompt, "```zig\n") orelse return error.MissingFence;
    const body_start = fence_start + "```zig\n".len;
    const fence_end = std.mem.indexOfPos(u8, big_prompt, body_start, "\n```") orelse return error.MissingFenceEnd;
    try std.testing.expectEqual(@as(usize, 12 * 1024), fence_end - body_start);

    // 2. Slash commands registry & execution
    try std.testing.expectEqual(@as(usize, 14), AGY_SLASH_COMMANDS.len);
    try std.testing.expectEqualStrings("/install", AGY_SLASH_COMMANDS[AGY_SLASH_COMMANDS.len - 1].cmd);
    state.agy_prompt.set("/codex");
    state.sendAgyPromptFromSession(&state.agy, &state.agy_prompt, null);
    try std.testing.expectEqual(agy_client.AgentProvider.codex, state.agy.provider);
    try std.testing.expect(state.agy_prompt.isEmpty());

    state.agy_prompt.set("/agy");
    state.sendAgyPromptFromSession(&state.agy, &state.agy_prompt, null);
    try std.testing.expectEqual(agy_client.AgentProvider.antigravity, state.agy.provider);
    try std.testing.expect(state.agy_prompt.isEmpty());

    state.agy_prompt.set("/plan");
    state.sendAgyPromptFromSession(&state.agy, &state.agy_prompt, null);
    try std.testing.expectEqual(agy_client.AgyMode.plan, state.agy.mode);
    try std.testing.expect(state.agy_prompt.isEmpty());

    state.agy_prompt.set("/fast");
    state.sendAgyPromptFromSession(&state.agy, &state.agy_prompt, null);
    try std.testing.expectEqual(agy_client.AgyMode.accept_edits, state.agy.mode);

    state.agy_prompt.set("/auto");
    state.sendAgyPromptFromSession(&state.agy, &state.agy_prompt, null);
    try std.testing.expectEqual(agy_client.AgyMode.auto, state.agy.mode);

    state.agy_prompt.set("/history");
    state.sendAgyPromptFromSession(&state.agy, &state.agy_prompt, null);
    try std.testing.expect(state.agy.open_picker_requested);
    state.agy.open_picker_requested = false;

    state.agy.pushChatEntry(.user_prompt, "old prompt", "");
    state.agy_prompt.set("/clear");
    state.sendAgyPromptFromSession(&state.agy, &state.agy_prompt, null);
    try std.testing.expectEqual(@as(usize, 0), state.agy.chatEntries().len);

    state.agy.pushChatEntry(.user_prompt, "old prompt 2", "");
    state.agy_prompt.set("/new");
    state.sendAgyPromptFromSession(&state.agy, &state.agy_prompt, null);
    try std.testing.expectEqual(@as(usize, 0), state.agy.chatEntries().len);

    try std.testing.expect(state.executeAgySlashCommand(&state.agy, &state.agy_prompt, null, "/explain"));
    try std.testing.expect(state.agy.promptHistoryAt(0) != null);
    try std.testing.expect(std.mem.indexOf(u8, state.agy.promptHistoryAt(0).?, "Explain") != null);

    try std.testing.expect(state.executeAgySlashCommand(&state.agy, &state.agy_prompt, null, "/fix"));
    try std.testing.expect(std.mem.indexOf(u8, state.agy.promptHistoryAt(0).?, "TODO / FIXME note") != null);

    try std.testing.expect(state.executeAgySlashCommand(&state.agy, &state.agy_prompt, null, "/review"));
    try std.testing.expect(std.mem.indexOf(u8, state.agy.promptHistoryAt(0).?, "Review") != null);

    try std.testing.expect(!state.executeAgySlashCommand(&state.agy, &state.agy_prompt, null, "/unknown_command"));

    // 3. attachImageFileToAgySession & pickAndAttachImageToAgySession
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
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
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "test_shot.png", .data = &sample_png });
    var png_abs_buf: [512]u8 = undefined;
    const png_abs_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, "test_shot.png", &png_abs_buf);
    const png_abs = png_abs_buf[0..png_abs_len];

    state.agy.clearPendingAttachments();
    try std.testing.expect(!state.attachImageFileToAgySession(&state.agy, "/tmp/__does_not_exist_123__.png"));
    platform.setTestPickedFile(png_abs);
    defer platform.setTestPickedFile(null);
    state.pickAndAttachImageToAgySession(&state.agy);
    try std.testing.expectEqual(@as(usize, 1), state.agy.pendingAttachments().len);
    try std.testing.expectEqualStrings("test_shot.png", state.agy.pendingAttachments()[0].name());
    try std.testing.expectEqualStrings("image/png", state.agy.pendingAttachments()[0].mimeType());

    // 4. loadContextMenuPromptIntoComposer loads prompt into current-split agent buffer & focuses it
    state.context_menu_agent_slot = null;
    state.doc.show_agent_panel = false;
    state.doc.right_panel_active = false;
    state.loadContextMenuPromptIntoComposer("Retry this prompt");
    try std.testing.expect(!state.doc.show_agent_panel);
    try std.testing.expect(state.findAgentPaneSlot() != null);
    try std.testing.expectEqualStrings("Retry this prompt", state.activeAgyPrompt().slice());
    try std.testing.expectEqual(state.activeEditorWidgetId(), state.ui_ctx.focused_id);

    // 5. toggleAgentInCurrentSplit opens agent in current split and switches back to prior buffer when clicked again
    if (state.fileCount() > 0) {
        state.setActivePaneSlot(0);
        state.openFileInPane(0, 0);
        try std.testing.expectEqual(@as(?usize, 0), state.paneActiveFile(0));
        state.toggleAgentInCurrentSplit();
        const ag_idx = state.paneActiveFile(0).?;
        try std.testing.expect(state.workspaceFiles()[ag_idx].is_agent);
        state.toggleAgentInCurrentSplit();
        try std.testing.expectEqual(@as(?usize, 0), state.paneActiveFile(0));
    }
}

test "EditorState: syncCrashBreadcrumbs and zero-allocation dumpCrashRecovery" {
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0 };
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

    state.openFile(0);
    state.doc.show_sidebar = true;
    state.doc.show_minimap = true;

    // Make both file 0 and scratch buffer dirty
    const idx = state.activeFileIndex().?;
    try std.testing.expect(state.buffers[idx].insertText("// dirty edit\n", false));
    try std.testing.expect(state.scratch_buf.insertText("# unsaved scratch\n", false));

    state.syncCrashBreadcrumbs(&pctx);
    try std.testing.expectEqualStrings(state.files[idx].path, pctx.breadcrumbs.activeFile());
    try std.testing.expect(pctx.breadcrumbs.active_buffer_bytes > 0);
    try std.testing.expect(pctx.breadcrumbs.dirty_buffer_count >= 2);
    try std.testing.expect((pctx.breadcrumbs.app_flags & platform.app_api.CrashBreadcrumbs.FlagShowSidebar) != 0);
    try std.testing.expect((pctx.breadcrumbs.app_flags & platform.app_api.CrashBreadcrumbs.FlagShowMinimap) != 0);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_buf: [512]u8 = undefined;
    const tmp_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &tmp_buf);
    const rec_dir = tmp_buf[0..tmp_len];

    const recovered = state.dumpCrashRecovery(rec_dir);
    try std.testing.expectEqual(@as(usize, 2), recovered);

    var scratch_z: [640:0]u8 = @splat(0);
    const scratch_path = try std.fmt.bufPrint(scratch_z[0 .. scratch_z.len - 1], "{s}/__scratch__.md", .{rec_dir});
    scratch_z[scratch_path.len] = 0;
    const fp = std.c.fopen(&scratch_z, "rb") orelse return error.MissingScratchRecovery;
    var rbuf: [128]u8 = undefined;
    const n = std.c.fread(&rbuf, 1, rbuf.len, fp);
    _ = std.c.fclose(fp);
    try std.testing.expectEqualStrings("# unsaved scratch\n", rbuf[0..n]);
}

test "EditorState: lazy zero-fault buffer allocation and incremental workspace indexing" {
    var tmp_ws = std.testing.tmpDir(.{});
    defer tmp_ws.cleanup();
    var ws_buf: [512]u8 = undefined;
    const ws_len = try std.Io.Dir.realPathFile(tmp_ws.dir, std.testing.io, ".", &ws_buf);
    const ws_abs = ws_buf[0..ws_len];

    try std.testing.expect(workspace_fs.mkdirRecursiveInWorkspace(ws_abs, "pkg/nested"));
    try std.testing.expect(workspace_fs.mkdirRecursiveInWorkspace(ws_abs, "other"));
    var pz: [512:0]u8 = @splat(0);
    const root_z = workspace_fs.resolvePathInWorkspaceZ(ws_abs, "root.zig", &pz).?;
    try std.testing.expect(workspace_fs.writeSliceToDiskAtomic(root_z.ptr, "pub const root = 1;\n"));
    const nested_z = workspace_fs.resolvePathInWorkspaceZ(ws_abs, "pkg/nested/deep.zig", &pz).?;
    try std.testing.expect(workspace_fs.writeSliceToDiskAtomic(nested_z.ptr, "pub const deep = 2;\n"));
    const other_z = workspace_fs.resolvePathInWorkspaceZ(ws_abs, "other/helper.zig", &pz).?;
    try std.testing.expect(workspace_fs.writeSliceToDiskAtomic(other_z.ptr, "pub const helper = 3;\n"));

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0, .start_empty_workspace = true };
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

    // 1. Open workspace and verify unopened discovered files do not allocate/initialize 46 KB buffer slots
    try std.testing.expect(state.openWorkspaceDirectory(ws_abs));
    const root_idx = state.findWorkspaceFileIndexByPath("root.zig") orelse return error.MissingRootFile;
    const nested_idx = state.findWorkspaceFileIndexByPath("pkg/nested/deep.zig") orelse return error.MissingNestedFile;
    const other_idx = state.findWorkspaceFileIndexByPath("other/helper.zig") orelse return error.MissingOtherFile;
    try std.testing.expect(state.findWorkspaceFileIndexByPath("root.zig") != null);
    try std.testing.expect(state.openBufferCount() >= 1);

    // Explicitly check unopened discovered file stays uninitialized until opened/loaded
    try std.testing.expect(state.fileByteSize(nested_idx) > 0);
    if (!state.isBufferOpen(nested_idx) and state.bufferVisibleInPane(nested_idx) == null) {
        try std.testing.expect(!state.buffer_initialized[nested_idx]);
    }
    if (!state.isBufferOpen(other_idx) and state.bufferVisibleInPane(other_idx) == null) {
        try std.testing.expect(!state.buffer_initialized[other_idx]);
    }
    state.openFileInPane(0, nested_idx);
    try std.testing.expect(state.buffer_initialized[nested_idx]);
    try std.testing.expectEqualStrings("pub const deep = 2;\n", state.buffers[nested_idx].slice());
    _ = root_idx;

    // 2. Verify incremental scanning (`beginWorkspaceScan` -> multi-step `advanceWorkspaceScan(1)` -> `finishWorkspaceScan`)
    try std.testing.expect(workspace_fs.mkdirRecursiveInWorkspace(ws_abs, "extra/sub"));
    const extra_z = workspace_fs.resolvePathInWorkspaceZ(ws_abs, "extra/sub/added.zig", &pz).?;
    try std.testing.expect(workspace_fs.writeSliceToDiskAtomic(extra_z.ptr, "pub const added = 4;\n"));

    for (0..state.file_count) |i| {
        state.file_storage[i].seen_on_disk = false;
    }
    state.beginWorkspaceScan(true, true, false);
    state.ws_scan_active = true;
    var steps: usize = 0;
    while (!state.advanceWorkspaceScan(1) and steps < 64) : (steps += 1) {}
    try std.testing.expect(steps >= 1);
    state.finishWorkspaceScan();
    try std.testing.expect(!state.ws_scan_active);
    try std.testing.expect(state.findWorkspaceFileIndexByPath("extra/sub/added.zig") != null);
}

test "EditorState: recent workspaces MRU tracking, removal, and JSON persistence" {
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1280.0, .height = 800.0, .start_empty_workspace = true };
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

    // 1. Recording workspaces maintains MRU order, deduplicates, and caps at MaxRecentWorkspaces
    state.recordRecentWorkspace("/tmp/ws_alpha/");
    state.recordRecentWorkspace("/tmp/ws_beta");
    state.recordRecentWorkspace("/tmp/ws_gamma");
    try std.testing.expectEqual(@as(usize, 3), state.recentWorkspaceCount());
    try std.testing.expectEqualStrings("/tmp/ws_gamma", state.recentWorkspaceAt(0));
    try std.testing.expectEqualStrings("/tmp/ws_beta", state.recentWorkspaceAt(1));
    try std.testing.expectEqualStrings("/tmp/ws_alpha", state.recentWorkspaceAt(2));

    // Re-opening an older workspace promotes it to index 0 without duplicating
    state.recordRecentWorkspace("/tmp/ws_alpha");
    try std.testing.expectEqual(@as(usize, 3), state.recentWorkspaceCount());
    try std.testing.expectEqualStrings("/tmp/ws_alpha", state.recentWorkspaceAt(0));
    try std.testing.expectEqualStrings("/tmp/ws_gamma", state.recentWorkspaceAt(1));
    try std.testing.expectEqualStrings("/tmp/ws_beta", state.recentWorkspaceAt(2));

    // 2. Removing an entry shifts subsequent entries
    state.removeRecentWorkspace(1);
    try std.testing.expectEqual(@as(usize, 2), state.recentWorkspaceCount());
    try std.testing.expectEqualStrings("/tmp/ws_alpha", state.recentWorkspaceAt(0));
    try std.testing.expectEqualStrings("/tmp/ws_beta", state.recentWorkspaceAt(1));

    // 3. Capacity cap enforcement
    for (0..12) |i| {
        var buf: [64]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "/tmp/ws_extra_{d}", .{i}) catch unreachable;
        state.recordRecentWorkspace(p);
    }
    try std.testing.expectEqual(MaxRecentWorkspaces, state.recentWorkspaceCount());
    try std.testing.expectEqualStrings("/tmp/ws_extra_11", state.recentWorkspaceAt(0));

    // 4. JSON save + load round-trip on disk
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var tmp_buf: [512]u8 = undefined;
    const tmp_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &tmp_buf);
    const tmp_abs = tmp_buf[0..tmp_len];
    var json_path_buf: [512:0]u8 = @splat(0);
    const json_path = try std.fmt.bufPrint(&json_path_buf, "{s}/recent_workspaces.json", .{tmp_abs});
    json_path_buf[json_path.len] = 0;

    try std.testing.expect(state.saveRecentWorkspacesToFile(&json_path_buf));

    const reloaded = try std.testing.allocator.create(EditorState);
    defer std.testing.allocator.destroy(reloaded);
    reloaded.* = .{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    reloaded.initResources(&pctx);
    defer reloaded.deinitResources();
    reloaded.loadRecentWorkspacesFromFile(&json_path_buf);

    try std.testing.expectEqual(state.recentWorkspaceCount(), reloaded.recentWorkspaceCount());
    for (0..state.recentWorkspaceCount()) |i| {
        try std.testing.expectEqualStrings(state.recentWorkspaceAt(i), reloaded.recentWorkspaceAt(i));
    }
}




