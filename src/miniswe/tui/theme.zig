//! Estilos del cascarón TUI de fx: el juego de alias que fx/src/ui/render.zig
//! expone al resto de la UI.
//!
//! En fx los alias son "pub var" porque applyTheme los reasigna al activar
//! un tema; Thrifty (post-entrega 18) los hace runtime igual: /theme
//! light|dark reconmuta el tema en vivo. "palette" re-exporta el módulo de
//! datos (Theme + fx_dark/fx_light + builtin/current/activate).
//!
//! Origen de cada valor: fx/src/ui/render.zig (fx:17-45), cableado a
//! shared_theme. diff_added_marker_style/diff_removed_marker_style quedan ""
//! hasta seleccionar tema explícito (fx:39-40), y ask_activity_label /
//! welcome_message_reserved_rows son constantes de presentación del footer
//! (fx:20,23).

const std = @import("std");

pub const palette = @import("shared/theme.zig");

pub const reset_style = "\x1b[0m";
pub const bold_style = "\x1b[1m";
pub const ask_activity_label = "⏺ Asking";
pub const welcome_message_reserved_rows: u16 = 11;

/// Tema activo (fx applyTheme; Thrifty arranca en fx_dark).
pub var is_light: bool = false;

pub var divider_style: []const u8 = palette.fx_dark.divider_style;
pub var hint_style: []const u8 = palette.fx_dark.hint_style;
pub var statusline_style: []const u8 = palette.fx_dark.statusline_style;
pub var tag_style: []const u8 = palette.fx_dark.tag_style;
pub var subtitle_style: []const u8 = palette.fx_dark.subtitle_style;
pub var system_notice_label_style: []const u8 = palette.fx_dark.system_notice_label_style;
pub var system_notice_text_style: []const u8 = palette.fx_dark.system_notice_text_style;
pub var dim_style: []const u8 = palette.fx_dark.dim_style;
pub var warning_style: []const u8 = palette.fx_dark.warning_style;
pub var green_style: []const u8 = palette.fx_dark.green_style;
pub var red_style: []const u8 = palette.fx_dark.red_style;
pub var diff_added_style: []const u8 = palette.fx_dark.diff_added_style;
pub var diff_removed_style: []const u8 = palette.fx_dark.diff_removed_style;
pub var diff_added_marker_style: []const u8 = "";
pub var diff_removed_marker_style: []const u8 = "";
pub var approval_button_active_style: []const u8 = palette.fx_dark.approval_button_active_style;
pub var approval_button_inactive_style: []const u8 = palette.fx_dark.approval_button_inactive_style;
pub var selected_completion_style: []const u8 = palette.fx_dark.selected_completion_style;
pub var permission_auto_style: []const u8 = palette.fx_dark.permission_auto_style;

/// Sincroniza TODOS los alias en vivo desde una paleta `Theme` dada.
pub fn applyPalette(t: palette.Theme) void {
    is_light = t.light;
    divider_style = t.divider_style;
    hint_style = t.hint_style;
    statusline_style = t.statusline_style;
    tag_style = t.tag_style;
    subtitle_style = t.subtitle_style;
    system_notice_label_style = t.system_notice_label_style;
    system_notice_text_style = t.system_notice_text_style;
    dim_style = t.dim_style;
    warning_style = t.warning_style;
    green_style = t.green_style;
    red_style = t.red_style;
    diff_added_style = t.diff_added_style;
    diff_removed_style = t.diff_removed_style;
    approval_button_active_style = t.approval_button_active_style;
    approval_button_inactive_style = t.approval_button_inactive_style;
    selected_completion_style = t.selected_completion_style;
    permission_auto_style = t.permission_auto_style;
}

/// Activa el tema builtin (fx applyTheme): reasigna TODOS los alias en vivo.
pub fn applyTheme(light: bool) void {
    applyPalette(palette.builtin(light));
}

test "theme pins the fx_dark palette bytes" {
    // Pin de regresión v2 (se conserva): los contratos tui-render esperan el
    // divisor fx_dark y el cierre reset exactos. El juego completo lo pinea
    // el contrato unit:tui-styles (PLAN_CARCASA C1).
    try std.testing.expectEqualStrings("\x1b[0m", reset_style);
    try std.testing.expectEqualStrings("\x1b[38;5;240m", divider_style);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", dim_style);
}

test "applyTheme reasigna el juego completo en vivo" {
    applyTheme(true);
    try std.testing.expect(is_light);
    try std.testing.expect(!std.mem.eql(u8, divider_style, palette.fx_dark.divider_style));
    applyTheme(false);
    try std.testing.expectEqualStrings(palette.fx_dark.divider_style, divider_style);
}
