//! Color palette and visual styling constants for the UI widget toolkit.

const skia = @import("skia");
const Color = skia.Color;

pub const Theme = struct {
    bg_canvas: u32 = Color.rgb(18, 19, 20),
    bg_panel: u32 = Color.rgb(25, 26, 27),
    bg_card: u32 = Color.rgb(34, 35, 37),
    border_subtle: u32 = Color.argb(180, 43, 45, 48),
    text_primary: u32 = Color.rgb(228, 230, 235),
    text_muted: u32 = Color.rgb(140, 144, 151),
    accent: u32 = Color.rgb(0, 127, 212),
    accent_hover: u32 = Color.rgb(56, 139, 253),
    accent_active: u32 = Color.rgb(0, 102, 180),
    control_bg: u32 = Color.rgb(42, 44, 46),
    control_hover: u32 = Color.rgb(55, 57, 60),
    danger: u32 = Color.rgb(241, 76, 76),
    warning: u32 = Color.rgb(204, 167, 0),
    success: u32 = Color.rgb(46, 160, 67),
};
