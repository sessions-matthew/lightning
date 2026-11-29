//! Ergonomic typography setup (`FontSet`) and 2-phase hardware scissor frame runner (`runTwoPhaseFrame`).
//! Eliminates repetitive font initialization and `Pass.input` / `Pass.paint` boilerplate across plugins.

const std = @import("std");
const skia = @import("skia");
const platform = @import("platform");
const root = @import("root.zig");
const PlatformContext = platform.PlatformContext;
const Context = root.Context;

pub const FontSizes = struct {
    h1: f32 = 22.0,
    h2: f32 = 17.5,
    h3: f32 = 14.5,
    title: f32 = 15.0,
    body: f32 = 13.5,
    mono: f32 = 12.0,
    code: f32 = 13.0,
};

/// Manages standard Sans, Bold, Italic, Bold-Italic, and Monospace typefaces + pre-configured
/// subpixel anti-aliased `skia.Font`s and a shared anti-aliased `skia.Paint`.
pub const FontSet = struct {
    paint: skia.Paint,
    typeface_sans: ?skia.Typeface = null,
    typeface_bold: ?skia.Typeface = null,
    typeface_italic: ?skia.Typeface = null,
    typeface_bold_italic: ?skia.Typeface = null,
    typeface_mono: ?skia.Typeface = null,
    h1: skia.Font,
    h2: skia.Font,
    h3: skia.Font,
    title: skia.Font,
    body: skia.Font,
    body_bold: skia.Font,
    body_italic: skia.Font,
    body_bold_italic: skia.Font,
    mono: skia.Font,
    code: skia.Font,

    fn matchFirstFamily(font_mgr: skia.FontMgr, families: []const [:0]const u8, weight: i32) ?skia.Typeface {
        return matchFirstFamilySlant(font_mgr, families, weight, .upright);
    }

    fn matchFirstFamilySlant(font_mgr: skia.FontMgr, families: []const [:0]const u8, weight: i32, slant: skia.FontSlant) ?skia.Typeface {
        for (families) |fam| {
            if (font_mgr.matchFamilyStyle(fam, weight, 5, slant) catch null) |tf| {
                return tf;
            }
        }
        return null;
    }

    fn matchFirstFile(font_mgr: skia.FontMgr, paths: []const [:0]const u8) ?skia.Typeface {
        for (paths) |p| {
            if (font_mgr.createFromFile(p)) |tf| {
                return tf;
            }
        }
        return null;
    }

    pub fn init(ctx: *const PlatformContext, sizes: FontSizes) FontSet {
        var tf_sans: ?skia.Typeface = null;
        var tf_bold: ?skia.Typeface = null;
        var tf_italic: ?skia.Typeface = null;
        var tf_bold_italic: ?skia.Typeface = null;
        var tf_mono: ?skia.Typeface = null;

        const os_tag = @import("builtin").os.tag;
        const sans_families = if (comptime os_tag == .windows)
            &[_][:0]const u8{ "Segoe UI", "Arial", "Helvetica Neue" }
        else if (comptime os_tag == .linux)
            &[_][:0]const u8{ "Roboto", "Ubuntu", "Noto Sans", "DejaVu Sans", "Liberation Sans", "Cantarell", "Arial", "sans-serif" }
        else
            &[_][:0]const u8{ "Helvetica Neue", "Segoe UI", "Arial" };
        const mono_families = if (comptime os_tag == .windows)
            &[_][:0]const u8{ "Cascadia Mono", "Consolas", "Courier New", "Menlo" }
        else if (comptime os_tag == .linux)
            &[_][:0]const u8{ "Droid Sans Mono", "JetBrains Mono", "Ubuntu Mono", "DejaVu Sans Mono", "Liberation Mono", "Noto Sans Mono", "monospace" }
        else
            &[_][:0]const u8{ "Menlo", "SF Mono", "Monaco", "Consolas" };

        const linux_sans_files = [_][:0]const u8{
            "/system/fonts/Roboto-Regular.ttf",
            "/usr/share/fonts/TTF/DejaVuSans.ttf",
            "/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
            "/usr/share/fonts/noto/NotoSans-Regular.ttf",
        };
        const linux_bold_files = [_][:0]const u8{
            "/system/fonts/Roboto-Bold.ttf",
            "/usr/share/fonts/TTF/DejaVuSans-Bold.ttf",
            "/usr/share/fonts/liberation/LiberationSans-Bold.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
            "/usr/share/fonts/noto/NotoSans-Bold.ttf",
        };
        const linux_italic_files = [_][:0]const u8{
            "/system/fonts/Roboto-Italic.ttf",
            "/usr/share/fonts/TTF/DejaVuSans-Oblique.ttf",
            "/usr/share/fonts/liberation/LiberationSans-Italic.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-Oblique.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Italic.ttf",
            "/usr/share/fonts/noto/NotoSans-Italic.ttf",
        };
        const linux_bold_italic_files = [_][:0]const u8{
            "/system/fonts/Roboto-BoldItalic.ttf",
            "/usr/share/fonts/TTF/DejaVuSans-BoldOblique.ttf",
            "/usr/share/fonts/liberation/LiberationSans-BoldItalic.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-BoldOblique.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-BoldItalic.ttf",
            "/usr/share/fonts/noto/NotoSans-BoldItalic.ttf",
        };
        const linux_mono_files = [_][:0]const u8{
            "/system/fonts/DroidSansMono.ttf",
            "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
            "/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
            "/usr/share/fonts/noto/NotoSansMono-Regular.ttf",
        };

        if (ctx.font_mgr) |font_mgr_ptr| {
            const font_mgr = skia.FontMgr{ .ptr = font_mgr_ptr };
            tf_sans = matchFirstFamily(font_mgr, sans_families, 400) orelse
                if (comptime os_tag == .linux) matchFirstFile(font_mgr, &linux_sans_files) else null;
            tf_bold = matchFirstFamily(font_mgr, sans_families, 700) orelse
                if (comptime os_tag == .linux) matchFirstFile(font_mgr, &linux_bold_files) else null;
            tf_italic = matchFirstFamilySlant(font_mgr, sans_families, 400, .italic) orelse
                if (comptime os_tag == .linux) matchFirstFile(font_mgr, &linux_italic_files) else null;
            tf_bold_italic = matchFirstFamilySlant(font_mgr, sans_families, 700, .italic) orelse
                if (comptime os_tag == .linux) matchFirstFile(font_mgr, &linux_bold_italic_files) else null;
            tf_mono = matchFirstFamily(font_mgr, mono_families, 400) orelse
                if (comptime os_tag == .linux) matchFirstFile(font_mgr, &linux_mono_files) else null;
        } else if (skia.FontMgr.initDefault() catch null) |owned_mgr| {
            defer owned_mgr.deinit();
            tf_sans = matchFirstFamily(owned_mgr, sans_families, 400) orelse
                if (comptime os_tag == .linux) matchFirstFile(owned_mgr, &linux_sans_files) else null;
            tf_bold = matchFirstFamily(owned_mgr, sans_families, 700) orelse
                if (comptime os_tag == .linux) matchFirstFile(owned_mgr, &linux_bold_files) else null;
            tf_italic = matchFirstFamilySlant(owned_mgr, sans_families, 400, .italic) orelse
                if (comptime os_tag == .linux) matchFirstFile(owned_mgr, &linux_italic_files) else null;
            tf_bold_italic = matchFirstFamilySlant(owned_mgr, sans_families, 700, .italic) orelse
                if (comptime os_tag == .linux) matchFirstFile(owned_mgr, &linux_bold_italic_files) else null;
            tf_mono = matchFirstFamily(owned_mgr, mono_families, 400) orelse
                if (comptime os_tag == .linux) matchFirstFile(owned_mgr, &linux_mono_files) else null;
        }

        const paint = skia.Paint.init() catch unreachable;
        paint.setAntiAlias(true);

        const eff_bold_tf = tf_bold orelse tf_sans;
        const eff_italic_tf = tf_italic orelse tf_sans;
        const italic_skew: f32 = if (tf_italic != null) 0.0 else -0.20;
        const eff_bold_italic_tf = tf_bold_italic orelse eff_bold_tf;
        const bold_italic_skew: f32 = if (tf_bold_italic != null) 0.0 else -0.20;

        return .{
            .paint = paint,
            .typeface_sans = tf_sans,
            .typeface_bold = tf_bold,
            .typeface_italic = tf_italic,
            .typeface_bold_italic = tf_bold_italic,
            .typeface_mono = tf_mono,
            .h1 = makeFont(eff_bold_tf, sizes.h1),
            .h2 = makeFont(eff_bold_tf, sizes.h2),
            .h3 = makeFont(eff_bold_tf, sizes.h3),
            .title = makeFont(eff_bold_tf, sizes.title),
            .body = makeFont(tf_sans, sizes.body),
            .body_bold = makeFont(eff_bold_tf, sizes.body),
            .body_italic = makeFontSkew(eff_italic_tf, sizes.body, italic_skew),
            .body_bold_italic = makeFontSkew(eff_bold_italic_tf, sizes.body, bold_italic_skew),
            .mono = makeFont(tf_mono orelse tf_sans, sizes.mono),
            .code = makeFont(tf_mono orelse tf_sans, sizes.code),
        };
    }

    pub fn initContext(self: *const FontSet, arena: std.mem.Allocator, ctx: *PlatformContext) Context {
        return .{
            .arena = arena,
            .canvas = undefined,
            .paint = self.paint,
            .font_title = self.title,
            .font_body = self.body,
            .font_mono = self.mono,
            .font_h1 = self.h1,
            .font_h2 = self.h2,
            .font_h3 = self.h3,
            .font_body_bold = self.body_bold,
            .font_body_italic = self.body_italic,
            .font_body_bold_italic = self.body_bold_italic,
            .platform_ctx = ctx,
        };
    }

    pub fn deinit(self: *FontSet) void {
        self.paint.deinit();
        self.h1.deinit();
        self.h2.deinit();
        self.h3.deinit();
        self.title.deinit();
        self.body.deinit();
        self.body_bold.deinit();
        self.body_italic.deinit();
        self.body_bold_italic.deinit();
        self.mono.deinit();
        self.code.deinit();
        if (self.typeface_sans) |tf| tf.deinit();
        if (self.typeface_bold) |tf| tf.deinit();
        if (self.typeface_italic) |tf| tf.deinit();
        if (self.typeface_bold_italic) |tf| tf.deinit();
        if (self.typeface_mono) |tf| tf.deinit();
    }

    fn makeFont(tf: ?skia.Typeface, size: f32) skia.Font {
        return makeFontSkew(tf, size, 0.0);
    }

    fn makeFontSkew(tf: ?skia.Typeface, size: f32, skew_x: f32) skia.Font {
        const f = skia.Font.initWithSkew(tf, size, skew_x) catch unreachable;
        f.setEdging(.antialias);
        f.setSubpixel(true);
        return f;
    }
};

/// Bundles standard per-frame arena, font set, and `ui.Context` initialization for standalone apps.
pub const AppCore = struct {
    frame_arena: std.heap.ArenaAllocator,
    fonts: FontSet,
    ui_ctx: Context,

    pub fn init(allocator: std.mem.Allocator, ctx: *PlatformContext, sizes: FontSizes) AppCore {
        var frame_arena = std.heap.ArenaAllocator.init(allocator);
        const fonts = FontSet.init(ctx, sizes);
        const ui_ctx = fonts.initContext(frame_arena.allocator(), ctx);
        return .{
            .frame_arena = frame_arena,
            .fonts = fonts,
            .ui_ctx = ui_ctx,
        };
    }

    pub fn deinit(self: *AppCore) void {
        self.ui_ctx.deinit();
        self.fonts.deinit();
        self.frame_arena.deinit();
    }
};

/// Executes the standard 2-phase (`Pass.input` -> damage-rect calculation -> `Pass.paint` hardware scissor)
/// frame pipeline for a plugin's `app_tick`.
pub fn runTwoPhaseFrame(
    uic: *Context,
    ctx: *PlatformContext,
    frame_arena: *std.heap.ArenaAllocator,
    show_dirty_overlay: bool,
    state: anytype,
    comptime buildFn: anytype,
) bool {
    const canvas_ptr = ctx.canvas orelse return false;
    const canvas = skia.Canvas{ .ptr = canvas_ptr };

    _ = frame_arena.reset(.retain_capacity);
    ctx.needs_continuous_redraw = false;

    uic.platform_ctx = ctx;
    const win_rect = skia.Rect.xywh(0, 0, ctx.width, ctx.height);

    // Pass 1: CPU-only layout, input & damage-rect calculation
    ctx.resetFrameSubphaseStats();
    ctx.beginWatchdogPhase(.pass_input);
    defer if (ctx.watchdog_phase != 0) {
        _ = ctx.endWatchdogPhase();
    };
    const t_input_start = platform.objc.getMonotonicNs();
    const paused_ns_start = ctx.watchdog_paused_ns;
    uic.beginPass(
        .input,
        frame_arena.allocator(),
        canvas,
        win_rect,
        ctx.mouse_x,
        ctx.mouse_y,
        ctx.mouse_down,
        ctx.mouse_pressed,
        ctx.mouse_released,
    );
    callBuildFn(buildFn, state, ctx);
    uic.endPass();
    if (uic.animating_this_frame) ctx.needs_continuous_redraw = true;
    const t_input_end = platform.objc.getMonotonicNs();
    const paused_delta = ctx.watchdog_paused_ns -% paused_ns_start;
    const net_input_ns = (t_input_end -| t_input_start) -| paused_delta;
    ctx.phase_input_us = @intCast(net_input_ns / 1000);
    _ = ctx.endWatchdogPhase();

    if (ctx.force_full_redraw) {
        uic.dirty_rect = win_rect;
        uic.damage_list.clear();
        uic.damage_list.add(win_rect);
        ctx.force_full_redraw = false;
    }

    const raw_dmg = uic.dirty_rect orelse return false;
    const dmg = skia.c.sk_rect_t{
        .left = @max(0.0, raw_dmg.left),
        .top = @max(0.0, raw_dmg.top),
        .right = @min(ctx.width, raw_dmg.right),
        .bottom = @min(ctx.height, raw_dmg.bottom),
    };
    const total_area = @max(1.0, skia.Rect.area(win_rect));
    const dirty_pct = (@min(total_area, uic.dirtyArea()) / total_area) * 100.0;
    ctx.show_dirty_overlay = show_dirty_overlay and (dirty_pct < 99.0);
    ctx.last_dirty_rect = dmg;

    // Pass 2: Hardware scissor-clipped paint pass (clipped to exact disjoint rects in `damage_list`)
    ctx.beginWatchdogPhase(.pass_paint);
    const t_paint_start = platform.objc.getMonotonicNs();
    _ = canvas.save();
    defer canvas.restore();

    uic.clipCanvasToDamage(dmg);
    canvas.clear(uic.theme.bg_canvas);

    uic.clip_damage = dmg;
    uic.beginPass(
        .paint,
        frame_arena.allocator(),
        canvas,
        win_rect,
        ctx.mouse_x,
        ctx.mouse_y,
        ctx.mouse_down,
        ctx.mouse_pressed,
        ctx.mouse_released,
    );
    callBuildFn(buildFn, state, ctx);
    uic.endPass();
    const t_paint_end = platform.objc.getMonotonicNs();
    ctx.phase_paint_us = @intCast((t_paint_end - t_paint_start) / 1000);
    _ = ctx.endWatchdogPhase();

    const tc_stats = uic.getTextCacheStats();
    ctx.text_cache_lookups = tc_stats.lookups;
    ctx.text_cache_hits = tc_stats.hits;
    ctx.text_cache_misses = tc_stats.misses;
    ctx.text_cache_evictions = tc_stats.evictions;

    return true;
}

fn callBuildFn(comptime buildFn: anytype, state: anytype, ctx: *PlatformContext) void {
    const fn_info = @typeInfo(@TypeOf(buildFn)).@"fn";
    if (fn_info.param_types.len == 1) {
        buildFn(state);
    } else {
        buildFn(state, ctx);
    }
}

/// Comptime generator that exports the standard 5 hot-reload C-ABI plugin symbols
/// (`app_init`, `app_before_reload`, `app_on_reload`, `app_deinit`, `app_tick`)
/// for a plugin state struct `StateType`.
///
/// `StateType` must have:
///   - `frame_arena: std.heap.ArenaAllocator`
///   - `ui_ctx: ui.Context`
///   - `snapshot_field`: struct field (e.g. `"doc"` or `"config"`) serialized across reloads,
///     containing `.show_dirty_overlay: bool`
///   - `init(self: *StateType, ctx: *PlatformContext) void` (or `initResources`)
///   - `deinit(self: *StateType) void` (or `deinitResources`)
///   - optional `onBeforeReload(self: *StateType, ctx: *PlatformContext) void` (or 1-arg `onBeforeReload(self: *StateType) void`)
///   - optional `onAfterReload(self: *StateType) void`
pub fn exportPlugin(
    comptime StateType: type,
    comptime snapshot_field: []const u8,
    comptime state_version: u64,
    comptime buildFn: anytype,
) void {
    const SnapshotType = @FieldType(StateType, snapshot_field);

    const Hooks = struct {
        fn app_init(ctx: *PlatformContext) callconv(.c) void {
            const state = std.heap.c_allocator.create(StateType) catch return;
            state.* = .{
                .frame_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator),
                .fonts = undefined,
                .ui_ctx = undefined,
            };
            if (@hasDecl(StateType, "init")) {
                state.init(ctx);
            } else {
                state.initResources(ctx);
            }

            ctx.state = state;
            ctx.state_size = @sizeOf(StateType);
            ctx.state_version = state_version;
            ctx.force_full_redraw = true;
            ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
        }

        fn app_before_reload(ctx: *PlatformContext) callconv(.c) void {
            const ptr = ctx.state orelse return;
            const state: *StateType = @ptrCast(@alignCast(ptr));
            if (ctx.state_store != null and ctx.host_use_state_raw != null) {
                ctx.pushScope("__app_runner");
                defer ctx.popScope();
                ctx.useState(root.WidgetId, "focused_id", 0).* = state.ui_ctx.focused_id;
            }
            if (@hasDecl(StateType, "onBeforeReload")) {
                const fn_info = @typeInfo(@TypeOf(StateType.onBeforeReload)).@"fn";
                if (fn_info.param_types.len == 1) {
                    state.onBeforeReload();
                } else {
                    state.onBeforeReload(ctx);
                }
            }
            ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
            if (@hasDecl(StateType, "deinit")) {
                state.deinit();
            } else {
                state.deinitResources();
            }
            std.heap.c_allocator.destroy(state);
            ctx.state = null;
        }

        fn app_on_reload(ctx: *PlatformContext) callconv(.c) void {
            if (ctx.state == null) {
                app_init(ctx);
            }
            if (ctx.state) |ptr| {
                const state: *StateType = @ptrCast(@alignCast(ptr));
                if (ctx.loadSnapshotJson(SnapshotType, std.heap.c_allocator)) |restored| {
                    @field(state, snapshot_field) = restored;
                }
                if (ctx.state_store != null and ctx.host_use_state_raw != null) {
                    ctx.pushScope("__app_runner");
                    defer ctx.popScope();
                    const saved_focus = ctx.useState(root.WidgetId, "focused_id", 0).*;
                    if (saved_focus != 0) {
                        state.ui_ctx.focused_id = saved_focus;
                    }
                }
                if (@hasDecl(StateType, "onAfterReload")) {
                    state.onAfterReload();
                }
                ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
            }
            ctx.force_full_redraw = true;
        }

        fn app_deinit(ctx: *PlatformContext) callconv(.c) void {
            const ptr = ctx.state orelse return;
            const state: *StateType = @ptrCast(@alignCast(ptr));
            if (@hasDecl(StateType, "deinit")) {
                state.deinit();
            } else {
                state.deinitResources();
            }
            std.heap.c_allocator.destroy(state);
            ctx.state = null;
        }

        fn app_tick(ctx: *PlatformContext) callconv(.c) bool {
            const state_ptr = ctx.state orelse return false;
            const state: *StateType = @ptrCast(@alignCast(state_ptr));
            const painted = runTwoPhaseFrame(
                &state.ui_ctx,
                ctx,
                &state.frame_arena,
                @field(state, snapshot_field).show_dirty_overlay,
                state,
                buildFn,
            );
            if (painted and (ctx.frame_count % 60 == 59)) {
                ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
            }
            return painted;
        }

        fn app_dump_crash_recovery(ctx: *PlatformContext, dir_ptr: [*]const u8, dir_len: usize) callconv(.c) usize {
            const ptr = ctx.state orelse return 0;
            const state: *StateType = @ptrCast(@alignCast(ptr));
            if (@hasDecl(StateType, "dumpCrashRecovery")) {
                return state.dumpCrashRecovery(dir_ptr[0..dir_len]);
            }
            return 0;
        }
    };

    @export(&Hooks.app_init, .{ .name = "app_init", .linkage = .strong });
    @export(&Hooks.app_before_reload, .{ .name = "app_before_reload", .linkage = .strong });
    @export(&Hooks.app_on_reload, .{ .name = "app_on_reload", .linkage = .strong });
    @export(&Hooks.app_deinit, .{ .name = "app_deinit", .linkage = .strong });
    @export(&Hooks.app_tick, .{ .name = "app_tick", .linkage = .strong });
    @export(&Hooks.app_dump_crash_recovery, .{ .name = "app_dump_crash_recovery", .linkage = .strong });
}

test "app_runner: runTwoPhaseFrame early-exit 0% idle GPU optimization and disjoint scissor damage" {
    const surface = try skia.Surface.initRasterN32Premul(480, 320);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = PlatformContext{ .width = 480.0, .height = 320.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    var fonts = FontSet.init(&pctx, .{});
    defer fonts.deinit();

    var frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame_arena.deinit();

    var uic = fonts.initContext(frame_arena.allocator(), &pctx);
    defer uic.deinit();

    const StatefulApp = struct {
        uic: *Context,
        input_passes: usize = 0,
        paint_passes: usize = 0,
        clicks: usize = 0,

        fn build(self: *@This(), _: *PlatformContext) void {
            if (self.uic.pass == .input) {
                self.input_passes += 1;
            } else {
                self.paint_passes += 1;
            }
            var col = self.uic.column(.{ .w = .pixels(200), .h = .pixels(100), .padding = root.Padding.all(8) });
            defer col.end();
            if (self.uic.btn("Click Me##runner_btn", .{ .w = .pixels(120), .h = 32 })) {
                self.clicks += 1;
            }
        }
    };

    var app = StatefulApp{ .uic = &uic };

    // Frame 1: force_full_redraw = true -> runs BOTH .input and .paint and returns true
    pctx.force_full_redraw = true;
    const painted_1 = runTwoPhaseFrame(&uic, &pctx, &frame_arena, false, &app, StatefulApp.build);
    try std.testing.expect(painted_1);
    try std.testing.expectEqual(@as(usize, 1), app.input_passes);
    try std.testing.expectEqual(@as(usize, 1), app.paint_passes);

    // Frame 2: Idle (no mouse move, no click, force_full_redraw = false) -> early-exits after .input (0% GPU!)
    const painted_2 = runTwoPhaseFrame(&uic, &pctx, &frame_arena, false, &app, StatefulApp.build);
    try std.testing.expect(!painted_2);
    try std.testing.expectEqual(@as(usize, 2), app.input_passes);
    try std.testing.expectEqual(@as(usize, 1), app.paint_passes);

    // Frame 3: Click inside button at (30, 20) -> marks button rect dirty, runs .paint, increments clicks
    pctx.mouse_x = 30.0;
    pctx.mouse_y = 20.0;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    pctx.mouse_released = true;
    const painted_3 = runTwoPhaseFrame(&uic, &pctx, &frame_arena, true, &app, StatefulApp.build);
    try std.testing.expect(painted_3);
    try std.testing.expectEqual(@as(usize, 3), app.input_passes);
    try std.testing.expectEqual(@as(usize, 2), app.paint_passes);
    try std.testing.expectEqual(@as(usize, 1), app.clicks);
}

test "app_runner: AppCore init/deinit and VTerm stashForReload/restoreAfterReload" {
    const surface = try skia.Surface.initRasterN32Premul(320, 200);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = PlatformContext{ .width = 320.0, .height = 200.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    var core = AppCore.init(std.testing.allocator, &pctx, .{});
    defer core.deinit();

    var vt_before = root.VTerm.init();
    defer vt_before.deinit();
    vt_before.feedBytes("STASHED_TERM_ROW\r\n");
    vt_before.master_fd = 77;
    vt_before.child_pid = 88;
    vt_before.stashForReload(&core.ui_ctx, "test_vt_stash");
    try std.testing.expectEqual(@as(c_int, -1), vt_before.master_fd);
    try std.testing.expectEqual(@as(c_int, -1), vt_before.child_pid);

    var vt_after = root.VTerm.init();
    vt_after.restoreAfterReload(&core.ui_ctx, "test_vt_stash", "/tmp");
    try std.testing.expectEqual(@as(c_int, 77), vt_after.master_fd);
    try std.testing.expectEqual(@as(c_int, 88), vt_after.child_pid);
    try std.testing.expectEqual(@as(u16, 4), vt_after.working_dir_len);
    vt_after.detachNativeHandles();
    vt_after.deinit();
}
