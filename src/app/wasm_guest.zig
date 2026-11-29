//! Full-App WebAssembly Guest Reactor Entrypoint (`src/app/wasm_guest.zig`).
//!
//! Compiles the entire Lightning IDE (`src/app/main.zig`, `ui`, `platform`, and Layer 0
//! guest Skia command batching) into a portable `wasm32-wasi` reactor binary
//! (`zig-out/wasm/lightning_guest.wasm`).
//!
//! Executed inside `platform.hot_wasm.HotWasm` on desktop (`--wasm` / `--hot-wasm`),
//! iOS, and Android for zero-relaunch, state-preserving live hot-reloading.

const std = @import("std");
const skia = @import("skia");
const platform = @import("platform");
const wp = platform.wasm_protocol;
const PlatformContext = platform.PlatformContext;
const KeyCode = platform.KeyCode;

const app_main = @import("main.zig");
comptime {
    _ = app_main;
}

extern "c" fn app_init(ctx: *PlatformContext) void;
extern "c" fn app_before_reload(ctx: *PlatformContext) void;
extern "c" fn app_on_reload(ctx: *PlatformContext) void;
extern "c" fn app_deinit(ctx: *PlatformContext) void;
extern "c" fn app_tick(ctx: *PlatformContext) bool;

var g_initialized: bool = false;
var g_store: platform.StateStore = undefined;
var g_snap: platform.SnapshotBuffer = undefined;
var g_ctx: PlatformContext = .{};
var g_font_mgr: ?skia.FontMgr = null;

var g_pkt: wp.WasmFramePacket = .{};
var g_out: wp.WasmFrameOutput = .{};

var g_state_blob: []u8 = &.{};
var g_import_state_buf: []u8 = &.{};
var g_import_snap_buf: []u8 = &.{};

var g_soft_kb_req: u8 = 0;
var g_window_action: u32 = 0;

const host_env = struct {
    extern "host" fn host_get_clipboard(buf_ptr: u32, buf_cap: u32) callconv(.c) u32;
    extern "host" fn host_set_clipboard(ptr: u32, len: u32) callconv(.c) void;
};

fn guestGetClipboardImpl(buf_ptr: ?[*]u8, buf_cap: usize) callconv(.c) usize {
    const p: u32 = if (buf_ptr) |bp| @intCast(@intFromPtr(bp)) else 0;
    const c: u32 = @intCast(@min(buf_cap, std.math.maxInt(u32)));
    return @intCast(host_env.host_get_clipboard(p, c));
}

fn guestSetClipboardImpl(ptr: [*]const u8, len: usize) callconv(.c) void {
    const p: u32 = if (len > 0) @intCast(@intFromPtr(ptr)) else 0;
    const l: u32 = @intCast(@min(len, std.math.maxInt(u32)));
    host_env.host_set_clipboard(p, l);
}

fn ensureStoresInitialized() void {
    if (g_initialized) return;
    g_store = platform.StateStore.init(std.heap.c_allocator);
    g_snap = platform.SnapshotBuffer.init(std.heap.c_allocator);
    g_ctx = .{};
    g_ctx.bindHostStores(&g_store, &g_snap);
    g_ctx.host_get_clipboard = &guestGetClipboardImpl;
    g_ctx.host_set_clipboard = &guestSetClipboardImpl;
    g_ctx.host_window_action = &guestWindowActionImpl;
    if (g_font_mgr == null) {
        g_font_mgr = skia.FontMgr.initDefault() catch null;
    }
    g_ctx.font_mgr = if (g_font_mgr) |fm| fm.ptr else null;
    g_ctx.canvas = @ptrCast(skia.wasm_guest_skia.screenCanvas().ptr);
    g_initialized = true;
}

fn guestWindowActionImpl(action: u32, _: f32, _: f32) callconv(.c) void {
    switch (action) {
        PlatformContext.ActionShowSoftKeyboard => {
            g_ctx.soft_keyboard_visible = true;
            g_soft_kb_req = @intFromEnum(wp.SoftKeyboardReq.show);
        },
        PlatformContext.ActionHideSoftKeyboard => {
            g_ctx.soft_keyboard_visible = false;
            g_soft_kb_req = @intFromEnum(wp.SoftKeyboardReq.hide);
        },
        PlatformContext.ActionToggleSoftKeyboard => {
            g_ctx.soft_keyboard_visible = !g_ctx.soft_keyboard_visible;
            g_soft_kb_req = @intFromEnum(wp.SoftKeyboardReq.toggle);
        },
        else => {
            g_window_action = action;
        },
    }
}

inline fn u32ToEnum(comptime E: type, val: u8, fallback: E) E {
    inline for (@typeInfo(E).@"enum".field_values) |fv| {
        if (val == fv) return @enumFromInt(fv);
    }
    return fallback;
}

fn unpackPacketIntoCtx(pkt: *const wp.WasmFramePacket, ctx: *PlatformContext) void {
    ctx.width = pkt.width;
    ctx.height = pkt.height;
    ctx.dpi_scale = if (pkt.dpi_scale > 0.1) pkt.dpi_scale else 1.0;
    ctx.mouse_x = pkt.mouse_x;
    ctx.mouse_y = pkt.mouse_y;
    ctx.scroll_dx = pkt.scroll_dx;
    ctx.scroll_dy = pkt.scroll_dy;
    ctx.magnify_delta = pkt.magnify_delta;
    ctx.safe_area_top = pkt.safe_area_top;
    ctx.safe_area_bottom = pkt.safe_area_bottom;
    ctx.safe_area_left = pkt.safe_area_left;
    ctx.safe_area_right = pkt.safe_area_right;

    ctx.window_id = pkt.window_id;
    ctx.reload_count = pkt.reload_count;

    ctx.is_fullscreen = (pkt.is_fullscreen != 0);
    ctx.is_touch_mode = (pkt.is_touch_mode != 0);
    ctx.soft_keyboard_visible = (pkt.soft_keyboard_visible != 0);
    ctx.start_empty_workspace = (pkt.start_empty_workspace != 0);
    if (pkt.force_full_redraw != 0) ctx.force_full_redraw = true;
    ctx.show_dirty_overlay = (pkt.show_dirty_overlay != 0);

    ctx.mouse_down = (pkt.mouse_down != 0);
    ctx.mouse_pressed = (pkt.mouse_pressed != 0);
    ctx.mouse_released = (pkt.mouse_released != 0);
    ctx.mouse_click_count = pkt.mouse_click_count;
    ctx.mouse_shift = (pkt.mouse_shift != 0);
    ctx.mouse_alt = (pkt.mouse_alt != 0);
    ctx.mouse_cmd = (pkt.mouse_cmd != 0);
    ctx.mouse_ctrl = (pkt.mouse_ctrl != 0);
    ctx.right_mouse_down = (pkt.right_mouse_down != 0);
    ctx.right_mouse_pressed = (pkt.right_mouse_pressed != 0);
    ctx.right_mouse_released = (pkt.right_mouse_released != 0);
    ctx.touch_panning = (pkt.touch_panning != 0);

    const kcount = @min(@as(usize, pkt.key_event_count), pkt.key_events.len);
    ctx.key_event_count = @intCast(kcount);
    for (0..kcount) |i| {
        const ke = pkt.key_events[i];
        ctx.key_events[i] = .{
            .key = u32ToEnum(KeyCode, ke.key, .none),
            .shift = (ke.shift != 0),
            .cmd = (ke.cmd != 0),
            .alt = (ke.alt != 0),
            .ctrl = (ke.ctrl != 0),
        };
    }

    const tlen = @min(@as(usize, pkt.text_input_len), pkt.text_input_buf.len);
    ctx.text_input_len = @intCast(tlen);
    if (tlen > 0) {
        @memcpy(ctx.text_input_buf[0..tlen], pkt.text_input_buf[0..tlen]);
    }

    const iwlen = @min(@as(usize, pkt.initial_workspace_len), pkt.initial_workspace_buf.len);
    ctx.setInitialWorkspace(pkt.initial_workspace_buf[0..iwlen]);
}

fn packActiveWorkspaceIntoOut() void {
    const ws = g_ctx.activeWorkspace();
    const n = @min(ws.len, g_out.active_workspace_buf.len);
    g_out.active_workspace_len = @intCast(n);
    if (n > 0) @memcpy(g_out.active_workspace_buf[0..n], ws[0..n]);
}

export fn wasm_guest_frame_pkt_ptr() u32 {
    return @intCast(@intFromPtr(&g_pkt));
}

export fn wasm_guest_frame_out_ptr() u32 {
    return @intCast(@intFromPtr(&g_out));
}

export fn wasm_guest_configure_roots(docs_ptr: u32, docs_len: u32, assets_ptr: u32, assets_len: u32) void {
    if (docs_ptr != 0 and docs_len > 0) {
        const p: [*]const u8 = @ptrFromInt(@as(usize, docs_ptr));
        platform.bundle.setDocumentsRoot(p[0..docs_len]);
    }
    if (assets_ptr != 0 and assets_len > 0) {
        const p: [*]const u8 = @ptrFromInt(@as(usize, assets_ptr));
        platform.bundle.setAssetsRoot(p[0..assets_len]);
    }
}

export fn wasm_guest_alloc_state_buf(len: u32) u32 {
    if (g_import_state_buf.len > 0) {
        std.heap.c_allocator.free(g_import_state_buf);
        g_import_state_buf = &.{};
    }
    if (len == 0) return 0;
    const buf = std.heap.c_allocator.alloc(u8, len) catch return 0;
    g_import_state_buf = buf;
    return @intCast(@intFromPtr(buf.ptr));
}

export fn wasm_guest_alloc_snap_buf(len: u32) u32 {
    if (g_import_snap_buf.len > 0) {
        std.heap.c_allocator.free(g_import_snap_buf);
        g_import_snap_buf = &.{};
    }
    if (len == 0) return 0;
    const buf = std.heap.c_allocator.alloc(u8, len) catch return 0;
    g_import_snap_buf = buf;
    return @intCast(@intFromPtr(buf.ptr));
}

export fn wasm_guest_init() void {
    ensureStoresInitialized();
    unpackPacketIntoCtx(&g_pkt, &g_ctx);
    app_init(&g_ctx);
    packActiveWorkspaceIntoOut();
}

export fn wasm_guest_tick() u32 {
    ensureStoresInitialized();
    unpackPacketIntoCtx(&g_pkt, &g_ctx);

    g_soft_kb_req = 0;
    g_window_action = 0;
    skia.wasm_guest_skia.resetCmdBuf();

    const painted = app_tick(&g_ctx);

    g_out.has_dirty_rect = if (painted) 1 else 0;
    g_out.needs_continuous_redraw = if (g_ctx.needs_continuous_redraw) 1 else 0;
    g_out.soft_keyboard_req = g_soft_kb_req;
    g_out.cursor_shape = @intFromEnum(g_ctx.cursor_shape);
    g_out.window_action = g_window_action;
    g_out.phase_input_us = g_ctx.phase_input_us;
    g_out.phase_paint_us = g_ctx.phase_paint_us;
    g_out.text_cache_lookups = @intCast(@min(g_ctx.text_cache_lookups, std.math.maxInt(u32)));
    g_out.text_cache_hits = @intCast(@min(g_ctx.text_cache_hits, std.math.maxInt(u32)));
    g_out.text_cache_misses = @intCast(@min(g_ctx.text_cache_misses, std.math.maxInt(u32)));
    g_out.text_cache_evictions = @intCast(@min(g_ctx.text_cache_evictions, std.math.maxInt(u32)));
    g_out.ime_cursor_x = g_ctx.ime_cursor_x;
    g_out.ime_cursor_y = g_ctx.ime_cursor_y;
    g_out.ime_cursor_h = g_ctx.ime_cursor_h;

    if (painted) {
        g_out.dirty_rect = .{
            g_ctx.last_dirty_rect.left,
            g_ctx.last_dirty_rect.top,
            g_ctx.last_dirty_rect.right,
            g_ctx.last_dirty_rect.bottom,
        };
        g_out.damage_count = 1;
        g_out.damage_rects[0] = g_out.dirty_rect;
        g_out.cmd_buf_ptr = skia.wasm_guest_skia.cmdBufPtr();
        g_out.cmd_buf_len = skia.wasm_guest_skia.cmdBufLen();
        g_ctx.frame_count += 1;
    } else {
        g_out.damage_count = 0;
        g_out.cmd_buf_ptr = 0;
        g_out.cmd_buf_len = 0;
    }

    packActiveWorkspaceIntoOut();
    g_ctx.clearFrameInput();

    return if (painted) 1 else 0;
}

export fn wasm_guest_before_reload() void {
    if (!g_initialized) return;
    if (g_state_blob.len > 0) {
        std.heap.c_allocator.free(g_state_blob);
        g_state_blob = &.{};
    }
    app_before_reload(&g_ctx);
    g_state_blob = g_store.serializeBlob(std.heap.c_allocator) catch &.{};
}

export fn wasm_guest_export_state_ptr() u32 {
    if (g_state_blob.len == 0) return 0;
    return @intCast(@intFromPtr(g_state_blob.ptr));
}

export fn wasm_guest_export_state_len() u32 {
    return @intCast(g_state_blob.len);
}

export fn wasm_guest_export_snapshot_ptr() u32 {
    if (!g_initialized) return 0;
    const s = g_snap.slice();
    if (s.len == 0) return 0;
    return @intCast(@intFromPtr(s.ptr));
}

export fn wasm_guest_export_snapshot_len() u32 {
    if (!g_initialized) return 0;
    return @intCast(g_snap.slice().len);
}

export fn wasm_guest_import_state(state_ptr: u32, state_len: u32, snap_ptr: u32, snap_len: u32) u32 {
    ensureStoresInitialized();
    var ok = true;
    if (state_ptr != 0 and state_len > 0) {
        const p: [*]const u8 = @ptrFromInt(@as(usize, state_ptr));
        g_store.deserializeBlob(p[0..state_len]) catch {
            ok = false;
        };
    }
    if (snap_ptr != 0 and snap_len > 0) {
        const p: [*]const u8 = @ptrFromInt(@as(usize, snap_ptr));
        g_snap.write(p[0..snap_len]);
    }
    return if (ok) 1 else 0;
}

export fn wasm_guest_after_reload() void {
    ensureStoresInitialized();
    unpackPacketIntoCtx(&g_pkt, &g_ctx);
    app_on_reload(&g_ctx);
    packActiveWorkspaceIntoOut();
}

export fn wasm_guest_deinit() void {
    if (!g_initialized) return;
    app_deinit(&g_ctx);
    if (g_state_blob.len > 0) {
        std.heap.c_allocator.free(g_state_blob);
        g_state_blob = &.{};
    }
    if (g_import_state_buf.len > 0) {
        std.heap.c_allocator.free(g_import_state_buf);
        g_import_state_buf = &.{};
    }
    if (g_import_snap_buf.len > 0) {
        std.heap.c_allocator.free(g_import_snap_buf);
        g_import_snap_buf = &.{};
    }
    if (g_font_mgr) |fm| {
        fm.deinit();
        g_font_mgr = null;
    }
    g_snap.deinit();
    g_store.deinit();
    g_initialized = false;
}
