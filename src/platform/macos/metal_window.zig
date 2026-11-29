//! Native macOS Cocoa + Metal GPU Window Host with live `.dylib` Hot-Reloading.
//! Features a full-bleed transparent unified dark titlebar, 0% idle CPU/GPU sleep,
//! and partial scissor updates on a persistent GPU backbuffer.

const std = @import("std");
const skia = @import("skia");
const app_api = @import("../app_api.zig");
const state_store = @import("../state_store.zig");
const HotDylib = @import("../hot_dylib.zig").HotDylib;
const hot_wasm_mod = @import("../hot_wasm.zig");
const wasm_sync_mod = @import("../wasm_sync.zig");
const fs_util = @import("../fs_util.zig");
const profiler = @import("../profiler.zig");
const watchdog = @import("../watchdog.zig");
const objc = @import("objc.zig");

export const embedded_info_plist linksection("__TEXT,__info_plist") =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\    <key>CFBundleIdentifier</key>
    \\    <string>com.lightning.editor</string>
    \\    <key>CFBundleName</key>
    \\    <string>Lightning</string>
    \\    <key>CFBundleDisplayName</key>
    \\    <string>Lightning</string>
    \\    <key>CFBundleIconFile</key>
    \\    <string>Lightning.icns</string>
    \\    <key>NSHighResolutionCapable</key>
    \\    <true/>
    \\    <key>NSRequiresAquaSystemAppearance</key>
    \\    <false/>
    \\    <key>NSPrefersDisplaySafeAreaCompatibilityMode</key>
    \\    <false/>
    \\    <key>NSBluetoothAlwaysUsageDescription</key>
    \\    <string>An application running in Lightning terminal requires access to Bluetooth.</string>
    \\    <key>NSBluetoothPeripheralUsageDescription</key>
    \\    <string>An application running in Lightning terminal requires access to Bluetooth.</string>
    \\    <key>NSLocalNetworkUsageDescription</key>
    \\    <string>An application running in Lightning terminal requires access to local network discovery.</string>
    \\    <key>NSMicrophoneUsageDescription</key>
    \\    <string>An application running in Lightning terminal requires access to the microphone.</string>
    \\    <key>NSCameraUsageDescription</key>
    \\    <string>An application running in Lightning terminal requires access to the camera.</string>
    \\</dict>
    \\</plist>
.*;

pub const Config = struct {
    title: [*:0]const u8 = "Lightning",
    width: f64 = 1080,
    height: f64 = 700,
    dylib_path: [*:0]const u8 = "zig-out/lib/libeditor_app.dylib",
    wasm_path: ?[*:0]const u8 = null,
    hot_wasm: bool = false,
    max_frames: ?usize = null,
    bench: bool = false,
    metrics_json_path: ?[]const u8 = null,
    trace_path: ?[]const u8 = null,
    scenario: ?[]const u8 = null,
    screenshot_path: ?[]const u8 = null,
    empty_workspace: bool = false,
    initial_workspace: ?[]const u8 = null,
    stall_panic_ms: ?u32 = null,
    stall_warn_ms: ?u32 = null,
};

const PendingWindowSpec = struct {
    workspace_buf: [512]u8 = @splat(0),
    workspace_len: u16 = 0,
    start_empty: bool = true,
};

const WindowInstance = struct {
    host: *MacWindowHost,
    window_id: u32,
    window: objc.id,
    content_view: objc.id,
    metal_layer: objc.id,
    text_input_context: objc.id = null,
    host_store: state_store.StateStore,
    host_snapshot: state_store.SnapshotBuffer,
    ctx: app_api.PlatformContext,
    backbuffer_surface: ?skia.Surface = null,
    prev_cursor_shape: app_api.CursorShape = .arrow,
    prev_mouse_down: bool = false,
    prev_right_mouse_down: bool = false,
    titlebar_drag_armed: bool = false,
    had_event: bool = false,
    saw_left_down: bool = false,
    saw_left_up: bool = false,
    saw_right_down: bool = false,
    saw_right_up: bool = false,
    redraw_frames_remaining: u8 = 2,
    prev_w: f32 = 0,
    prev_h: f32 = 0,
    prev_scale: f32 = 0,
    prev_fullscreen: bool = false,
    last_frame_time: f64 = 0,
    last_idle_poll_time: f64 = 0,
    cached_mouse_screen_x: f64 = -99999.0,
    cached_mouse_screen_y: f64 = -99999.0,
    cached_cursor_over_our_window: bool = true,
    saved_windowed_frame: objc.NSRect = .{
        .origin = .{ .x = 100, .y = 100 },
        .size = .{ .width = 1080, .height = 700 },
    },
    has_saved_windowed_frame: bool = false,
    in_fullscreen_enter: bool = false,
    in_fullscreen_exit: bool = false,
    enforcing_frame: bool = false,
    in_callback: bool = false,
    pending_close: bool = false,
    last_synced_ws_buf: [512]u8 = @splat(0),
    last_synced_ws_len: usize = std.math.maxInt(usize),

    fn isFullScreenActive(self: *const WindowInstance) bool {
        if (self.in_fullscreen_exit) return false;
        if (self.in_fullscreen_enter) return true;
        const cur_style = objc.msgSend0(self.window, usize, "styleMask");
        return (cur_style & objc.NSWindowStyleMaskFullScreen) != 0;
    }

    fn enforceFullScreenFrame(self: *WindowInstance) void {
        if (self.enforcing_frame or !self.isFullScreenActive()) return;
        const screen = objc.msgSend0(self.window, objc.id, "screen");
        if (screen == null) return;
        const screen_frame = objc.msgSend0(screen, objc.NSRect, "frame");
        const cur_frame = objc.msgSend0(self.window, objc.NSRect, "frame");
        const cv_frame = objc.msgSend0(self.content_view, objc.NSRect, "frame");
        const cur_level = objc.msgSend0(self.window, isize, "level");
        const target_level: isize = 25; // NSStatusWindowLevel (above Fullscreen Space level-24 notch mask)

        const frame_mismatch = @abs(cur_frame.origin.x - screen_frame.origin.x) > 0.5 or
            @abs(cur_frame.origin.y - screen_frame.origin.y) > 0.5 or
            @abs(cur_frame.size.width - screen_frame.size.width) > 0.5 or
            @abs(cur_frame.size.height - screen_frame.size.height) > 0.5;
        const cv_mismatch = @abs(cv_frame.origin.x) > 0.5 or
            @abs(cv_frame.origin.y) > 0.5 or
            @abs(cv_frame.size.width - screen_frame.size.width) > 0.5 or
            @abs(cv_frame.size.height - screen_frame.size.height) > 0.5;

        if (frame_mismatch or cv_mismatch or cur_level != target_level) {
            self.enforcing_frame = true;
            defer self.enforcing_frame = false;

            const cur_style = objc.msgSend0(self.window, usize, "styleMask");
            if ((cur_style & objc.NSWindowStyleMaskFullSizeContentView) == 0) {
                _ = objc.msgSend1(self.window, void, "setStyleMask:", cur_style | objc.NSWindowStyleMaskFullSizeContentView);
            }
            _ = objc.msgSend1(self.window, void, "setTitlebarAppearsTransparent:", true);
            _ = objc.msgSend1(self.window, void, "setTitleVisibility:", @as(isize, 1));
            if (cur_level != target_level) {
                _ = objc.msgSend1(self.window, void, "setLevel:", target_level);
            }
            if (frame_mismatch) {
                _ = objc.msgSend2(self.window, void, "setFrame:display:", screen_frame, true);
            }
            const full_cv = objc.NSRect{
                .origin = .{ .x = 0, .y = 0 },
                .size = screen_frame.size,
            };
            _ = objc.msgSend1(self.content_view, void, "setFrame:", full_cv);
        }
    }

    fn renderOnResize(self: *WindowInstance) void {
        if (self.in_callback) return;
        self.in_callback = true;
        defer self.in_callback = false;

        const pool = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(pool);

        if (self.isFullScreenActive()) {
            self.enforceFullScreenFrame();
        }

        const bounds = objc.msgSend0(self.content_view, objc.NSRect, "bounds");
        const scale = objc.msgSend0(self.window, objc.CGFloat, "backingScaleFactor");
        if (bounds.size.width <= 0 or bounds.size.height <= 0) return;

        const is_fullscreen = self.isFullScreenActive();
        self.prev_fullscreen = is_fullscreen;

        self.ctx.width = @floatCast(bounds.size.width);
        self.ctx.height = @floatCast(bounds.size.height);
        self.ctx.dpi_scale = @floatCast(scale);
        self.ctx.is_fullscreen = is_fullscreen;

        const phys_w: i32 = @intFromFloat(@round(bounds.size.width * scale));
        const phys_h: i32 = @intFromFloat(@round(bounds.size.height * scale));
        if (self.backbuffer_surface) |old_s| old_s.deinit();
        self.backbuffer_surface = skia.Surface.initRenderTarget(
            self.host.gr_context,
            skia.ImageInfo.initBgra8888Premul(phys_w, phys_h),
            1,
        ) catch return;

        _ = objc.msgSend1(self.metal_layer, void, "setFrame:", bounds);
        _ = objc.msgSend1(self.metal_layer, void, "setContentsScale:", scale);
        _ = objc.msgSend1(self.metal_layer, void, "setDrawableSize:", objc.NSSize{
            .width = bounds.size.width * scale,
            .height = bounds.size.height * scale,
        });

        self.ctx.force_full_redraw = true;
        self.redraw_frames_remaining = 2;
        self.prev_w = self.ctx.width;
        self.prev_h = self.ctx.height;
        self.prev_scale = self.ctx.dpi_scale;

        const mouse_loc = objc.msgSend0(self.window, objc.NSPoint, "mouseLocationOutsideOfEventStream");
        self.ctx.mouse_x = @floatCast(mouse_loc.x);
        self.ctx.mouse_y = self.ctx.height - @as(f32, @floatCast(mouse_loc.y));

        const backbuffer = self.backbuffer_surface.?;
        const back_canvas = backbuffer.canvas();
        _ = back_canvas.save();
        back_canvas.scale(self.ctx.dpi_scale, self.ctx.dpi_scale);

        self.ctx.canvas = back_canvas.ptr;
        self.ctx.phase_input_us = 0;
        self.ctx.phase_paint_us = 0;
        const prev_dispatch = self.host.active_dispatch_window;
        self.host.active_dispatch_window = self;
        defer self.host.active_dispatch_window = prev_dispatch;
        self.host.syncProcessCwdForWindow(self);

        const wd_opt = self.host.render_watchdog;
        if (wd_opt) |wd| {
            wd.bindWindow(&self.ctx, &self.host_snapshot, self.host.metrics_collector, self.host.hot_lib.app_dump_crash_recovery);
        }
        defer if (wd_opt) |wd| wd.unbindWindow(&self.ctx);

        self.ctx.beginWatchdogPhase(.live_resize_tick);
        if (self.host.use_wasm) {
            if (self.host.hot_wasm) |*hw| {
                _ = hw.tick(&self.ctx);
            }
        } else if (self.host.hot_lib.app_tick) |tick_fn| {
            _ = tick_fn(&self.ctx);
        }
        if (wd_opt) |wd| wd.finishTickPhase(&self.ctx) else _ = self.ctx.endWatchdogPhase();

        self.host.syncWindowNativeTitle(self);
        self.ctx.canvas = null;
        self.ctx.clearFrameInput();
        back_canvas.restore();

        self.ctx.beginWatchdogPhase(.next_drawable);
        var drawable_handle: skia.c.gr_mtl_handle_t = null;
        const drawable_surface = skia.Surface.initMetalLayer(
            self.host.gr_context,
            self.metal_layer orelse {
                if (wd_opt) |wd| wd.endPhase(&self.ctx) else _ = self.ctx.endWatchdogPhase();
                return;
            },
            1,
            .bgra_8888,
            &drawable_handle,
        ) catch {
            if (wd_opt) |wd| wd.endPhase(&self.ctx) else _ = self.ctx.endWatchdogPhase();
            return;
        };
        if (wd_opt) |wd| wd.endPhase(&self.ctx) else _ = self.ctx.endWatchdogPhase();
        defer drawable_surface.deinit();

        const drawable_canvas = drawable_surface.canvas();
        backbuffer.draw(drawable_canvas, 0, 0, null);

        if (self.ctx.show_dirty_overlay) {
            _ = drawable_canvas.save();
            drawable_canvas.scale(self.ctx.dpi_scale, self.ctx.dpi_scale);
            drawable_canvas.drawRect(self.ctx.last_dirty_rect, self.host.debug_paint);
            drawable_canvas.restore();
        }

        self.ctx.beginWatchdogPhase(.gpu_flush);
        self.host.gr_context.flushAndSubmit(false);
        if (wd_opt) |wd| wd.endPhase(&self.ctx) else _ = self.ctx.endWatchdogPhase();
        self.last_frame_time = objc.CFAbsoluteTimeGetCurrent();

        if (drawable_handle) |drawable_ptr| {
            self.ctx.beginWatchdogPhase(.metal_present);
            const drawable: objc.id = @constCast(drawable_ptr);
            const cmd_buf = objc.msgSend0(self.host.mtl_queue, objc.id, "commandBuffer");
            _ = objc.msgSend1(cmd_buf, void, "presentDrawable:", drawable);
            _ = objc.msgSend0(cmd_buf, void, "commit");
            _ = objc.msgSend0(cmd_buf, void, "waitUntilScheduled");
            if (wd_opt) |wd| wd.endPhase(&self.ctx) else _ = self.ctx.endWatchdogPhase();
            objc.CFRelease(drawable_ptr);
        }
        self.ctx.frame_count += 1;
    }
};

const MacWindowHost = struct {
    allocator: std.mem.Allocator,
    config: Config,
    app: objc.id,
    mtl_device: objc.id,
    mtl_queue: objc.id,
    delegate_obj: objc.id,
    gr_context: skia.DirectContext,
    font_mgr: skia.FontMgr,
    debug_paint: skia.Paint,
    hot_lib: HotDylib,
    hot_wasm: ?hot_wasm_mod.HotWasm = null,
    use_wasm: bool = false,
    wasm_sync: ?wasm_sync_mod.WasmSyncServer = null,
    windows: std.ArrayListUnmanaged(*WindowInstance) = .empty,
    pending_new_windows: std.ArrayListUnmanaged(PendingWindowSpec) = .empty,
    next_window_id: u32 = 0,
    active_dispatch_window: ?*WindowInstance = null,
    render_watchdog: ?*watchdog.RenderWatchdog = null,
    metrics_collector: ?*const profiler.FrameMetricsCollector = null,
    modal_panel_depth: u32 = 0,
    last_host_cwd_buf: [512]u8 = @splat(0),
    last_host_cwd_len: usize = 0,

    fn isModalPanelActive(self: *const MacWindowHost) bool {
        return self.modal_panel_depth > 0;
    }

    fn findWindowByNSWindow(self: *const MacWindowHost, ns_win: objc.id) ?*WindowInstance {
        if (ns_win == null) return null;
        for (self.windows.items) |win| {
            if (win.window == ns_win) return win;
        }
        return null;
    }

    fn findWindowByContentView(self: *const MacWindowHost, ns_view: objc.id) ?*WindowInstance {
        if (ns_view == null) return null;
        for (self.windows.items) |win| {
            if (win.content_view == ns_view) return win;
        }
        return null;
    }

    fn findWindowByObj(self: *const MacWindowHost, obj: objc.id) ?*WindowInstance {
        return self.findWindowByNSWindow(obj) orelse self.findWindowByContentView(obj);
    }

    fn activeOrKeyWindow(self: *const MacWindowHost) ?*WindowInstance {
        if (self.active_dispatch_window) |w| return w;
        const key_win = objc.msgSend0(self.app, objc.id, "keyWindow");
        if (self.findWindowByNSWindow(key_win)) |w| return w;
        const main_win = objc.msgSend0(self.app, objc.id, "mainWindow");
        if (self.findWindowByNSWindow(main_win)) |w| return w;
        if (self.windows.items.len > 0) {
            return self.windows.items[self.windows.items.len - 1];
        }
        return null;
    }

    fn queueNewWindow(self: *MacWindowHost, workspace_path: []const u8, start_empty: bool) bool {
        var spec = PendingWindowSpec{ .start_empty = start_empty };
        const n = @min(workspace_path.len, spec.workspace_buf.len);
        if (n > 0) {
            @memcpy(spec.workspace_buf[0..n], workspace_path[0..n]);
            spec.workspace_len = @intCast(n);
            spec.start_empty = false;
        }
        self.pending_new_windows.append(self.allocator, spec) catch return false;
        return true;
    }

    fn syncProcessCwdForWindow(self: *MacWindowHost, win: *WindowInstance) void {
        const ws = win.ctx.activeWorkspace();
        if (ws.len == 0 or ws.len >= 510 or std.mem.eql(u8, ws, ".")) return;
        const cur_cached = self.last_host_cwd_buf[0..self.last_host_cwd_len];
        if (std.mem.eql(u8, cur_cached, ws)) return;

        var dir_z: [512:0]u8 = @splat(0);
        @memcpy(dir_z[0..ws.len], ws);
        dir_z[ws.len] = 0;
        if (fs_util.chdir(&dir_z) == 0) {
            @memcpy(self.last_host_cwd_buf[0..ws.len], ws);
            self.last_host_cwd_len = ws.len;
        }
    }

    fn syncWindowNativeTitle(self: *MacWindowHost, win: *WindowInstance) void {
        const ws = win.ctx.activeWorkspace();
        const prev_ws = if (win.last_synced_ws_len <= win.last_synced_ws_buf.len)
            win.last_synced_ws_buf[0..win.last_synced_ws_len]
        else
            null;
        if (prev_ws != null and std.mem.eql(u8, prev_ws.?, ws)) return;

        const copy_len = @min(ws.len, win.last_synced_ws_buf.len);
        if (copy_len > 0) @memcpy(win.last_synced_ws_buf[0..copy_len], ws[0..copy_len]);
        win.last_synced_ws_len = copy_len;

        const base_title = std.mem.sliceTo(self.config.title, 0);
        var title_buf: [512]u8 = undefined;
        const title_z: [*:0]const u8 = if (ws.len > 0 and !std.mem.eql(u8, ws, ".")) blk: {
            const ws_base = std.fs.path.basename(ws);
            const shown = if (ws_base.len > 0) ws_base else ws;
            const s = std.fmt.bufPrintSentinel(&title_buf, "{s} — {s}", .{ base_title, shown }, 0) catch break :blk self.config.title;
            break :blk s.ptr;
        } else self.config.title;
        _ = objc.msgSend1(win.window, void, "setTitle:", objc.nsString(title_z));
    }

    fn createWindowInstance(self: *MacWindowHost, workspace_opt: ?[]const u8, start_empty: bool) !*WindowInstance {
        const NSWindow = createWindowClass();
        const win_alloc = objc.msgSend0(NSWindow, objc.id, "alloc");

        var initial_rect = objc.NSRect{
            .origin = .{ .x = 100, .y = 100 },
            .size = .{ .width = self.config.width, .height = self.config.height },
        };
        if (self.windows.items.len > 0) {
            const ref_win = self.activeOrKeyWindow() orelse self.windows.items[self.windows.items.len - 1];
            const ref_frame = objc.msgSend0(ref_win.window, objc.NSRect, "frame");
            initial_rect.origin.x = ref_frame.origin.x + 28.0;
            initial_rect.origin.y = ref_frame.origin.y - 28.0;
            const ref_screen = objc.msgSend0(ref_win.window, objc.id, "screen");
            if (ref_screen != null) {
                const vis = objc.msgSend0(ref_screen, objc.NSRect, "visibleFrame");
                if (initial_rect.origin.x + initial_rect.size.width > vis.origin.x + vis.size.width) {
                    initial_rect.origin.x = vis.origin.x + 40.0;
                }
                if (initial_rect.origin.y < vis.origin.y) {
                    initial_rect.origin.y = vis.origin.y + vis.size.height - initial_rect.size.height - 40.0;
                }
            }
        }

        const style_mask = objc.NSWindowStyleMaskTitled |
            objc.NSWindowStyleMaskClosable |
            objc.NSWindowStyleMaskMiniaturizable |
            objc.NSWindowStyleMaskResizable |
            objc.NSWindowStyleMaskFullSizeContentView;

        const window = objc.msgSend4(
            win_alloc,
            objc.id,
            "initWithContentRect:styleMask:backing:defer:",
            initial_rect,
            style_mask,
            @as(usize, 2), // NSBackingStoreBuffered
            false,
        );

        const NSAppearance = objc.objc_getClass("NSAppearance");
        const dark_aqua = objc.msgSend1(NSAppearance, objc.id, "appearanceNamed:", objc.nsString("NSAppearanceNameDarkAqua"));
        if (dark_aqua != null) {
            _ = objc.msgSend1(window, void, "setAppearance:", dark_aqua);
        }

        const NSColor = objc.objc_getClass("NSColor");
        const win_bg = objc.msgSend4(
            NSColor,
            objc.id,
            "colorWithSRGBRed:green:blue:alpha:",
            @as(objc.CGFloat, 11.0 / 255.0),
            @as(objc.CGFloat, 15.0 / 255.0),
            @as(objc.CGFloat, 25.0 / 255.0),
            @as(objc.CGFloat, 1.0),
        );
        _ = objc.msgSend1(window, void, "setBackgroundColor:", win_bg);
        _ = objc.msgSend1(window, void, "setTitle:", objc.nsString(self.config.title));
        _ = objc.msgSend1(window, void, "setTitlebarAppearsTransparent:", true);
        _ = objc.msgSend1(window, void, "setTitleVisibility:", @as(isize, 1)); // NSWindowTitleHidden = 1
        _ = objc.msgSend1(window, void, "setMovableByWindowBackground:", false);
        _ = objc.msgSend1(window, void, "setCollectionBehavior:", objc.NSWindowCollectionBehaviorFullScreenPrimary);

        if (self.windows.items.len == 0) {
            _ = objc.msgSend0(window, void, "center");
        }
        _ = objc.msgSend1(window, void, "setReleasedWhenClosed:", false);
        _ = objc.msgSend1(window, void, "setAcceptsMouseMovedEvents:", true);

        const CAMetalLayer = objc.objc_getClass("CAMetalLayer");
        const metal_layer = objc.msgSend0(CAMetalLayer, objc.id, "layer") orelse return error.MetalNotSupported;
        _ = objc.msgSend1(metal_layer, void, "setDevice:", self.mtl_device);
        _ = objc.msgSend1(metal_layer, void, "setPixelFormat:", @as(usize, 80)); // BGRA8Unorm
        _ = objc.msgSend1(metal_layer, void, "setFramebufferOnly:", false);
        _ = objc.msgSend1(metal_layer, void, "setDisplaySyncEnabled:", !self.config.bench);
        _ = objc.msgSend1(metal_layer, void, "setMaximumDrawableCount:", @as(usize, 2)); // Double-buffered swapchain (saves ~12MB IOSurface)
        _ = objc.msgSend1(metal_layer, void, "setAllowsNextDrawableTimeout:", true);

        const ContentViewClass = createContentViewClass();
        const cv_alloc = objc.msgSend0(ContentViewClass, objc.id, "alloc");
        const content_view = objc.msgSend1(cv_alloc, objc.id, "initWithFrame:", initial_rect);
        _ = objc.msgSend1(window, void, "setContentView:", content_view);
        _ = objc.msgSend1(content_view, void, "setWantsLayer:", true);
        _ = objc.msgSend1(content_view, void, "setLayer:", metal_layer);
        _ = objc.msgSend1(content_view, void, "setLayerContentsRedrawPolicy:", @as(isize, 1)); // NSViewLayerContentsRedrawDuringViewResize
        _ = objc.msgSend1(metal_layer, void, "setAutoresizingMask:", @as(c_uint, (1 << 1) | (1 << 4))); // kCALayerWidthSizable | kCALayerHeightSizable

        if (self.delegate_obj != null) {
            _ = objc.msgSend1(window, void, "setDelegate:", self.delegate_obj);
        }

        _ = objc.msgSend1(window, bool, "makeFirstResponder:", content_view);
        _ = objc.msgSend1(window, void, "makeKeyAndOrderFront:", @as(objc.id, null));

        const win = try self.allocator.create(WindowInstance);
        errdefer self.allocator.destroy(win);

        const win_id = self.next_window_id;
        self.next_window_id += 1;

        win.* = .{
            .host = self,
            .window_id = win_id,
            .window = window,
            .content_view = content_view,
            .metal_layer = metal_layer,
            .host_store = state_store.StateStore.init(self.allocator),
            .host_snapshot = state_store.SnapshotBuffer.init(self.allocator),
            .ctx = .{
                .gr_context = self.gr_context.ptr,
                .font_mgr = self.font_mgr.ptr,
                .host_get_clipboard = &macGetClipboardImpl,
                .host_set_clipboard = &macSetClipboardImpl,
                .host_pick_folder = &macPickFolderImpl,
                .host_pick_file = &macPickFileImpl,
                .host_save_file = &macSaveFileImpl,
                .host_window_action = &macWindowActionImpl,
                .host_new_window = &macNewWindowImpl,
                .host_watchdog_ctl = &watchdog.hostWatchdogCtlImpl,
                .window_id = win_id,
                .start_empty_workspace = start_empty,
            },
            .saved_windowed_frame = initial_rect,
        };
        win.ctx.bindHostStores(&win.host_store, &win.host_snapshot);
        if (workspace_opt) |ws| {
            if (ws.len > 0) {
                win.ctx.setInitialWorkspace(ws);
                win.ctx.setActiveWorkspace(ws);
                win.ctx.start_empty_workspace = false;
            }
        }

        const bounds_init = objc.msgSend0(content_view, objc.NSRect, "bounds");
        const scale_init = objc.msgSend0(window, objc.CGFloat, "backingScaleFactor");
        win.ctx.width = @floatCast(bounds_init.size.width);
        win.ctx.height = @floatCast(bounds_init.size.height);
        win.ctx.dpi_scale = @floatCast(scale_init);

        try self.windows.append(self.allocator, win);
        errdefer _ = self.windows.pop();

        const prev_dispatch = self.active_dispatch_window;
        self.active_dispatch_window = win;
        defer self.active_dispatch_window = prev_dispatch;

        self.syncProcessCwdForWindow(win);
        if (self.use_wasm) {
            const hw = &(self.hot_wasm orelse return error.DylibLoadFailed);
            if (!hw.hasGuest()) {
                const wasm_path_z: [*:0]const u8 = self.config.wasm_path orelse "zig-out/wasm/lightning_guest.wasm";
                hw.loadFromFile(wasm_path_z, &win.ctx) catch return error.DylibLoadFailed;
            } else {
                win.ctx.force_full_redraw = true;
            }
        } else if (!self.hot_lib.initInstance(&win.ctx)) {
            return error.DylibLoadFailed;
        }
        if (self.render_watchdog) |wd| {
            wd.registerWindow(&win.ctx, &win.host_snapshot, self.metrics_collector, self.hot_lib.app_dump_crash_recovery);
        }
        self.syncWindowNativeTitle(win);

        if (objc.msgSend0(content_view, objc.id, "inputContext")) |input_ctx| {
            _ = objc.msgSend0(input_ctx, void, "activate");
        }
        return win;
    }

    fn destroyWindowInstance(self: *MacWindowHost, win: *WindowInstance) void {
        if (self.render_watchdog) |wd| {
            wd.unregisterWindow(&win.ctx);
        }
        const prev_dispatch = self.active_dispatch_window;
        if (prev_dispatch == win) {
            self.active_dispatch_window = null;
        } else {
            self.active_dispatch_window = win;
        }
        self.syncProcessCwdForWindow(win);
        if (!self.use_wasm) {
            self.hot_lib.deinitInstance(&win.ctx);
        }
        if (prev_dispatch != win) {
            self.active_dispatch_window = prev_dispatch;
        }

        if (win.backbuffer_surface) |s| s.deinit();
        win.host_store.deinit();
        win.host_snapshot.deinit();

        if (win.text_input_context != null) {
            _ = objc.msgSend0(win.text_input_context, void, "release");
            win.text_input_context = null;
        }
        _ = objc.msgSend1(win.window, void, "setDelegate:", @as(objc.id, null));
        if (objc.msgSend0(win.window, bool, "isVisible")) {
            _ = objc.msgSend1(win.window, void, "orderOut:", @as(objc.id, null));
        }
        _ = objc.msgSend0(win.window, void, "close");
        self.allocator.destroy(win);
    }

    fn checkHotReloadAll(self: *MacWindowHost) bool {
        var did_reload = false;
        if (self.wasm_sync) |*ws| {
            const hw_ptr: ?*hot_wasm_mod.HotWasm = if (self.use_wasm and self.hot_wasm != null) &self.hot_wasm.? else null;
            const pctx: ?*app_api.PlatformContext = if (self.windows.items.len > 0) &self.windows.items[0].ctx else null;
            const sync_res = ws.poll(hw_ptr, pctx);
            if (sync_res.app_reloaded or sync_res.plugin_updated) {
                for (self.windows.items) |win| {
                    win.ctx.force_full_redraw = true;
                    win.redraw_frames_remaining = @max(win.redraw_frames_remaining, 2);
                }
                if (sync_res.app_reloaded) did_reload = true;
            }
        }
        if (self.windows.items.len == 0) return did_reload;
        if (self.use_wasm) {
            if (self.hot_wasm) |*hw| {
                if (hw.checkAndReload(&self.windows.items[0].ctx)) {
                    for (self.windows.items) |win| {
                        win.ctx.force_full_redraw = true;
                        win.redraw_frames_remaining = @max(win.redraw_frames_remaining, 2);
                    }
                    did_reload = true;
                }
            }
            return did_reload;
        }
        var ctx_buf: [64]*app_api.PlatformContext = undefined;
        const count = @min(self.windows.items.len, ctx_buf.len);
        for (self.windows.items[0..count], 0..) |win, idx| {
            ctx_buf[idx] = &win.ctx;
        }
        return self.hot_lib.checkAndReloadMulti(ctx_buf[0..count]) or did_reload;
    }
};

var g_mac_host: ?*MacWindowHost = null;

const SingleInstanceIpc = struct {
    const SockAddrUn = extern struct {
        sun_len: u8 = @sizeOf(SockAddrUn),
        sun_family: u8 = 1,
        sun_path: [104]u8 = @splat(0),
    };

    const AF_UNIX: c_int = 1;
    const SOCK_STREAM: c_int = 1;
    const F_GETFL: c_int = 3;
    const F_SETFL: c_int = 4;
    const O_NONBLOCK: c_int = 0x0004;

    extern "c" fn getuid() u32;
    extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
    extern "c" fn bind(sockfd: c_int, addr: *const SockAddrUn, addrlen: u32) c_int;
    extern "c" fn listen(sockfd: c_int, backlog: c_int) c_int;
    extern "c" fn accept(sockfd: c_int, addr: ?*SockAddrUn, addrlen: ?*u32) c_int;
    extern "c" fn connect(sockfd: c_int, addr: *const SockAddrUn, addrlen: u32) c_int;
    extern "c" fn unlink(path: [*:0]const u8) c_int;

    listen_fd: c_int = -1,
    sock_path: [104:0]u8 = @splat(0),

    fn fillAddr(path_out: *[104:0]u8) ?SockAddrUn {
        const uid = getuid();
        var tmp: [104]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "/tmp/lightning-editor-ipc-{d}.sock", .{uid}) catch return null;
        var addr = SockAddrUn{};
        @memcpy(addr.sun_path[0..s.len], s);
        addr.sun_path[s.len] = 0;
        @memcpy(path_out[0..s.len], s);
        path_out[s.len] = 0;
        return addr;
    }

    fn setNonBlock(fd: c_int) void {
        const flags = std.c.fcntl(fd, F_GETFL, @as(c_int, 0));
        if (flags >= 0) {
            _ = std.c.fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        }
    }

    fn tryHandoff(config: Config) bool {
        var path_buf: [104:0]u8 = @splat(0);
        const addr = fillAddr(&path_buf) orelse return false;
        const fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return false;
        defer _ = std.c.close(fd);

        if (connect(fd, &addr, @sizeOf(SockAddrUn)) != 0) {
            return false;
        }

        var msg_buf: [768]u8 = undefined;
        var msg_slice: []const u8 = "NEW\n";
        if (config.empty_workspace) {
            msg_slice = "EMPTY\n";
        } else if (config.initial_workspace) |ws| {
            if (ws.len > 0) {
                if (ws[0] == '/') {
                    msg_slice = std.fmt.bufPrint(&msg_buf, "OPEN {s}\n", .{ws}) catch "NEW\n";
                } else {
                    var cwd_buf: [512]u8 = undefined;
                    if (getcwd(&cwd_buf, cwd_buf.len)) |cwd_ptr| {
                        const cwd = std.mem.span(cwd_ptr);
                        msg_slice = if (std.mem.eql(u8, ws, "."))
                            (std.fmt.bufPrint(&msg_buf, "OPEN {s}\n", .{cwd}) catch "NEW\n")
                        else
                            (std.fmt.bufPrint(&msg_buf, "OPEN {s}/{s}\n", .{ cwd, ws }) catch "NEW\n");
                    } else {
                        msg_slice = std.fmt.bufPrint(&msg_buf, "OPEN {s}\n", .{ws}) catch "NEW\n";
                    }
                }
            }
        }

        var written: usize = 0;
        while (written < msg_slice.len) {
            const n = std.c.write(fd, msg_slice[written..].ptr, msg_slice.len - written);
            if (n <= 0) break;
            written += @intCast(n);
        }
        return written == msg_slice.len;
    }

    fn startListening() SingleInstanceIpc {
        var self = SingleInstanceIpc{};
        const addr = fillAddr(&self.sock_path) orelse return self;
        _ = unlink(&self.sock_path);
        const fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return self;
        if (bind(fd, &addr, @sizeOf(SockAddrUn)) != 0 or listen(fd, 8) != 0) {
            _ = std.c.close(fd);
            return self;
        }
        setNonBlock(fd);
        self.listen_fd = fd;
        return self;
    }

    fn deinit(self: *SingleInstanceIpc) void {
        if (self.listen_fd >= 0) {
            _ = std.c.close(self.listen_fd);
            self.listen_fd = -1;
            _ = unlink(&self.sock_path);
        }
    }

    fn poll(self: *SingleInstanceIpc, host: *MacWindowHost) bool {
        if (self.listen_fd < 0) return false;
        var opened_any = false;
        var i: usize = 0;
        while (i < 8) : (i += 1) {
            const cfd = accept(self.listen_fd, null, null);
            if (cfd < 0) break;
            defer _ = std.c.close(cfd);

            var buf: [768]u8 = undefined;
            var total: usize = 0;
            var retries: usize = 0;
            while (total < buf.len and retries < 20) {
                const n = std.c.read(cfd, buf[total..].ptr, buf.len - total);
                if (n > 0) {
                    total += @intCast(n);
                    if (std.mem.indexOfScalar(u8, buf[0..total], '\n') != null) break;
                } else if (n == 0) {
                    break;
                } else {
                    retries += 1;
                }
            }

            const line = std.mem.trimEnd(u8, buf[0..total], "\r\n");
            if (std.mem.eql(u8, line, "EMPTY")) {
                if (host.queueNewWindow("", true)) opened_any = true;
            } else if (std.mem.eql(u8, line, "NEW")) {
                if (host.queueNewWindow("", false)) opened_any = true;
            } else if (std.mem.startsWith(u8, line, "OPEN ")) {
                const ws = line[5..];
                if (host.queueNewWindow(ws, false)) opened_any = true;
            }
        }
        return opened_any;
    }
};

pub fn run(config: Config) !void {
    const use_wasm = config.hot_wasm or (config.wasm_path != null);
    const is_default_editor = std.mem.endsWith(u8, std.mem.span(config.dylib_path), "libeditor_app.dylib");
    const allow_single_instance = (!use_wasm and config.max_frames == null and !config.bench and config.scenario == null and is_default_editor);
    if (allow_single_instance and SingleInstanceIpc.tryHandoff(config)) {
        return;
    }
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    // 1. Initialize NSApplication, Metal Device/Queue, Skia DirectContext & FontMgr
    const NSApplication = objc.objc_getClass("NSApplication");
    const app = objc.msgSend0(NSApplication, objc.id, "sharedApplication");
    _ = objc.msgSend1(app, bool, "setActivationPolicy:", @as(isize, 0));

    const mtl_device = objc.MTLCreateSystemDefaultDevice() orelse return error.MetalNotSupported;
    const mtl_queue = objc.msgSend0(mtl_device, objc.id, "newCommandQueue") orelse return error.MetalNotSupported;

    const delegate_obj = createWindowResizeDelegate();
    if (delegate_obj != null) {
        setupMainMenu(app, delegate_obj, config.title);
    }
    _ = objc.msgSend0(app, void, "finishLaunching");

    const gr_context = try skia.DirectContext.initMetal(mtl_device, mtl_queue);
    defer gr_context.deinit();

    // Size Skia's GPU resource cache limit to 64 MB across open windows for Retina surfaces, text blobs, and path masks
    gr_context.setResourceCacheLimit(64 * 1024 * 1024);

    const font_mgr = try skia.FontMgr.initDefault();
    defer font_mgr.deinit();

    const debug_paint = try skia.Paint.init();
    defer debug_paint.deinit();
    debug_paint.setAntiAlias(true);
    debug_paint.setStyle(.stroke);
    debug_paint.setStrokeWidth(1.5);
    debug_paint.setColor(skia.Color.argb(220, 16, 185, 129));

    const wasm_path_z: [*:0]const u8 = config.wasm_path orelse "zig-out/wasm/lightning_guest.wasm";
    var host = MacWindowHost{
        .allocator = std.heap.c_allocator,
        .config = config,
        .app = app,
        .mtl_device = mtl_device,
        .mtl_queue = mtl_queue,
        .delegate_obj = delegate_obj,
        .gr_context = gr_context,
        .font_mgr = font_mgr,
        .debug_paint = debug_paint,
        .hot_lib = HotDylib{
            .watch_path = config.dylib_path,
        },
        .hot_wasm = if (use_wasm) hot_wasm_mod.HotWasm.init(std.heap.c_allocator, config.initial_workspace orelse ".") else null,
        .use_wasm = use_wasm,
        .wasm_sync = wasm_sync_mod.WasmSyncServer.init(
            std.heap.c_allocator,
            wasm_sync_mod.DEFAULT_PORT,
            if (use_wasm) std.mem.sliceTo(wasm_path_z, 0) else "",
            "zig-out/wasm-plugins",
        ),
    };
    g_mac_host = &host;
    defer {
        for (host.windows.items) |win| {
            host.destroyWindowInstance(win);
        }
        host.windows.deinit(host.allocator);
        host.pending_new_windows.deinit(host.allocator);
        if (host.wasm_sync) |*ws| {
            ws.deinit();
            host.wasm_sync = null;
        }
        if (host.hot_wasm) |*hw| {
            hw.deinit();
            host.hot_wasm = null;
        }
        host.hot_lib.handle = null;
        host.hot_lib.has_temp_path = false;
        g_mac_host = null;
    }

    _ = try host.createWindowInstance(config.initial_workspace, config.empty_workspace);
    activateMacApp(app);

    var trace_collector = profiler.TraceCollector.init(std.heap.c_allocator, config.trace_path != null);
    defer {
        if (config.trace_path) |tp| {
            trace_collector.writeJsonFile(tp) catch {};
        }
        trace_collector.deinit();
    }

    var metrics_collector = profiler.FrameMetricsCollector.init(std.heap.c_allocator);
    defer {
        if (config.bench) {
            metrics_collector.printSummary();
        }
        if (config.metrics_json_path) |mp| {
            metrics_collector.writeJsonFile(mp) catch {};
        }
        metrics_collector.deinit();
    }

    var debug_server = profiler.LiveDebugServer.init(std.heap.c_allocator);
    defer debug_server.deinit();

    var ipc_server = if (allow_single_instance) SingleInstanceIpc.startListening() else SingleInstanceIpc{};
    defer ipc_server.deinit();

    var render_watchdog = watchdog.RenderWatchdog.init(.{
        .panic_ms = config.stall_panic_ms,
        .warn_ms = config.stall_warn_ms,
    });
    render_watchdog.start();
    host.render_watchdog = &render_watchdog;
    host.metrics_collector = &metrics_collector;
    for (host.windows.items) |w| {
        render_watchdog.registerWindow(&w.ctx, &w.host_snapshot, &metrics_collector, host.hot_lib.app_dump_crash_recovery);
    }
    defer {
        host.render_watchdog = null;
        host.metrics_collector = null;
        render_watchdog.deinit();
    }

    const scenario = if (config.scenario) |s| profiler.ScenarioKind.fromString(s) else .none;
    const effective_max_frames: ?usize = config.max_frames orelse if (config.bench) 300 else null;

    const NSDate = objc.objc_getClass("NSDate");
    const NSEvent = objc.objc_getClass("NSEvent");
    const NSWindowClass = objc.objc_getClass("NSWindow");
    var purged_for_idle = false;
    var last_loop_frame_time: f64 = 0;
    var host_tick_count: u64 = 0;
    const min_frame_interval: f64 = 1.0 / 60.0; // Pace animation & drag loop to 60Hz VSync

    // 4. Multi-Window Event-Driven Idle-Sleeping & Partial Scissor Render Loop
    while (host.windows.items.len > 0 or host.pending_new_windows.items.len > 0) {
        var t_frame_start = profiler.nowNs();
        const frame_pool = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(frame_pool);

        var any_active_window = (host.pending_new_windows.items.len > 0);
        for (host.windows.items) |win| {
            if (win.ctx.needs_continuous_redraw or win.redraw_frames_remaining > 0 or win.ctx.force_full_redraw) {
                any_active_window = true;
                break;
            }
        }

        const should_sleep = (scenario == .none) and !any_active_window and (effective_max_frames == null);
        if (should_sleep and !purged_for_idle) {
            gr_context.purgeUnlockedResources(false);
            gr_context.freeGpuResources();
            purged_for_idle = true;
        } else if (!should_sleep) {
            purged_for_idle = false;
        }

        const now = objc.CFAbsoluteTimeGetCurrent();
        const elapsed = now - last_loop_frame_time;
        const is_sleeping_wait = should_sleep or (elapsed < min_frame_interval and effective_max_frames == null and !config.bench);
        var wait_until = if (should_sleep)
            objc.msgSend1(NSDate, objc.id, "dateWithTimeIntervalSinceNow:", @as(f64, 0.25))
        else if (elapsed < min_frame_interval and effective_max_frames == null and !config.bench)
            objc.msgSend1(NSDate, objc.id, "dateWithTimeIntervalSinceNow:", min_frame_interval - elapsed)
        else
            objc.msgSend0(NSDate, objc.id, "distantPast");

        for (host.windows.items) |win| {
            win.had_event = false;
            win.saw_left_down = false;
            win.saw_left_up = false;
            win.saw_right_down = false;
            win.saw_right_up = false;
        }

        if (scenario != .none) {
            if (host.activeOrKeyWindow()) |active_win| {
                profiler.runScenarioTick(scenario, active_win.ctx.frame_count, &active_win.ctx);
                active_win.redraw_frames_remaining = 2;
            }
        }

        var t_events_start = profiler.nowNs();
        var first_event_wait = is_sleeping_wait;
        while (true) {
            const event = objc.msgSend4(
                app,
                objc.id,
                "nextEventMatchingMask:untilDate:inMode:dequeue:",
                @as(usize, std.math.maxInt(usize)),
                wait_until,
                objc.NSDefaultRunLoopMode,
                true,
            );
            if (first_event_wait) {
                first_event_wait = false;
                const t_woke = profiler.nowNs();
                t_frame_start = t_woke;
                t_events_start = t_woke;
            }
            if (event == null) break;

            wait_until = objc.msgSend0(NSDate, objc.id, "distantPast");

            const event_window = objc.msgSend0(event, objc.id, "window");
            const win_opt = if (event_window != null)
                host.findWindowByNSWindow(event_window)
            else
                host.activeOrKeyWindow();

            // Forward events belonging to auxiliary panels (e.g., macOS Emoji & Symbols picker)
            // directly to AppKit so they never trigger clicks, scrolling, or key actions in our windows.
            if (event_window != null and win_opt == null) {
                if (host.activeOrKeyWindow()) |active_win| {
                    active_win.redraw_frames_remaining = @max(active_win.redraw_frames_remaining, 30);
                }
                _ = objc.msgSend1(app, void, "sendEvent:", event);
                _ = objc.msgSend0(app, void, "updateWindows");
                continue;
            }

            if (win_opt) |win| {
                const bounds_now = objc.msgSend0(win.content_view, objc.NSRect, "bounds");
                const cur_h: f32 = @floatCast(bounds_now.size.height);
                const event_type = objc.msgSend0(event, usize, "type");
                const screen_pt = objc.msgSend0(NSEvent, objc.NSPoint, "mouseLocation");
                const my_win_num = objc.msgSend0(win.window, isize, "windowNumber");

                if (screen_pt.x != win.cached_mouse_screen_x or
                    screen_pt.y != win.cached_mouse_screen_y or
                    event_type == objc.NSEventTypeLeftMouseDown or
                    event_type == objc.NSEventTypeRightMouseDown)
                {
                    const top_win_at_event = objc.msgSend2(
                        NSWindowClass,
                        isize,
                        "windowNumberAtPoint:belowWindowWithWindowNumber:",
                        screen_pt,
                        @as(isize, 0),
                    );
                    for (host.windows.items) |other_win| {
                        other_win.cached_mouse_screen_x = screen_pt.x;
                        other_win.cached_mouse_screen_y = screen_pt.y;
                        const other_num = objc.msgSend0(other_win.window, isize, "windowNumber");
                        const now_over = (other_num <= 0) or (top_win_at_event == other_num);
                        if (now_over or other_win.cached_cursor_over_our_window) {
                            other_win.had_event = true;
                        }
                        other_win.cached_cursor_over_our_window = now_over;
                    }
                } else if (win.cached_cursor_over_our_window or win.prev_mouse_down or win.prev_right_mouse_down or event_type == objc.NSEventTypeKeyDown or event_type == objc.NSEventTypeKeyUp or event_type == objc.NSEventTypeFlagsChanged) {
                    win.had_event = true;
                }
                const event_over_our_window = win.cached_cursor_over_our_window;

                if (event_type == objc.NSEventTypeRightMouseDown) {
                    if (event_window == win.window and event_over_our_window) {
                        win.saw_right_down = true;
                        win.prev_right_mouse_down = true;
                    }
                } else if (event_type == objc.NSEventTypeRightMouseUp) {
                    for (host.windows.items) |w| {
                        if (w.prev_right_mouse_down or w.saw_right_down) {
                            w.saw_right_up = true;
                        }
                        w.prev_right_mouse_down = false;
                    }
                } else if (event_type == objc.NSEventTypeLeftMouseDown) {
                    win.titlebar_drag_armed = false;
                    if (event_window == win.window and event_over_our_window) {
                        const cur_style = objc.msgSend0(win.window, usize, "styleMask");
                        const in_fullscreen = ((cur_style & objc.NSWindowStyleMaskFullScreen) != 0) or win.in_fullscreen_enter;
                        const loc = objc.msgSend0(event, objc.NSPoint, "locationInWindow");
                        const click_x: f32 = @floatCast(loc.x);
                        const click_y: f32 = cur_h - @as(f32, @floatCast(loc.y));
                        const cur_w: f32 = @floatCast(bounds_now.size.width);
                        if (!in_fullscreen) {
                            const pill_left = (cur_w - 300.0) * 0.5;
                            const pill_right = pill_left + 300.0;
                            const in_center_pill = (click_x >= pill_left and click_x <= pill_right and click_y >= 5.0 and click_y <= 31.0);
                            if (click_y >= 6.0 and click_y <= 36.0 and click_x > 78.0 and click_x < cur_w - 8.0 and !in_center_pill) {
                                const click_count = objc.msgSend0(event, isize, "clickCount");
                                if (click_count >= 2) {
                                    _ = objc.msgSend1(win.window, void, "zoom:", @as(objc.id, null));
                                    continue;
                                }
                                win.titlebar_drag_armed = true;
                            }
                        }
                        if (click_x >= 0 and click_x <= cur_w and click_y >= 0 and click_y <= cur_h) {
                            win.saw_left_down = true;
                            win.prev_mouse_down = true;
                            const raw_clicks = objc.msgSend0(event, isize, "clickCount");
                            win.ctx.mouse_click_count = @intCast(std.math.clamp(raw_clicks, 1, 4));
                            const flags = objc.msgSend0(event, usize, "modifierFlags");
                            win.ctx.mouse_shift = (flags & objc.NSEventModifierFlagShift) != 0;
                            win.ctx.mouse_alt = (flags & objc.NSEventModifierFlagOption) != 0;
                            win.ctx.mouse_ctrl = (flags & objc.NSEventModifierFlagControl) != 0;
                            win.ctx.mouse_cmd = (flags & objc.NSEventModifierFlagCommand) != 0;
                        }
                    }
                    _ = my_win_num;
                } else if (event_type == objc.NSEventTypeLeftMouseDragged) {
                    if (win.titlebar_drag_armed) {
                        win.titlebar_drag_armed = false;
                        win.prev_mouse_down = false;
                        win.saw_left_down = false;
                        watchdog.pauseModalGlobal();
                        defer watchdog.resumeModalGlobal();
                        _ = objc.msgSend1(win.window, void, "performWindowDragWithEvent:", event);
                        continue;
                    }
                } else if (event_type == objc.NSEventTypeLeftMouseUp) {
                    for (host.windows.items) |w| {
                        w.titlebar_drag_armed = false;
                        if (w.prev_mouse_down or w.saw_left_down) {
                            w.saw_left_up = true;
                        }
                        w.prev_mouse_down = false;
                    }
                } else if (event_type == objc.NSEventTypeScrollWheel) {
                    if (event_window == win.window and event_over_our_window) {
                        const has_precise = objc.msgSend0(event, bool, "hasPreciseScrollingDeltas");
                        const raw_dx: f32 = @floatCast(objc.msgSend0(event, objc.CGFloat, "scrollingDeltaX"));
                        const raw_dy: f32 = @floatCast(objc.msgSend0(event, objc.CGFloat, "scrollingDeltaY"));
                        const flags = objc.msgSend0(event, usize, "modifierFlags");
                        win.ctx.mouse_shift = (flags & objc.NSEventModifierFlagShift) != 0;
                        const mult: f32 = if (has_precise) 1.0 else 14.0;
                        win.ctx.scroll_dx += raw_dx * mult;
                        win.ctx.scroll_dy += raw_dy * mult;
                    }
                } else if (event_type == objc.NSEventTypeMagnify) {
                    if (event_window == win.window and event_over_our_window) {
                        const raw_mag: f32 = @floatCast(objc.msgSend0(event, objc.CGFloat, "magnification"));
                        win.ctx.magnify_delta += raw_mag;
                    }
                } else if (event_type == objc.NSEventTypeSmartMagnify) {
                    if (event_window == win.window and event_over_our_window) {
                        win.ctx.magnify_delta += 0.35;
                    }
                } else if (event_type == objc.NSEventTypeKeyDown) {
                    render_watchdog.bindWindow(&win.ctx, &win.host_snapshot, &metrics_collector, host.hot_lib.app_dump_crash_recovery);
                    defer render_watchdog.unbindWindow(&win.ctx);
                    win.ctx.beginWatchdogPhase(.events);
                    const handled_key = handleMacKeyDown(&host, win, event);
                    render_watchdog.endPhase(&win.ctx);
                    if (handled_key) {
                        win.had_event = true;
                        continue;
                    }
                }
            }

            _ = objc.msgSend1(app, void, "sendEvent:", event);
            _ = objc.msgSend0(app, void, "updateWindows");
        }

        const t_events_end = profiler.nowNs();
        const events_ns = t_events_end - t_events_start;
        trace_collector.record("AppKit.Events", "event", t_events_start, t_events_end);

        if (host.activeOrKeyWindow()) |dbg_win| {
            render_watchdog.registerWindow(&dbg_win.ctx, &dbg_win.host_snapshot, &metrics_collector, host.hot_lib.app_dump_crash_recovery);
            if (debug_server.poll(&dbg_win.ctx, &metrics_collector, &trace_collector)) {
                dbg_win.redraw_frames_remaining = @max(dbg_win.redraw_frames_remaining, 2);
            }
        }
        if (ipc_server.poll(&host)) {
            activateMacApp(app);
        }

        // Reap any windows closed via titlebar close button (`!isVisible`) or `Shift+Cmd+W` (`pending_close`)
        var w_idx: usize = host.windows.items.len;
        while (w_idx > 0) {
            w_idx -= 1;
            const win = host.windows.items[w_idx];
            if (win.pending_close or !objc.msgSend0(win.window, bool, "isVisible")) {
                _ = host.windows.orderedRemove(w_idx);
                host.destroyWindowInstance(win);
            }
        }

        if (host.windows.items.len == 0 and host.pending_new_windows.items.len == 0) break;

        if (effective_max_frames) |limit| {
            if (host.windows.items.len > 0 and host.windows.items[0].ctx.frame_count >= limit) break;
        }

        // Check for hot-reloaded dylib (every ~15 ticks when animating, or on every 250ms idle wakeup)
        if (should_sleep or host_tick_count % 15 == 0) {
            if (host.checkHotReloadAll()) {
                for (host.windows.items) |win| {
                    win.ctx.force_full_redraw = true;
                    win.redraw_frames_remaining = 2;
                }
            }
        }
        host_tick_count += 1;

        var any_presented = false;
        for (host.windows.items) |win| {
            const bounds = objc.msgSend0(win.content_view, objc.NSRect, "bounds");
            const scale = objc.msgSend0(win.window, objc.CGFloat, "backingScaleFactor");
            if (bounds.size.width <= 0 or bounds.size.height <= 0) continue;

            const cur_style_mask = objc.msgSend0(win.window, usize, "styleMask");
            const is_fullscreen = (((cur_style_mask & objc.NSWindowStyleMaskFullScreen) != 0) or win.in_fullscreen_enter) and !win.in_fullscreen_exit;
            if (is_fullscreen) {
                win.enforceFullScreenFrame();
            }
            if (is_fullscreen != win.prev_fullscreen) {
                win.prev_fullscreen = is_fullscreen;
                win.ctx.force_full_redraw = true;
                win.redraw_frames_remaining = 4;
            }

            win.ctx.width = @floatCast(bounds.size.width);
            win.ctx.height = @floatCast(bounds.size.height);
            win.ctx.dpi_scale = @floatCast(scale);
            win.ctx.is_fullscreen = is_fullscreen;

            const size_changed = (win.ctx.width != win.prev_w) or (win.ctx.height != win.prev_h) or (win.ctx.dpi_scale != win.prev_scale);
            if (size_changed or win.backbuffer_surface == null) {
                const phys_w: i32 = @intFromFloat(@round(bounds.size.width * scale));
                const phys_h: i32 = @intFromFloat(@round(bounds.size.height * scale));
                if (win.backbuffer_surface) |old_s| old_s.deinit();
                win.backbuffer_surface = try skia.Surface.initRenderTarget(
                    gr_context,
                    skia.ImageInfo.initBgra8888Premul(phys_w, phys_h),
                    1,
                );
                _ = objc.msgSend1(win.metal_layer, void, "setFrame:", bounds);
                _ = objc.msgSend1(win.metal_layer, void, "setContentsScale:", scale);
                _ = objc.msgSend1(win.metal_layer, void, "setDrawableSize:", objc.NSSize{
                    .width = bounds.size.width * scale,
                    .height = bounds.size.height * scale,
                });
                win.ctx.force_full_redraw = true;
                win.redraw_frames_remaining = 4;
                win.prev_w = win.ctx.width;
                win.prev_h = win.ctx.height;
                win.prev_scale = win.ctx.dpi_scale;
            } else if (win.had_event or win.ctx.text_input_len > 0 or win.ctx.key_event_count > 0) {
                win.redraw_frames_remaining = @max(win.redraw_frames_remaining, 2);
            }

            if (win.redraw_frames_remaining > 0) {
                win.redraw_frames_remaining -= 1;
            }

            const has_user_input = win.had_event or
                win.saw_left_down or win.saw_left_up or
                win.saw_right_down or win.saw_right_up or
                win.ctx.text_input_len > 0 or
                win.ctx.key_event_count > 0 or
                win.ctx.scroll_dx != 0 or
                win.ctx.scroll_dy != 0 or
                win.ctx.magnify_delta != 0;

            const win_should_sleep = (scenario == .none) and !win.ctx.needs_continuous_redraw and (win.redraw_frames_remaining == 0) and (effective_max_frames == null);
            if (win_should_sleep and !has_user_input and !size_changed and !win.ctx.force_full_redraw) {
                if (now - win.last_idle_poll_time < 0.9) {
                    continue;
                }
                win.last_idle_poll_time = now;
            } else {
                win.last_idle_poll_time = now;
            }

            const my_win_num = objc.msgSend0(win.window, isize, "windowNumber");
            const screen_mouse_loc = objc.msgSend0(NSEvent, objc.NSPoint, "mouseLocation");
            if (screen_mouse_loc.x != win.cached_mouse_screen_x or screen_mouse_loc.y != win.cached_mouse_screen_y) {
                win.cached_mouse_screen_x = screen_mouse_loc.x;
                win.cached_mouse_screen_y = screen_mouse_loc.y;
                const top_win_num = objc.msgSend2(
                    NSWindowClass,
                    isize,
                    "windowNumberAtPoint:belowWindowWithWindowNumber:",
                    screen_mouse_loc,
                    @as(isize, 0),
                );
                win.cached_cursor_over_our_window = (my_win_num <= 0) or (top_win_num == my_win_num);
            }
            const cursor_over_our_window = win.cached_cursor_over_our_window;

            const pressed_mask = objc.msgSend0(NSEvent, usize, "pressedMouseButtons");
            if (win.prev_mouse_down and (pressed_mask & 1) == 0) {
                win.prev_mouse_down = false;
                win.saw_left_up = true;
            }
            if (win.prev_right_mouse_down and (pressed_mask & 2) == 0) {
                win.prev_right_mouse_down = false;
                win.saw_right_up = true;
            }

            win.ctx.mouse_down = win.prev_mouse_down or win.saw_left_down;
            win.ctx.mouse_pressed = win.saw_left_down;
            win.ctx.mouse_released = win.saw_left_up;

            win.ctx.right_mouse_down = win.prev_right_mouse_down or win.saw_right_down;
            win.ctx.right_mouse_pressed = win.saw_right_down;
            win.ctx.right_mouse_released = win.saw_right_up;

            if (cursor_over_our_window or win.ctx.mouse_down or win.ctx.right_mouse_down) {
                const mouse_loc = objc.msgSend0(win.window, objc.NSPoint, "mouseLocationOutsideOfEventStream");
                win.ctx.mouse_x = @floatCast(mouse_loc.x);
                win.ctx.mouse_y = win.ctx.height - @as(f32, @floatCast(mouse_loc.y));
            } else {
                win.ctx.mouse_x = -10000.0;
                win.ctx.mouse_y = -10000.0;
            }

            const backbuffer = win.backbuffer_surface.?;
            const back_canvas = backbuffer.canvas();
            _ = back_canvas.save();
            back_canvas.scale(win.ctx.dpi_scale, win.ctx.dpi_scale);

            const mod_flags = objc.msgSend0(NSEvent, usize, "modifierFlags");
            win.ctx.mouse_shift = (mod_flags & objc.NSEventModifierFlagShift) != 0;
            win.ctx.mouse_alt = (mod_flags & objc.NSEventModifierFlagOption) != 0;
            win.ctx.mouse_ctrl = (mod_flags & objc.NSEventModifierFlagControl) != 0;
            win.ctx.mouse_cmd = (mod_flags & objc.NSEventModifierFlagCommand) != 0;

            win.ctx.canvas = back_canvas.ptr;
            win.ctx.cursor_shape = .arrow;
            win.ctx.phase_input_us = 0;
            win.ctx.phase_paint_us = 0;

            const prev_dispatch = host.active_dispatch_window;
            host.active_dispatch_window = win;
            host.syncProcessCwdForWindow(win);
            render_watchdog.bindWindow(&win.ctx, &win.host_snapshot, &metrics_collector, host.hot_lib.app_dump_crash_recovery);
            defer render_watchdog.unbindWindow(&win.ctx);

            const t_tick_start = profiler.nowNs();
            profiler.signpostStart(.app_tick, @intCast(win.ctx.frame_count));
            win.ctx.beginWatchdogPhase(.pass_input);
            const did_paint = if (host.use_wasm)
                (if (host.hot_wasm) |*hw| hw.tick(&win.ctx) else false)
            else if (host.hot_lib.app_tick) |tick_fn|
                tick_fn(&win.ctx)
            else
                false;
            render_watchdog.finishTickPhase(&win.ctx);
            profiler.signpostEnd(.app_tick, @intCast(win.ctx.frame_count));
            const t_tick_end = profiler.nowNs();
            host.syncWindowNativeTitle(win);
            host.active_dispatch_window = prev_dispatch;

            win.ctx.canvas = null;
            win.ctx.clearFrameInput();

            if (win.ctx.phase_input_us > 0) {
                const input_dur_ns = @as(u64, win.ctx.phase_input_us) * 1000;
                trace_collector.record("Pass.input", "layout", t_tick_start, t_tick_start + input_dur_ns);
            }
            if (win.ctx.phase_paint_us > 0) {
                const paint_dur_ns = @as(u64, win.ctx.phase_paint_us) * 1000;
                trace_collector.record("Pass.paint", "render", t_tick_end - paint_dur_ns, t_tick_end);
            }

            if (cursor_over_our_window and win.ctx.cursor_shape != win.prev_cursor_shape) {
                win.prev_cursor_shape = win.ctx.cursor_shape;
                applyMacCursorShape(win.ctx.cursor_shape);
            }

            back_canvas.restore();

            if (!did_paint and effective_max_frames == null) {
                metrics_collector.recordIdleWakeup(&win.ctx);
                win.last_frame_time = objc.CFAbsoluteTimeGetCurrent();
                continue;
            }

            win.ctx.beginWatchdogPhase(.next_drawable);
            var drawable_handle: skia.c.gr_mtl_handle_t = null;
            const drawable_surface = skia.Surface.initMetalLayer(
                gr_context,
                win.metal_layer orelse {
                    render_watchdog.endPhase(&win.ctx);
                    continue;
                },
                1,
                .bgra_8888,
                &drawable_handle,
            ) catch {
                render_watchdog.endPhase(&win.ctx);
                continue;
            };
            render_watchdog.endPhase(&win.ctx);
            defer drawable_surface.deinit();

            const drawable_canvas = drawable_surface.canvas();
            backbuffer.draw(drawable_canvas, 0, 0, null);

            if (win.ctx.show_dirty_overlay) {
                _ = drawable_canvas.save();
                drawable_canvas.scale(win.ctx.dpi_scale, win.ctx.dpi_scale);
                drawable_canvas.drawRect(win.ctx.last_dirty_rect, debug_paint);
                drawable_canvas.restore();
            }

            const t_flush_start = profiler.nowNs();
            profiler.signpostStart(.gpu_flush, @intCast(win.ctx.frame_count));
            win.ctx.beginWatchdogPhase(.gpu_flush);
            gr_context.flushAndSubmit(false);
            render_watchdog.endPhase(&win.ctx);
            profiler.signpostEnd(.gpu_flush, @intCast(win.ctx.frame_count));
            const t_flush_end = profiler.nowNs();
            trace_collector.record("Skia.FlushAndSubmit", "gpu", t_flush_start, t_flush_end);
            win.last_frame_time = objc.CFAbsoluteTimeGetCurrent();
            any_presented = true;

            if (win.ctx.frame_count % 120 == 0) {
                gr_context.performDeferredCleanup(2000);
            }

            var t_present_start: u64 = 0;
            var t_present_end: u64 = 0;
            if (drawable_handle) |drawable_ptr| {
                win.ctx.beginWatchdogPhase(.metal_present);
                t_present_start = profiler.nowNs();
                profiler.signpostStart(.metal_present, @intCast(win.ctx.frame_count));
                const drawable: objc.id = @constCast(drawable_ptr);
                const cmd_buf = objc.msgSend0(mtl_queue, objc.id, "commandBuffer");
                _ = objc.msgSend1(cmd_buf, void, "presentDrawable:", drawable);
                _ = objc.msgSend0(cmd_buf, void, "commit");
                profiler.signpostEnd(.metal_present, @intCast(win.ctx.frame_count));
                t_present_end = profiler.nowNs();
                render_watchdog.endPhase(&win.ctx);
                trace_collector.record("Metal.Present", "gpu", t_present_start, t_present_end);
                objc.CFRelease(drawable_ptr);
            }

            const t_frame_end = profiler.nowNs();
            trace_collector.record("Frame", "frame", t_frame_start, t_frame_end);

            const gpu_usage = gr_context.getResourceCacheUsage();
            const total_win_area = @max(1.0, win.ctx.width * win.ctx.height);
            const dirty_area = skia.Rect.area(win.ctx.last_dirty_rect);
            metrics_collector.recordFrame(
                .{
                    .total_ns = t_frame_end - t_frame_start,
                    .events_ns = events_ns,
                    .input_ns = @as(u64, win.ctx.phase_input_us) * 1000,
                    .paint_ns = @as(u64, win.ctx.phase_paint_us) * 1000,
                    .gpu_flush_ns = t_flush_end - t_flush_start,
                    .metal_present_ns = if (t_present_end >= t_present_start) t_present_end - t_present_start else 0,
                    .damage_pct = @floatCast((dirty_area / total_win_area) * 100.0),
                },
                gpu_usage.bytes,
                gpu_usage.resources,
                &win.ctx,
            );

            win.ctx.frame_count += 1;
        }

        if (any_presented) {
            last_loop_frame_time = objc.CFAbsoluteTimeGetCurrent();
        }

        // Materialize any windows requested during `app_tick` (e.g. Cmd+N / Shift+Cmd+N)
        if (host.pending_new_windows.items.len > 0) {
            for (host.pending_new_windows.items) |spec| {
                const ws_slice: ?[]const u8 = if (spec.workspace_len > 0)
                    spec.workspace_buf[0..spec.workspace_len]
                else
                    null;
                const new_win = host.createWindowInstance(ws_slice, spec.start_empty) catch continue;
                new_win.ctx.force_full_redraw = true;
                new_win.redraw_frames_remaining = 4;
            }
            host.pending_new_windows.clearRetainingCapacity();
            activateMacApp(app);
        }
    }
}

fn handleMacKeyDown(host: *MacWindowHost, win: *WindowInstance, event: objc.id) bool {
    const ctx = &win.ctx;
    const flags = objc.msgSend0(event, usize, "modifierFlags");
    const shift = (flags & objc.NSEventModifierFlagShift) != 0;
    const ctrl = (flags & objc.NSEventModifierFlagControl) != 0;
    const alt = (flags & objc.NSEventModifierFlagOption) != 0;
    const cmd = (flags & objc.NSEventModifierFlagCommand) != 0;

    const hw_keycode = objc.msgSend0(event, u16, "keyCode");

    // Allow Cmd+Q (12) to pass through to AppKit for standard application termination
    if (cmd and hw_keycode == 12) {
        return false;
    }

    // Standard macOS window cycling: Cmd+` / Shift+Cmd+` (keyCode 50)
    if (cmd and !ctrl and !alt and hw_keycode == 50) {
        const count = host.windows.items.len;
        if (count > 1) {
            var cur_idx: usize = 0;
            for (host.windows.items, 0..) |w, i| {
                if (w == win) {
                    cur_idx = i;
                    break;
                }
            }
            const next_idx = if (shift)
                (cur_idx + count - 1) % count
            else
                (cur_idx + 1) % count;
            const next_win = host.windows.items[next_idx];
            _ = objc.msgSend1(next_win.window, void, "makeKeyAndOrderFront:", @as(objc.id, null));
            _ = objc.msgSend1(next_win.window, bool, "makeFirstResponder:", next_win.content_view);
            next_win.redraw_frames_remaining = @max(next_win.redraw_frames_remaining, 2);
        }
        return true;
    }

    // Standard macOS Fullscreen toggle shortcut: Ctrl+Cmd+F (keyCode 3)
    if (cmd and ctrl and hw_keycode == 3) {
        _ = objc.msgSend1(win.window, void, "toggleFullScreen:", @as(objc.id, null));
        return true;
    }

    const mapped_key: app_api.KeyCode = switch (hw_keycode) {
        123 => .left,
        124 => .right,
        125 => .down,
        126 => .up,
        115 => .home,
        119 => .end,
        116 => .page_up,
        121 => .page_down,
        51 => .backspace,
        117 => .delete_forward,
        36, 76 => .enter,
        48 => .tab,
        53 => .escape,
        0 => if (cmd or ctrl) .key_a else .none,
        1 => if (cmd or ctrl) .key_s else .none,
        2 => if (cmd or ctrl) .key_d else .none,
        3 => if (cmd or ctrl) .key_f else .none,
        4 => if (cmd or ctrl) .key_h else .none,
        5 => if (cmd or ctrl) .key_g else .none,
        6 => if (cmd or ctrl) .key_z else .none,
        7 => if (cmd or ctrl) .key_x else .none,
        8 => if (cmd or ctrl) .key_c else .none,
        9 => if (cmd or ctrl) .key_v else .none,
        11 => if (cmd or ctrl) .key_b else .none,
        12 => if (cmd or ctrl) .key_q else .none,
        13 => if (cmd or ctrl) .key_w else .none,
        14 => if (cmd or ctrl) .key_e else .none,
        15 => if (cmd or ctrl) .key_r else .none,
        16 => if (cmd or ctrl) .key_y else .none,
        17 => if (cmd or ctrl) .key_t else .none,
        18 => if (cmd or ctrl) .key_1 else .none,
        19 => if (cmd or ctrl) .key_2 else .none,
        20 => if (cmd or ctrl) .key_3 else .none,
        21 => if (cmd or ctrl) .key_4 else .none,
        23 => if (cmd or ctrl) .key_5 else .none,
        22 => if (cmd or ctrl) .key_6 else .none,
        26 => if (cmd or ctrl) .key_7 else .none,
        28 => if (cmd or ctrl) .key_8 else .none,
        25 => if (cmd or ctrl) .key_9 else .none,
        29 => if (cmd or ctrl) .key_0 else .none,
        27 => if (cmd or ctrl) .key_minus else .none,
        30 => if (cmd or ctrl) .key_rbracket else .none,
        31 => if (cmd or ctrl) .key_o else .none,
        32 => if (cmd or ctrl) .key_u else .none,
        33 => if (cmd or ctrl) .key_lbracket else .none,
        34 => if (cmd or ctrl) .key_i else .none,
        35 => if (cmd or ctrl) .key_p else .none,
        37 => if (cmd or ctrl) .key_l else .none,
        38 => if (cmd or ctrl) .key_j else .none,
        40 => if (cmd or ctrl) .key_k else .none,
        42 => if (cmd or ctrl) .key_backslash else .none,
        44 => if (cmd or ctrl) .key_slash else .none,
        45 => if (cmd or ctrl) .key_n else .none,
        46 => if (cmd or ctrl) .key_m else .none,
        49 => if (cmd or ctrl) .key_space else .none,
        122 => .f1,
        120 => .f2,
        99 => .f3,
        118 => .f4,
        96 => .f5,
        97 => .f6,
        98 => .f7,
        100 => .f8,
        101 => .f9,
        109 => .f10,
        103 => .f11,
        111 => .f12,
        else => .none,
    };

    if (mapped_key != .none) {
        ctx.pushKeyEvent(.{
            .key = mapped_key,
            .shift = shift,
            .cmd = cmd,
            .alt = alt,
            .ctrl = ctrl,
        });
        return true;
    }

    if (!cmd and !ctrl) {
        const chars_ns = objc.msgSend0(event, objc.id, "characters");
        if (chars_ns != null) {
            if (objc.msgSend0(chars_ns, ?[*:0]const u8, "UTF8String")) |c_str| {
                const slice = std.mem.span(c_str);
                // Filter out macOS Private Use Area function keys (0xEF 0x9C ...)
                if (slice.len >= 3 and slice[0] == 0xEF and slice[1] == 0x9C) {
                    return true;
                }
                ctx.pushTextInput(slice);
                return true;
            }
        }
    }

    return true;
}

fn applyMacCursorShape(shape: app_api.CursorShape) void {
    const NSCursor = objc.objc_getClass("NSCursor");
    if (NSCursor == null) return;
    const cursor_obj: objc.id = switch (shape) {
        .arrow => objc.msgSend0(NSCursor, objc.id, "arrowCursor"),
        .pointing_hand => objc.msgSend0(NSCursor, objc.id, "pointingHandCursor"),
        .ibeam => objc.msgSend0(NSCursor, objc.id, "IBeamCursor"),
        .resize_ew => objc.msgSend0(NSCursor, objc.id, "resizeLeftRightCursor"),
        .resize_ns => objc.msgSend0(NSCursor, objc.id, "resizeUpDownCursor"),
        .crosshair => objc.msgSend0(NSCursor, objc.id, "crosshairCursor"),
        .grab => objc.msgSend0(NSCursor, objc.id, "openHandCursor"),
        .grabbing => objc.msgSend0(NSCursor, objc.id, "closedHandCursor"),
        .not_allowed => objc.msgSend0(NSCursor, objc.id, "operationNotAllowedCursor"),
    };
    if (cursor_obj != null) {
        _ = objc.msgSend0(cursor_obj, void, "set");
    }
}

fn macGetClipboardImpl(buf_ptr: ?[*]u8, buf_cap: usize) callconv(.c) usize {
    const NSPasteboard = objc.objc_getClass("NSPasteboard");
    if (NSPasteboard == null) return 0;
    const pb = objc.msgSend0(NSPasteboard, objc.id, "generalPasteboard");
    if (pb == null) return 0;
    const ns_str = objc.msgSend1(pb, objc.id, "stringForType:", objc.nsString("public.utf8-plain-text"));
    if (ns_str == null) return 0;
    const c_str = objc.msgSend0(ns_str, ?[*:0]const u8, "UTF8String") orelse return 0;
    const slice = std.mem.span(c_str);
    if (buf_ptr) |bp| {
        if (buf_cap > 0) {
            const n = @min(slice.len, buf_cap);
            @memcpy(bp[0..n], slice[0..n]);
        }
    }
    return slice.len;
}

fn macSetClipboardImpl(ptr: [*]const u8, len: usize) callconv(.c) void {
    const NSPasteboard = objc.objc_getClass("NSPasteboard");
    if (NSPasteboard == null) return;
    const pb = objc.msgSend0(NSPasteboard, objc.id, "generalPasteboard");
    if (pb == null) return;
    _ = objc.msgSend0(pb, isize, "clearContents");

    const NSString = objc.objc_getClass("NSString");
    const str_alloc = objc.msgSend0(NSString, objc.id, "alloc");
    const ns_str = objc.msgSend3(
        str_alloc,
        objc.id,
        "initWithBytes:length:encoding:",
        ptr,
        len,
        @as(usize, 4), // NSUTF8StringEncoding = 4
    );
    if (ns_str != null) {
        _ = objc.msgSend2(pb, bool, "setString:forType:", ns_str, objc.nsString("public.utf8-plain-text"));
    }
}

extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;

fn macNewWindowImpl(workspace_ptr: ?[*]const u8, workspace_len: usize) callconv(.c) bool {
    const host = g_mac_host orelse return false;
    const ws_slice: []const u8 = if (workspace_ptr) |p| p[0..workspace_len] else "";
    return host.queueNewWindow(ws_slice, ws_slice.len == 0);
}

fn macWindowActionImpl(action: u32, _: f32, _: f32) callconv(.c) void {
    const host = g_mac_host orelse return;
    switch (action) {
        app_api.PlatformContext.ActionCloseWindow => {
            if (host.activeOrKeyWindow()) |win| {
                win.pending_close = true;
                win.redraw_frames_remaining = @max(win.redraw_frames_remaining, 2);
            }
        },
        app_api.PlatformContext.ActionNewWindow => {
            _ = host.queueNewWindow("", true);
        },
        else => {},
    }
}

extern "c" const _NSConcreteStackBlock: [32]?*anyopaque;

const ModalSheetState = struct {
    done: bool = false,
    response: isize = 0,
};

const g_modal_sheet_layout: u8 = 0;

const ObjcBlockDescriptor = extern struct {
    reserved: usize = 0,
    size: usize,
    signature: [*:0]const u8,
    layout: *const u8,
};

const ModalSheetBlock = extern struct {
    isa: *const anyopaque,
    flags: c_uint = 0xC0000000, // BLOCK_HAS_SIGNATURE | BLOCK_HAS_EXTENDED_LAYOUT
    reserved: c_uint = 0,
    invoke: *const fn (*ModalSheetBlock, isize) callconv(.c) void,
    descriptor: *const ObjcBlockDescriptor,
    state: *ModalSheetState,
};

const g_modal_sheet_block_desc = ObjcBlockDescriptor{
    .reserved = 0,
    .size = @sizeOf(ModalSheetBlock),
    .signature = "v16@?0q8",
    .layout = &g_modal_sheet_layout,
};

fn onModalSheetComplete(block: *ModalSheetBlock, resp: isize) callconv(.c) void {
    block.state.response = resp;
    block.state.done = true;
}

fn activateMacApp(app: objc.id) void {
    if (app == null) return;
    if (objc.objc_getClass("NSRunningApplication")) |NSRunningApplication| {
        const cur_app = objc.msgSend0(NSRunningApplication, objc.id, "currentApplication");
        if (cur_app != null) {
            // NSApplicationActivateAllWindows (1 << 0) | NSApplicationActivateIgnoringOtherApps (1 << 1)
            _ = objc.msgSend1(cur_app, bool, "activateWithOptions:", @as(usize, 3));
        }
    }
    _ = objc.msgSend1(app, void, "activateIgnoringOtherApps:", true);
    const sel_activate = objc.sel_registerName("activate");
    if (objc.msgSend1(app, bool, "respondsToSelector:", sel_activate)) {
        _ = objc.msgSend0(app, void, "activate");
    }
}

fn prepareMacModalPanel(prefer_parent_dir: bool, start_dir_z_buf: *[512:0]u8) bool {
    const host = g_mac_host;
    const active_win = if (host) |h| h.activeOrKeyWindow() else null;
    const NSApplication = objc.objc_getClass("NSApplication");
    const NSDate = objc.objc_getClass("NSDate");
    const app = if (NSApplication != null) objc.msgSend0(NSApplication, objc.id, "sharedApplication") else null;

    if (active_win) |win| {
        if (objc.msgSend0(win.window, bool, "isMiniaturized")) {
            _ = objc.msgSend1(win.window, void, "deminiaturize:", @as(objc.id, null));
        }
        _ = objc.msgSend1(win.window, void, "makeKeyAndOrderFront:", @as(objc.id, null));
        if (win.text_input_context != null) {
            _ = objc.msgSend0(win.text_input_context, void, "deactivate");
        }
    }

    if (app != null) {
        activateMacApp(app);
    }

    // Drain any pending menu-tracking / key-up events in NSDefaultRunLoopMode before launching
    // the XPC-backed NSOpenPanel modal session, and yield briefly so NSApp becomes active
    // (`foreground=1`) before openAndSavePanelService initializes its sidebar ViewBridge session.
    if (app != null and NSDate != null) {
        const distant_past = objc.msgSend0(NSDate, objc.id, "distantPast");
        var drain_i: usize = 0;
        while (drain_i < 24) : (drain_i += 1) {
            const ev = objc.msgSend4(
                app,
                objc.id,
                "nextEventMatchingMask:untilDate:inMode:dequeue:",
                @as(usize, std.math.maxInt(usize)),
                distant_past,
                objc.NSDefaultRunLoopMode,
                true,
            );
            if (ev == null) break;
            _ = objc.msgSend1(app, void, "sendEvent:", ev);
        }

        const is_interactive = (host != null and host.?.config.max_frames == null and !host.?.config.bench);
        if (is_interactive and !objc.msgSend0(app, bool, "isActive")) {
            var act_i: usize = 0;
            while (act_i < 12 and !objc.msgSend0(app, bool, "isActive")) : (act_i += 1) {
                const slice_until = objc.msgSend1(NSDate, objc.id, "dateWithTimeIntervalSinceNow:", @as(f64, 0.005));
                const ev = objc.msgSend4(
                    app,
                    objc.id,
                    "nextEventMatchingMask:untilDate:inMode:dequeue:",
                    @as(usize, std.math.maxInt(usize)),
                    slice_until,
                    objc.NSDefaultRunLoopMode,
                    true,
                );
                if (ev != null) {
                    _ = objc.msgSend1(app, void, "sendEvent:", ev);
                }
            }
        }
    }

    // Determine a fast local starting directory (prefer parent of active workspace for folder
    // selection without stepping into hidden `/Volumes` or `/Users`, and avoid iCloud-backed
    // ~/Documents or ~/Desktop where evicted cloud files can stall Finder/OpenPanel).
    const active_ws = if (active_win) |w| w.ctx.activeWorkspace() else "";
    var cwd_buf: [512]u8 = undefined;
    const base_dir_opt: ?[]const u8 = if (active_ws.len > 0 and active_ws.len < 500 and !std.mem.eql(u8, active_ws, "."))
        active_ws
    else if (getcwd(&cwd_buf, cwd_buf.len)) |cwd_z|
        std.mem.sliceTo(cwd_z, 0)
    else
        null;

    var has_start_dir = false;
    if (base_dir_opt) |cwd_slice| {
        if (cwd_slice.len > 0 and cwd_slice.len < 500) {
            var chosen: []const u8 = cwd_slice;
            if (prefer_parent_dir) {
                if (std.fs.path.dirname(cwd_slice)) |parent| {
                    if (parent.len > 1 and
                        !std.mem.eql(u8, parent, "/Volumes") and
                        !std.mem.eql(u8, parent, "/Users") and
                        !std.mem.endsWith(u8, parent, "/Documents") and
                        !std.mem.endsWith(u8, parent, "/Desktop"))
                    {
                        chosen = parent;
                    }
                }
            }
            if (std.mem.endsWith(u8, chosen, "/Documents") or std.mem.endsWith(u8, chosen, "/Desktop")) {
                if (std.fs.path.dirname(chosen)) |up| {
                    if (up.len > 1 and
                        !std.mem.eql(u8, up, "/Volumes") and
                        !std.mem.eql(u8, up, "/Users"))
                    {
                        chosen = up;
                    }
                }
            }
            @memcpy(start_dir_z_buf[0..chosen.len], chosen);
            start_dir_z_buf[chosen.len] = 0;
            if (fs_util.opendir(start_dir_z_buf)) |dirp| {
                _ = fs_util.closedir(dirp);
                has_start_dir = true;
            } else {
                start_dir_z_buf[0] = 0;
                has_start_dir = false;
            }
        }
    }

    // Clear any stale security-scoped bookmark in NSOSPLastRootDirectory before `[NSOpenPanel openPanel]`
    // initializes openAndSavePanelService (which otherwise resolves the bookmark during `_initBridgeAndStuff`).
    if (objc.objc_getClass("NSUserDefaults")) |NSUserDefaults| {
        const defaults = objc.msgSend0(NSUserDefaults, objc.id, "standardUserDefaults");
        if (defaults != null) {
            _ = objc.msgSend1(defaults, void, "removeObjectForKey:", objc.nsString("NSOSPLastRootDirectory"));
            if (has_start_dir) {
                const start_ns = objc.nsString(start_dir_z_buf);
                _ = objc.msgSend2(defaults, void, "setObject:forKey:", start_ns, objc.nsString("NSNavLastRootDirectory"));
            }
        }
    }
    return has_start_dir;
}

fn macPickFolderImpl(buf_ptr: [*]u8, buf_cap: usize) callconv(.c) usize {
    if (buf_cap == 0) return 0;
    watchdog.pauseModalGlobal();
    defer watchdog.resumeModalGlobal();
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    var start_dir_z_buf: [512:0]u8 = @splat(0);
    const has_start_dir = prepareMacModalPanel(true, &start_dir_z_buf);

    const NSOpenPanel = objc.objc_getClass("NSOpenPanel");
    if (NSOpenPanel == null) return 0;
    const panel = objc.msgSend0(NSOpenPanel, objc.id, "openPanel");
    if (panel == null) return 0;

    // Allow choosing both directories AND files so files inside folders are never greyed out,
    // and selecting either a folder or a file inside a project opens that workspace/file cleanly.
    _ = objc.msgSend1(panel, void, "setCanChooseFiles:", true);
    _ = objc.msgSend1(panel, void, "setCanChooseDirectories:", true);
    _ = objc.msgSend1(panel, void, "setAllowsMultipleSelection:", false);
    _ = objc.msgSend1(panel, void, "setCanCreateDirectories:", true);
    _ = objc.msgSend1(panel, void, "setResolvesAliases:", true);
    _ = objc.msgSend1(panel, void, "setTitle:", objc.nsString("Open Workspace Folder or File"));
    _ = objc.msgSend1(panel, void, "setPrompt:", objc.nsString("Open"));

    return runMacModalPanelAndCopyUrlPath(panel, has_start_dir, &start_dir_z_buf, buf_ptr, buf_cap);
}

fn runMacModalPanelAndCopyUrlPath(
    panel: objc.id,
    has_start_dir: bool,
    start_dir_z_buf: *const [512:0]u8,
    buf_ptr: [*]u8,
    buf_cap: usize,
) usize {
    const host = g_mac_host;
    if (host) |h| {
        h.modal_panel_depth += 1;
    }
    defer if (host) |h| {
        if (h.modal_panel_depth > 0) h.modal_panel_depth -= 1;
    };

    if (has_start_dir) {
        if (objc.objc_getClass("NSURL")) |NSURL| {
            const dir_url = objc.msgSend2(
                NSURL,
                objc.id,
                "fileURLWithPath:isDirectory:",
                objc.nsString(start_dir_z_buf),
                true,
            );
            if (dir_url != null) {
                _ = objc.msgSend1(panel, void, "setDirectoryURL:", dir_url);
            }
        }
    }

    const active_win = if (host) |h| h.activeOrKeyWindow() else null;
    const prev_in_cb = if (active_win) |win| blk: {
        const prev = win.in_callback;
        win.in_callback = true;
        win.ctx.clearFrameInput();
        win.ctx.mouse_down = false;
        break :blk prev;
    } else false;

    const NSApplication = objc.objc_getClass("NSApplication");
    const NSDate = objc.objc_getClass("NSDate");
    const app = if (NSApplication != null) objc.msgSend0(NSApplication, objc.id, "sharedApplication") else null;

    const can_sheet = if (active_win) |win|
        (app != null and NSDate != null and objc.msgSend0(win.window, bool, "isVisible") and
            objc.msgSend1(panel, bool, "respondsToSelector:", objc.sel_registerName("beginSheetModalForWindow:completionHandler:")))
    else
        false;

    var resp: isize = 0;
    if (can_sheet) {
        const win = active_win.?;
        var sheet_state = ModalSheetState{};
        var sheet_block = ModalSheetBlock{
            .isa = @ptrCast(&_NSConcreteStackBlock),
            .invoke = &onModalSheetComplete,
            .descriptor = &g_modal_sheet_block_desc,
            .state = &sheet_state,
        };
        _ = objc.msgSend2(
            panel,
            void,
            "beginSheetModalForWindow:completionHandler:",
            win.window,
            @as(objc.id, @ptrCast(&sheet_block)),
        );

        var ensured_sheet_key = false;
        while (!sheet_state.done) {
            if (!objc.msgSend0(win.window, bool, "isVisible")) break;

            const modal_pool = objc.objc_autoreleasePoolPush();
            defer objc.objc_autoreleasePoolPop(modal_pool);

            if (!ensured_sheet_key and objc.msgSend0(panel, bool, "isVisible")) {
                ensured_sheet_key = true;
                if (!objc.msgSend0(app, bool, "isActive")) {
                    activateMacApp(app);
                }
                if (!objc.msgSend0(panel, bool, "isKeyWindow")) {
                    _ = objc.msgSend0(panel, void, "makeKeyWindow");
                }
            }

            var wait_until = objc.msgSend1(NSDate, objc.id, "dateWithTimeIntervalSinceNow:", @as(f64, 0.03));
            const distant_past = objc.msgSend0(NSDate, objc.id, "distantPast");
            while (!sheet_state.done) {
                const ev = objc.msgSend4(
                    app,
                    objc.id,
                    "nextEventMatchingMask:untilDate:inMode:dequeue:",
                    @as(usize, std.math.maxInt(usize)),
                    wait_until,
                    objc.NSDefaultRunLoopMode,
                    true,
                );
                if (ev == null) break;
                wait_until = distant_past;

                const ev_win = objc.msgSend0(ev, objc.id, "window");
                const ev_type = objc.msgSend0(ev, usize, "type");
                const is_other_editor_win = (ev_win != null and host != null and blk_other: {
                    if (host.?.findWindowByNSWindow(ev_win)) |sw| {
                        break :blk_other (sw != win);
                    }
                    break :blk_other false;
                });
                if (is_other_editor_win) {
                    const is_user_input = (ev_type == objc.NSEventTypeLeftMouseDown or
                        ev_type == objc.NSEventTypeLeftMouseUp or
                        ev_type == objc.NSEventTypeLeftMouseDragged or
                        ev_type == objc.NSEventTypeRightMouseDown or
                        ev_type == objc.NSEventTypeRightMouseUp or
                        ev_type == objc.NSEventTypeKeyDown or
                        ev_type == objc.NSEventTypeKeyUp or
                        ev_type == objc.NSEventTypeScrollWheel or
                        ev_type == objc.NSEventTypeMagnify or
                        ev_type == objc.NSEventTypeSmartMagnify);
                    if (is_user_input) continue;
                }

                _ = objc.msgSend1(app, void, "sendEvent:", ev);
                _ = objc.msgSend0(app, void, "updateWindows");
            }
        }
        resp = sheet_state.response;
        if (objc.msgSend0(panel, bool, "isVisible")) {
            _ = objc.msgSend1(panel, void, "orderOut:", @as(objc.id, null));
        }
    } else {
        if (app != null) {
            activateMacApp(app);
        }
        resp = objc.msgSend0(panel, isize, "runModal");
        _ = objc.msgSend1(panel, void, "orderOut:", @as(objc.id, null));
    }

    if (active_win) |win| {
        win.in_callback = prev_in_cb;
        if (app != null) {
            activateMacApp(app);
        }
        _ = objc.msgSend1(win.window, void, "makeKeyAndOrderFront:", @as(objc.id, null));
        _ = objc.msgSend1(win.window, bool, "makeFirstResponder:", win.content_view);
        if (win.text_input_context != null) {
            _ = objc.msgSend0(win.text_input_context, void, "activate");
        }
        win.ctx.clearFrameInput();
        win.ctx.mouse_down = false;
        win.ctx.mouse_pressed = false;
        win.ctx.mouse_released = false;
        win.ctx.force_full_redraw = true;
        win.redraw_frames_remaining = 4;
    }
    if (resp != 1) return 0; // NSModalResponseOK == 1

    const url = objc.msgSend0(panel, objc.id, "URL");
    if (url == null) return 0;
    const path_ns = objc.msgSend0(url, objc.id, "path");
    if (path_ns == null) return 0;
    const c_str = objc.msgSend0(path_ns, ?[*:0]const u8, "UTF8String") orelse return 0;
    const slice = std.mem.span(c_str);
    const n = @min(slice.len, buf_cap);
    @memcpy(buf_ptr[0..n], slice[0..n]);
    return n;
}

fn macPickFileImpl(buf_ptr: [*]u8, buf_cap: usize) callconv(.c) usize {
    if (buf_cap == 0) return 0;
    watchdog.pauseModalGlobal();
    defer watchdog.resumeModalGlobal();
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    var start_dir_z_buf: [512:0]u8 = @splat(0);
    const has_start_dir = prepareMacModalPanel(false, &start_dir_z_buf);

    const NSOpenPanel = objc.objc_getClass("NSOpenPanel");
    if (NSOpenPanel == null) return 0;
    const panel = objc.msgSend0(NSOpenPanel, objc.id, "openPanel");
    if (panel == null) return 0;

    _ = objc.msgSend1(panel, void, "setCanChooseFiles:", true);
    _ = objc.msgSend1(panel, void, "setCanChooseDirectories:", false);
    _ = objc.msgSend1(panel, void, "setAllowsMultipleSelection:", false);
    _ = objc.msgSend1(panel, void, "setCanCreateDirectories:", false);
    _ = objc.msgSend1(panel, void, "setResolvesAliases:", true);
    _ = objc.msgSend1(panel, void, "setTitle:", objc.nsString("Open File"));
    _ = objc.msgSend1(panel, void, "setPrompt:", objc.nsString("Open"));

    return runMacModalPanelAndCopyUrlPath(panel, has_start_dir, &start_dir_z_buf, buf_ptr, buf_cap);
}

fn macSaveFileImpl(buf_ptr: [*]u8, buf_cap: usize) callconv(.c) usize {
    if (buf_cap == 0) return 0;
    watchdog.pauseModalGlobal();
    defer watchdog.resumeModalGlobal();
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    var start_dir_z_buf: [512:0]u8 = @splat(0);
    const has_start_dir = prepareMacModalPanel(false, &start_dir_z_buf);

    const NSSavePanel = objc.objc_getClass("NSSavePanel");
    if (NSSavePanel == null) return 0;
    const panel = objc.msgSend0(NSSavePanel, objc.id, "savePanel");
    if (panel == null) return 0;

    _ = objc.msgSend1(panel, void, "setCanCreateDirectories:", true);
    _ = objc.msgSend1(panel, void, "setTitle:", objc.nsString("Save File"));
    _ = objc.msgSend1(panel, void, "setPrompt:", objc.nsString("Save"));

    return runMacModalPanelAndCopyUrlPath(panel, has_start_dir, &start_dir_z_buf, buf_ptr, buf_cap);
}

fn setupMainMenu(app: objc.id, delegate_obj: objc.id, app_name: [*:0]const u8) void {
    const NSMenu = objc.objc_getClass("NSMenu");
    const NSMenuItem = objc.objc_getClass("NSMenuItem");
    if (NSMenu == null or NSMenuItem == null) return;

    const main_menu = objc.msgSend0(objc.msgSend0(NSMenu, objc.id, "alloc"), objc.id, "init");
    if (main_menu == null) return;

    // 1. Application Menu
    const app_menu_item = objc.msgSend0(objc.msgSend0(NSMenuItem, objc.id, "alloc"), objc.id, "init");
    const app_menu = objc.msgSend1(objc.msgSend0(NSMenu, objc.id, "alloc"), objc.id, "initWithTitle:", objc.nsString(app_name));

    var quit_title_buf: [128]u8 = undefined;
    const quit_title = std.fmt.bufPrintSentinel(&quit_title_buf, "Quit {s}", .{std.mem.sliceTo(app_name, 0)}, 0) catch "Quit";
    const quit_item = objc.msgSend3(
        objc.msgSend0(NSMenuItem, objc.id, "alloc"),
        objc.id,
        "initWithTitle:action:keyEquivalent:",
        objc.nsString(quit_title),
        objc.sel_registerName("terminate:"),
        objc.nsString("q"),
    );
    _ = objc.msgSend1(quit_item, void, "setTarget:", app);
    _ = objc.msgSend1(app_menu, void, "addItem:", quit_item);
    _ = objc.msgSend1(app_menu_item, void, "setSubmenu:", app_menu);
    _ = objc.msgSend1(main_menu, void, "addItem:", app_menu_item);

    // 2. File Menu
    const file_menu_item = objc.msgSend0(objc.msgSend0(NSMenuItem, objc.id, "alloc"), objc.id, "init");
    const file_menu = objc.msgSend1(objc.msgSend0(NSMenu, objc.id, "alloc"), objc.id, "initWithTitle:", objc.nsString("File"));

    const new_win_item = objc.msgSend3(
        objc.msgSend0(NSMenuItem, objc.id, "alloc"),
        objc.id,
        "initWithTitle:action:keyEquivalent:",
        objc.nsString("New Window"),
        objc.sel_registerName("onMenuNewWindow:"),
        objc.nsString("n"),
    );
    _ = objc.msgSend1(new_win_item, void, "setTarget:", delegate_obj);
    _ = objc.msgSend1(file_menu, void, "addItem:", new_win_item);

    const open_ws_new_win_item = objc.msgSend3(
        objc.msgSend0(NSMenuItem, objc.id, "alloc"),
        objc.id,
        "initWithTitle:action:keyEquivalent:",
        objc.nsString("Open Workspace in New Window..."),
        objc.sel_registerName("onMenuOpenWorkspaceNewWindow:"),
        objc.nsString("N"),
    );
    _ = objc.msgSend1(open_ws_new_win_item, void, "setTarget:", delegate_obj);
    _ = objc.msgSend1(file_menu, void, "addItem:", open_ws_new_win_item);

    const open_ws_item = objc.msgSend3(
        objc.msgSend0(NSMenuItem, objc.id, "alloc"),
        objc.id,
        "initWithTitle:action:keyEquivalent:",
        objc.nsString("Open Workspace Folder..."),
        objc.sel_registerName("onMenuOpenWorkspace:"),
        objc.nsString("o"),
    );
    _ = objc.msgSend1(open_ws_item, void, "setTarget:", delegate_obj);
    _ = objc.msgSend1(file_menu, void, "addItem:", open_ws_item);

    _ = objc.msgSend1(file_menu, void, "addItem:", objc.msgSend0(NSMenuItem, objc.id, "separatorItem"));

    const save_item = objc.msgSend3(
        objc.msgSend0(NSMenuItem, objc.id, "alloc"),
        objc.id,
        "initWithTitle:action:keyEquivalent:",
        objc.nsString("Save"),
        objc.sel_registerName("onMenuSave:"),
        objc.nsString("s"),
    );
    _ = objc.msgSend1(save_item, void, "setTarget:", delegate_obj);
    _ = objc.msgSend1(file_menu, void, "addItem:", save_item);

    const save_as_item = objc.msgSend3(
        objc.msgSend0(NSMenuItem, objc.id, "alloc"),
        objc.id,
        "initWithTitle:action:keyEquivalent:",
        objc.nsString("Save As..."),
        objc.sel_registerName("onMenuSaveAs:"),
        objc.nsString("S"),
    );
    _ = objc.msgSend1(save_as_item, void, "setTarget:", delegate_obj);
    _ = objc.msgSend1(file_menu, void, "addItem:", save_as_item);

    _ = objc.msgSend1(file_menu, void, "addItem:", objc.msgSend0(NSMenuItem, objc.id, "separatorItem"));

    const close_tab_item = objc.msgSend3(
        objc.msgSend0(NSMenuItem, objc.id, "alloc"),
        objc.id,
        "initWithTitle:action:keyEquivalent:",
        objc.nsString("Close Editor"),
        objc.sel_registerName("onMenuCloseTab:"),
        objc.nsString("w"),
    );
    _ = objc.msgSend1(close_tab_item, void, "setTarget:", delegate_obj);
    _ = objc.msgSend1(file_menu, void, "addItem:", close_tab_item);

    const close_win_item = objc.msgSend3(
        objc.msgSend0(NSMenuItem, objc.id, "alloc"),
        objc.id,
        "initWithTitle:action:keyEquivalent:",
        objc.nsString("Close Window"),
        objc.sel_registerName("onMenuCloseWindow:"),
        objc.nsString("W"),
    );
    _ = objc.msgSend1(close_win_item, void, "setTarget:", delegate_obj);
    _ = objc.msgSend1(file_menu, void, "addItem:", close_win_item);

    _ = objc.msgSend1(file_menu_item, void, "setSubmenu:", file_menu);
    _ = objc.msgSend1(main_menu, void, "addItem:", file_menu_item);

    // 2b. Edit Menu (first-responder chain for NSOpenPanel/NSSavePanel text fields: search, GoToSheet, rename)
    const edit_menu_item = objc.msgSend0(objc.msgSend0(NSMenuItem, objc.id, "alloc"), objc.id, "init");
    const edit_menu = objc.msgSend1(objc.msgSend0(NSMenu, objc.id, "alloc"), objc.id, "initWithTitle:", objc.nsString("Edit"));

    const edit_items = [_]struct { title: [*:0]const u8, sel: [*:0]const u8, key: [*:0]const u8 }{
        .{ .title = "Undo", .sel = "undo:", .key = "z" },
        .{ .title = "Redo", .sel = "redo:", .key = "Z" },
        .{ .title = "-", .sel = "", .key = "" },
        .{ .title = "Cut", .sel = "cut:", .key = "x" },
        .{ .title = "Copy", .sel = "copy:", .key = "c" },
        .{ .title = "Paste", .sel = "paste:", .key = "v" },
        .{ .title = "Select All", .sel = "selectAll:", .key = "a" },
    };
    for (edit_items) |ei| {
        if (ei.title[0] == '-') {
            _ = objc.msgSend1(edit_menu, void, "addItem:", objc.msgSend0(NSMenuItem, objc.id, "separatorItem"));
        } else {
            const item = objc.msgSend3(
                objc.msgSend0(NSMenuItem, objc.id, "alloc"),
                objc.id,
                "initWithTitle:action:keyEquivalent:",
                objc.nsString(ei.title),
                objc.sel_registerName(ei.sel),
                objc.nsString(ei.key),
            );
            _ = objc.msgSend1(edit_menu, void, "addItem:", item);
        }
    }

    _ = objc.msgSend1(edit_menu_item, void, "setSubmenu:", edit_menu);
    _ = objc.msgSend1(main_menu, void, "addItem:", edit_menu_item);

    // 3. Window Menu
    const window_menu_item = objc.msgSend0(objc.msgSend0(NSMenuItem, objc.id, "alloc"), objc.id, "init");
    const window_menu = objc.msgSend1(objc.msgSend0(NSMenu, objc.id, "alloc"), objc.id, "initWithTitle:", objc.nsString("Window"));

    const min_item = objc.msgSend3(
        objc.msgSend0(NSMenuItem, objc.id, "alloc"),
        objc.id,
        "initWithTitle:action:keyEquivalent:",
        objc.nsString("Minimize"),
        objc.sel_registerName("performMiniaturize:"),
        objc.nsString("m"),
    );
    _ = objc.msgSend1(window_menu, void, "addItem:", min_item);

    const zoom_item = objc.msgSend3(
        objc.msgSend0(NSMenuItem, objc.id, "alloc"),
        objc.id,
        "initWithTitle:action:keyEquivalent:",
        objc.nsString("Zoom"),
        objc.sel_registerName("performZoom:"),
        objc.nsString(""),
    );
    _ = objc.msgSend1(window_menu, void, "addItem:", zoom_item);

    _ = objc.msgSend1(window_menu, void, "addItem:", objc.msgSend0(NSMenuItem, objc.id, "separatorItem"));

    const front_item = objc.msgSend3(
        objc.msgSend0(NSMenuItem, objc.id, "alloc"),
        objc.id,
        "initWithTitle:action:keyEquivalent:",
        objc.nsString("Bring All to Front"),
        objc.sel_registerName("arrangeInFront:"),
        objc.nsString(""),
    );
    _ = objc.msgSend1(window_menu, void, "addItem:", front_item);

    _ = objc.msgSend1(window_menu_item, void, "setSubmenu:", window_menu);
    _ = objc.msgSend1(main_menu, void, "addItem:", window_menu_item);
    _ = objc.msgSend1(app, void, "setWindowsMenu:", window_menu);

    _ = objc.msgSend1(app, void, "setMainMenu:", main_menu);
}

fn onWindowConstrainFrameRect(window: objc.id, _: objc.SEL, frame_rect: objc.NSRect, screen: objc.id) callconv(.c) objc.NSRect {
    if (g_mac_host) |host| {
        if (host.findWindowByNSWindow(window)) |win| {
            if (win.isFullScreenActive()) {
                const target_screen = if (screen != null) screen else objc.msgSend0(window, objc.id, "screen");
                if (target_screen != null) {
                    return objc.msgSend0(target_screen, objc.NSRect, "frame");
                }
                return frame_rect;
            }
        }
    }
    if (screen != null) {
        const vis = objc.msgSend0(screen, objc.NSRect, "visibleFrame");
        var r = frame_rect;
        const max_top = vis.origin.y + vis.size.height;
        if (r.origin.y + r.size.height > max_top) {
            r.origin.y = max_top - r.size.height;
        }
        return r;
    }
    return frame_rect;
}

fn onWindowCanBecomeKey(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return true;
}

const NSRange = extern struct {
    location: usize,
    length: usize,
};

fn pushInsertedObjcString(target_obj: objc.id, str_or_attr: objc.id) void {
    if (str_or_attr == null) return;
    const host = g_mac_host orelse return;
    if (host.isModalPanelActive()) return;
    const win = host.findWindowByObj(target_obj) orelse host.activeOrKeyWindow() orelse return;
    if (win.in_callback) return;
    var ns_str = str_or_attr;
    const sel_utf8 = objc.sel_registerName("UTF8String");
    if (!objc.msgSend1(ns_str, bool, "respondsToSelector:", sel_utf8)) {
        const sel_string = objc.sel_registerName("string");
        if (objc.msgSend1(ns_str, bool, "respondsToSelector:", sel_string)) {
            ns_str = objc.msgSend0(ns_str, objc.id, "string");
        } else {
            return;
        }
    }
    if (ns_str == null) return;
    if (objc.msgSend0(ns_str, ?[*:0]const u8, "UTF8String")) |c_str| {
        const slice = std.mem.span(c_str);
        if (slice.len > 0) {
            win.ctx.pushTextInput(slice);
            win.redraw_frames_remaining = 2;
        }
    }
}

fn onWindowInsertText(self: objc.id, _: objc.SEL, text_obj: objc.id) callconv(.c) void {
    pushInsertedObjcString(self, text_obj);
}

fn onWindowInsertTextReplacementRange(self: objc.id, _: objc.SEL, text_obj: objc.id, _: NSRange) callconv(.c) void {
    pushInsertedObjcString(self, text_obj);
}

fn onViewConformsToProtocol(_: objc.id, _: objc.SEL, protocol: objc.id) callconv(.c) bool {
    if (protocol != null) {
        if (objc.objc_getProtocol("NSTextInputClient")) |ti_proto| {
            if (protocol == ti_proto) return true;
        }
        if (objc.protocol_getName(protocol)) |name_ptr| {
            const name = std.mem.span(name_ptr);
            if (std.mem.eql(u8, name, "NSTextInputClient") or std.mem.eql(u8, name, "NSTextInput")) {
                return true;
            }
        }
    }
    return false;
}

fn onViewDoCommandBySelector(_: objc.id, _: objc.SEL, _: objc.SEL) callconv(.c) void {}

fn onViewSetMarkedText(_: objc.id, _: objc.SEL, _: objc.id, _: NSRange, _: NSRange) callconv(.c) void {}

fn onViewUnmarkText(_: objc.id, _: objc.SEL) callconv(.c) void {}

fn onViewSelectedRange(_: objc.id, _: objc.SEL) callconv(.c) NSRange {
    return .{ .location = 0, .length = 0 };
}

fn onViewMarkedRange(_: objc.id, _: objc.SEL) callconv(.c) NSRange {
    return .{ .location = 0x7fffffffffffffff, .length = 0 };
}

fn onViewHasMarkedText(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return false;
}

fn onViewAttributedSubstring(_: objc.id, _: objc.SEL, _: NSRange, _: ?*NSRange) callconv(.c) objc.id {
    return null;
}

fn onViewValidAttributesForMarkedText(_: objc.id, _: objc.SEL) callconv(.c) objc.id {
    return objc.msgSend0(objc.objc_getClass("NSArray"), objc.id, "array");
}

fn onViewFirstRectForCharacterRange(self: objc.id, _: objc.SEL, _: NSRange, actual_range: ?*NSRange) callconv(.c) objc.NSRect {
    if (actual_range) |ar| {
        ar.* = .{ .location = 0, .length = 0 };
    }
    if (g_mac_host) |host| {
        if (host.findWindowByContentView(self) orelse host.activeOrKeyWindow()) |win| {
            const bounds = objc.msgSend0(self, objc.NSRect, "bounds");
            const cur_h: f64 = bounds.size.height;
            const cx: f64 = @floatCast(win.ctx.ime_cursor_x);
            const cy_top: f64 = @floatCast(win.ctx.ime_cursor_y);
            const ch: f64 = @max(16.0, @as(f64, @floatCast(win.ctx.ime_cursor_h)));
            const local_rect = objc.NSRect{
                .origin = .{
                    .x = std.math.clamp(cx, 16.0, @max(16.0, bounds.size.width - 16.0)),
                    .y = std.math.clamp(cur_h - (cy_top + ch), 16.0, @max(16.0, cur_h - 16.0)),
                },
                .size = .{ .width = 2.0, .height = ch },
            };
            return objc.msgSend1(win.window, objc.NSRect, "convertRectToScreen:", local_rect);
        }
    }
    return .{ .origin = .{ .x = 200, .y = 200 }, .size = .{ .width = 2, .height = 20 } };
}

fn onViewInputContext(self: objc.id, _: objc.SEL) callconv(.c) objc.id {
    if (g_mac_host) |host| {
        if (host.findWindowByContentView(self)) |win| {
            if (win.text_input_context == null) {
                const NSTextInputContext = objc.objc_getClass("NSTextInputContext");
                if (NSTextInputContext != null) {
                    const alloc = objc.msgSend0(NSTextInputContext, objc.id, "alloc");
                    win.text_input_context = objc.msgSend1(alloc, objc.id, "initWithClient:", self);
                }
            }
            return win.text_input_context;
        }
    }
    return null;
}

fn onViewCharacterIndexForPoint(_: objc.id, _: objc.SEL, _: objc.NSPoint) callconv(.c) usize {
    return 0;
}

fn onViewMouseDownCanMoveWindow(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return false;
}

fn createContentViewClass() objc.Class {
    const class_name = "ZSkiaContentView";
    var cls = objc.objc_getClass(class_name);
    if (cls == null) {
        const NSView = objc.objc_getClass("NSView");
        cls = objc.objc_allocateClassPair(NSView, class_name, 0);
        if (cls != null) {
            if (objc.objc_getProtocol("NSTextInputClient")) |proto| {
                _ = objc.class_addProtocol(cls, proto);
            }
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("mouseDownCanMoveWindow"),
                @ptrCast(&onViewMouseDownCanMoveWindow),
                "B@:",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("conformsToProtocol:"),
                @ptrCast(&onViewConformsToProtocol),
                "B@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("inputContext"),
                @ptrCast(&onViewInputContext),
                "@@:",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("acceptsFirstResponder"),
                @ptrCast(&onWindowCanBecomeKey),
                "B@:",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("insertText:"),
                @ptrCast(&onWindowInsertText),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("insertText:replacementRange:"),
                @ptrCast(&onWindowInsertTextReplacementRange),
                "v@:@{_NSRange=QQ}",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("doCommandBySelector:"),
                @ptrCast(&onViewDoCommandBySelector),
                "v@::",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("setMarkedText:selectedRange:replacementRange:"),
                @ptrCast(&onViewSetMarkedText),
                "v@:@{_NSRange=QQ}{_NSRange=QQ}",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("unmarkText"),
                @ptrCast(&onViewUnmarkText),
                "v@:",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("selectedRange"),
                @ptrCast(&onViewSelectedRange),
                "{_NSRange=QQ}@:",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("markedRange"),
                @ptrCast(&onViewMarkedRange),
                "{_NSRange=QQ}@:",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("hasMarkedText"),
                @ptrCast(&onViewHasMarkedText),
                "B@:",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("attributedSubstringForProposedRange:actualRange:"),
                @ptrCast(&onViewAttributedSubstring),
                "@@:{_NSRange=QQ}^{_NSRange=QQ}",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("validAttributesForMarkedText"),
                @ptrCast(&onViewValidAttributesForMarkedText),
                "@@:",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("firstRectForCharacterRange:actualRange:"),
                @ptrCast(&onViewFirstRectForCharacterRange),
                "{CGRect={CGPoint=dd}{CGSize=dd}}@:{_NSRange=QQ}^{_NSRange=QQ}",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("characterIndexForPoint:"),
                @ptrCast(&onViewCharacterIndexForPoint),
                "Q@:{CGPoint=dd}",
            );
            objc.objc_registerClassPair(cls);
        }
    }
    return cls orelse objc.objc_getClass("NSView");
}

fn createWindowClass() objc.Class {
    const class_name = "ZSkiaWindow";
    var cls = objc.objc_getClass(class_name);
    if (cls == null) {
        const NSWindow = objc.objc_getClass("NSWindow");
        cls = objc.objc_allocateClassPair(NSWindow, class_name, 0);
        if (cls != null) {
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("constrainFrameRect:toScreen:"),
                @ptrCast(&onWindowConstrainFrameRect),
                "{CGRect={CGPoint=dd}{CGSize=dd}}@:{CGRect={CGPoint=dd}{CGSize=dd}}@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("canBecomeKeyWindow"),
                @ptrCast(&onWindowCanBecomeKey),
                "B@:",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("canBecomeMainWindow"),
                @ptrCast(&onWindowCanBecomeKey),
                "B@:",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("insertText:"),
                @ptrCast(&onWindowInsertText),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("insertText:replacementRange:"),
                @ptrCast(&onWindowInsertTextReplacementRange),
                "v@:@{_NSRange=QQ}",
            );
            objc.objc_registerClassPair(cls);
        }
    }
    return cls orelse objc.objc_getClass("NSWindow");
}

fn windowFromNotification(notif: objc.id) ?*WindowInstance {
    const host = g_mac_host orelse return null;
    if (notif == null) return host.activeOrKeyWindow();
    const ns_win = objc.msgSend0(notif, objc.id, "object");
    return host.findWindowByNSWindow(ns_win);
}

fn onWindowDidResize(_: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    if (windowFromNotification(notif)) |win| {
        win.enforceFullScreenFrame();
        win.renderOnResize();
    }
}

fn onWindowDidMove(_: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    if (windowFromNotification(notif)) |win| {
        if (win.isFullScreenActive()) {
            win.enforceFullScreenFrame();
            win.renderOnResize();
        }
    }
}

fn onWindowWillEnterFullScreen(_: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    if (windowFromNotification(notif)) |win| {
        const cur_style = objc.msgSend0(win.window, usize, "styleMask");
        if ((cur_style & objc.NSWindowStyleMaskFullScreen) == 0) {
            win.saved_windowed_frame = objc.msgSend0(win.window, objc.NSRect, "frame");
            win.has_saved_windowed_frame = true;
        }
        win.in_fullscreen_enter = true;
        win.in_fullscreen_exit = false;
    }
}

fn onCustomWindowsToEnterFullScreen(_: objc.id, _: objc.SEL, window: objc.id) callconv(.c) objc.id {
    const NSArray = objc.objc_getClass("NSArray");
    return objc.msgSend1(NSArray, objc.id, "arrayWithObject:", window);
}

fn onStartCustomEnterFullScreen(_: objc.id, _: objc.SEL, window: objc.id, duration: f64) callconv(.c) void {
    _ = duration;
    if (g_mac_host) |host| {
        if (host.findWindowByNSWindow(window)) |win| {
            if (!win.has_saved_windowed_frame) {
                win.saved_windowed_frame = objc.msgSend0(window, objc.NSRect, "frame");
                win.has_saved_windowed_frame = true;
            }
            win.in_fullscreen_enter = true;
            win.in_fullscreen_exit = false;
            const cur_style = objc.msgSend0(window, usize, "styleMask");
            _ = objc.msgSend1(
                window,
                void,
                "setStyleMask:",
                cur_style | objc.NSWindowStyleMaskFullScreen | objc.NSWindowStyleMaskFullSizeContentView,
            );
            win.enforceFullScreenFrame();
            win.renderOnResize();
        }
    }
}

fn onWindowDidEnterFullScreen(_: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    if (windowFromNotification(notif)) |win| {
        win.in_fullscreen_enter = false;
        win.in_fullscreen_exit = false;
        win.enforceFullScreenFrame();
        win.renderOnResize();
        win.redraw_frames_remaining = 6;
    }
}

fn onWindowWillExitFullScreen(_: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    if (windowFromNotification(notif)) |win| {
        win.in_fullscreen_enter = false;
        win.in_fullscreen_exit = true;
        _ = objc.msgSend1(win.window, void, "setLevel:", @as(isize, 0));
    }
}

fn onCustomWindowsToExitFullScreen(_: objc.id, _: objc.SEL, window: objc.id) callconv(.c) objc.id {
    const NSArray = objc.objc_getClass("NSArray");
    return objc.msgSend1(NSArray, objc.id, "arrayWithObject:", window);
}

fn onStartCustomExitFullScreen(_: objc.id, _: objc.SEL, window: objc.id, duration: f64) callconv(.c) void {
    _ = duration;
    if (g_mac_host) |host| {
        if (host.findWindowByNSWindow(window)) |win| {
            win.in_fullscreen_enter = false;
            win.in_fullscreen_exit = true;
            _ = objc.msgSend1(window, void, "setLevel:", @as(isize, 0));
            const cur_style = objc.msgSend0(window, usize, "styleMask");
            _ = objc.msgSend1(
                window,
                void,
                "setStyleMask:",
                (cur_style & ~objc.NSWindowStyleMaskFullScreen) | objc.NSWindowStyleMaskFullSizeContentView,
            );
            if (win.has_saved_windowed_frame) {
                _ = objc.msgSend2(window, void, "setFrame:display:", win.saved_windowed_frame, true);
            }
            win.renderOnResize();
        }
    }
}

fn onWindowDidExitFullScreen(_: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    if (windowFromNotification(notif)) |win| {
        win.in_fullscreen_enter = false;
        win.in_fullscreen_exit = false;
        _ = objc.msgSend1(win.window, void, "setLevel:", @as(isize, 0));
        if (win.has_saved_windowed_frame) {
            _ = objc.msgSend2(win.window, void, "setFrame:display:", win.saved_windowed_frame, true);
        }
        win.renderOnResize();
    }
}

fn onWillUseFullScreenPresentationOptions(_: objc.id, _: objc.SEL, _: objc.id, proposed_options: usize) callconv(.c) usize {
    // NSApplicationPresentationAutoHideDock (1 << 0) | NSApplicationPresentationAutoHideMenuBar (1 << 2) | NSApplicationPresentationFullScreen (1 << 10)
    return proposed_options | (1 << 0) | (1 << 2) | (1 << 10);
}

fn pushMenuKeyEvent(key: app_api.KeyCode, shift: bool) void {
    const host = g_mac_host orelse return;
    if (host.isModalPanelActive()) return;
    if (host.activeOrKeyWindow()) |win| {
        win.ctx.pushKeyEvent(.{ .key = key, .cmd = true, .shift = shift });
        win.ctx.force_full_redraw = true;
        win.redraw_frames_remaining = 4;
    } else if (key == .key_n and !shift) {
        _ = host.queueNewWindow("", true);
    }
}

fn onValidateMenuItem(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) bool {
    if (g_mac_host) |host| {
        return !host.isModalPanelActive();
    }
    return true;
}

fn onMenuNewWindow(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    pushMenuKeyEvent(.key_n, false);
}

fn onMenuOpenWorkspaceNewWindow(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    pushMenuKeyEvent(.key_n, true);
}

fn onMenuOpenWorkspace(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    pushMenuKeyEvent(.key_o, false);
}

fn onMenuSave(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    pushMenuKeyEvent(.key_s, false);
}

fn onMenuSaveAs(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    pushMenuKeyEvent(.key_s, true);
}

fn onMenuCloseTab(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    pushMenuKeyEvent(.key_w, false);
}

fn onMenuCloseWindow(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    pushMenuKeyEvent(.key_w, true);
}

fn createWindowResizeDelegate() objc.id {
    const class_name = "ZSkiaWindowDelegate";
    var cls = objc.objc_getClass(class_name);
    if (cls == null) {
        const NSObject = objc.objc_getClass("NSObject");
        cls = objc.objc_allocateClassPair(NSObject, class_name, 0);
        if (cls != null) {
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("windowDidResize:"),
                @ptrCast(&onWindowDidResize),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("windowDidMove:"),
                @ptrCast(&onWindowDidMove),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("windowWillEnterFullScreen:"),
                @ptrCast(&onWindowWillEnterFullScreen),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("customWindowsToEnterFullScreenForWindow:"),
                @ptrCast(&onCustomWindowsToEnterFullScreen),
                "@@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("window:startCustomAnimationToEnterFullScreenWithDuration:"),
                @ptrCast(&onStartCustomEnterFullScreen),
                "v@:@d",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("windowDidEnterFullScreen:"),
                @ptrCast(&onWindowDidEnterFullScreen),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("windowWillExitFullScreen:"),
                @ptrCast(&onWindowWillExitFullScreen),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("customWindowsToExitFullScreenForWindow:"),
                @ptrCast(&onCustomWindowsToExitFullScreen),
                "@@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("window:startCustomAnimationToExitFullScreenWithDuration:"),
                @ptrCast(&onStartCustomExitFullScreen),
                "v@:@d",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("windowDidExitFullScreen:"),
                @ptrCast(&onWindowDidExitFullScreen),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("window:willUseFullScreenPresentationOptions:"),
                @ptrCast(&onWillUseFullScreenPresentationOptions),
                "Q@:@Q",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("onMenuNewWindow:"),
                @ptrCast(&onMenuNewWindow),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("onMenuOpenWorkspaceNewWindow:"),
                @ptrCast(&onMenuOpenWorkspaceNewWindow),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("onMenuOpenWorkspace:"),
                @ptrCast(&onMenuOpenWorkspace),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("onMenuSave:"),
                @ptrCast(&onMenuSave),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("onMenuSaveAs:"),
                @ptrCast(&onMenuSaveAs),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("onMenuCloseTab:"),
                @ptrCast(&onMenuCloseTab),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("onMenuCloseWindow:"),
                @ptrCast(&onMenuCloseWindow),
                "v@:@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("validateMenuItem:"),
                @ptrCast(&onValidateMenuItem),
                "B@:@",
            );
            objc.objc_registerClassPair(cls);
        }
    }
    if (cls == null) return null;
    const alloc = objc.msgSend0(cls, objc.id, "alloc");
    return objc.msgSend0(alloc, objc.id, "init");
}
