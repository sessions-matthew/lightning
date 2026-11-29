//! Right-side Antigravity (`agy`) Agent Panel & `*agent-N*` Split Buffer (`views/agent_panel.zig`).
//! Neutral charcoal workbench aesthetic with:
//!   - 36pt header bar: semantic status dot + conversation selector pill, compact token pill,
//!     and crisp vector toolbar actions (History, New, TUI Handoff, New Agent to Side, Close)
//!   - Polished empty state with vector emblem, starter actions, and workspace recent cards
//!   - Virtualized rich transcript stream: elevated user prompt bubbles with hover Copy/Edit,
//!     categorized `inlineStepRowRich` tool rows with `Diff` pills, collapsible thinking/command cards,
//!     Markdown responses with `Copy`/`Insert` code block actions, interactive `ask_question` cards,
//!     and floating `"↓ Latest"` jump pill
//!   - Overflow-free responsive composer (260pt..full width) with `@` file fuzzy autocomplete,
//!     `/` slash command menu, prompt history recall (`↑`/`↓`), image attachments, mode & model/effort pickers,
//!     and searchable conversation history picker

const std = @import("std");
const skia = @import("skia");
const platform = @import("platform");
const ui = @import("ui");
const state_mod = @import("../state.zig");
const agy_client = @import("../agy_client.zig");
const EditorState = state_mod.EditorState;

const TranscriptHeightCache = ui.VariableHeightCache(agy_client.MaxChatEntries);

// Neutral charcoal workbench tokens matching `src/ui/theme.zig` & `src/ui/cards.zig`
const SURFACE_COMPOSER = skia.Color.rgb(31, 32, 35);
const SURFACE_USER_BUBBLE = skia.Color.rgb(34, 36, 40);
const BORDER_USER_BUBBLE = skia.Color.rgb(50, 53, 58);
const BORDER_SUBTLE = skia.Color.rgb(46, 48, 52);
const BORDER_ELEVATED = skia.Color.rgb(58, 61, 67);
const SURFACE_POPOVER_ROW_SEL = skia.Color.argb(46, 56, 139, 253);

const ComposerToken = union(enum) {
    none,
    slash: struct {
        query: []const u8,
        start: usize,
        end: usize,
    },
    mention: struct {
        query: []const u8,
        start: usize,
        end: usize,
    },
};

const MentionKind = enum(u8) {
    selection,
    diagnostics,
    terminal,
    file,
};

const MentionCandidate = struct {
    kind: MentionKind,
    label: []const u8,
    meta: []const u8,
    badge: []const u8,
    badge_color: u32,
    insert_token: []const u8,
    score: i32,
};

const SlashCandidate = struct {
    spec: state_mod.AgySlashSpec,
    score: i32,
};

const PendingAgentAction = union(enum) {
    none,
    switch_provider: agy_client.AgentProvider,
    reset_conversation,
    load_conversation: struct {
        id_buf: [64]u8 = @splat(0),
        id_len: u8 = 0,
    },
    send_prompt,
    send_starter_explain,
    send_starter_diagnostics,
    send_starter_review,
    execute_slash: []const u8,
    submit_question: bool, // true = skip, false = submit
    handoff_tui,
    new_agent_side,
    install_cli,
    cancel_cli_install,
};

fn isTokenDelimiter(ch: u8) bool {
    return switch (ch) {
        ' ', '\t', '\n', '\r', '(', ')', '[', ']', '{', '}', ',', '"', '\'', '<', '>' => true,
        else => false,
    };
}

fn isMentionBoundaryBefore(s: []const u8, idx: usize) bool {
    if (idx == 0) return true;
    return switch (s[idx - 1]) {
        ' ', '\t', '\n', '\r', '(', '[', '{', ',', '"', '\'' => true,
        else => false,
    };
}

/// Detects an active `/slash` prefix or `@mention` token around `cursor_opt` (or end of `text`).
fn detectComposerToken(text: []const u8, cursor_opt: ?usize) ComposerToken {
    if (text.len == 0) return .none;
    const cur = @min(cursor_opt orelse text.len, text.len);

    // 1. Leading `/<query>` command (single line, no whitespace yet)
    if (text[0] == '/' and std.mem.indexOfAny(u8, text, " \t\r\n") == null) {
        return .{
            .slash = .{
                .query = text[1..],
                .start = 0,
                .end = text.len,
            },
        };
    }

    // 2. Active `@<query>` token containing `cur`
    var scan_start = cur;
    while (scan_start > 0) {
        const prev = text[scan_start - 1];
        if (prev == '@') {
            const at_idx = scan_start - 1;
            if (!isMentionBoundaryBefore(text, at_idx)) return .none;
            var scan_end = cur;
            while (scan_end < text.len and !isTokenDelimiter(text[scan_end])) : (scan_end += 1) {}
            return .{
                .mention = .{
                    .query = text[at_idx + 1 .. cur],
                    .start = at_idx,
                    .end = scan_end,
                },
            };
        }
        if (isTokenDelimiter(prev)) break;
        scan_start -= 1;
    }

    return .none;
}

fn hashComposerToken(tok: ComposerToken) u64 {
    return switch (tok) {
        .none => 0,
        .slash => |s| blk: {
            var h = std.hash.Fnv1a_64.init();
            h.update("slash:");
            h.update(s.query);
            const v = h.final();
            break :blk if (v == 0) 1 else v;
        },
        .mention => |m| blk: {
            var h = std.hash.Fnv1a_64.init();
            h.update("mention:");
            h.update(std.mem.asBytes(&m.start));
            h.update(m.query);
            const v = h.final();
            break :blk if (v == 0) 1 else v;
        },
    };
}

fn getPromptCursorOpt(uic: *ui.Context, text_len: usize) ?usize {
    if (uic.platform_ctx != null) {
        const st = uic.useState(ui.TextInputState, "##agy_prompt_input", .{});
        if (!st.initialized or st.last_len != text_len or st.cursor > text_len) return text_len;
        return @min(@as(usize, st.cursor), text_len);
    }
    return text_len;
}

fn syncPromptCursor(uic: *ui.Context, prompt: *const platform.InlineString(8192), cursor_pos: usize) void {
    const pos: u32 = @intCast(@min(cursor_pos, prompt.len));
    const len_u32: u32 = @intCast(prompt.len);
    if (uic.platform_ctx != null) {
        const st = uic.useState(ui.TextInputState, "##agy_prompt_input", .{});
        st.cursor = pos;
        st.anchor = pos;
        st.last_len = len_u32;
        st.initialized = true;
    } else {
        uic.fallback_text_input_state.cursor = pos;
        uic.fallback_text_input_state.anchor = pos;
        uic.fallback_text_input_state.last_len = len_u32;
        uic.fallback_text_input_state.initialized = true;
    }
}

fn setPromptTextAndMoveCursorToEnd(
    uic: *ui.Context,
    prompt: *platform.InlineString(8192),
    text: []const u8,
) void {
    prompt.set(text);
    syncPromptCursor(uic, prompt, prompt.len);
}

fn applyMentionCompletion(
    uic: *ui.Context,
    prompt: *platform.InlineString(8192),
    tok_start: usize,
    tok_end: usize,
    insert_token: []const u8,
) void {
    const old_s = prompt.slice();
    if (tok_start > old_s.len or tok_end > old_s.len or tok_start > tok_end) return;
    var tmp: [8192]u8 = undefined;
    const prefix = old_s[0..tok_start];
    const suffix = old_s[tok_end..];
    const has_trailing_space = (suffix.len > 0 and suffix[0] == ' ');
    const written = std.fmt.bufPrint(
        &tmp,
        "{s}@{s}{s}{s}",
        .{ prefix, insert_token, if (has_trailing_space) "" else " ", suffix },
    ) catch return;
    prompt.set(written);
    const new_cur = @min(written.len, prefix.len + 1 + insert_token.len + 1);
    syncPromptCursor(uic, prompt, new_cur);
}

fn langBadgeInfo(lang: ui.CodeLanguage) struct { badge: []const u8, color: u32 } {
    return switch (lang) {
        .zig => .{ .badge = "ZIG", .color = skia.Color.rgb(245, 158, 11) },
        .cpp => .{ .badge = "C++", .color = skia.Color.rgb(96, 165, 250) },
        .rust => .{ .badge = "RS", .color = skia.Color.rgb(251, 146, 60) },
        .python => .{ .badge = "PY", .color = skia.Color.rgb(56, 189, 248) },
        .typescript => .{ .badge = "TS", .color = skia.Color.rgb(56, 189, 248) },
        .go => .{ .badge = "GO", .color = skia.Color.rgb(45, 212, 191) },
        .java => .{ .badge = "JV", .color = skia.Color.rgb(248, 113, 113) },
        .markdown => .{ .badge = "MD", .color = skia.Color.rgb(125, 211, 252) },
        .json => .{ .badge = "JSN", .color = skia.Color.rgb(250, 204, 21) },
        .bash => .{ .badge = "SH", .color = skia.Color.rgb(74, 222, 128) },
        .systemverilog, .vhdl, .chisel => .{ .badge = "HDL", .color = skia.Color.rgb(192, 132, 252) },
        .devicetree => .{ .badge = "DTS", .color = skia.Color.rgb(167, 139, 250) },
        .plain => .{ .badge = "TXT", .color = skia.Color.rgb(156, 163, 175) },
    };
}

fn isFirstPartyWorkspacePath(path: []const u8) bool {
    return !std.mem.startsWith(u8, path, "vendor/") and
        !std.mem.startsWith(u8, path, "assets/zig/lib/");
}

fn buildMentionCandidates(
    state: *const EditorState,
    query: []const u8,
    out: *[7]MentionCandidate,
) []const MentionCandidate {
    var pool: [96]MentionCandidate = undefined;
    var count: usize = 0;

    const specials = [_]struct {
        kind: MentionKind,
        label: []const u8,
        meta: []const u8,
        badge: []const u8,
        color: u32,
        token: []const u8,
    }{
        .{
            .kind = .selection,
            .label = "@selection",
            .meta = "Active editor or terminal selection",
            .badge = "SEL",
            .color = skia.Color.rgb(56, 189, 248),
            .token = "selection",
        },
        .{
            .kind = .diagnostics,
            .label = "@diagnostics",
            .meta = "Errors & warnings in active file",
            .badge = "DIAG",
            .color = skia.Color.rgb(245, 158, 11),
            .token = "diagnostics",
        },
        .{
            .kind = .terminal,
            .label = "@terminal",
            .meta = "Recent terminal buffer output",
            .badge = "TERM",
            .color = skia.Color.rgb(52, 211, 153),
            .token = "terminal",
        },
    };

    for (specials, 0..) |sp, idx| {
        const sc: ?i32 = if (query.len == 0)
            200 - @as(i32, @intCast(idx))
        else blk: {
            const s_tok = ui.fuzzyScore(sp.token, query);
            const s_lbl = ui.fuzzyScore(sp.label, query);
            const s_meta = ui.fuzzyScore(sp.meta, query);
            if (s_tok == null and s_lbl == null and s_meta == null) break :blk null;
            var best = @max(s_tok orelse -999, s_lbl orelse -999);
            if (s_tok) |st| best = @max(best, st + 50);
            if (s_meta) |sm| best = @max(best, @divTrunc(sm, 2));
            break :blk best;
        };
        if (sc) |score| {
            if (count < pool.len) {
                pool[count] = .{
                    .kind = sp.kind,
                    .label = sp.label,
                    .meta = sp.meta,
                    .badge = sp.badge,
                    .badge_color = sp.color,
                    .insert_token = sp.token,
                    .score = score,
                };
                count += 1;
            }
        }
    }

    const active_f_idx = state.activeFileIndex();
    const wfs = state.workspaceFiles();
    for (wfs, 0..) |wf, idx| {
        if (wf.isSpecial()) continue;
        const is_first_party = isFirstPartyWorkspacePath(wf.path);
        const is_open = state.isBufferOpen(idx);
        const sc: ?i32 = if (query.len == 0) blk: {
            var base: i32 = if (active_f_idx != null and active_f_idx.? == idx)
                85
            else if (is_open)
                70
            else
                30;
            if (is_first_party) base += 45;
            if (is_open) base += 25;
            base -= @as(i32, @intCast(@min(idx, 29)));
            break :blk base;
        } else blk: {
            const name_sc = ui.fuzzyScore(wf.name, query);
            const path_sc = ui.fuzzyScore(wf.path, query);
            if (name_sc == null and path_sc == null) break :blk null;
            var best = @max(name_sc orelse -999, path_sc orelse -999);
            if (name_sc) |ns| best = @max(best, ns + 15);
            if (is_first_party) best += 45;
            if (is_open) best += 25;
            if (active_f_idx != null and active_f_idx.? == idx) best += 8;
            break :blk best;
        };
        if (sc) |score| {
            const b = langBadgeInfo(wf.language);
            const cand = MentionCandidate{
                .kind = .file,
                .label = wf.name,
                .meta = wf.path,
                .badge = b.badge,
                .badge_color = b.color,
                .insert_token = wf.path,
                .score = score,
            };
            if (count < pool.len) {
                pool[count] = cand;
                count += 1;
            } else {
                var min_i: usize = 0;
                for (1..pool.len) |pi| {
                    if (pool[pi].score < pool[min_i].score) min_i = pi;
                }
                if (score > pool[min_i].score) {
                    pool[min_i] = cand;
                }
            }
        }
    }

    if (count > 1) {
        ui.sortByScoreDesc(MentionCandidate, pool[0..count]);
    }
    const n = @min(count, out.len);
    for (0..n) |i| {
        out[i] = pool[i];
    }
    return out[0..n];
}

fn buildSlashCandidates(
    query: []const u8,
    out: *[state_mod.AGY_SLASH_COMMANDS.len]SlashCandidate,
) []const SlashCandidate {
    var count: usize = 0;
    for (state_mod.AGY_SLASH_COMMANDS) |spec| {
        const sc: ?i32 = if (query.len == 0)
            100
        else blk: {
            const name_no_slash = if (spec.cmd.len > 1) spec.cmd[1..] else spec.cmd;
            const s_name = ui.fuzzyScore(name_no_slash, query);
            const s_cmd = ui.fuzzyScore(spec.cmd, query);
            const s_desc = ui.fuzzyScore(spec.description, query);
            if (s_name == null and s_cmd == null and s_desc == null) break :blk null;
            var best = @max(s_name orelse -999, s_cmd orelse -999);
            if (s_name) |sn| {
                best = @max(best, sn + 30);
                if (name_no_slash.len >= query.len and std.ascii.eqlIgnoreCase(name_no_slash[0..query.len], query)) {
                    best += 50;
                }
            }
            if (s_desc) |sd| best = @max(best, @divTrunc(sd, 2));
            break :blk best;
        };
        if (sc) |score| {
            out[count] = .{ .spec = spec, .score = score };
            count += 1;
        }
    }
    if (query.len > 0 and count > 1) {
        ui.sortByScoreDesc(SlashCandidate, out[0..count]);
    }
    return out[0..count];
}

fn compactModelBaseName(base_label: []const u8) []const u8 {
    if (std.mem.eql(u8, base_label, "Claude Opus 4.6")) return "Opus 4.6";
    if (std.mem.eql(u8, base_label, "Claude Sonnet 4.6")) return "Sonnet 4.6";
    if (std.mem.eql(u8, base_label, "Claude Sonnet 4.5")) return "Sonnet 4.5";
    if (std.mem.eql(u8, base_label, "Gemini 3.1 Pro")) return "Gemini 3.1";
    if (std.mem.eql(u8, base_label, "Gemini 3 Flash")) return "Flash 3";
    if (std.mem.eql(u8, base_label, "GPT-OSS 120B")) return "GPT-OSS";
    if (std.mem.startsWith(u8, base_label, "Claude ")) return base_label["Claude ".len..];
    if (std.mem.endsWith(u8, base_label, " Pro")) return base_label[0 .. base_label.len - " Pro".len];
    return base_label;
}

fn compactModelChipLabel(
    uic: *ui.Context,
    base_label: []const u8,
    effort: agy_client.AgyEffort,
    max_text_w: f32,
) []const u8 {
    const short_base = compactModelBaseName(base_label);
    const eff_full = switch (effort) {
        .low => "Low",
        .medium => "Med",
        .high => "High",
        .xhigh => "XHigh",
        .max => "Max",
    };
    const eff_tiny = switch (effort) {
        .low => "L",
        .medium => "M",
        .high => "H",
        .xhigh => "XH",
        .max => "X",
    };

    const full = uic.fmt("{s} · {s}", .{ short_base, eff_full });
    if (uic.measureTextCached(uic.font_body, full) <= max_text_w) return full;

    const tiny = uic.fmt("{s} · {s}", .{ short_base, eff_tiny });
    if (uic.measureTextCached(uic.font_body, tiny) <= max_text_w) return tiny;

    if (uic.measureTextCached(uic.font_body, short_base) <= max_text_w) return short_base;

    return ui.elideTextToWidth(uic, uic.font_body, short_base, max_text_w);
}

/// Draws a sleek charcoal pill button with optional vector chevron and optional accent highlight.
fn drawComposerPill(
    uic: *ui.Context,
    raw_id: []const u8,
    display_text: []const u8,
    w: f32,
    h: f32,
    active: bool,
    accent_highlight: bool,
    show_chevron: bool,
) bool {
    const resolved = uic.resolveIdAndLabel(raw_id);
    const r = uic.nextRect(w, h);
    const clicked = uic.trackInteraction(resolved.wid, r, r);
    const hovered = (uic.hot_id == resolved.wid);
    if (hovered) uic.setCursor(.pointing_hand);

    if (uic.shouldPaint(r)) {
        const radius = h * 0.45;
        uic.paint.setStyle(.fill);
        if (accent_highlight) {
            uic.paint.setColor(if (active or hovered)
                skia.Color.argb(68, 56, 139, 253)
            else
                skia.Color.argb(42, 56, 139, 253));
        } else if (active) {
            uic.paint.setColor(if (hovered) uic.theme.control_hover else uic.theme.control_bg);
        } else if (hovered) {
            uic.paint.setColor(uic.theme.control_bg);
        } else {
            uic.paint.setColor(skia.Color.rgb(38, 40, 44));
        }
        uic.canvas.drawRoundRect(r, radius, radius, uic.paint);

        uic.paint.setStyle(.stroke);
        uic.paint.setStrokeWidth(1.0);
        if (accent_highlight) {
            uic.paint.setColor(skia.Color.argb(175, 56, 139, 253));
        } else if (active) {
            uic.paint.setColor(uic.theme.accent_hover);
        } else if (hovered) {
            uic.paint.setColor(skia.Color.rgb(74, 77, 84));
        } else {
            uic.paint.setColor(skia.Color.rgb(52, 54, 60));
        }
        uic.canvas.drawRoundRect(r, radius, radius, uic.paint);

        const fg = if (accent_highlight)
            skia.Color.rgb(147, 197, 253)
        else if (active or hovered)
            uic.theme.text_primary
        else
            uic.theme.text_muted;

        const pad_l: f32 = 7.0;
        const chev_reserve: f32 = if (show_chevron) 22.0 else 7.0;
        const text_clip_r = @max(r.left + pad_l, r.right - chev_reserve);

        {
            const save_c = uic.canvas.save();
            defer uic.canvas.restoreToCount(save_c);
            uic.canvas.clipRect(skia.Rect.ltrb(r.left + 4.0, r.top, text_clip_r, r.bottom), .intersect, false);

            const tw = uic.measureTextCached(uic.font_body, display_text);
            const inner_text_w = @max(0.0, text_clip_r - (r.left + pad_l));
            const tx = if (tw <= inner_text_w)
                r.left + pad_l + (inner_text_w - tw) * 0.5
            else
                r.left + pad_l;
            uic.paint.setStyle(.fill);
            uic.paint.setColor(fg);
            uic.drawTextCached(uic.font_body, display_text, tx, r.top + h * 0.67);
        }

        if (show_chevron) {
            uic.drawIcon(
                .chevron_down,
                skia.Rect.xywh(r.right - 16.5, r.top + (h - 10.0) * 0.5, 10.0, 10.0),
                fg,
            );
        }
    }

    if (clicked) uic.invalidateWindow();
    return clicked;
}

/// Draws the 36pt header conversation selector pill with semantic status dot,
/// grapheme-safe title, and vector `.chevron_down` icon.
fn drawConvSelectorPill(
    uic: *ui.Context,
    raw_id: []const u8,
    title: []const u8,
    dot_color: u32,
    w: f32,
    active: bool,
) bool {
    const h: f32 = 24.0;
    const resolved = uic.resolveIdAndLabel(raw_id);
    const r = uic.nextRect(w, h);
    const clicked = uic.trackInteraction(resolved.wid, r, r);
    const hovered = (uic.hot_id == resolved.wid);
    if (hovered) uic.setCursor(.pointing_hand);

    if (uic.shouldPaint(r)) {
        const radius: f32 = 11.0;
        uic.paint.setStyle(.fill);
        uic.paint.setColor(if (active)
            SURFACE_POPOVER_ROW_SEL
        else if (hovered)
            uic.theme.control_bg
        else
            skia.Color.rgb(32, 34, 37));
        uic.canvas.drawRoundRect(r, radius, radius, uic.paint);

        uic.paint.setStyle(.stroke);
        uic.paint.setStrokeWidth(1.0);
        uic.paint.setColor(if (active)
            skia.Color.argb(175, 56, 139, 253)
        else if (hovered)
            skia.Color.rgb(72, 75, 82)
        else
            BORDER_SUBTLE);
        uic.canvas.drawRoundRect(r, radius, radius, uic.paint);

        // Semantic status dot
        const cy = (r.top + r.bottom) * 0.5;
        uic.paint.setStyle(.fill);
        uic.paint.setColor(dot_color);
        uic.canvas.drawCircle(r.left + 11.0, cy, 3.2, uic.paint);

        // Elided conversation title
        const text_left = r.left + 19.0;
        const text_right = @max(text_left + 8.0, r.right - 18.0);
        const display = ui.elideTextToWidth(uic, uic.font_body, title, text_right - text_left);
        {
            const save_c = uic.canvas.save();
            defer uic.canvas.restoreToCount(save_c);
            uic.canvas.clipRect(skia.Rect.ltrb(text_left, r.top, text_right, r.bottom), .intersect, false);
            uic.paint.setStyle(.fill);
            uic.paint.setColor(if (active or hovered) skia.Color.rgb(242, 244, 248) else uic.theme.text_primary);
            uic.drawTextCached(uic.font_body, display, text_left, r.top + h * 0.67);
        }

        // Vector chevron down
        uic.drawIcon(
            .chevron_down,
            skia.Rect.xywh(r.right - 16.0, r.top + (h - 12.0) * 0.5, 12.0, 12.0),
            if (active or hovered) uic.theme.text_primary else uic.theme.text_muted,
        );
    }

    if (clicked) uic.invalidateWindow();
    return clicked;
}

/// Draws a neutral charcoal icon-prefixed starter action row in the empty state.
fn drawStarterActionRow(
    uic: *ui.Context,
    raw_id: []const u8,
    icon: ui.Icon,
    icon_color: u32,
    title: []const u8,
) bool {
    const h: f32 = 30.0;
    const resolved = uic.resolveIdAndLabel(raw_id);
    const r = uic.nextRect(0, h);
    const clicked = uic.trackInteraction(resolved.wid, r, r);
    const hovered = (uic.hot_id == resolved.wid);
    if (hovered) uic.setCursor(.pointing_hand);

    if (uic.shouldPaint(r)) {
        uic.paint.setStyle(.fill);
        uic.paint.setColor(if (hovered) uic.theme.control_bg else SURFACE_COMPOSER);
        uic.canvas.drawRoundRect(r, 7.0, 7.0, uic.paint);

        uic.paint.setStyle(.stroke);
        uic.paint.setStrokeWidth(1.0);
        uic.paint.setColor(if (hovered) skia.Color.rgb(74, 77, 84) else BORDER_SUBTLE);
        uic.canvas.drawRoundRect(r, 7.0, 7.0, uic.paint);

        uic.drawIcon(icon, skia.Rect.xywh(r.left + 9.0, r.top + 7.5, 15.0, 15.0), icon_color);

        const text_left = r.left + 30.0;
        const text_right = @max(text_left + 12.0, r.right - 22.0);
        const clipped_title = ui.elideTextToWidth(uic, uic.font_body, title, text_right - text_left);
        {
            const save_c = uic.canvas.save();
            defer uic.canvas.restoreToCount(save_c);
            uic.canvas.clipRect(skia.Rect.ltrb(text_left, r.top, text_right, r.bottom), .intersect, false);
            uic.paint.setStyle(.fill);
            uic.paint.setColor(if (hovered) skia.Color.rgb(242, 244, 248) else uic.theme.text_primary);
            uic.drawTextCached(uic.font_body, clipped_title, text_left, r.top + 19.5);
        }

        uic.drawIcon(
            .chevron_right,
            skia.Rect.xywh(r.right - 18.0, r.top + 9.0, 12.0, 12.0),
            if (hovered) uic.theme.text_primary else uic.theme.text_muted,
        );
    }

    if (clicked) uic.invalidateWindow();
    return clicked;
}

/// Draws a two-column `/` slash command menu row with fixed command alignment and clean description elision.
fn drawSlashCommandRow(
    uic: *ui.Context,
    raw_id: []const u8,
    cmd: []const u8,
    args_hint: []const u8,
    description: []const u8,
    selected: bool,
    show_args: bool,
) bool {
    const h: f32 = 25.0;
    const resolved = uic.resolveIdAndLabel(raw_id);
    const r = uic.nextRect(0, h);
    const clicked = uic.trackInteraction(resolved.wid, r, r);
    const hovered = (uic.hot_id == resolved.wid);
    if (hovered) uic.setCursor(.pointing_hand);

    if (uic.shouldPaint(r)) {
        if (selected or hovered) {
            uic.paint.setStyle(.fill);
            uic.paint.setColor(if (selected) skia.Color.rgb(49, 52, 59) else skia.Color.rgb(40, 43, 48));
            uic.canvas.drawRoundRect(r, 5.0, 5.0, uic.paint);
            if (selected) {
                uic.paint.setStyle(.stroke);
                uic.paint.setStrokeWidth(1.0);
                uic.paint.setColor(uic.theme.accent);
                uic.canvas.drawRoundRect(skia.Rect.ltrb(r.left + 0.5, r.top + 0.5, r.right - 0.5, r.bottom - 0.5), 5.0, 5.0, uic.paint);
            }
        }

        const badge_r = skia.Rect.xywh(r.left + 6.0, r.top + (h - 15.0) * 0.5, 16.0, 15.0);
        uic.paint.setStyle(.fill);
        uic.paint.setColor(skia.Color.argb(34, 56, 139, 253));
        uic.canvas.drawRoundRect(badge_r, 3.5, 3.5, uic.paint);
        const slash_w = uic.measureTextCached(uic.font_mono, "/");
        uic.paint.setColor(uic.theme.accent_hover);
        uic.drawTextCached(uic.font_mono, "/", badge_r.left + (16.0 - slash_w) * 0.5, r.top + 16.0);

        const cmd_x = badge_r.right + 6.0;
        const baseline_y = r.top + 16.5;
        uic.paint.setColor(if (selected) skia.Color.rgb(240, 243, 248) else uic.theme.text_primary);
        uic.drawTextCached(uic.font_mono, cmd, cmd_x, baseline_y);
        var cmd_end = cmd_x + uic.measureTextCached(uic.font_mono, cmd);

        if (show_args and args_hint.len > 0) {
            const args_x = cmd_end + 5.0;
            uic.paint.setColor(uic.theme.text_muted);
            uic.drawTextCached(uic.font_mono, args_hint, args_x, baseline_y);
            cmd_end = args_x + uic.measureTextCached(uic.font_mono, args_hint);
        }

        const desc_x = @max(cmd_end + 10.0, r.left + 102.0);
        const avail_desc_w = r.right - 8.0 - desc_x;
        if (avail_desc_w >= 48.0 and description.len > 0) {
            const clipped_desc = ui.elideTextToWidth(uic, uic.font_body, description, avail_desc_w);
            const save_c = uic.canvas.save();
            defer uic.canvas.restoreToCount(save_c);
            uic.canvas.clipRect(skia.Rect.ltrb(desc_x, r.top, r.right - 6.0, r.bottom), .intersect, false);
            uic.paint.setColor(if (selected) skia.Color.rgb(185, 190, 198) else uic.theme.text_muted);
            uic.drawTextCached(uic.font_body, clipped_desc, desc_x, baseline_y);
        }
    }

    if (clicked) uic.invalidateWindow();
    return clicked;
}

/// Draws a crisp vector pencil icon inside `r` for user-prompt edit affordances.
fn drawPencilIcon(uic: *ui.Context, r: skia.c.sk_rect_t, color: u32) void {
    const cx = (r.left + r.right) * 0.5;
    const cy = (r.top + r.bottom) * 0.5;
    uic.paint.setStyle(.stroke);
    uic.paint.setStrokeWidth(1.3);
    uic.paint.setStrokeCap(.round);
    uic.paint.setStrokeJoin(.round);
    uic.paint.setColor(color);
    defer {
        uic.paint.setStrokeCap(.butt);
        uic.paint.setStrokeJoin(.miter);
    }
    // Pencil diagonal shaft + nib triangle
    uic.canvas.drawLine(cx - 4.2, cy + 4.2, cx + 2.6, cy - 2.6, uic.paint);
    uic.canvas.drawLine(cx + 2.6, cy - 2.6, cx + 4.4, cy - 0.8, uic.paint);
    uic.canvas.drawLine(cx + 4.4, cy - 0.8, cx - 2.4, cy + 6.0 - 1.8, uic.paint);
    uic.canvas.drawLine(cx - 4.5, cy + 4.5, cx - 2.4, cy + 4.2, uic.paint);
    uic.canvas.drawLine(cx + 1.4, cy - 1.4, cx + 3.2, cy + 0.4, uic.paint);
}

/// Renders an interactive `ask_question` card inside the Agent Panel conversation stream,
/// supporting single-select radio options, multi-select checkboxes, custom write-in input,
/// and Submit / Skip actions over `/HandleCascadeUserInteraction`.
fn drawPendingQuestionCard(
    uic: *ui.Context,
    session: *agy_client.AgySession,
    entry_idx: usize,
) PendingAgentAction {
    const q_slice = session.pending_question.questionSliceMut();
    if (q_slice.len == 0) return .none;

    var card_scope = uic.scopedId(entry_idx);
    defer card_scope.end();

    const card_w = @max(180.0, uic.availableWidth());
    const pad_x: f32 = 12.0;
    const pad_y: f32 = 10.0;
    const gap_y: f32 = 6.0;
    const inner_w = @max(120.0, card_w - pad_x * 2.0);
    const opt_text_w = @max(80.0, inner_w - 34.0);
    const title_line_h: f32 = 18.0;

    const WrappedQuestionLayout = struct {
        title_lines: []const []const u8,
        title_h: f32,
        opt_labels: [8][]const u8 = @splat(""),
        opt_recommended: [8]bool = @splat(false),
    };

    var layouts: [6]WrappedQuestionLayout = undefined;
    var total_h: f32 = pad_y * 2.0 + 20.0;
    var item_count: usize = 1;

    for (q_slice, 0..) |*q, q_i| {
        const t_lines = uic.wrapText(uic.font_body, q.question(), inner_w - 4.0);
        const sub_h: f32 = if (q.is_multi_select) 15.0 else 2.0;
        const t_h = @as(f32, @floatFromInt(@max(t_lines.len, 1))) * title_line_h + sub_h;

        layouts[q_i] = .{
            .title_lines = t_lines,
            .title_h = t_h,
        };
        if (q_i > 0) {
            total_h += 6.0;
            item_count += 1;
        }
        total_h += t_h;
        item_count += 1;

        for (q.optionSlice(), 0..) |*opt, o_i| {
            const parsed = ui.parseRecommendedOptionLabel(opt.text());
            const o_h = ui.measureSelectableOptionCardHeight(uic, parsed.label, parsed.is_recommended, opt_text_w);
            layouts[q_i].opt_labels[o_i] = parsed.label;
            layouts[q_i].opt_recommended[o_i] = parsed.is_recommended;
            total_h += o_h;
            item_count += 1;
        }

        total_h += 26.0;
        item_count += 1;
    }

    total_h += 26.0;
    item_count += 1;
    if (item_count > 1) {
        total_h += @as(f32, @floatFromInt(item_count - 1)) * gap_y;
    }

    var card = uic.box(.{
        .direction = .column,
        .h = .pixels(total_h),
        .padding = ui.Padding.xy(pad_x, pad_y),
        .gap = gap_y,
        .bg_color = uic.theme.bg_card,
        .border_color = skia.Color.argb(150, 56, 139, 253),
        .border_width = 1.0,
        .corner_radius = 10.0,
    });
    defer card.end();

    // Header Row with vector `.agent` icon
    {
        const hdr_r = uic.nextRect(0, 20.0);
        if (uic.shouldPaint(hdr_r)) {
            uic.drawIcon(.agent, skia.Rect.xywh(hdr_r.left, hdr_r.top + 2.5, 15.0, 15.0), uic.theme.accent_hover);
            uic.paint.setStyle(.fill);
            uic.paint.setColor(uic.theme.text_primary);
            const hdr_title = if (q_slice.len > 1)
                uic.fmt("Agent Questions ({d})", .{q_slice.len})
            else
                "Agent Question";
            uic.drawTextCached(uic.font_body, hdr_title, hdr_r.left + 20.0, hdr_r.top + 14.5);
        }
    }

    var submit_requested = false;
    var skip_requested = false;

    for (q_slice, 0..) |*q, q_i| {
        var q_scope = uic.scopedId(q_i);
        defer q_scope.end();

        if (q_i > 0) {
            const div_r = uic.nextRect(0, 6.0);
            if (uic.shouldPaint(div_r)) {
                const y = @floor((div_r.top + div_r.bottom) * 0.5);
                uic.paint.setStyle(.fill);
                uic.paint.setColor(BORDER_SUBTLE);
                uic.canvas.drawRect(skia.Rect.xywh(div_r.left, y, div_r.right - div_r.left, 1.0), uic.paint);
            }
        }

        const q_lay = layouts[q_i];
        const title_r = uic.nextRect(0, q_lay.title_h);
        if (uic.shouldPaint(title_r)) {
            uic.paint.setStyle(.fill);
            uic.paint.setColor(uic.theme.text_primary);
            for (q_lay.title_lines, 0..) |line_str, l_idx| {
                const ly = title_r.top + 14.5 + @as(f32, @floatFromInt(l_idx)) * title_line_h;
                uic.drawTextCached(uic.font_body, line_str, title_r.left + 2.0, ly);
            }
            if (q.is_multi_select) {
                const sub_y = title_r.top + 13.5 + @as(f32, @floatFromInt(q_lay.title_lines.len)) * title_line_h;
                uic.paint.setColor(uic.theme.text_muted);
                uic.drawTextCached(uic.font_body, "Select all options that apply", title_r.left + 2.0, sub_y);
            }
        }

        for (q.optionSlice(), 0..) |_, o_i| {
            const selected = q.isOptionSelected(o_i) and (!q.use_write_in or q.is_multi_select);
            if (uic.selectableOptionCard(
                uic.fmt("##agy_q_opt_{d}", .{o_i}),
                q_lay.opt_labels[o_i],
                q_lay.opt_recommended[o_i],
                selected,
                q.is_multi_select,
                opt_text_w,
            )) {
                q.selectOption(o_i);
            }
        }

        // Write-In ("Other...") Input Row (26pt)
        {
            var wi_row = uic.row(.{
                .h = .pixels(26.0),
                .gap = 4,
            });
            defer wi_row.end();

            const tog_r = uic.nextRect(22.0, 26.0);
            const tog_wid = uic.resolveIdAndLabel("##agy_q_wi_tog").wid;
            const tog_clicked = uic.trackInteraction(tog_wid, tog_r, tog_r);
            if (uic.hot_id == tog_wid) uic.setCursor(.pointing_hand);

            const tf_wid = uic.resolveIdAndLabel("##agy_q_wi_input").wid;
            if (tog_clicked) {
                q.toggleWriteIn();
                if (q.use_write_in) uic.focused_id = tf_wid;
                uic.invalidateWindow();
            }

            const wi_selected = q.use_write_in or (q.write_in.trim(" \t\r\n").len > 0);
            if (uic.shouldPaint(tog_r)) {
                const ind_cx = tog_r.left + 12.0;
                const ind_cy = tog_r.top + 13.0;
                if (q.is_multi_select) {
                    const box_r = skia.Rect.xywh(ind_cx - 6.0, ind_cy - 6.0, 12.0, 12.0);
                    if (wi_selected) {
                        uic.paint.setStyle(.fill);
                        uic.paint.setColor(uic.theme.accent);
                        uic.canvas.drawRoundRect(box_r, 3.0, 3.0, uic.paint);
                        uic.drawIcon(.check, box_r, skia.Color.white);
                    } else {
                        uic.paint.setStyle(.stroke);
                        uic.paint.setStrokeWidth(1.2);
                        uic.paint.setColor(uic.theme.text_muted);
                        uic.canvas.drawRoundRect(box_r, 3.0, 3.0, uic.paint);
                    }
                } else {
                    uic.paint.setStyle(.stroke);
                    uic.paint.setStrokeWidth(1.3);
                    uic.paint.setColor(if (wi_selected) uic.theme.accent_hover else uic.theme.text_muted);
                    uic.canvas.drawCircle(ind_cx, ind_cy, 5.5, uic.paint);
                    if (wi_selected) {
                        uic.paint.setStyle(.fill);
                        uic.paint.setColor(uic.theme.accent_hover);
                        uic.canvas.drawCircle(ind_cx, ind_cy, 2.8, uic.paint);
                    }
                }
            }

            const tf_w = @max(80.0, inner_w - 28.0);
            const tf_res = uic.textFieldInline(
                "##agy_q_wi_input",
                &q.write_in,
                "Other (type custom answer)...",
                .{
                    .w = .pixels(tf_w),
                    .h = 26.0,
                    .use_body_font = true,
                    .pad_x = 8.0,
                },
            );
            if (tf_res.changed and q.write_in.trim(" \t\r\n").len > 0) {
                q.use_write_in = true;
                if (!q.is_multi_select) q.selected_mask = 0;
                q.skipped = false;
            }
            if (tf_res.submitted and session.pending_question.hasAnySelection()) {
                submit_requested = true;
            }
        }
    }

    // Footer Row (`Skip` and `Submit` buttons)
    {
        var footer = uic.row(.{
            .h = .pixels(26.0),
            .gap = 6,
        });
        defer footer.end();

        const can_submit = session.pending_question.hasAnySelection();
        if (uic.availableWidth() > 144.0) {
            uic.fillSpacer(138.0);
        }

        if (uic.chip("Skip##agy_q_skip", .{
            .w = 56.0,
            .h = 24.0,
            .bordered = true,
        })) {
            skip_requested = true;
        }

        if (uic.chip("Submit##agy_q_submit", .{
            .w = 72.0,
            .h = 24.0,
            .active = can_submit,
            .bordered = true,
        })) {
            if (can_submit) {
                submit_requested = true;
            }
        }
    }

    if (submit_requested) return .{ .submit_question = false };
    if (skip_requested) return .{ .submit_question = true };
    return .none;
}

/// Renders a collapsible thinking block dropdown.
fn drawThinkingDropdown(
    uic: *ui.Context,
    state: *EditorState,
    session: *agy_client.AgySession,
    agent_slot_opt: ?usize,
    salt_prefix: []const u8,
    entry_idx: usize,
    total_entries: usize,
    thinking_text: []const u8,
    duration_label: []const u8,
) void {
    const is_active_streaming = (session.is_running_turn and entry_idx + 1 == total_entries);
    const toggle_slot: ?*u8 = if (entry_idx < session.thinking_toggle.len) &session.thinking_toggle[entry_idx] else null;
    const res = uic.thinkingDisclosureEx(
        salt_prefix,
        entry_idx,
        duration_label,
        thinking_text,
        is_active_streaming,
        .{
            .toggle_slot = toggle_slot,
            .id_salt = uic.fmt("{s}_think_md_{d}", .{ salt_prefix, entry_idx }),
        },
    );
    if (res.right_clicked) {
        state.context_menu_index = entry_idx;
        state.context_menu_agent_slot = if (agent_slot_opt) |s| @intCast(s) else null;
        state.openContextMenu(.agent_message, state.activePaneIndex(), state.activeFileIndex(), false);
    }
    if (res.clicked_link) |link_url| {
        _ = state.openLinkOrFileUrl(link_url);
    }
}

/// Renders a collapsible shell command (`run_command`) dropdown.
fn drawShellCommandDropdown(
    uic: *ui.Context,
    state: *EditorState,
    session: *agy_client.AgySession,
    agent_slot_opt: ?usize,
    entry_idx: usize,
    cmd_line: []const u8,
    summary: []const u8,
    output: []const u8,
    exit_code: i16,
) void {
    const toggle_slot: ?*u8 = if (entry_idx < session.thinking_toggle.len) &session.thinking_toggle[entry_idx] else null;
    const res = uic.commandExecutionCardEx(
        "agy_sh",
        entry_idx,
        cmd_line,
        output,
        ui.CommandCardStatus.fromExitCode(exit_code),
        .{
            .summary = summary,
            .toggle_slot = toggle_slot,
        },
    );
    if (res.right_clicked) {
        state.context_menu_index = entry_idx;
        state.context_menu_agent_slot = if (agent_slot_opt) |s| @intCast(s) else null;
        state.openContextMenu(.agent_message, state.activePaneIndex(), state.activeFileIndex(), false);
    }
}

fn mapToolKindToStepCategory(kind: agy_client.ToolDisplayKind) ui.StepCategory {
    return switch (kind) {
        .read => .read,
        .edit => .edit,
        .write => .write,
        .search => .search,
        .command => .command,
        .subagent => .subagent,
        .web => .web,
        .generic => .generic,
    };
}

/// Renders a categorized `.tool_call` step row with semantic icon, verb, detail, secondary summary,
/// clickable file/line opening, and optional `"Diff"` pill for edited/written files.
fn drawToolStepRow(
    uic: *ui.Context,
    state: *EditorState,
    session: *const agy_client.AgySession,
    agent_slot_opt: ?usize,
    entry: agy_client.ChatEntry,
    entry_idx: usize,
) void {
    var rel_buf: [256]u8 = undefined;
    const info = session.classifyToolEntry(entry, &rel_buf);
    const cat = mapToolKindToStepCategory(info.kind);

    const res = uic.inlineStepRowRich(
        uic.fmt("##agy_step_{d}", .{entry_idx}),
        .{
            .category = cat,
            .verb = info.verb,
            .detail = info.primary,
            .secondary_detail = info.secondary,
            .action_label = if (info.diff_path.len > 0) "Diff" else "",
            .clickable = (info.open_target.len > 0),
        },
    );

    if (res.action_clicked and info.diff_path.len > 0) {
        state.openGitDiffForFile(info.diff_path, "", false, true);
    } else if (res.clicked and info.open_target.len > 0) {
        _ = state.openLinkOrFileUrl(info.open_target);
    } else if (res.right_clicked) {
        state.context_menu_index = entry_idx;
        state.context_menu_agent_slot = if (agent_slot_opt) |s| @intCast(s) else null;
        state.openContextMenu(.agent_message, state.activePaneIndex(), state.activeFileIndex(), false);
    }
}

/// Renders an elevated charcoal user prompt bubble with hover `Copy` / `Edit` icon affordances
/// inside the bubble bounds (without consuming any extra `nextRect` calls).
fn drawUserPromptBubble(
    uic: *ui.Context,
    state: *EditorState,
    prompt: *platform.InlineString(8192),
    prompt_wid: ui.WidgetId,
    salt_prefix: []const u8,
    entry_idx: usize,
    text: []const u8,
) void {
    const top_c = &uic.stack[uic.stack_len - 1];
    const exp_top = top_c.cursor_y + (if (top_c.item_count > 0) top_c.gap else 0.0);
    const exp_left = top_c.content_bounds.left;
    const exp_right = top_c.content_bounds.right;

    const md_res = uic.markdownBubble(text, .{
        .bg_color = SURFACE_USER_BUBBLE,
        .border_color = BORDER_USER_BUBBLE,
        .border_width = 1.0,
        .corner_radius = 10.0,
        .id_salt = uic.fmt("{s}_usr_{d}", .{ salt_prefix, entry_idx }),
        .base_dir = state.workspaceRoot(),
    });

    const bubble_r = skia.Rect.ltrb(exp_left, exp_top, exp_right, top_c.cursor_y);
    const bubble_w = bubble_r.right - bubble_r.left;
    const bubble_h = bubble_r.bottom - bubble_r.top;
    var over_affordance = false;

    if (uic.isRectInViewport(bubble_r) and bubble_w >= 100.0 and bubble_h >= 24.0) {
        const btn_sz: f32 = 20.0;
        const copy_r = skia.Rect.xywh(bubble_r.right - btn_sz - 6.0, bubble_r.top + 5.0, btn_sz, btn_sz);
        const edit_r = skia.Rect.xywh(copy_r.left - btn_sz - 3.0, bubble_r.top + 5.0, btn_sz, btn_sz);
        const pill_bg_r = skia.Rect.ltrb(edit_r.left - 3.0, edit_r.top - 2.0, copy_r.right + 3.0, copy_r.bottom + 2.0);

        const copy_key = uic.fmt("{s}_usr_copy_{d}", .{ salt_prefix, entry_idx });
        const copy_wid = uic.resolveIdAndLabel(uic.fmt("##usr_copy_{d}", .{entry_idx})).wid;
        const edit_wid = uic.resolveIdAndLabel(uic.fmt("##usr_edit_{d}", .{entry_idx})).wid;

        const copy_act = uic.pollCopyFeedback(copy_key, copy_wid, copy_r, bubble_r);
        const edit_clicked = uic.trackInteraction(edit_wid, edit_r, bubble_r);
        const edit_hov = (uic.hot_id == edit_wid);
        const bub_hov = uic.isHovered(bubble_r);

        if (uic.pass == .input and uic.platform_ctx != null) {
            const prev_hov = uic.useState(bool, uic.fmt("{s}_usr_hov_{d}", .{ salt_prefix, entry_idx }), false);
            if (prev_hov.* != bub_hov) {
                prev_hov.* = bub_hov;
                uic.markDirty(bubble_r);
            }
        }
        if (copy_act.hovered or edit_hov) {
            uic.setCursor(.pointing_hand);
            over_affordance = true;
        }
        if (copy_act.clicked) {
            if (uic.platform_ctx) |pctx| {
                _ = pctx.setClipboardText(text);
            }
            state.setStatusNotice("Copied prompt to clipboard");
            uic.invalidateWindow();
        } else if (edit_clicked) {
            setPromptTextAndMoveCursorToEnd(uic, prompt, text);
            uic.focused_id = prompt_wid;
            state.setStatusNotice("Loaded prompt into composer");
            uic.invalidateWindow();
        }

        const show_affordances = bub_hov or copy_act.hovered or edit_hov or copy_act.show_copied;
        if (show_affordances and uic.shouldPaint(bubble_r)) {
            uic.paint.setStyle(.fill);
            uic.paint.setColor(skia.Color.argb(236, 34, 36, 40));
            uic.canvas.drawRoundRect(pill_bg_r, 5.0, 5.0, uic.paint);
            uic.paint.setStyle(.stroke);
            uic.paint.setStrokeWidth(1.0);
            uic.paint.setColor(BORDER_ELEVATED);
            uic.canvas.drawRoundRect(pill_bg_r, 5.0, 5.0, uic.paint);

            if (edit_hov) {
                uic.paint.setStyle(.fill);
                uic.paint.setColor(uic.theme.control_hover);
                uic.canvas.drawRoundRect(edit_r, 4.0, 4.0, uic.paint);
            }
            drawPencilIcon(
                uic,
                edit_r,
                if (edit_hov) uic.theme.text_primary else uic.theme.text_muted,
            );

            if (copy_act.show_copied) {
                uic.paint.setStyle(.fill);
                uic.paint.setColor(skia.Color.withAlpha(uic.theme.success, 48));
                uic.canvas.drawRoundRect(copy_r, 4.0, 4.0, uic.paint);
                uic.drawIcon(.check, skia.Rect.ltrb(copy_r.left + 3.0, copy_r.top + 3.0, copy_r.right - 3.0, copy_r.bottom - 3.0), uic.theme.success);
            } else {
                if (copy_act.hovered) {
                    uic.paint.setStyle(.fill);
                    uic.paint.setColor(uic.theme.control_hover);
                    uic.canvas.drawRoundRect(copy_r, 4.0, 4.0, uic.paint);
                }
                uic.drawIcon(
                    .copy,
                    skia.Rect.ltrb(copy_r.left + 3.0, copy_r.top + 3.0, copy_r.right - 3.0, copy_r.bottom - 3.0),
                    if (copy_act.hovered) uic.theme.text_primary else uic.theme.text_muted,
                );
            }
        }
    }

    if (!over_affordance) {
        if (md_res.clicked_link) |link_url| {
            _ = state.openLinkOrFileUrl(link_url);
        }
    }
}

fn computeEntrySignature(
    session: *const agy_client.AgySession,
    entry: agy_client.ChatEntry,
    entry_idx: usize,
    total_entries: usize,
) u64 {
    const text = session.entryText(entry);
    const aux = session.entryAuxText(entry);
    const detail = session.entryDetailText(entry);
    const is_active_streaming = (session.is_running_turn and entry_idx + 1 == total_entries);
    const expanded: u8 = switch (entry.kind) {
        .thinking => @intFromBool(session.isThinkingExpanded(entry_idx, is_active_streaming)),
        .shell_command => @intFromBool(session.isThinkingExpanded(entry_idx, false)),
        else => 0,
    };

    var h = std.hash.Wyhash.init(0x9E37_79B9_7F4A_7C15);
    h.update(std.mem.asBytes(&entry.kind));
    h.update(std.mem.asBytes(&entry.exit_code));
    h.update(std.mem.asBytes(&expanded));
    const t_len = text.len;
    const a_len = aux.len;
    const d_len = detail.len;
    h.update(std.mem.asBytes(&t_len));
    h.update(std.mem.asBytes(&a_len));
    h.update(std.mem.asBytes(&d_len));
    if (text.len <= 128) {
        h.update(text);
    } else {
        h.update(text[0..64]);
        h.update(text[text.len - 64 ..]);
    }
    if (aux.len > 0) h.update(aux[0..@min(aux.len, 64)]);
    if (detail.len > 0) h.update(detail[detail.len -| 64 ..]);
    const res = h.final();
    return if (res == 0) 1 else res;
}

/// Renders a 2-line past conversation card in neutral charcoal with crisp vector indicators.
fn drawConversationSummaryRowEx(
    uic: *ui.Context,
    raw_id: []const u8,
    conv: *const agy_client.ConversationSummary,
    is_active_conv: bool,
    is_kbd_selected: bool,
) bool {
    const resolved = uic.resolveIdAndLabel(raw_id);
    const r = uic.nextRect(0, 42.0);
    const clicked = uic.trackInteraction(resolved.wid, r, r);
    const hovered = (uic.hot_id == resolved.wid);
    if (hovered) uic.setCursor(.pointing_hand);

    if (uic.shouldPaint(r)) {
        uic.paint.setStyle(.fill);
        uic.paint.setColor(if (is_active_conv or is_kbd_selected)
            SURFACE_POPOVER_ROW_SEL
        else if (hovered)
            uic.theme.control_bg
        else
            SURFACE_COMPOSER);
        uic.canvas.drawRoundRect(r, 7.0, 7.0, uic.paint);

        uic.paint.setStyle(.stroke);
        uic.paint.setStrokeWidth(1.0);
        uic.paint.setColor(if (is_active_conv or is_kbd_selected)
            skia.Color.argb(175, 56, 139, 253)
        else if (hovered)
            skia.Color.rgb(74, 77, 84)
        else
            BORDER_SUBTLE);
        uic.canvas.drawRoundRect(r, 7.0, 7.0, uic.paint);

        const save_cnt = uic.canvas.save();
        defer uic.canvas.restoreToCount(save_cnt);
        uic.canvas.clipRect(skia.Rect.ltrb(r.left + 8.0, r.top, r.right - 8.0, r.bottom), .intersect, false);

        const text_x = r.left + 24.0;
        if (conv.is_running) {
            uic.paint.setStyle(.fill);
            uic.paint.setColor(uic.theme.success);
            uic.canvas.drawCircle(r.left + 13.0, r.top + 14.0, 3.5, uic.paint);
        } else if (is_active_conv) {
            uic.drawIcon(.check, skia.Rect.xywh(r.left + 6.5, r.top + 6.5, 13.0, 13.0), uic.theme.accent_hover);
        } else {
            uic.drawIcon(
                .chevron_right,
                skia.Rect.xywh(r.left + 6.5, r.top + 6.5, 13.0, 13.0),
                if (conv.matches_cwd) uic.theme.accent_hover else uic.theme.text_muted,
            );
        }

        // Primary title line (elided safely to fit)
        const avail_w = @max(40.0, (r.right - 8.0) - text_x);
        const title_disp = ui.elideTextToWidth(uic, uic.font_body, conv.title(), avail_w);
        uic.paint.setStyle(.fill);
        uic.paint.setColor(if (is_active_conv or is_kbd_selected or hovered) skia.Color.rgb(242, 244, 248) else uic.theme.text_primary);
        uic.drawTextCached(uic.font_body, title_disp, text_x, r.top + 17.5);

        // Secondary metadata line (`workspace · N steps · MM-DD`)
        const ws_name = conv.workspaceBasename();
        const date_str = conv.shortDate();
        const meta_line = if (date_str.len > 0)
            uic.fmt("{s} · {d} steps · {s}", .{ ws_name, conv.step_count, date_str })
        else
            uic.fmt("{s} · {d} steps", .{ ws_name, conv.step_count });

        uic.paint.setColor(if (conv.matches_cwd) skia.Color.rgb(166, 172, 182) else uic.theme.text_muted);
        uic.drawTextCached(uic.font_mono, meta_line, text_x, r.top + 34.0);
    }

    if (clicked) uic.invalidateWindow();
    return clicked;
}

fn drawConversationSummaryRow(
    uic: *ui.Context,
    raw_id: []const u8,
    conv: *const agy_client.ConversationSummary,
    is_active_conv: bool,
) bool {
    return drawConversationSummaryRowEx(uic, raw_id, conv, is_active_conv, false);
}

/// Renders attached image thumbnails for a `.user_prompt` chat entry.
fn drawUserPromptAttachments(
    uic: *ui.Context,
    state: *EditorState,
    entry_idx: usize,
    media_paths: []const u8,
) void {
    var items: [agy_client.MaxPendingAttachments]ui.AttachmentDisplayItem = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, media_paths, '\n');
    while (it.next()) |raw_p| {
        const p = std.mem.trim(u8, raw_p, " \t\r");
        if (p.len > 0 and count < items.len) {
            items[count] = .{ .path = p };
            count += 1;
        }
    }
    if (count == 0) return;

    var scope = uic.scopedId(entry_idx);
    defer scope.end();

    if (uic.attachmentGallery("usr", items[0..count], .{
        .removable = false,
        .align_right = true,
        .row_height = 88.0,
    })) |i| {
        _ = state.openLinkOrFileUrl(items[i].path);
    }
}

/// Renders the horizontal strip of pending pasted image attachments inside the composer box.
fn drawPendingAttachmentsStrip(
    uic: *ui.Context,
    state: *EditorState,
    session: *agy_client.AgySession,
    att_count: usize,
    deferred_remove: *?usize,
) void {
    const atts = session.pendingAttachments();
    const count = @min(@min(att_count, atts.len), agy_client.MaxPendingAttachments);
    if (count == 0) {
        _ = uic.nextRect(0, 46.0);
        return;
    }

    var items: [agy_client.MaxPendingAttachments]ui.AttachmentDisplayItem = undefined;
    for (atts[0..count], 0..) |*att, idx| {
        items[idx] = .{
            .path = att.path(),
            .name = att.name(),
            .width = att.width,
            .height = att.height,
        };
    }

    var clicked_idx: ?usize = null;
    var removed_idx: ?usize = null;
    _ = uic.attachmentGallery("agy_att", items[0..count], .{
        .removable = true,
        .row_height = 46.0,
        .clicked_idx_out = &clicked_idx,
        .removed_idx_out = &removed_idx,
    });
    if (removed_idx) |rm_idx| {
        deferred_remove.* = rm_idx;
    } else if (clicked_idx) |open_idx| {
        _ = state.openLinkOrFileUrl(items[open_idx].path);
    }
}

/// Draws a live streaming status row with accent indicator, active tool / `"Thinking..."`,
/// and live compact token badge when tokens are available and width permits.
fn drawStreamingStatusRow(
    uic: *ui.Context,
    session: *const agy_client.AgySession,
    panel_w: f32,
) void {
    const status_r = uic.nextRect(0, 24.0);
    if (!uic.shouldPaint(status_r)) return;

    var tok_buf: [24]u8 = undefined;
    const tok_str = agy_client.formatCompactTokens(session.usage.total_tokens, &tok_buf);
    const show_tok = (tok_str.len > 0 and panel_w >= 285.0);
    const tok_w: f32 = if (show_tok) uic.measureTextCached(uic.font_mono, tok_str) + 12.0 else 0.0;

    // Accent status dot with soft outer halo
    const cx = status_r.left + 10.0;
    const cy = (status_r.top + status_r.bottom) * 0.5;
    uic.paint.setStyle(.fill);
    uic.paint.setColor(skia.Color.argb(55, 56, 139, 253));
    uic.canvas.drawCircle(cx, cy, 5.5, uic.paint);
    uic.paint.setColor(uic.theme.accent_hover);
    uic.canvas.drawCircle(cx, cy, 3.0, uic.paint);

    const active_tool = session.activeToolText();
    const raw_msg = if (active_tool.len > 0)
        uic.fmt("{s}...", .{active_tool})
    else
        "Thinking...";
    const text_left = status_r.left + 21.0;
    const text_right = if (show_tok) @max(text_left + 20.0, status_r.right - tok_w - 8.0) else status_r.right - 4.0;
    const clipped = ui.elideTextToWidth(uic, uic.font_body, raw_msg, text_right - text_left);

    uic.paint.setColor(uic.theme.text_muted);
    uic.drawTextCached(uic.font_body, clipped, text_left, status_r.top + 16.0);

    if (show_tok) {
        const pill_r = skia.Rect.xywh(status_r.right - tok_w - 2.0, status_r.top + 3.0, tok_w, 18.0);
        uic.paint.setStyle(.fill);
        uic.paint.setColor(SURFACE_COMPOSER);
        uic.canvas.drawRoundRect(pill_r, 9.0, 9.0, uic.paint);
        uic.paint.setStyle(.stroke);
        uic.paint.setStrokeWidth(1.0);
        uic.paint.setColor(BORDER_SUBTLE);
        uic.canvas.drawRoundRect(pill_r, 9.0, 9.0, uic.paint);

        uic.paint.setStyle(.fill);
        uic.paint.setColor(uic.theme.text_muted);
        uic.drawTextCached(uic.font_mono, tok_str, pill_r.left + 6.0, pill_r.top + 13.0);
    }
}

/// Refreshes conversation history from Antigravity Hub while preserving locally seeded
/// offline demo conversations (whose IDs start with `"demo-conv-"`).
fn refreshConversationsPreserveDemo(state: *EditorState, session: *agy_client.AgySession) void {
    state.syncAgyHubState();
    const convs = session.availableConversations();
    const is_demo_seeded = std.mem.startsWith(u8, session.conversationId(), "demo-conv-") or
        (convs.len > 0 and std.mem.startsWith(u8, convs[0].id(), "demo-conv-"));
    if (!is_demo_seeded and (session.ls_port != 0 or !session.conversations_fetched or session.conversation_count == 0)) {
        session.refreshConversations();
        state.syncAgyHubState();
    }
}

pub fn build(state: *EditorState, panel_h: f32) void {
    const uic = &state.ui_ctx;
    var scope = uic.scopedState("agy_agent_panel");
    defer scope.end();

    const panel_w = std.math.clamp(state.doc.agent_panel_width, 260.0, 560.0);
    buildSession(state, &state.agy, &state.agy_prompt, null, null, panel_w, panel_h);
}

/// Renders an interactive `*agent-N*` buffer inside a split pane (`pane_idx`), backed by
/// `state.agent_sessions[agent_slot]` and `state.agent_prompts[agent_slot]`, sharing the same
/// underlying `agy` process hub as `state.agy`.
pub fn buildBuffer(state: *EditorState, pane_idx: usize, agent_slot: usize, panel_h: f32) void {
    const uic = &state.ui_ctx;
    const clamped_slot = state.ensureAgentSlot(agent_slot);
    var scope = uic.scopedState("agy_agent_buf");
    defer scope.end();
    var inst_scope = uic.scopedState(uic.fmt("pane_{d}_slot_{d}", .{ pane_idx, clamped_slot }));
    defer inst_scope.end();

    const panel_w = @max(220.0, uic.availableWidth());
    buildSession(
        state,
        &state.agent_sessions[clamped_slot],
        &state.agent_prompts[clamped_slot],
        pane_idx,
        clamped_slot,
        panel_w,
        panel_h,
    );
}

fn buildSession(
    state: *EditorState,
    session: *agy_client.AgySession,
    prompt: *platform.InlineString(8192),
    pane_idx_opt: ?usize,
    agent_slot_opt: ?usize,
    panel_w: f32,
    panel_h: f32,
) void {
    const uic = &state.ui_ctx;

    const prompt_wid = uic.resolveIdAndLabel("##agy_prompt_input").wid;
    const conv_search_wid = uic.resolveIdAndLabel("##conv_picker_search").wid;
    if (pane_idx_opt) |p_idx| {
        if (uic.focused_id == EditorState.editorWidgetIdForPane(p_idx)) {
            uic.focused_id = prompt_wid;
        }
        if (uic.pass == .input and uic.focused_id == prompt_wid) {
            state.setActivePaneSlot(p_idx);
        }
    }

    if (uic.pass == .input and !uic.in_settle_pass) {
        state.syncAgyHubState();
        session.syncWorkspaceRoot(state.effectiveAgentWorkspaceRoot());
        if (!state.anyModelsAttemptedFor(session.provider)) {
            session.ensureModelsLoaded();
        }
        if (!state.anyConversationsAttemptedFor(session.provider)) {
            session.ensureConversationsLoaded();
        }
        state.syncAgyHubState();
    }

    const provider_picker_open = uic.useState(bool, "provider_picker_open", false);
    const model_picker_open = uic.useState(bool, "model_picker_open", false);
    const model_fam_rects = uic.useState(usize, "model_fam_rects", 0);
    const effort_flyout_open = uic.useState(bool, "effort_flyout_open", false);
    const effort_flyout_row = uic.useState(usize, "effort_flyout_row", 0);
    const mode_picker_open = uic.useState(bool, "mode_picker_open", false);
    const conv_picker_open = uic.useState(bool, "conv_picker_open", false);
    const conv_filter_workspace = uic.useState(bool, "conv_filter_workspace", true);
    const conv_search = uic.useState(platform.InlineString(128), "conv_search_query", .{});
    const conv_sel_idx = uic.useState(usize, "conv_sel_idx", 0);
    const mention_sel_idx = uic.useState(usize, "mention_sel_idx", 0);
    const slash_sel_idx = uic.useState(usize, "slash_sel_idx", 0);
    const dismissed_tok_hash = uic.useState(u64, "dismissed_tok_hash", 0);
    const history_browse_idx = uic.useState(i32, "history_browse_idx", -1);
    const last_rendered_gen = uic.useState(u32, "last_rendered_gen", 0);
    const last_running_state = uic.useState(bool, "last_running_state", false);
    const scroll_body_rects = uic.useState(usize, "scroll_body_rects", 0);
    const mutated_entries_in_input = uic.useState(bool, "mutated_entries_in_input", false);

    if (uic.pass == .input) {
        mutated_entries_in_input.* = false;
        if (session.open_picker_requested) {
            session.open_picker_requested = false;
            conv_picker_open.* = true;
            conv_search.clear();
            conv_sel_idx.* = 0;
            provider_picker_open.* = false;
            model_picker_open.* = false;
            effort_flyout_open.* = false;
            mode_picker_open.* = false;
            uic.focused_id = conv_search_wid;
            if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
        }
    }

    const bg_main = if (pane_idx_opt != null) uic.theme.bg_canvas else uic.theme.bg_panel;

    var panel = uic.box(.{
        .direction = .column,
        .w = if (pane_idx_opt != null) .fill else .pixels(panel_w),
        .h = .pixels(panel_h),
        .padding = ui.Padding.all(0),
        .gap = 0,
        .bg_color = bg_main,
        .border_color = uic.theme.border_subtle,
        .border_edges = if (pane_idx_opt != null) .none else .left_only,
    });
    const panel_rect = panel.rect;
    defer panel.end();

    if (uic.pass == .input) {
        if (last_rendered_gen.* != session.ui_generation or last_running_state.* != session.is_running_turn) {
            last_rendered_gen.* = session.ui_generation;
            last_running_state.* = session.is_running_turn;
            uic.markDirty(panel_rect);
        }
    }

    if (pane_idx_opt) |p_idx| {
        if (uic.pass == .input and uic.mouse_pressed and uic.isHovered(panel_rect)) {
            state.setActivePaneSlot(p_idx);
        }
    }

    const salt_prefix = if (pane_idx_opt) |p_idx|
        uic.fmt("agy_buf_{d}_{d}", .{ p_idx, agent_slot_opt orelse 0 })
    else
        "agy";
    const transcript_scroll_id = if (pane_idx_opt) |p_idx|
        uic.fmt("agy_transcript_scroll_{d}_{d}", .{ p_idx, agent_slot_opt orelse 0 })
    else
        "agy_transcript_scroll";
    const picker_scroll_id = if (pane_idx_opt) |p_idx|
        uic.fmt("agy_conv_picker_scroll_{d}_{d}", .{ p_idx, agent_slot_opt orelse 0 })
    else
        "agy_conv_picker_scroll";
    const slash_scroll_id = if (pane_idx_opt) |p_idx|
        uic.fmt("agy_slash_scroll_{d}_{d}", .{ p_idx, agent_slot_opt orelse 0 })
    else
        "agy_slash_scroll";

    const header_h: f32 = 36.0;
    const input_w = @max(80.0, panel_w - 40.0);
    const prompt_measure_opts = ui.TextAreaOptions{
        .w = .pixels(input_w),
        .min_lines = 1,
        .max_lines = 8,
        .line_h = 19.0,
        .pad_x = 4.0,
        .pad_y = 4.5,
        .borderless = true,
        .use_body_font = true,
        .submit_on_enter = true,
    };
    const composer_input_h = uic.useState(f32, "composer_input_h", 28.0);
    const rendered_att_count = uic.useState(usize, "rendered_att_count", 0);
    if (uic.pass == .input) {
        const is_active_agent_target = (uic.focused_id == prompt_wid) or
            uic.isHovered(panel_rect) or
            (pane_idx_opt != null and state.activePaneIndex() == pane_idx_opt.?);
        if (is_active_agent_target and uic.shortcut(.{ .key = .key_v, .shift = false, .alt = false })) {
            if (uic.platform_ctx) |pctx| {
                if (pctx.getClipboardImageAlloc(uic.arena)) |clip_img| {
                    uic.focused_id = prompt_wid;
                    _ = state.attachClipboardImageToAgySession(session, clip_img);
                    uic.key_events = &.{};
                    uic.markDirty(panel_rect);
                } else if (uic.focused_id != prompt_wid and uic.isHovered(panel_rect)) {
                    uic.focused_id = prompt_wid;
                }
            }
        }
        const cur_att_count = session.pendingAttachments().len;
        if (rendered_att_count.* != cur_att_count) {
            rendered_att_count.* = cur_att_count;
            uic.markDirty(panel_rect);
        }
        const max_input_h = @max(28.0, panel_h - header_h - 140.0);
        const measured_h = @min(max_input_h, uic.measureTextAreaHeight(prompt.slice(), input_w, prompt_measure_opts));
        if (@abs(measured_h - composer_input_h.*) > 0.5) {
            if (measured_h > composer_input_h.*) {
                session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, 1);
            }
            composer_input_h.* = measured_h;
            uic.markDirty(panel_rect);
        }
    }
    const att_count = uic.latch(usize, rendered_att_count.*);
    const att_extra_h: f32 = if (att_count > 0) 54.0 else 0.0;
    const input_h = uic.latch(f32, composer_input_h.*);
    const composer_outer_h: f32 = input_h + 76.0 + att_extra_h;

    var family_buf: [16]agy_client.ModelFamily = undefined;
    const families = session.uniqueModelFamilies(&family_buf);
    const family_count = uic.latch(usize, @max(@as(usize, 1), families.len));

    const provider_menu_rect = skia.Rect.xywh(
        panel_rect.left + 8.0,
        panel_rect.top + header_h + 4.0,
        @min(196.0, @max(148.0, panel_w - 16.0)),
        2.0 * 28.0 + 12.0,
    );

    const model_menu_h: f32 = @as(f32, @floatFromInt(family_count)) * 30.0 + 40.0;
    const flyout_w: f32 = 88.0;
    const model_menu_w: f32 = @min(204.0, @max(148.0, panel_w - flyout_w - 22.0));
    const model_menu_rect = skia.Rect.xywh(
        panel_rect.left + 10.0,
        @max(panel_rect.top + 40.0, panel_rect.bottom - composer_outer_h - model_menu_h - 4.0),
        model_menu_w,
        model_menu_h,
    );

    const clamped_row = if (effort_flyout_row.* < family_count) effort_flyout_row.* else 0;
    const effort_count = uic.latch(usize, if (session.provider == .codex) @as(usize, 5) else @as(usize, 3));
    const flyout_h: f32 = @as(f32, @floatFromInt(effort_count)) * 28.0 + 12.0;
    const raw_flyout_y = model_menu_rect.top + 30.0 + @as(f32, @floatFromInt(clamped_row)) * 30.0;
    const flyout_y = std.math.clamp(
        raw_flyout_y,
        panel_rect.top + 40.0,
        @max(panel_rect.top + 40.0, panel_rect.bottom - composer_outer_h - flyout_h - 4.0),
    );
    const effort_flyout_rect = skia.Rect.xywh(
        model_menu_rect.right + 4.0,
        flyout_y,
        flyout_w,
        flyout_h,
    );

    const mode_menu_h: f32 = 3.0 * 28.0 + 12.0;
    const mode_menu_w: f32 = 176.0;
    const mode_menu_rect = skia.Rect.xywh(
        panel_rect.left + 14.0,
        @max(panel_rect.top + 40.0, panel_rect.bottom - composer_outer_h - mode_menu_h - 4.0),
        mode_menu_w,
        mode_menu_h,
    );

    const conv_menu_h: f32 = std.math.clamp(panel_h - header_h - 24.0, 180.0, 400.0);
    const conv_menu_rect = skia.Rect.xywh(
        panel_rect.left + 8.0,
        panel_rect.top + header_h + 4.0,
        @max(180.0, panel_w - 16.0),
        conv_menu_h,
    );

    if (provider_picker_open.*) {
        uic.setBlockingOverlay(provider_menu_rect);
    } else if (conv_picker_open.*) {
        uic.setBlockingOverlay(conv_menu_rect);
    } else if (model_picker_open.*) {
        if (effort_flyout_open.*) {
            uic.setBlockingOverlay(skia.Rect.ltrb(
                model_menu_rect.left,
                @min(model_menu_rect.top, effort_flyout_rect.top),
                effort_flyout_rect.right,
                @max(model_menu_rect.bottom, effort_flyout_rect.bottom),
            ));
        } else {
            uic.setBlockingOverlay(model_menu_rect);
        }
    } else if (mode_picker_open.*) {
        uic.setBlockingOverlay(mode_menu_rect);
    }
    defer uic.setBlockingOverlay(null);

    const entries = session.chatEntries();
    var pending_action: PendingAgentAction = .none;

    // 1. Minimal 36pt Top Bar
    var toggled_conv_picker = false;
    var toggled_provider_picker = false;
    {
        const hdr_gap: f32 = 3.0;
        var header = uic.box(.{
            .direction = .row,
            .h = .pixels(header_h),
            .padding = ui.Padding.xy(10, 6),
            .gap = hdr_gap,
            .bg_color = bg_main,
            .border_color = BORDER_SUBTLE,
            .border_edges = .bottom_only,
        });
        defer header.end();

        // Derive conversation title
        var conv_title: []const u8 = session.activeTitle();
        if (conv_title.len == 0) {
            for (entries) |entry| {
                if (entry.kind == .user_prompt) {
                    const raw = std.mem.trim(u8, session.entryText(entry), " \t\r\n");
                    if (raw.len > 0) {
                        const first_nl = std.mem.indexOfScalar(u8, raw, '\n') orelse raw.len;
                        conv_title = raw[0..first_nl];
                    }
                    break;
                }
            }
        }
        if (conv_title.len == 0) {
            if (pane_idx_opt) |p_idx| {
                if (state.paneActiveFile(p_idx)) |f_idx| {
                    conv_title = state.workspaceFiles()[f_idx].name;
                }
            }
            if (conv_title.len == 0) conv_title = "New Agent";
        }

        const status_dot_col = if (session.is_running_turn)
            uic.theme.success
        else if (session.conversationId().len > 0 or entries.len > 0)
            uic.theme.accent_hover
        else
            uic.theme.text_muted;

        const prov_badge = if (panel_w < 285.0) session.provider.compactBadge() else session.provider.shortBadge();
        const prov_nat_w = uic.measureTextCached(uic.font_body, prov_badge) + 28.0;
        const provider_pill_w = uic.latch(f32, std.math.clamp(prov_nat_w, 46.0, 74.0));

        var tok_buf: [24]u8 = undefined;
        const tok_str = agy_client.formatCompactTokens(session.usage.total_tokens, &tok_buf);
        const show_token_pill = uic.latch(bool, tok_str.len > 0 and panel_w >= 310.0);
        const tok_pill_w = uic.latch(f32, if (show_token_pill) uic.measureTextCached(uic.font_mono, tok_str) + 12.0 else 0.0);

        const hdr_btn_count: usize = if (agent_slot_opt == null) 5 else 4;
        const btns_w: f32 = @as(f32, @floatFromInt(hdr_btn_count)) * 22.0 +
            @as(f32, @floatFromInt(hdr_btn_count - 1)) * hdr_gap;
        const right_group_w: f32 = btns_w + (if (show_token_pill) tok_pill_w + hdr_gap else 0.0);
        const hdr_inner_w = @max(120.0, panel_w - 20.0);
        const max_title_pill_w = @max(48.0, hdr_inner_w - provider_pill_w - right_group_w - hdr_gap * 3.0);
        const nat_title_w = uic.measureTextCached(uic.font_body, conv_title) + 42.0;
        const title_pill_w = uic.latch(f32, std.math.clamp(nat_title_w, @min(64.0, max_title_pill_w), max_title_pill_w));
        const hdr_spacer_w = uic.latch(f32, @max(0.0, hdr_inner_w - provider_pill_w - title_pill_w - right_group_w - hdr_gap * 3.0));

        if (drawComposerPill(
            uic,
            "##agy_provider_btn",
            prov_badge,
            provider_pill_w,
            22.0,
            provider_picker_open.*,
            session.provider == .codex,
            true,
        )) {
            provider_picker_open.* = !provider_picker_open.*;
            if (provider_picker_open.*) {
                conv_picker_open.* = false;
                model_picker_open.* = false;
                effort_flyout_open.* = false;
                mode_picker_open.* = false;
            }
            toggled_provider_picker = true;
            uic.invalidateWindow();
        }

        if (drawConvSelectorPill(uic, "##agy_conv_picker_btn", conv_title, status_dot_col, title_pill_w, conv_picker_open.*)) {
            conv_picker_open.* = !conv_picker_open.*;
            if (conv_picker_open.*) {
                conv_search.clear();
                conv_sel_idx.* = 0;
                provider_picker_open.* = false;
                model_picker_open.* = false;
                effort_flyout_open.* = false;
                mode_picker_open.* = false;
                refreshConversationsPreserveDemo(state, session);
                uic.focused_id = conv_search_wid;
                if (uic.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            }
            toggled_conv_picker = true;
            uic.invalidateWindow();
        }

        if (hdr_spacer_w > 0.5) {
            uic.spacer(hdr_spacer_w);
        }

        if (show_token_pill) {
            const tok_r = uic.nextRect(tok_pill_w, 20.0);
            if (uic.shouldPaint(tok_r)) {
                const tok_y = tok_r.top + 1.0;
                const draw_r = skia.Rect.xywh(tok_r.left, tok_y, tok_pill_w, 20.0);
                uic.paint.setStyle(.fill);
                uic.paint.setColor(SURFACE_COMPOSER);
                uic.canvas.drawRoundRect(draw_r, 10.0, 10.0, uic.paint);
                uic.paint.setStyle(.stroke);
                uic.paint.setStrokeWidth(1.0);
                uic.paint.setColor(BORDER_SUBTLE);
                uic.canvas.drawRoundRect(draw_r, 10.0, 10.0, uic.paint);

                uic.paint.setStyle(.fill);
                uic.paint.setColor(uic.theme.text_muted);
                uic.drawTextCached(uic.font_mono, tok_str, draw_r.left + 6.0, draw_r.top + 13.5);
            }
        }

        if (uic.toolbarIconBtn(
            "##agy_hist_btn",
            .history,
            22.0,
            22.0,
            true,
            if (conv_picker_open.*) uic.theme.accent_hover else null,
        )) {
            conv_picker_open.* = !conv_picker_open.*;
            if (conv_picker_open.*) {
                conv_search.clear();
                conv_sel_idx.* = 0;
                provider_picker_open.* = false;
                model_picker_open.* = false;
                effort_flyout_open.* = false;
                mode_picker_open.* = false;
                refreshConversationsPreserveDemo(state, session);
                uic.focused_id = conv_search_wid;
                if (uic.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
            }
            toggled_conv_picker = true;
            uic.invalidateWindow();
        }

        if (uic.toolbarIconBtn("##agy_reset", .plus, 22.0, 22.0, true, null)) {
            provider_picker_open.* = false;
            conv_picker_open.* = false;
            pending_action = .reset_conversation;
            uic.invalidateWindow();
        }

        if (uic.toolbarIconBtn("##agy_tui", .terminal, 22.0, 22.0, true, null)) {
            pending_action = .handoff_tui;
        }

        if (uic.toolbarIconBtn("##split_agy_buf", .split_horizontal, 22.0, 22.0, true, null)) {
            pending_action = .new_agent_side;
        }

        if (agent_slot_opt == null) {
            if (uic.toolbarIconBtn("##close_agy_panel", .close, 22.0, 22.0, true, null)) {
                state.doc.show_agent_panel = false;
                uic.invalidateWindow();
            }
        }
    }

    // 1b. Deterministic on-demand mobile CLI install banner (iOS missing CLI or active download)
    const is_ios_ui = (@import("builtin").os.tag == .ios);
    const active_cli_kind: platform.agent_pkg.AgentCliKind = if (session.provider == .codex) .codex else .agy;
    const installer_busy_latched = uic.latch(bool, state.agent_pkg_installer.isBusy());
    const show_install_banner = uic.latch(
        bool,
        installer_busy_latched or
            state.debug_force_install_banner or
            (is_ios_ui and !platform.agent_pkg.isInstalled(active_cli_kind)),
    );
    const install_banner_h: f32 = if (show_install_banner) 64.0 else 0.0;
    if (show_install_banner) {
        if (drawMobileCliInstallBanner(uic, state, session.provider, installer_busy_latched, panel_w)) |act| {
            pending_action = act;
        }
    }

    // 2. Conversation Stream (or polished empty state with Recent Conversations)
    const body_h = @max(60.0, panel_h - header_h - install_banner_h - composer_outer_h);

    if (uic.pass == .input) {
        const ss = uic.useState(ui.ScrollState, transcript_scroll_id, .{});
        const min_entries_h = @as(f32, @floatFromInt(entries.len)) * 36.0;
        if (entries.len > 0 and (ss.content_height == 0.0 or session.scroll_to_bottom_frames >= 2) and ss.content_height < min_entries_h) {
            ss.content_height = min_entries_h;
        }
        ss.viewport_height = @max(1.0, body_h - 24.0);
        if (session.scroll_to_bottom_frames > ss.scroll_to_bottom_frames) {
            ss.scroll_to_bottom_frames = session.scroll_to_bottom_frames;
        }
        if (entries.len == 0) {
            ss.auto_scroll_pinned = true;
            ss.scroll_to_bottom_frames = 0;
            session.scroll_to_bottom_frames = 0;
        } else {
            const scrolled_up = uic.isHovered(panel_rect) and !uic.mouse_shift and @abs(uic.scroll_dy) > @abs(uic.scroll_dx);
            if (ss.updateTailPin(
                scrolled_up,
                if (scrolled_up) uic.scroll_dy else 0.0,
                session.is_running_turn,
                36.0,
            )) {
                uic.markDirty(panel_rect);
            }
            session.scroll_to_bottom_frames = ss.scroll_to_bottom_frames;
        }
    }

    const is_empty = uic.latch(bool, entries.len == 0);
    const is_loading = uic.latch(bool, session.loading_conversation);
    const latched_entry_count = uic.latch(usize, entries.len);
    const show_running_status = uic.latch(bool, session.is_running_turn and !session.pending_question.active);

    {
        var scroll = uic.scrollPanel(transcript_scroll_id, .{
            .h = .pixels(body_h),
            .padding = ui.Padding.xy(14, 12),
            .gap = 10,
            .bg_color = bg_main,
        });
        defer scroll.end();

        const after_begin_rects = uic.pass_rect_count;
        if (uic.pass == .paint and mutated_entries_in_input.*) {
            const safe_body_rects = @min(scroll_body_rects.*, 8192);
            for (0..safe_body_rects) |_| {
                _ = uic.nextRect(0, 0);
            }
        } else if (is_empty) {
            if (is_loading) {
                const top_pad = @max(24.0, (body_h - 80.0) * 0.4);
                _ = uic.nextRect(0, top_pad);
                const load_r = uic.nextRect(0, 36.0);
                uic.emptyStateHero(load_r, "Loading conversation...", "", null);
            } else {
                const all_convs = session.availableConversations();
                const ws_convs_count = uic.latch(usize, session.workspaceConversationCount());
                const top_pad = if (ws_convs_count > 0) 6.0 else @max(20.0, (body_h - 240.0) * 0.34);
                _ = uic.nextRect(0, top_pad);

                const hero_r = uic.nextRect(0, 92.0);
                if (uic.shouldPaint(hero_r)) {
                    const cx = (hero_r.left + hero_r.right) * 0.5;
                    const badge_r = skia.Rect.xywh(cx - 17.0, hero_r.top + 2.0, 34.0, 34.0);
                    uic.paint.setStyle(.fill);
                    uic.paint.setColor(skia.Color.argb(30, 56, 139, 253));
                    uic.canvas.drawRoundRect(badge_r, 9.0, 9.0, uic.paint);
                    uic.paint.setStyle(.stroke);
                    uic.paint.setStrokeWidth(1.0);
                    uic.paint.setColor(skia.Color.argb(95, 56, 139, 253));
                    uic.canvas.drawRoundRect(badge_r, 9.0, 9.0, uic.paint);
                    uic.drawIcon(.agent, skia.Rect.xywh(cx - 9.5, hero_r.top + 9.5, 19.0, 19.0), uic.theme.accent_hover);

                    const hero_title = "What can I help you build?";
                    const tw = uic.measureTextCached(uic.font_body, hero_title);
                    uic.paint.setStyle(.fill);
                    uic.paint.setColor(uic.theme.text_primary);
                    uic.drawTextCached(uic.font_body, hero_title, cx - tw * 0.5, hero_r.top + 56.0);

                    const raw_hint = if (panel_w < 305.0)
                        "Cmd+L · @ file · / cmd"
                    else if (panel_w < 380.0)
                        "Cmd+L · @ file · / cmd · Cmd+V image"
                    else
                        "Cmd+L focus · @ file · / command · Cmd+V image";
                    const avail_hint_w = @max(80.0, (hero_r.right - hero_r.left) - 8.0);
                    const hint_txt = ui.elideTextToWidth(uic, uic.font_mono, raw_hint, avail_hint_w);
                    const hw = uic.measureTextCached(uic.font_mono, hint_txt);
                    uic.paint.setColor(uic.theme.text_muted);
                    uic.drawTextCached(uic.font_mono, hint_txt, cx - hw * 0.5, hero_r.top + 76.0);
                }

                // Neutral charcoal icon-prefixed starter action rows
                {
                    var starter_col = uic.box(.{
                        .direction = .column,
                        .h = .pixels(110.0),
                        .padding = ui.Padding.xy(4, 2),
                        .gap = 6,
                    });
                    defer starter_col.end();

                    if (drawStarterActionRow(
                        uic,
                        "##starter_explain",
                        .files,
                        uic.theme.accent_hover,
                        "Explain active file",
                    )) {
                        pending_action = .send_starter_explain;
                    }

                    if (drawStarterActionRow(
                        uic,
                        "##starter_fix",
                        .bolt,
                        uic.theme.warning,
                        if (panel_w < 300.0) "Fix diagnostics" else "Fix diagnostics in buffer",
                    )) {
                        pending_action = .send_starter_diagnostics;
                    }

                    if (drawStarterActionRow(
                        uic,
                        "##starter_review",
                        .search,
                        skia.Color.rgb(186, 148, 255),
                        if (panel_w < 300.0) "Review code" else "Review code & suggest improvements",
                    )) {
                        pending_action = .send_starter_review;
                    }
                }

                // Recent Conversations matching the current workspace
                if (ws_convs_count > 0) {
                    _ = uic.nextRect(0, 4.0);
                    {
                        var sec_hdr = uic.row(.{
                            .h = .pixels(22.0),
                            .gap = 6,
                        });
                        defer sec_hdr.end();

                        uic.label("Recent in Workspace", uic.theme.text_muted);

                        if (uic.availableWidth() > 54.0) {
                            uic.fillSpacer(50.0);
                        }

                        if (uic.chip("All ▸##empty_view_all_convs", .{
                            .w = 46.0,
                            .h = 20.0,
                        })) {
                            conv_picker_open.* = true;
                            conv_search.clear();
                            conv_sel_idx.* = 0;
                            toggled_conv_picker = true;
                            refreshConversationsPreserveDemo(state, session);
                            uic.focused_id = conv_search_wid;
                            if (uic.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
                            uic.invalidateWindow();
                        }
                    }

                    const preview_limit = @min(ws_convs_count, 6);
                    var shown: usize = 0;
                    const active_cid = session.conversationId();

                    for (all_convs, 0..) |*conv, c_idx| {
                        if (shown >= preview_limit) break;
                        if (!conv.matches_cwd) continue;
                        var c_scope = uic.scopedId(c_idx);
                        defer c_scope.end();

                        const is_cur = (active_cid.len > 0 and std.mem.eql(u8, conv.id(), active_cid));
                        if (drawConversationSummaryRowEx(uic, "##empty_recent_conv", conv, is_cur, false)) {
                            var op = PendingAgentAction{ .load_conversation = .{} };
                            const cid = conv.id();
                            const cn = @min(cid.len, op.load_conversation.id_buf.len);
                            @memcpy(op.load_conversation.id_buf[0..cn], cid[0..cn]);
                            op.load_conversation.id_len = @intCast(cn);
                            pending_action = op;
                        }
                        shown += 1;
                    }
                }
            }
        } else {
            const entry_cache = uic.useState(TranscriptHeightCache, "entry_height_cache", .{});
            if (uic.pass == .input) {
                entry_cache.syncWidthAndResetCullMask(uic.availableWidth());
            }
            const vp_top = scroll.rect.top - 240.0;
            const vp_bot = scroll.rect.bottom + 240.0;

            var opened_entry_menu = false;
            var has_question_card = false;
            const iter_count = @min(entries.len, latched_entry_count);
            for (entries[0..iter_count], 0..) |entry, entry_idx| {
                const item_top_y = uic.nextCursorY();
                const sig = if (uic.pass == .input and entry_idx < agy_client.MaxChatEntries and entry.kind != .question_prompt)
                    computeEntrySignature(session, entry, entry_idx, iter_count)
                else
                    0;

                if (entry_cache.cullOrBeginItem(uic, entry_idx, sig, item_top_y, vp_top, vp_bot)) |culled_r| {
                    if (uic.rightClicked(culled_r)) {
                        state.context_menu_index = entry_idx;
                        state.context_menu_agent_slot = if (agent_slot_opt) |s| @intCast(s) else null;
                        state.openContextMenu(.agent_message, state.activePaneIndex(), state.activeFileIndex(), false);
                        opened_entry_menu = true;
                    }
                    continue;
                }

                const text = session.entryText(entry);
                const aux = session.entryAuxText(entry);
                switch (entry.kind) {
                    .user_prompt => {
                        if (aux.len > 0) {
                            drawUserPromptAttachments(uic, state, entry_idx, aux);
                        }
                        if (std.mem.trim(u8, text, " \t\r\n").len > 0 or aux.len == 0) {
                            drawUserPromptBubble(uic, state, prompt, prompt_wid, salt_prefix, entry_idx, text);
                        }
                    },
                    .thinking => drawThinkingDropdown(uic, state, session, agent_slot_opt, salt_prefix, entry_idx, iter_count, text, aux),
                    .tool_call => drawToolStepRow(uic, state, session, agent_slot_opt, entry, entry_idx),
                    .shell_command => drawShellCommandDropdown(
                        uic,
                        state,
                        session,
                        agent_slot_opt,
                        entry_idx,
                        text,
                        aux,
                        session.entryDetailText(entry),
                        entry.exit_code,
                    ),
                    .assistant_markdown => {
                        const trimmed = std.mem.trim(u8, text, " \t\r\n");
                        if (trimmed.len > 0) {
                            const md_res = uic.markdownEx(trimmed, .{
                                .font_h1 = uic.font_h2,
                                .font_h2 = uic.font_h3,
                                .font_h3 = uic.font_title,
                                .id_salt = uic.fmt("{s}_md_{d}", .{ salt_prefix, entry_idx }),
                                .base_dir = state.workspaceRoot(),
                                .enable_insert_action = true,
                            });
                            if (md_res.inserted_code) |code| {
                                _ = state.activeEditorBuffer().insertText(code, false);
                                state.setStatusNotice("Inserted code block into active buffer");
                            } else if (md_res.clicked_link) |link_url| {
                                _ = state.openLinkOrFileUrl(link_url);
                            }
                        }
                    },
                    .error_banner => uic.banner(text, .err),
                    .question_prompt => {
                        has_question_card = true;
                        const q_act = drawPendingQuestionCard(uic, session, entry_idx);
                        if (q_act != .none) pending_action = q_act;
                    },
                }
                const bot_y = uic.stack[uic.stack_len - 1].cursor_y;
                if (uic.pass == .input and entry_idx < agy_client.MaxChatEntries) {
                    const measured_h = bot_y - item_top_y;
                    entry_cache.recordHeight(entry_idx, sig, measured_h);
                }
                const entry_r = skia.Rect.ltrb(scroll.rect.left, item_top_y, scroll.rect.right, bot_y);
                if (uic.rightClicked(entry_r)) {
                    state.context_menu_index = entry_idx;
                    state.context_menu_agent_slot = if (agent_slot_opt) |s| @intCast(s) else null;
                    state.openContextMenu(.agent_message, state.activePaneIndex(), state.activeFileIndex(), false);
                    opened_entry_menu = true;
                }
            }
            if (!opened_entry_menu and uic.rightClicked(scroll.rect)) {
                state.context_menu_index = if (iter_count > 0) iter_count - 1 else 0;
                state.context_menu_agent_slot = if (agent_slot_opt) |s| @intCast(s) else null;
                state.openContextMenu(.agent_message, state.activePaneIndex(), state.activeFileIndex(), false);
            }

            if (show_running_status and !has_question_card) {
                drawStreamingStatusRow(uic, session, panel_w);
            }
        }
        if (uic.pass == .input) {
            scroll_body_rects.* = uic.pass_rect_count - after_begin_rects;
        }
    }

    var ss_pinned: bool = true;
    {
        const ss_after = uic.useState(ui.ScrollState, transcript_scroll_id, .{});
        if (uic.pass == .input) {
            const prev_sy = ss_after.scroll_y;
            if (entries.len > 0 and ss_after.finishTailPinPass(session.is_running_turn)) {
                session.scroll_to_bottom_frames = @max(session.scroll_to_bottom_frames, ss_after.scroll_to_bottom_frames);
                if (uic.platform_ctx) |pctx| {
                    if (uic.reconciler == null or ss_after.scroll_to_bottom_frames > 0) {
                        pctx.needs_continuous_redraw = true;
                    }
                }
            }
            if (uic.reconciler != null and @abs(ss_after.scroll_y - prev_sy) > 0.5) {
                uic.notifyStateChanged();
            }
        }
        ss_pinned = ss_after.auto_scroll_pinned or (ss_after.maxScrollY() <= 4.0);
    }

    // Key interception BEFORE `textAreaInlineEx` for `@mention` / `/slash` popovers & prompt history recall
    var pre_mention_items: [7]MentionCandidate = undefined;
    var pre_slash_items: [state_mod.AGY_SLASH_COMMANDS.len]SlashCandidate = undefined;
    var pre_tok: ComposerToken = .none;
    if (uic.pass == .input and
        uic.focused_id == prompt_wid and
        !conv_picker_open.* and !model_picker_open.* and !mode_picker_open.*)
    {
        const pre_text = prompt.slice();
        pre_tok = detectComposerToken(pre_text, getPromptCursorOpt(uic, pre_text.len));
        const pre_hash = hashComposerToken(pre_tok);
        if (pre_hash != dismissed_tok_hash.*) {
            dismissed_tok_hash.* = 0;
        }
        const not_dismissed = (pre_hash != 0 and pre_hash != dismissed_tok_hash.*);

        switch (pre_tok) {
            .mention => |m| if (not_dismissed) {
                const cands = buildMentionCandidates(state, m.query, &pre_mention_items);
                if (cands.len > 0) {
                    if (mention_sel_idx.* >= cands.len) mention_sel_idx.* = cands.len - 1;
                    var intercepted = false;
                    for (uic.key_events) |kev| {
                        switch (kev.key) {
                            .up => {
                                mention_sel_idx.* = if (mention_sel_idx.* == 0) cands.len - 1 else mention_sel_idx.* - 1;
                                intercepted = true;
                            },
                            .down => {
                                mention_sel_idx.* = (mention_sel_idx.* + 1) % cands.len;
                                intercepted = true;
                            },
                            .tab, .enter => if (!kev.shift and !kev.alt and !kev.cmd and !kev.ctrl) {
                                const chosen = cands[@min(mention_sel_idx.*, cands.len - 1)];
                                applyMentionCompletion(uic, prompt, m.start, m.end, chosen.insert_token);
                                mention_sel_idx.* = 0;
                                intercepted = true;
                            },
                            .escape => {
                                dismissed_tok_hash.* = pre_hash;
                                intercepted = true;
                            },
                            else => {},
                        }
                    }
                    if (intercepted) {
                        uic.key_events = &.{};
                        uic.markDirty(panel_rect);
                        uic.invalidateWindow();
                    }
                }
            },
            .slash => |s| if (not_dismissed) {
                const cands = buildSlashCandidates(s.query, &pre_slash_items);
                if (cands.len > 0) {
                    if (slash_sel_idx.* >= cands.len) slash_sel_idx.* = cands.len - 1;
                    var intercepted = false;
                    for (uic.key_events) |kev| {
                        switch (kev.key) {
                            .up => {
                                slash_sel_idx.* = if (slash_sel_idx.* == 0) cands.len - 1 else slash_sel_idx.* - 1;
                                intercepted = true;
                            },
                            .down => {
                                slash_sel_idx.* = (slash_sel_idx.* + 1) % cands.len;
                                intercepted = true;
                            },
                            .tab, .enter => if (!kev.shift and !kev.alt and !kev.cmd and !kev.ctrl) {
                                const chosen = cands[@min(slash_sel_idx.*, cands.len - 1)];
                                pending_action = .{ .execute_slash = chosen.spec.cmd };
                                slash_sel_idx.* = 0;
                                intercepted = true;
                            },
                            .escape => {
                                dismissed_tok_hash.* = pre_hash;
                                intercepted = true;
                            },
                            else => {},
                        }
                    }
                    if (intercepted) {
                        uic.key_events = &.{};
                        uic.markDirty(panel_rect);
                        uic.invalidateWindow();
                    }
                }
            },
            .none => {},
        }

        // Prompt history recall (`↑` / `↓`) when no popover is open and composer is empty or browsing history
        const has_active_popover = switch (pre_tok) {
            .none => false,
            .mention => |m| (pre_hash != dismissed_tok_hash.* and buildMentionCandidates(state, m.query, &pre_mention_items).len > 0),
            .slash => |s| (pre_hash != dismissed_tok_hash.* and buildSlashCandidates(s.query, &pre_slash_items).len > 0),
        };
        if (!has_active_popover and (prompt.isEmpty() or history_browse_idx.* >= 0)) {
            var hist_handled = false;
            for (uic.key_events) |kev| {
                if (kev.cmd or kev.ctrl or kev.alt or kev.shift) continue;
                if (kev.key == .up) {
                    const next_idx: i32 = if (history_browse_idx.* < 0) 0 else history_browse_idx.* + 1;
                    if (session.promptHistoryAt(@intCast(next_idx))) |recalled| {
                        history_browse_idx.* = next_idx;
                        setPromptTextAndMoveCursorToEnd(uic, prompt, recalled);
                        hist_handled = true;
                    }
                } else if (kev.key == .down and history_browse_idx.* >= 0) {
                    if (history_browse_idx.* == 0) {
                        history_browse_idx.* = -1;
                        setPromptTextAndMoveCursorToEnd(uic, prompt, "");
                        hist_handled = true;
                    } else {
                        const next_idx = history_browse_idx.* - 1;
                        if (session.promptHistoryAt(@intCast(next_idx))) |recalled| {
                            history_browse_idx.* = next_idx;
                            setPromptTextAndMoveCursorToEnd(uic, prompt, recalled);
                            hist_handled = true;
                        }
                    }
                }
            }
            if (hist_handled) {
                uic.key_events = &.{};
                uic.markDirty(panel_rect);
                uic.invalidateWindow();
            }
        }
    }

    // 3. Bottom Unified Charcoal Composer Card
    {
        var comp_wrap = uic.box(.{
            .direction = .column,
            .h = .pixels(composer_outer_h),
            .padding = ui.Padding.xy(10, 8),
            .gap = 0,
            .bg_color = bg_main,
        });
        defer comp_wrap.end();

        const input_focused = (uic.focused_id == prompt_wid);
        var card = uic.box(.{
            .direction = .column,
            .h = .pixels(composer_outer_h - 16.0),
            .padding = ui.Padding.xy(10, 8),
            .gap = 8,
            .bg_color = SURFACE_COMPOSER,
            .border_color = if (input_focused) skia.Color.argb(175, 56, 139, 253) else BORDER_SUBTLE,
            .border_width = 1.0,
            .corner_radius = 10.0,
        });
        defer card.end();

        // Pending image attachments strip
        var deferred_remove_att: ?usize = null;
        if (att_count > 0) {
            drawPendingAttachmentsStrip(uic, state, session, att_count, &deferred_remove_att);
        }

        const can_send = !prompt.isEmpty() or session.pendingAttachments().len > 0;
        var pasted_img_from_tf: ?platform.ClipboardImage = null;
        {
            var input_row = uic.row(.{
                .h = .pixels(input_h),
                .gap = 0,
            });
            defer input_row.end();

            const prompt_placeholder = if (session.pending_question.active)
                (if (input_w < 270.0) "Reply or use card above..." else "Reply to agent's question, or use card above...")
            else if (att_count > 0)
                (if (input_w < 270.0) "Add message or press Enter..." else "Add a message for your attached image(s), or press Enter to send...")
            else if (input_w < 270.0)
                "Ask anything · @ file · / cmd"
            else
                "Ask anything, @ file, / command, Cmd+V image...";

            const tf = uic.textAreaInlineEx(
                "##agy_prompt_input",
                prompt,
                prompt_placeholder,
                .{
                    .w = .pixels(input_w),
                    .h = input_h,
                    .line_h = 19.0,
                    .pad_x = 4.0,
                    .pad_y = 4.5,
                    .borderless = true,
                    .use_body_font = true,
                    .submit_on_enter = true,
                    .allow_image_paste = true,
                },
            );
            pasted_img_from_tf = tf.pasted_image;
            if (tf.changed) {
                history_browse_idx.* = -1;
            }
            if (tf.submitted and can_send) {
                pending_action = .send_prompt;
            }
            if (uic.pass == .input and (tf.changed or tf.submitted)) {
                const next_h = uic.measureTextAreaHeight(prompt.slice(), input_w, prompt_measure_opts);
                if (@abs(next_h - input_h) > 0.5) {
                    if (uic.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
                    uic.markDirty(panel_rect);
                    uic.invalidateWindow();
                }
            }
        }

        // Responsive Bottom Control Row (260pt..full width)
        var toggled_picker = false;
        {
            const bar_inner_w = @max(120.0, panel_w - 40.0);
            const bar_gap: f32 = if (bar_inner_w < 250.0) 3.0 else 4.0;
            var bar = uic.row(.{
                .h = .pixels(24.0),
                .gap = bar_gap,
            });
            defer bar.end();

            // 1. `@file` context toggle chip
            var raw_ctx_label: []const u8 = if (bar_inner_w < 250.0) "@Ctx" else "@ Context";
            if (state.doc.agy_include_context) {
                if (state.contextFileIndexForAgent()) |f_idx| {
                    const wf = state.workspaceFiles()[f_idx];
                    if (!wf.isSpecial()) {
                        const buf = &state.buffers[f_idx];
                        if (buf.hasSelection()) {
                            const sel = buf.selectionRange();
                            const s_lc = buf.offsetToLineCol(sel.start);
                            const e_lc = buf.offsetToLineCol(sel.end);
                            raw_ctx_label = uic.fmt("@{s}:{d}-{d}", .{ wf.name, s_lc.line + 1, e_lc.line + 1 });
                        } else {
                            raw_ctx_label = uic.fmt("@{s}", .{wf.name});
                        }
                    }
                }
            }
            const ctx_max_w: f32 = if (bar_inner_w < 245.0)
                50.0
            else if (bar_inner_w < 310.0)
                82.0
            else
                114.0;
            const ctx_disp = ui.elideTextToWidth(uic, uic.font_body, raw_ctx_label, @max(22.0, ctx_max_w - 14.0));
            const ctx_nat_w = uic.measureTextCached(uic.font_body, ctx_disp) + 14.0;
            const ctx_w = uic.latch(f32, std.math.clamp(ctx_nat_w, 40.0, ctx_max_w));

            if (drawComposerPill(
                uic,
                "##agy_ctx_toggle",
                ctx_disp,
                ctx_w,
                22.0,
                state.doc.agy_include_context,
                false,
                false,
            )) {
                state.doc.agy_include_context = !state.doc.agy_include_context;
                uic.invalidateWindow();
            }

            // 2. `.paperclip` image attachment button
            const paperclip_w: f32 = 22.0;
            if (uic.toolbarIconBtn(
                "##agy_attach_img",
                .paperclip,
                paperclip_w,
                22.0,
                true,
                if (att_count > 0) uic.theme.accent_hover else null,
            )) {
                state.pickAndAttachImageToAgySession(session);
            }

            // 3. Mode chip (`Plan` / `Fast` / `Auto`) with distinct accent highlight in `Plan` mode
            const mode_str = switch (session.mode) {
                .plan => "Plan",
                .accept_edits => "Fast",
                .auto => "Auto",
            };
            const mode_overhead: f32 = 29.0;
            const mode_tw = uic.measureTextCached(uic.font_body, mode_str);
            const mode_max_w: f32 = if (bar_inner_w < 245.0) 60.0 else 66.0;
            const mode_w = uic.latch(f32, std.math.clamp(mode_tw + mode_overhead, 48.0, mode_max_w));
            if (drawComposerPill(
                uic,
                "##agy_mode",
                mode_str,
                mode_w,
                22.0,
                mode_picker_open.*,
                session.mode == .plan,
                true,
            )) {
                mode_picker_open.* = !mode_picker_open.*;
                if (mode_picker_open.*) {
                    provider_picker_open.* = false;
                    model_picker_open.* = false;
                    effort_flyout_open.* = false;
                    conv_picker_open.* = false;
                }
                toggled_picker = true;
            }

            // 4. Smart width-adaptive Model+Effort chip
            const send_w: f32 = 24.0;
            const model_overhead: f32 = 29.0;
            const fixed_used = ctx_w + paperclip_w + mode_w + send_w + 4.0 * bar_gap;
            const avail_for_model = @max(36.0, bar_inner_w - fixed_used);
            const model_max_w = @min(156.0, avail_for_model);
            const active_base = session.activeBaseModelLabel();
            const model_disp = compactModelChipLabel(uic, active_base, session.effort, @max(18.0, model_max_w - model_overhead));
            const model_tw = uic.measureTextCached(uic.font_body, model_disp);
            const model_w = uic.latch(f32, @min(model_max_w, @max(42.0, model_tw + model_overhead)));

            if (drawComposerPill(
                uic,
                "##agy_model_picker_btn",
                model_disp,
                model_w,
                22.0,
                model_picker_open.*,
                false,
                true,
            )) {
                model_picker_open.* = !model_picker_open.*;
                if (model_picker_open.*) {
                    provider_picker_open.* = false;
                    mode_picker_open.* = false;
                    conv_picker_open.* = false;
                    effort_flyout_open.* = false;
                    state.syncAgyHubState();
                    session.ensureModelsLoaded();
                    state.syncAgyHubState();
                } else {
                    effort_flyout_open.* = false;
                }
                toggled_picker = true;
            }

            // 5. Remaining spacer + right-aligned `circularActionButton`
            const spacer_w = uic.latch(f32, blk: {
                const rem = bar_inner_w - fixed_used - model_w;
                break :blk if (rem > bar_gap + 1.0) rem - bar_gap else 0.0;
            });
            if (spacer_w > 0.0) {
                uic.spacer(spacer_w);
            }

            if (uic.circularActionButton(
                "##agy_send_or_stop",
                session.is_running_turn,
                can_send,
            )) {
                provider_picker_open.* = false;
                model_picker_open.* = false;
                effort_flyout_open.* = false;
                mode_picker_open.* = false;
                conv_picker_open.* = false;
                if (session.is_running_turn) {
                    session.interruptTurn();
                    uic.invalidateWindow();
                } else if (can_send) {
                    pending_action = .send_prompt;
                }
            }
        }

        if (uic.pass == .input) {
            if (pasted_img_from_tf) |clip_img| {
                _ = state.attachClipboardImageToAgySession(session, clip_img);
                if (uic.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
                uic.markDirty(panel_rect);
                uic.invalidateWindow();
            }
            if (deferred_remove_att) |rm_idx| {
                session.removePendingAttachment(rm_idx);
                if (uic.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
                uic.markDirty(panel_rect);
                uic.invalidateWindow();
            }
        }

        // Dismiss open picker when clicking outside the menu & side flyout
        if (!toggled_picker and !toggled_conv_picker and !toggled_provider_picker) {
            if (provider_picker_open.* and uic.clickedOutside(&.{provider_menu_rect})) {
                provider_picker_open.* = false;
                uic.invalidateWindow();
            }
            if (conv_picker_open.* and uic.clickedOutside(&.{conv_menu_rect})) {
                conv_picker_open.* = false;
                uic.invalidateWindow();
            }
            if (model_picker_open.*) {
                const active_rects: []const skia.c.sk_rect_t = if (effort_flyout_open.*)
                    &.{ model_menu_rect, effort_flyout_rect }
                else
                    &.{model_menu_rect};
                if (uic.clickedOutside(active_rects)) {
                    model_picker_open.* = false;
                    effort_flyout_open.* = false;
                    uic.invalidateWindow();
                }
            }
            if (mode_picker_open.* and uic.clickedOutside(&.{mode_menu_rect})) {
                mode_picker_open.* = false;
                uic.invalidateWindow();
            }
        }
    }

    // Evaluate active `@mention` / `/slash` tokens on current (possibly updated) prompt text
    var mention_items_buf: [7]MentionCandidate = undefined;
    var slash_items_buf: [state_mod.AGY_SLASH_COMMANDS.len]SlashCandidate = undefined;
    const cur_text = prompt.slice();
    const cur_tok = if (uic.focused_id == prompt_wid and
        !provider_picker_open.* and !conv_picker_open.* and !model_picker_open.* and !mode_picker_open.*)
        detectComposerToken(cur_text, getPromptCursorOpt(uic, cur_text.len))
    else
        ComposerToken.none;
    const cur_tok_hash = hashComposerToken(cur_tok);
    const tok_not_dismissed = (cur_tok_hash != 0 and cur_tok_hash != dismissed_tok_hash.*);

    var mention_cands: []const MentionCandidate = &.{};
    var mention_start: usize = 0;
    var mention_end: usize = 0;
    switch (cur_tok) {
        .mention => |m| if (tok_not_dismissed) {
            mention_cands = buildMentionCandidates(state, m.query, &mention_items_buf);
            mention_start = m.start;
            mention_end = m.end;
        },
        else => {},
    }

    var slash_cands: []const SlashCandidate = &.{};
    switch (cur_tok) {
        .slash => |s| if (tok_not_dismissed) {
            slash_cands = buildSlashCandidates(s.query, &slash_items_buf);
        },
        else => {},
    }

    const show_mention = uic.latch(bool, mention_cands.len > 0);
    const mention_count_latched = @min(mention_items_buf.len, uic.latch(usize, mention_cands.len));
    const show_slash = uic.latch(bool, !show_mention and slash_cands.len > 0);
    const slash_count_latched = @min(slash_items_buf.len, uic.latch(usize, slash_cands.len));

    // 4. Floating `"↓ Latest"` / `"↓ Streaming..."` Jump Pill (~10pt above composer)
    const show_jump_pill = uic.latch(
        bool,
        entries.len > 0 and !ss_pinned and
            !provider_picker_open.* and !conv_picker_open.* and !model_picker_open.* and !mode_picker_open.* and
            !show_mention and !show_slash,
    );
    if (show_jump_pill) {
        const pill_lbl = if (session.is_running_turn) "Streaming..." else "Latest";
        const pill_tw = uic.measureTextCached(uic.font_body, pill_lbl);
        const pill_w = @min(panel_w - 28.0, @max(84.0, pill_tw + 32.0));
        const pill_h: f32 = 26.0;
        const pill_rect = skia.Rect.xywh(
            panel_rect.left + (panel_w - pill_w) * 0.5,
            @max(panel_rect.top + header_h + 8.0, panel_rect.bottom - composer_outer_h - pill_h - 10.0),
            pill_w,
            pill_h,
        );
        var jump_ov = uic.overlayBox(pill_rect, .{
            .direction = .row,
            .padding = ui.Padding.all(0),
            .gap = 0,
            .bg_color = skia.Color.rgb(42, 45, 51),
            .border_color = if (session.is_running_turn) uic.theme.accent_hover else skia.Color.rgb(74, 78, 86),
            .border_width = 1.0,
            .corner_radius = 13.0,
        });
        defer jump_ov.end();

        const btn_r = uic.nextRect(0, pill_h);
        const jump_wid = uic.resolveIdAndLabel("##agy_jump_latest").wid;
        const jump_clicked = uic.trackInteraction(jump_wid, btn_r, pill_rect);
        const jump_hov = (uic.hot_id == jump_wid);
        if (jump_hov) uic.setCursor(.pointing_hand);

        if (uic.shouldPaint(btn_r)) {
            if (jump_hov) {
                uic.paint.setStyle(.fill);
                uic.paint.setColor(uic.theme.control_hover);
                uic.canvas.drawRoundRect(btn_r, 13.0, 13.0, uic.paint);
            }
            const fg = if (session.is_running_turn)
                uic.theme.accent_hover
            else if (jump_hov)
                uic.theme.text_primary
            else
                skia.Color.rgb(214, 218, 224);
            uic.drawIcon(.arrow_down, skia.Rect.xywh(btn_r.left + 8.0, btn_r.top + 6.5, 13.0, 13.0), fg);
            uic.paint.setStyle(.fill);
            uic.paint.setColor(fg);
            uic.drawTextCached(uic.font_body, pill_lbl, btn_r.left + 23.0, btn_r.top + 17.5);
        }

        if (jump_clicked) {
            const ss_jump = uic.useState(ui.ScrollState, transcript_scroll_id, .{});
            ss_jump.auto_scroll_pinned = true;
            ss_jump.scroll_to_bottom_frames = 2;
            ss_jump.scroll_y = ss_jump.maxScrollY();
            session.scroll_to_bottom_frames = 2;
            uic.markDirty(panel_rect);
            if (uic.reconciler != null) uic.notifyStateChanged() else uic.invalidateWindow();
        }
    }

    // 5. Floating `@` Mention Autocomplete Popover
    if (show_mention) {
        const m_n = @min(mention_cands.len, mention_count_latched);
        const max_avail_h = @max(80.0, panel_h - header_h - composer_outer_h - 14.0);
        const raw_menu_h = 20.0 + 14.0 + @as(f32, @floatFromInt(@max(m_n, 1))) * 26.0;
        const menu_h = @min(max_avail_h, raw_menu_h);
        const menu_w = @max(180.0, panel_w - 20.0);
        const menu_rect = skia.Rect.xywh(
            panel_rect.left + 10.0,
            @max(panel_rect.top + header_h + 4.0, panel_rect.bottom - composer_outer_h - menu_h - 4.0),
            menu_w,
            menu_h,
        );

        var menu = uic.overlayBox(menu_rect, .{
            .direction = .column,
            .padding = ui.Padding.xy(8, 6),
            .gap = 2,
            .bg_color = uic.theme.bg_card,
            .border_color = BORDER_ELEVATED,
            .border_width = 1.0,
            .corner_radius = 8.0,
        });
        defer menu.end();

        // Compact header row
        {
            const hdr_r = uic.nextRect(0, 18.0);
            if (uic.shouldPaint(hdr_r)) {
                uic.paint.setStyle(.fill);
                uic.paint.setColor(uic.theme.text_muted);
                uic.drawTextCached(uic.font_mono, "@ Mention Context / File", hdr_r.left + 4.0, hdr_r.top + 13.0);
                if (menu_w >= 260.0) {
                    const hint_s = "↑↓ · Tab/↵";
                    const hw = uic.measureTextCached(uic.font_mono, hint_s);
                    uic.drawTextCached(uic.font_mono, hint_s, hdr_r.right - hw - 4.0, hdr_r.top + 13.0);
                }
            }
        }

        const clamped_sel = if (m_n > 0) @min(mention_sel_idx.*, m_n - 1) else 0;
        for (0..mention_count_latched) |idx| {
            var id_g = uic.scopedId(idx);
            defer id_g.end();
            if (idx >= m_n) {
                _ = uic.nextRect(0, 24.0);
                continue;
            }
            const item = mention_cands[idx];
            if (uic.listItem(.{
                .label = item.label,
                .meta = if (panel_w >= 285.0) item.meta else "",
                .icon_text = item.badge,
                .icon_color = item.badge_color,
                .icon_bg = skia.Color.withAlpha(item.badge_color, 34),
                .selected = (idx == clamped_sel),
                .height = 24.0,
                .mono_label = (item.kind != .file),
            })) {
                mention_sel_idx.* = idx;
                applyMentionCompletion(uic, prompt, mention_start, mention_end, item.insert_token);
                uic.focused_id = prompt_wid;
                uic.invalidateWindow();
            }
        }
    }

    // 6. Floating `/` Slash Command Menu Popover
    if (show_slash) {
        const s_n = @min(slash_cands.len, slash_count_latched);
        const max_avail_h = @max(88.0, panel_h - header_h - composer_outer_h - 14.0);
        const list_content_h = @as(f32, @floatFromInt(@max(s_n, 1))) * 26.0 + 4.0;
        const menu_h = @min(max_avail_h, 28.0 + list_content_h);
        const list_h = @max(40.0, menu_h - 28.0);
        const menu_w = @max(180.0, panel_w - 20.0);
        const menu_rect = skia.Rect.xywh(
            panel_rect.left + 10.0,
            @max(panel_rect.top + header_h + 4.0, panel_rect.bottom - composer_outer_h - menu_h - 4.0),
            menu_w,
            menu_h,
        );

        var menu = uic.overlayBox(menu_rect, .{
            .direction = .column,
            .padding = ui.Padding.xy(8, 6),
            .gap = 2,
            .bg_color = uic.theme.bg_card,
            .border_color = BORDER_ELEVATED,
            .border_width = 1.0,
            .corner_radius = 8.0,
        });
        defer menu.end();

        {
            const hdr_r = uic.nextRect(0, 18.0);
            if (uic.shouldPaint(hdr_r)) {
                uic.paint.setStyle(.fill);
                uic.paint.setColor(uic.theme.text_muted);
                uic.drawTextCached(uic.font_mono, "/ Slash Commands", hdr_r.left + 4.0, hdr_r.top + 13.0);
                if (menu_w >= 260.0) {
                    const hint_s = "↑↓ · Tab/↵ run";
                    const hw = uic.measureTextCached(uic.font_mono, hint_s);
                    uic.drawTextCached(uic.font_mono, hint_s, hdr_r.right - hw - 4.0, hdr_r.top + 13.0);
                }
            }
        }

        var slash_scroll = uic.scrollPanel(slash_scroll_id, .{
            .h = .pixels(list_h),
            .padding = ui.Padding.xy(0, 1),
            .gap = 2,
            .bg_color = skia.Color.transparent,
        });
        defer slash_scroll.end();

        const clamped_sel = if (s_n > 0) @min(slash_sel_idx.*, s_n - 1) else 0;
        for (0..slash_count_latched) |idx| {
            var id_g = uic.scopedId(idx);
            defer id_g.end();
            if (idx >= s_n) {
                _ = uic.nextRect(0, 25.0);
                continue;
            }
            const item = slash_cands[idx];
            if (drawSlashCommandRow(
                uic,
                "##slash_row",
                item.spec.cmd,
                item.spec.args_hint,
                item.spec.description,
                idx == clamped_sel,
                panel_w >= 460.0,
            )) {
                slash_sel_idx.* = idx;
                pending_action = .{ .execute_slash = item.spec.cmd };
                uic.focused_id = prompt_wid;
                uic.invalidateWindow();
            }
        }
    }

    // 7. Floating Searchable Conversation History Picker Overlay
    const show_conv_picker = uic.latch(bool, conv_picker_open.*);
    if (show_conv_picker) {
        const all_convs = session.availableConversations();
        const ws_count = session.workspaceConversationCount();
        const active_cid = session.conversationId();

        var ov = uic.beginSearchableOverlay(conv_menu_rect, .{
            .input_id = "##conv_picker_search",
            .box = .{
                .direction = .column,
                .padding = ui.Padding.xy(8, 8),
                .gap = 6,
                .bg_color = uic.theme.bg_card,
                .border_color = BORDER_ELEVATED,
                .border_width = 1.0,
                .corner_radius = 10.0,
            },
        });
        defer ov.end();

        // Top filter & action bar (24pt)
        {
            const top_inner_w = @max(140.0, (conv_menu_rect.right - conv_menu_rect.left) - 16.0);
            const compact_bar = (top_inner_w < 250.0);
            var top_bar = uic.row(.{
                .h = .pixels(24.0),
                .gap = if (compact_bar) 4 else 5,
            });
            defer top_bar.end();

            const ws_lbl = if (compact_bar)
                uic.fmt("WS ({d})##conv_flt_ws", .{ws_count})
            else
                uic.fmt("Workspace ({d})##conv_flt_ws", .{ws_count});
            if (uic.chip(ws_lbl, .{
                .min_w = if (compact_bar) 56.0 else 86.0,
                .h = 22.0,
                .pad_x = if (compact_bar) 6.0 else 8.0,
                .active = conv_filter_workspace.*,
                .bordered = true,
            })) {
                conv_filter_workspace.* = true;
                conv_sel_idx.* = 0;
                uic.invalidateWindow();
            }

            const all_lbl = uic.fmt("All ({d})##conv_flt_all", .{all_convs.len});
            if (uic.chip(all_lbl, .{
                .min_w = if (compact_bar) 48.0 else 54.0,
                .h = 22.0,
                .pad_x = if (compact_bar) 6.0 else 8.0,
                .active = !conv_filter_workspace.*,
                .bordered = true,
            })) {
                conv_filter_workspace.* = false;
                conv_sel_idx.* = 0;
                uic.invalidateWindow();
            }

            if (uic.availableWidth() > 78.0) {
                uic.fillSpacer(72.0);
            }

            if (uic.chip(if (compact_bar) "+##conv_picker_new" else "+ New##conv_picker_new", .{
                .w = if (compact_bar) 26.0 else 48.0,
                .h = 22.0,
                .bordered = true,
            })) {
                conv_picker_open.* = false;
                pending_action = .reset_conversation;
                uic.focused_id = prompt_wid;
                uic.invalidateWindow();
            }

            if (uic.toolbarIconBtn("##conv_picker_refresh", .refresh, 22.0, 22.0, true, null)) {
                refreshConversationsPreserveDemo(state, session);
                if (uic.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
                uic.invalidateWindow();
            }
        }

        // Inline Search Box (`"Filter conversations..."`)
        const search_tf = ov.searchInput(
            conv_search,
            "Filter conversations...",
            .{
                .w = .fill,
                .h = 26.0,
                .use_body_font = true,
            },
            conv_sel_idx,
        );

        const filter_q = std.mem.trim(u8, conv_search.slice(), " \t\r\n");
        var matched_indices: [agy_client.MaxConversations]usize = undefined;
        var matched_count: usize = 0;
        for (all_convs, 0..) |*conv, c_idx| {
            if (conv_filter_workspace.* and !conv.matches_cwd) continue;
            if (filter_q.len > 0) {
                const title_hit = ui.fuzzyScore(conv.title(), filter_q) != null;
                const ws_hit = ui.fuzzyScore(conv.workspaceBasename(), filter_q) != null;
                if (!title_hit and !ws_hit) continue;
            }
            if (matched_count < matched_indices.len) {
                matched_indices[matched_count] = c_idx;
                matched_count += 1;
            }
        }

        // Keyboard navigation (`↑`, `↓`, `Enter`, `Esc`)
        switch (ov.pollNavigation(conv_sel_idx, matched_count)) {
            .dismissed => {
                conv_picker_open.* = false;
                uic.focused_id = prompt_wid;
            },
            .submitted => |sel_opt| if (sel_opt) |sel| {
                const chosen_idx = matched_indices[sel];
                const cid = all_convs[chosen_idx].id();
                var op = PendingAgentAction{ .load_conversation = .{} };
                const cn = @min(cid.len, op.load_conversation.id_buf.len);
                @memcpy(op.load_conversation.id_buf[0..cn], cid[0..cn]);
                op.load_conversation.id_len = @intCast(cn);
                pending_action = op;
                conv_picker_open.* = false;
                uic.focused_id = prompt_wid;
            },
            .none => {},
        }

        const latched_matched_count = uic.latch(usize, matched_count);
        const clamped_conv_sel = if (matched_count > 0) @min(conv_sel_idx.*, matched_count - 1) else 0;
        const list_h = @max(60.0, conv_menu_h - 78.0);

        var list_scroll = uic.scrollPanel(picker_scroll_id, .{
            .h = .pixels(list_h),
            .padding = ui.Padding.xy(2, 2),
            .gap = 5,
            .bg_color = skia.Color.transparent,
        });
        defer list_scroll.end();

        if (latched_matched_count == 0) {
            const msg = if (!session.conversations_fetched)
                (if (session.provider == .codex) "Fetching conversations from Codex..." else "Fetching conversations from Antigravity Hub...")
            else if (filter_q.len > 0)
                "No conversations match your filter."
            else if (conv_filter_workspace.*)
                "No conversations found for this workspace."
            else
                "No past conversations found.";
            const empty_r = uic.nextRect(0, 60.0);
            uic.emptyStateHero(empty_r, msg, "", null);
        } else {
            for (0..latched_matched_count) |m_idx| {
                const c_idx = if (m_idx < matched_count) matched_indices[m_idx] else 0;
                if (c_idx >= all_convs.len) {
                    _ = uic.nextRect(0, 42.0);
                    continue;
                }
                const conv = &all_convs[c_idx];
                var c_scope = uic.scopedId(c_idx);
                defer c_scope.end();

                const is_cur = (active_cid.len > 0 and std.mem.eql(u8, conv.id(), active_cid));
                const is_kbd_sel = (m_idx == clamped_conv_sel and (search_tf.focused or filter_q.len > 0));
                if (drawConversationSummaryRowEx(uic, "##picker_conv_row", conv, is_cur, is_kbd_sel)) {
                    conv_picker_open.* = false;
                    var op = PendingAgentAction{ .load_conversation = .{} };
                    const cid = conv.id();
                    const cn = @min(cid.len, op.load_conversation.id_buf.len);
                    @memcpy(op.load_conversation.id_buf[0..cn], cid[0..cn]);
                    op.load_conversation.id_len = @intCast(cn);
                    pending_action = op;
                    uic.focused_id = prompt_wid;
                }
            }
        }
    }

    // 7b. Floating Provider Switcher Menu (`Antigravity` / `OpenAI Codex`)
    const show_provider_picker = uic.latch(bool, provider_picker_open.*);
    if (show_provider_picker) {
        var menu = uic.overlayBox(provider_menu_rect, .{
            .direction = .column,
            .padding = ui.Padding.xy(6, 6),
            .gap = 2,
            .bg_color = uic.theme.bg_card,
            .border_color = BORDER_ELEVATED,
            .border_width = 1.0,
            .corner_radius = 8.0,
        });
        defer menu.end();

        if (uic.menuItem("Antigravity (agy)##prov_agy", session.provider == .antigravity)) {
            provider_picker_open.* = false;
            if (session.provider != .antigravity) {
                pending_action = .{ .switch_provider = .antigravity };
            }
            uic.invalidateWindow();
        }
        if (uic.menuItem("OpenAI Codex##prov_codex", session.provider == .codex)) {
            provider_picker_open.* = false;
            if (session.provider != .codex) {
                pending_action = .{ .switch_provider = .codex };
            }
            uic.invalidateWindow();
        }
    }

    // 8. Floating Model Picker Popup Menu + Side Effort Flyout (`Low` .. `Max`)
    const show_model_picker = uic.latch(bool, model_picker_open.*);
    if (show_model_picker) {
        const active_base = session.activeBaseModelLabel();
        const cur_eff_txt = switch (session.effort) {
            .low => "Low",
            .medium => "Med",
            .high => "High",
            .xhigh => "XHigh",
            .max => "Max",
        };

        {
            var menu = uic.overlayBox(model_menu_rect, .{
                .direction = .column,
                .padding = ui.Padding.xy(5, 5),
                .gap = 2,
                .bg_color = uic.theme.bg_card,
                .border_color = BORDER_ELEVATED,
                .border_width = 1.0,
                .corner_radius = 8.0,
            });
            defer menu.end();

            {
                var prov_tabs = uic.row(.{
                    .h = .pixels(26.0),
                    .gap = 4.0,
                    .padding = ui.Padding.xy(2, 2),
                });
                defer prov_tabs.end();

                const tab_w = @max(60.0, (model_menu_w - 18.0) * 0.5);
                if (drawComposerPill(uic, "##mp_tab_agy", "Antigravity", tab_w, 22.0, session.provider == .antigravity, false, false)) {
                    if (session.provider != .antigravity) {
                        effort_flyout_open.* = false;
                        pending_action = .{ .switch_provider = .antigravity };
                        uic.invalidateWindow();
                    }
                }
                if (drawComposerPill(uic, "##mp_tab_codex", "Codex", tab_w, 22.0, session.provider == .codex, session.provider == .codex, false)) {
                    if (session.provider != .codex) {
                        effort_flyout_open.* = false;
                        pending_action = .{ .switch_provider = .codex };
                        uic.invalidateWindow();
                    }
                }
            }

            const before_fams_rects = uic.pass_rect_count;
            if (uic.pass == .paint and mutated_entries_in_input.*) {
                const safe_fam_rects = @min(model_fam_rects.*, 256);
                for (0..safe_fam_rects) |_| {
                    _ = uic.nextRect(0, 0);
                }
            } else {
                for (families, 0..) |fam, idx| {
                    var id_guard = uic.scopedId(idx);
                    defer id_guard.end();

                    const is_sel = std.mem.eql(u8, fam.base_label, active_base);
                    const is_flyout_row = (effort_flyout_open.* and effort_flyout_row.* == idx);
                    const row_res = uic.menuItemWithSubtrigger(
                        uic.fmt("{s}##model_fam", .{fam.base_label}),
                        fam.base_label,
                        is_sel,
                        if (is_sel) cur_eff_txt else "High",
                        is_flyout_row,
                    );

                    if (row_res.subtrigger_hovered and uic.pass == .input) {
                        if (!effort_flyout_open.* or effort_flyout_row.* != idx) {
                            effort_flyout_open.* = true;
                            effort_flyout_row.* = idx;
                            uic.invalidateWindow();
                        }
                    }
                    if (row_res.subtrigger_clicked) {
                        if (effort_flyout_open.* and effort_flyout_row.* == idx) {
                            effort_flyout_open.* = false;
                        } else {
                            effort_flyout_open.* = true;
                            effort_flyout_row.* = idx;
                        }
                        uic.invalidateWindow();
                    } else if (row_res.row_clicked) {
                        session.selectModelFamilyAndEffort(fam.base_label, session.effort);
                        model_picker_open.* = false;
                        effort_flyout_open.* = false;
                        state.setStatusNotice(uic.fmt("Model: {s}", .{session.activeModelLabel()}));
                        uic.invalidateWindow();
                    }
                }
            }
            if (uic.pass == .input) {
                model_fam_rects.* = uic.pass_rect_count - before_fams_rects;
            }
        }

        const show_effort_flyout = uic.latch(bool, effort_flyout_open.* and clamped_row < families.len);
        if (show_effort_flyout) {
            const is_codex_eff = uic.latch(bool, session.provider == .codex);
            const target_family = if (clamped_row < families.len) families[clamped_row].base_label else active_base;
            const is_target_active = std.mem.eql(u8, target_family, active_base);

            var flyout = uic.overlayBox(effort_flyout_rect, .{
                .direction = .column,
                .padding = ui.Padding.xy(5, 5),
                .gap = 2,
                .bg_color = uic.theme.bg_card,
                .border_color = BORDER_ELEVATED,
                .border_width = 1.0,
                .corner_radius = 8.0,
            });
            defer flyout.end();

            if (is_codex_eff) {
                if (uic.menuItem("Max##eff_max", is_target_active and session.effort == .max)) {
                    session.selectModelFamilyAndEffort(target_family, .max);
                    effort_flyout_open.* = false;
                    model_picker_open.* = false;
                    state.setStatusNotice(uic.fmt("{s} · Max", .{target_family}));
                    uic.invalidateWindow();
                }
                if (uic.menuItem("XHigh##eff_xhigh", is_target_active and session.effort == .xhigh)) {
                    session.selectModelFamilyAndEffort(target_family, .xhigh);
                    effort_flyout_open.* = false;
                    model_picker_open.* = false;
                    state.setStatusNotice(uic.fmt("{s} · XHigh", .{target_family}));
                    uic.invalidateWindow();
                }
            }
            if (uic.menuItem("High##eff_high", is_target_active and session.effort == .high)) {
                session.selectModelFamilyAndEffort(target_family, .high);
                effort_flyout_open.* = false;
                model_picker_open.* = false;
                state.setStatusNotice(uic.fmt("{s} · High", .{target_family}));
                uic.invalidateWindow();
            }
            if (uic.menuItem("Medium##eff_med", is_target_active and session.effort == .medium)) {
                session.selectModelFamilyAndEffort(target_family, .medium);
                effort_flyout_open.* = false;
                model_picker_open.* = false;
                state.setStatusNotice(uic.fmt("{s} · Medium", .{target_family}));
                uic.invalidateWindow();
            }
            if (uic.menuItem("Low##eff_low", is_target_active and session.effort == .low)) {
                session.selectModelFamilyAndEffort(target_family, .low);
                effort_flyout_open.* = false;
                model_picker_open.* = false;
                state.setStatusNotice(uic.fmt("{s} · Low", .{target_family}));
                uic.invalidateWindow();
            }
        }
    }

    // 9. Floating Mode Picker Popup Menu (`Plan` / `Fast` / `Auto`)
    const show_mode_picker = uic.latch(bool, mode_picker_open.*);
    if (show_mode_picker) {
        var menu = uic.overlayBox(mode_menu_rect, .{
            .direction = .column,
            .padding = ui.Padding.xy(6, 6),
            .gap = 2,
            .bg_color = uic.theme.bg_card,
            .border_color = BORDER_ELEVATED,
            .border_width = 1.0,
            .corner_radius = 8.0,
        });
        defer menu.end();

        if (uic.menuItem("Plan##mode_plan", session.mode == .plan)) {
            session.mode = .plan;
            mode_picker_open.* = false;
            uic.invalidateWindow();
        }
        if (uic.menuItem("Fast (Accept Edits)##mode_fast", session.mode == .accept_edits)) {
            session.mode = .accept_edits;
            mode_picker_open.* = false;
            uic.invalidateWindow();
        }
        if (uic.menuItem("Auto##mode_auto", session.mode == .auto)) {
            session.mode = .auto;
            mode_picker_open.* = false;
            uic.invalidateWindow();
        }
    }

    // Execute deferred state-mutating actions at the end of `Pass.input`
    if (uic.pass == .input) {
        const pre_len = session.chatEntries().len;
        const pre_provider = session.provider;
        switch (pending_action) {
            .none => {},
            .switch_provider => |prov| {
                state.switchAgentSessionProvider(session, prov);
                if (model_picker_open.*) {
                    session.ensureModelsLoaded();
                }
            },
            .reset_conversation => {
                session.resetConversation();
                uic.invalidateWindow();
            },
            .load_conversation => |lc| {
                const cid = lc.id_buf[0..@min(@as(usize, lc.id_len), lc.id_buf.len)];
                state.loadAgyConversationInto(session, cid, agent_slot_opt);
                if (pane_idx_opt != null) uic.focused_id = prompt_wid;
            },
            .send_prompt => {
                state.sendAgyPromptFromSession(session, prompt, agent_slot_opt);
                syncPromptCursor(uic, prompt, prompt.len);
            },
            .send_starter_explain => {
                setPromptTextAndMoveCursorToEnd(uic, prompt, "Explain how this code works concisely.");
                state.sendAgyPromptFromSession(session, prompt, agent_slot_opt);
                syncPromptCursor(uic, prompt, prompt.len);
            },
            .send_starter_diagnostics => {
                state.sendAgyDiagnosticsPrompt();
            },
            .send_starter_review => {
                setPromptTextAndMoveCursorToEnd(uic, prompt, "Review this code for edge cases, bugs, or performance improvements.");
                state.sendAgyPromptFromSession(session, prompt, agent_slot_opt);
                syncPromptCursor(uic, prompt, prompt.len);
            },
            .execute_slash => |cmd| {
                _ = state.executeAgySlashCommand(session, prompt, agent_slot_opt, cmd);
                if (session.open_picker_requested) {
                    session.open_picker_requested = false;
                    provider_picker_open.* = false;
                    conv_picker_open.* = true;
                    conv_search.clear();
                    conv_sel_idx.* = 0;
                    uic.focused_id = conv_search_wid;
                }
                syncPromptCursor(uic, prompt, prompt.len);
            },
            .submit_question => |skip_all| {
                state.submitAgyQuestionResponseFor(session, skip_all);
            },
            .handoff_tui => state.handoffAgySessionToTerminal(session),
            .new_agent_side => state.createAgentBuffer(true),
            .install_cli => _ = state.startAgentCliInstallForSession(session, "", false),
            .cancel_cli_install => state.cancelAgentCliInstall(),
        }
        const post_len = session.chatEntries().len;
        if (post_len != pre_len or session.provider != pre_provider or
            pending_action == .reset_conversation or pending_action == .load_conversation or pending_action == .switch_provider)
        {
            if (uic.reconciler != null) {
                uic.notifyStateChanged();
                uic.markDirty(panel_rect);
            } else {
                mutated_entries_in_input.* = true;
                uic.markDirty(panel_rect);
                uic.invalidateWindow();
            }
        }

        if (session.hasInFlightIo() or
            (session.is_running_turn and !session.pending_question.active) or
            session.active_poll_frames > 0 or
            session.scroll_to_bottom_frames > 0)
        {
            if (uic.platform_ctx) |pctx| pctx.needs_continuous_redraw = true;
        }
    }
}

// ============================================================================
// Comprehensive Unit Tests
// ============================================================================

fn initTestEditorState(pctx: *platform.PlatformContext) !*EditorState {
    const state = try std.testing.allocator.create(EditorState);
    state.* = .{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    state.initResources(pctx);
    return state;
}

fn renderAgentPanelFrame(
    state: *EditorState,
    pctx: *platform.PlatformContext,
    comptime buildFn: anytype,
) bool {
    return ui.runSettledTwoPhaseFrame(&state.ui_ctx, pctx, &state.frame_arena, &state.reconciler, false, state, buildFn);
}

test "agent_panel: token detection, mention ranking, slash filtering, and width-adaptive labels" {
    // 1. Token detection
    switch (detectComposerToken("", null)) {
        .none => {},
        else => return error.TestUnexpectedResult,
    }
    switch (detectComposerToken("/", null)) {
        .slash => |s| try std.testing.expectEqualStrings("", s.query),
        else => return error.TestUnexpectedResult,
    }
    switch (detectComposerToken("/pl", null)) {
        .slash => |s| try std.testing.expectEqualStrings("pl", s.query),
        else => return error.TestUnexpectedResult,
    }
    switch (detectComposerToken("/plan build", null)) {
        .none => {},
        else => return error.TestUnexpectedResult,
    }
    switch (detectComposerToken("Check @car", null)) {
        .mention => |m| {
            try std.testing.expectEqualStrings("car", m.query);
            try std.testing.expectEqual(@as(usize, 6), m.start);
            try std.testing.expectEqual(@as(usize, 10), m.end);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (detectComposerToken("email@example.com", null)) {
        .none => {},
        else => return error.TestUnexpectedResult,
    }
    switch (detectComposerToken("@cards ", null)) {
        .none => {},
        else => return error.TestUnexpectedResult,
    }

    // 2. Slash candidate filtering
    var slash_out: [state_mod.AGY_SLASH_COMMANDS.len]SlashCandidate = undefined;
    const all_slash = buildSlashCandidates("", &slash_out);
    try std.testing.expectEqual(state_mod.AGY_SLASH_COMMANDS.len, all_slash.len);
    const plan_slash = buildSlashCandidates("pl", &slash_out);
    try std.testing.expect(plan_slash.len >= 1);
    try std.testing.expectEqualStrings("/plan", plan_slash[0].spec.cmd);

    // 3. Mention ranking with workspace files
    const surface = try skia.Surface.initRasterN32Premul(640, 800);
    defer surface.deinit();
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 640.0, .height = 800.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    const state = try initTestEditorState(&pctx);
    defer {
        state.deinitResources();
        std.testing.allocator.destroy(state);
    }
    state.registerDiscoveredWorkspaceFile("vendor/libfoo/foo_helper.zig");
    state.registerDiscoveredWorkspaceFile("assets/zig/lib/std/foo_helper.zig");
    state.registerDiscoveredWorkspaceFile("src/ui/cards.zig");
    state.registerDiscoveredWorkspaceFile("src/app/foo_helper.zig");
    state.registerDiscoveredWorkspaceFile("src/app/open_first_match.zig");
    state.registerDiscoveredWorkspaceFile("src/app/closed_first_match.zig");
    for (state.workspaceFiles(), 0..) |wf, idx| {
        if (std.mem.eql(u8, wf.path, "src/app/open_first_match.zig")) {
            state.openFile(idx);
            break;
        }
    }

    var m_out: [7]MentionCandidate = undefined;
    const default_m = buildMentionCandidates(state, "", &m_out);
    try std.testing.expectEqual(@as(usize, 7), default_m.len);
    try std.testing.expectEqual(MentionKind.selection, default_m[0].kind);
    try std.testing.expectEqual(MentionKind.diagnostics, default_m[1].kind);
    try std.testing.expectEqual(MentionKind.terminal, default_m[2].kind);

    const card_m = buildMentionCandidates(state, "cards", &m_out);
    try std.testing.expect(card_m.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, card_m[0].insert_token, "cards.zig") != null);

    // `@diag` prioritizes @diagnostics at top
    const diag_m = buildMentionCandidates(state, "diag", &m_out);
    try std.testing.expect(diag_m.len >= 1);
    try std.testing.expectEqual(MentionKind.diagnostics, diag_m[0].kind);

    // First-party workspace files (+45) rank strictly above vendor/ and assets/zig/lib/
    try std.testing.expect(!isFirstPartyWorkspacePath("vendor/libfoo/foo_helper.zig"));
    try std.testing.expect(!isFirstPartyWorkspacePath("assets/zig/lib/std/foo_helper.zig"));
    try std.testing.expect(isFirstPartyWorkspacePath("src/app/foo_helper.zig"));
    const fp_m = buildMentionCandidates(state, "foo_helper", &m_out);
    try std.testing.expect(fp_m.len >= 2);
    try std.testing.expectEqualStrings("src/app/foo_helper.zig", fp_m[0].insert_token);
    try std.testing.expectEqualStrings("assets/zig/lib/std/foo_helper.zig", fp_m[1].insert_token);

    // Open buffer (+25) ranks strictly above closed sibling first-party file
    const open_m = buildMentionCandidates(state, "first_match", &m_out);
    try std.testing.expect(open_m.len >= 2);
    try std.testing.expectEqualStrings("src/app/open_first_match.zig", open_m[0].insert_token);
}

test "agent_panel: 2-phase Pass.input == Pass.paint determinism across widths (260pt, 340pt, 640pt), demo transcript, question, @mention, /slash, history, and jump pill" {
    const surface = try skia.Surface.initRasterN32Premul(800, 900);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 800.0, .height = 900.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    const state = try initTestEditorState(&pctx);
    defer {
        state.deinitResources();
        std.testing.allocator.destroy(state);
    }
    state.registerDiscoveredWorkspaceFile("src/ui/cards.zig");
    state.registerDiscoveredWorkspaceFile("src/app/views/agent_panel.zig");

    const SidePanelHarness = struct {
        fn render(st: *EditorState, ctx: *platform.PlatformContext) void {
            _ = ctx;
            var outer = st.ui_ctx.row(.{ .h = .pixels(900.0), .gap = 0 });
            defer outer.end();
            build(st, 900.0);
        }
    };
    const SplitBufferHarness = struct {
        fn render(st: *EditorState, ctx: *platform.PlatformContext) void {
            _ = ctx;
            var outer = st.ui_ctx.box(.{ .direction = .column, .w = .pixels(640.0), .h = .pixels(900.0), .gap = 0 });
            defer outer.end();
            buildBuffer(st, 0, 0, 900.0);
        }
    };

    const prompt_wid = ui.scopedIdPath(&.{"agy_agent_panel"}, "##agy_prompt_input");

    // 1. Empty state across 260pt (narrow) and 340pt (default)
    const widths = [_]f32{ 260.0, 340.0 };
    for (widths) |w| {
        state.doc.agent_panel_width = w;
        pctx.force_full_redraw = true;
        try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
        try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    }

    // 2. Demo transcript at 260pt, 340pt, and 640pt split buffer
    _ = state.ensureAgentSlot(0);
    state.agy.seedDemoShowcase(.rich_conversation, state.workspaceRoot());
    state.agent_sessions[0].seedDemoShowcase(.rich_conversation, state.workspaceRoot());
    for (widths) |w| {
        state.doc.agent_panel_width = w;
        pctx.force_full_redraw = true;
        try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
        try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    }
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SplitBufferHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // 3. Scroll up to reveal floating "↓ Latest" jump pill and verify determinism
    state.doc.agent_panel_width = 340.0;
    {
        var g = state.ui_ctx.scopedState("agy_agent_panel");
        const ss = state.ui_ctx.useState(ui.ScrollState, "agy_transcript_scroll", .{});
        ss.content_height = 1400.0;
        ss.viewport_height = 500.0;
        ss.scrollToY(120.0);
        g.end();
    }
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // 4. @mention popover + Tab acceptance without submitting
    state.ui_ctx.focused_id = prompt_wid;
    state.agy_prompt.set("@cards");
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    pctx.pushKeyEvent(.{ .key = .tab });
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    try std.testing.expect(std.mem.startsWith(u8, state.agy_prompt.slice(), "@src/ui/cards.zig "));

    // 5. /slash command menu popover + Tab execution of `/plan`
    state.agy.mode = .accept_edits;
    state.ui_ctx.focused_id = prompt_wid;
    state.agy_prompt.set("/pl");
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    pctx.pushKeyEvent(.{ .key = .tab });
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    try std.testing.expectEqual(agy_client.AgyMode.plan, state.agy.mode);
    try std.testing.expect(state.agy_prompt.isEmpty());

    // 6. Prompt history recall (`ArrowUp` -> `ArrowDown`)
    state.agy.recordPromptHistory("First test prompt");
    state.agy.recordPromptHistory("Second test prompt");
    state.ui_ctx.focused_id = prompt_wid;
    pctx.pushKeyEvent(.{ .key = .up });
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    try std.testing.expectEqualStrings("Second test prompt", state.agy_prompt.slice());

    pctx.pushKeyEvent(.{ .key = .up });
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    try std.testing.expectEqualStrings("First test prompt", state.agy_prompt.slice());

    pctx.pushKeyEvent(.{ .key = .down });
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqualStrings("Second test prompt", state.agy_prompt.slice());

    pctx.pushKeyEvent(.{ .key = .down });
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expect(state.agy_prompt.isEmpty());

    // 7. Searchable History Picker overlay (open + search filter + Escape close)
    state.agy.open_picker_requested = true;
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    pctx.pushTextInput("Charcoal");
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    pctx.pushKeyEvent(.{ .key = .escape });
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // 8. Pending question card determinism
    state.agy.seedDemoShowcase(.pending_question, state.workspaceRoot());
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // 9. Clicking `+` (reset conversation) during Pass.input maintains Pass.input == Pass.paint
    pctx.mouse_x = 278.0; // near header `+` button at 340pt width
    pctx.mouse_y = 18.0;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    pctx.clearFrameInput();
    pctx.mouse_down = false;
    pctx.mouse_released = true;
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
}

test "agent_panel: multi-provider switcher (Antigravity + Codex), Model Picker provider tabs, 5-level Codex effort flyout, and 2-phase determinism" {
    const surface = try skia.Surface.initRasterN32Premul(800, 900);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 800.0, .height = 900.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    const state = try initTestEditorState(&pctx);
    defer {
        state.deinitResources();
        std.testing.allocator.destroy(state);
    }

    const SidePanelHarness = struct {
        fn render(st: *EditorState, ctx: *platform.PlatformContext) void {
            _ = ctx;
            var outer = st.ui_ctx.row(.{ .h = .pixels(900.0), .gap = 0 });
            defer outer.end();
            build(st, 900.0);
        }
    };
    const SplitBufferHarness = struct {
        fn render(st: *EditorState, ctx: *platform.PlatformContext) void {
            _ = ctx;
            var outer = st.ui_ctx.box(.{ .direction = .column, .w = .pixels(640.0), .h = .pixels(900.0), .gap = 0 });
            defer outer.end();
            buildBuffer(st, 0, 0, 900.0);
        }
    };

    // 1. Slash command provider switching: `/codex`, `/provider`, `/provider codex`
    try std.testing.expectEqual(agy_client.AgentProvider.antigravity, state.agy.provider);
    try std.testing.expect(state.executeAgySlashCommand(&state.agy, &state.agy_prompt, null, "/codex"));
    try std.testing.expectEqual(agy_client.AgentProvider.codex, state.agy.provider);
    try std.testing.expect(state.agy.model_count >= 1);

    try std.testing.expect(state.executeAgySlashCommand(&state.agy, &state.agy_prompt, null, "/provider"));
    try std.testing.expectEqual(agy_client.AgentProvider.antigravity, state.agy.provider);

    try std.testing.expect(state.executeAgySlashCommand(&state.agy, &state.agy_prompt, null, "/provider codex"));
    try std.testing.expectEqual(agy_client.AgentProvider.codex, state.agy.provider);
    try std.testing.expect(state.agy.model_count >= 1);

    // 2. Render `.codex` rich showcase across 260pt (narrow CDX badge), 340pt (Codex badge), and 640pt split buffer
    _ = state.ensureAgentSlot(0);
    state.agent_sessions[0].setProvider(.codex);
    state.agy.seedDemoShowcase(.rich_conversation, state.workspaceRoot());
    state.agent_sessions[0].seedDemoShowcase(.rich_conversation, state.workspaceRoot());

    for ([_]f32{ 260.0, 340.0 }) |w| {
        state.doc.agent_panel_width = w;
        pctx.force_full_redraw = true;
        try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
        try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
    }
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SplitBufferHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // 3. Open Provider Switcher popover at 340pt width and verify 2-phase determinism
    state.doc.agent_panel_width = 340.0;
    {
        var g = state.ui_ctx.scopedState("agy_agent_panel");
        const p_open = state.ui_ctx.useState(bool, "provider_picker_open", false);
        p_open.* = true;
        g.end();
    }
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // 4. Close Provider Picker, open Model Picker + 5-level Codex Effort Flyout, and verify 2-phase determinism
    {
        var g = state.ui_ctx.scopedState("agy_agent_panel");
        const p_open = state.ui_ctx.useState(bool, "provider_picker_open", false);
        const m_open = state.ui_ctx.useState(bool, "model_picker_open", false);
        const e_open = state.ui_ctx.useState(bool, "effort_flyout_open", false);
        const e_row = state.ui_ctx.useState(usize, "effort_flyout_row", 0);
        p_open.* = false;
        m_open.* = true;
        e_open.* = true;
        e_row.* = 0;
        g.end();
    }
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, SidePanelHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
}

test "agent_panel: buildBuffer isolates StateStore scope across simultaneous split panes and avoids rect replay clobber" {
    const surface = try skia.Surface.initRasterN32Premul(1200, 900);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 1200.0, .height = 900.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    const state = try initTestEditorState(&pctx);
    defer {
        state.deinitResources();
        std.testing.allocator.destroy(state);
    }

    _ = state.ensureAgentSlot(0);
    _ = state.ensureAgentSlot(1);
    state.agent_sessions[0].seedDemoShowcase(.rich_conversation, state.workspaceRoot());
    state.agent_sessions[1].setProvider(.codex);
    state.agent_sessions[1].resetConversation();

    // Open `model_picker_open` ONLY on pane 0 / slot 0
    {
        var g0 = state.ui_ctx.scopedState("agy_agent_buf");
        defer g0.end();
        var g0_inst = state.ui_ctx.scopedState("pane_0_slot_0");
        defer g0_inst.end();
        state.ui_ctx.useState(bool, "model_picker_open", false).* = true;
    }

    const DualSplitHarness = struct {
        fn render(st: *EditorState, ctx: *platform.PlatformContext) void {
            _ = ctx;
            var outer = st.ui_ctx.row(.{ .h = .pixels(900.0), .gap = 0 });
            defer outer.end();
            {
                var p0 = st.ui_ctx.box(.{ .direction = .column, .w = .pixels(600.0), .h = .pixels(900.0), .gap = 0 });
                defer p0.end();
                buildBuffer(st, 0, 0, 900.0);
            }
            {
                var p1 = st.ui_ctx.box(.{ .direction = .column, .w = .pixels(600.0), .h = .pixels(900.0), .gap = 0 });
                defer p1.end();
                buildBuffer(st, 1, 1, 900.0);
            }
        }
    };

    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, DualSplitHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Verify independent `model_picker_open` and `scroll_body_rects` across pane 0 and pane 1
    var rect_cnt_0: usize = 0;
    var rect_cnt_1: usize = 0;
    var picker_0: bool = false;
    var picker_1: bool = true;
    {
        var g = state.ui_ctx.scopedState("agy_agent_buf");
        defer g.end();
        {
            var g0 = state.ui_ctx.scopedState("pane_0_slot_0");
            defer g0.end();
            rect_cnt_0 = state.ui_ctx.useState(usize, "scroll_body_rects", 0).*;
            picker_0 = state.ui_ctx.useState(bool, "model_picker_open", false).*;
        }
        {
            var g1 = state.ui_ctx.scopedState("pane_1_slot_1");
            defer g1.end();
            rect_cnt_1 = state.ui_ctx.useState(usize, "scroll_body_rects", 0).*;
            picker_1 = state.ui_ctx.useState(bool, "model_picker_open", false).*;
        }
    }
    try std.testing.expect(picker_0);
    try std.testing.expect(!picker_1);
    try std.testing.expect(rect_cnt_0 != rect_cnt_1);
    try std.testing.expect(rect_cnt_0 > rect_cnt_1);
}

fn drawMobileCliInstallBanner(
    uic: *ui.Context,
    state: *EditorState,
    prov: agy_client.AgentProvider,
    is_busy_latched: bool,
    panel_w: f32,
) ?PendingAgentAction {
    var banner = uic.box(.{
        .direction = .row,
        .h = .pixels(64.0),
        .padding = ui.Padding.xy(10, 8),
        .gap = 8,
        .bg_color = SURFACE_USER_BUBBLE,
        .border_color = BORDER_ELEVATED,
        .border_edges = .bottom_only,
    });
    defer banner.end();

    const btn_w: f32 = if (is_busy_latched) 68.0 else 96.0;
    const text_col_w = uic.latch(f32, @max(80.0, panel_w - 28.0 - btn_w));
    {
        var col = uic.box(.{
            .direction = .column,
            .w = .pixels(text_col_w),
            .h = .pixels(46.0),
            .gap = 2,
        });
        defer col.end();

        const title_r = uic.nextRect(text_col_w, 20.0);
        const sub_r = uic.nextRect(text_col_w, 18.0);
        if (uic.shouldPaint(title_r)) {
            const title_txt: []const u8 = if (is_busy_latched)
                "Downloading upstream CLI..."
            else if (prov == .codex)
                "Codex CLI not installed"
            else
                "Antigravity CLI not installed";
            uic.paint.setStyle(.fill);
            uic.paint.setColor(uic.theme.text_primary);
            uic.drawTextCached(uic.font_body, ui.elideTextToWidth(uic, uic.font_body, title_txt, text_col_w), title_r.left, title_r.top + 14.0);
        }
        if (uic.shouldPaint(sub_r)) {
            const raw_sub: []const u8 = if (is_busy_latched)
                (if (state.agent_pkg_installer.last_line.len > 0) state.agent_pkg_installer.last_line.slice() else "Fetching linux-arm64 release...")
            else
                "Tap Install or run /install to pull upstream binary";
            uic.paint.setStyle(.fill);
            uic.paint.setColor(uic.theme.text_muted);
            uic.drawTextCached(uic.font_mono, ui.elideTextToWidth(uic, uic.font_mono, raw_sub, text_col_w), sub_r.left, sub_r.top + 13.0);
        }
    }

    if (is_busy_latched) {
        if (uic.btn("Cancel##cancel_cli_inst", .{ .w = .pixels(btn_w), .h = 26.0, .variant = .secondary })) {
            return .cancel_cli_install;
        }
    } else {
        const lbl = if (prov == .codex) "Install Codex##inst_cli" else "Install agy##inst_cli";
        if (uic.btn(lbl, .{ .w = .pixels(btn_w), .h = 26.0, .variant = .primary })) {
            return .install_cli;
        }
    }
    return null;
}

test "agent_panel: mobile CLI install banner preserves 2-phase .input/.paint rect determinism" {
    const surface = try skia.Surface.initRasterN32Premul(800, 720);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 800.0, .height = 720.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    const state = try initTestEditorState(&pctx);
    defer {
        state.deinitResources();
        std.testing.allocator.destroy(state);
    }

    state.doc.show_agent_panel = true;
    state.debug_force_install_banner = true;

    const BannerHarness = struct {
        fn render(st: *EditorState, ctx: *platform.PlatformContext) void {
            _ = ctx;
            var pbox = st.ui_ctx.box(.{ .direction = .column, .w = .pixels(340.0), .h = .pixels(720.0), .gap = 0 });
            defer pbox.end();
            build(st, 720.0);
        }
    };

    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, BannerHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);

    // Switch provider to Codex and re-verify 2-phase layout determinism with the Codex install banner
    state.switchAgentSessionProvider(&state.agy, .codex);
    pctx.force_full_redraw = true;
    try std.testing.expect(renderAgentPanelFrame(state, &pctx, BannerHarness.render));
    try std.testing.expectEqual(state.ui_ctx.last_input_rect_count, state.ui_ctx.last_paint_rect_count);
}
