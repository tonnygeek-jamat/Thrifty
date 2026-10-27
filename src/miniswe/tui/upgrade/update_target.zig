//! Canal del build (stable/dev).
//! TALLADO desde fx: src/core/upgrade/update_target.zig (archivo fx
//! completo: 289 líneas). PLAN_CARCASA C3.
//!
//! Se conserva VERBATIM `Channel` (fx:11-24, con parse/label): es lo único
//! que ui/render.zig consume (parsear build_options.update_channel). Se
//! talla el resto de fx (Target/manifests de actualización): arnés de fx.
const std = @import("std");

pub const Channel = enum {
    stable,
    dev,

    pub fn parse(raw: []const u8) ?Channel {
        if (std.ascii.eqlIgnoreCase(raw, "stable")) return .stable;
        if (std.ascii.eqlIgnoreCase(raw, "dev")) return .dev;
        return null;
    }

    pub fn label(self: Channel) []const u8 {
        return @tagName(self);
    }
};
