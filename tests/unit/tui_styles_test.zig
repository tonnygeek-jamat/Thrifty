//! CONTRATO unit:tui-styles (PLAN_CARCASA C1) — la paleta COMPLETA de fx:
//! el struct Theme + fx_dark/fx_light verbatim (tui/shared/theme.zig, tallado
//! de fx/src/core/shared/theme.zig SIN carga de temas JSON) y los alias de
//! estilo que fx/ui/render.zig expone al resto de la UI (tui/theme.zig).
//!
//! v2 sólo traía 3 estilos literales; la carcasa real (footer, transcript,
//! statusline) consume el juego completo. Pines byte a byte.
const std = @import("std");
const miniswe = @import("miniswe");

const theme = miniswe.tui.theme;
const fx_dark = theme.palette.fx_dark;
const fx_light = theme.palette.fx_light;

test "fx_dark pinea la paleta histórica completa de tx-dark" {
    try std.testing.expectEqualStrings("tx-dark", fx_dark.name);
    try std.testing.expect(!fx_dark.light);
    try std.testing.expectEqualStrings("\x1b[38;5;240m", fx_dark.divider_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.statusline_style);
    try std.testing.expectEqualStrings("\x1b[1;38;5;255m", fx_dark.tag_style);
    try std.testing.expectEqualStrings("\x1b[1;38;5;255m", fx_dark.subtitle_style);
    try std.testing.expectEqualStrings("\x1b[1;38;5;252m", fx_dark.system_notice_label_style);
    try std.testing.expectEqualStrings("\x1b[38;5;250m", fx_dark.system_notice_text_style);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.dim_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.warning_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.green_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.red_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.diff_added_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.diff_removed_style);
    try std.testing.expectEqualStrings("\x1b[38;2;48;164;108m", fx_dark.diff_added_marker_truecolor);
    try std.testing.expectEqualStrings("\x1b[38;2;229;72;77m", fx_dark.diff_removed_marker_truecolor);
    try std.testing.expectEqualStrings("\x1b[38;5;71m", fx_dark.diff_added_marker_fallback);
    try std.testing.expectEqualStrings("\x1b[38;5;167m", fx_dark.diff_removed_marker_fallback);
    try std.testing.expectEqualStrings("\x1b[48;5;255m\x1b[38;5;235m\x1b[1m", fx_dark.approval_button_active_style);
    try std.testing.expectEqualStrings("\x1b[48;5;239m\x1b[38;5;255m", fx_dark.approval_button_inactive_style);
    try std.testing.expectEqualStrings("\x1b[1;38;5;255m", fx_dark.selected_completion_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.permission_auto_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.user_card_marker_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.user_card_accent_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.inline_code_open);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.task_completed_open);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.tool_stdout_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.tool_stderr_style);
    try std.testing.expectEqualStrings("\x1b[38;5;75m", fx_dark.link_style);
    // Sintaxis: los slots divididos defaulted al color de keyword (fx:1206).
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.syntax.keyword_style);
    try std.testing.expectEqualStrings(fx_dark.syntax.keyword_style, fx_dark.syntax.function_style);
    try std.testing.expectEqualStrings(fx_dark.syntax.keyword_style, fx_dark.syntax.variable_style);
    try std.testing.expectEqualStrings(fx_dark.syntax.keyword_style, fx_dark.syntax.operator_style);
    try std.testing.expectEqualStrings("\x1b[38;5;250m", fx_dark.syntax.string_style);
    try std.testing.expectEqualStrings("\x1b[38;5;250m", fx_dark.syntax.number_style);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.syntax.comment_style);
}

test "builtin selecciona la variante por bandera light y current/activate conmutan" {
    try std.testing.expectEqualStrings("tx-dark", theme.palette.builtin(false).name);
    try std.testing.expectEqualStrings("tx-light", theme.palette.builtin(true).name);
    const previous = theme.palette.current();
    defer theme.palette.activate(previous);
    theme.palette.activate(fx_light);
    try std.testing.expectEqualStrings("tx-light", theme.palette.current().name);
    theme.palette.activate(fx_dark);
    try std.testing.expectEqualStrings("tx-dark", theme.palette.current().name);
}

test "alias de estilo (render.zig de fx): juego completo sobre fx_dark" {
    try std.testing.expectEqualStrings("\x1b[0m", theme.reset_style);
    try std.testing.expectEqualStrings("\x1b[1m", theme.bold_style);
    try std.testing.expectEqualStrings(fx_dark.divider_style, theme.divider_style);
    try std.testing.expectEqualStrings(fx_dark.hint_style, theme.hint_style);
    try std.testing.expectEqualStrings(fx_dark.statusline_style, theme.statusline_style);
    try std.testing.expectEqualStrings(fx_dark.tag_style, theme.tag_style);
    try std.testing.expectEqualStrings(fx_dark.subtitle_style, theme.subtitle_style);
    try std.testing.expectEqualStrings(fx_dark.system_notice_label_style, theme.system_notice_label_style);
    try std.testing.expectEqualStrings(fx_dark.system_notice_text_style, theme.system_notice_text_style);
    try std.testing.expectEqualStrings(fx_dark.dim_style, theme.dim_style);
    try std.testing.expectEqualStrings(fx_dark.warning_style, theme.warning_style);
    try std.testing.expectEqualStrings(fx_dark.green_style, theme.green_style);
    try std.testing.expectEqualStrings(fx_dark.red_style, theme.red_style);
    try std.testing.expectEqualStrings(fx_dark.diff_added_style, theme.diff_added_style);
    try std.testing.expectEqualStrings(fx_dark.diff_removed_style, theme.diff_removed_style);
    try std.testing.expectEqualStrings(fx_dark.approval_button_active_style, theme.approval_button_active_style);
    try std.testing.expectEqualStrings(fx_dark.approval_button_inactive_style, theme.approval_button_inactive_style);
    try std.testing.expectEqualStrings(fx_dark.selected_completion_style, theme.selected_completion_style);
    try std.testing.expectEqualStrings(fx_dark.permission_auto_style, theme.permission_auto_style);
    // Sin tema seleccionado los marcadores de diff van monócromos (fx render.zig:39-40).
    try std.testing.expectEqualStrings("", theme.diff_added_marker_style);
    try std.testing.expectEqualStrings("", theme.diff_removed_marker_style);
}

test "constantes de presentación del footer de fx" {
    try std.testing.expectEqualStrings("⏺ Asking", theme.ask_activity_label);
    try std.testing.expectEqual(@as(u16, 11), theme.welcome_message_reserved_rows);
}

test "thrifty_theme activa colores semánticos y marcadores de diff sin romper fx" {
    const render = miniswe.tui.render;
    const thrifty = miniswe.tui.thrifty_theme;
    const dark = thrifty.builtin(false);
    const light = thrifty.builtin(true);

    try std.testing.expectEqualStrings("thrifty-dark", dark.name);
    try std.testing.expect(!dark.light);
    try std.testing.expectEqualStrings("thrifty-light", light.name);
    try std.testing.expect(light.light);

    try std.testing.expect(!std.mem.eql(u8, dark.red_style, fx_dark.red_style));
    try std.testing.expect(!std.mem.eql(u8, dark.green_style, fx_dark.green_style));
    try std.testing.expect(!std.mem.eql(u8, dark.warning_style, fx_dark.warning_style));
    try std.testing.expect(dark.user_card_accent_style.len > 0);
    try std.testing.expect(dark.approval_button_active_style.len > 0);

    defer render.applyTheme(fx_dark, null);
    render.applyTheme(dark, null);
    try std.testing.expect(render.thrifty_theme_active);
    try std.testing.expect(!std.mem.eql(u8, render.diff_added_marker_style, ""));
    try std.testing.expect(!std.mem.eql(u8, render.diff_removed_marker_style, ""));

    render.applyTheme(fx_dark, null);
    try std.testing.expect(!render.thrifty_theme_active);
    try std.testing.expectEqualStrings("", render.diff_added_marker_style);
}

test "render.applyTheme sincroniza divider_style heredado para row_text" {
    const render = miniswe.tui.render;
    const thrifty = miniswe.tui.thrifty_theme;
    const dark = thrifty.builtin(false);
    defer render.applyTheme(fx_dark, null);

    render.applyTheme(dark, null);
    try std.testing.expectEqualStrings(dark.divider_style, miniswe.tui.theme.divider_style);

    var div = try miniswe.tui.row_text.composeDividerRow(std.testing.allocator, 8);
    defer div.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.startsWith(u8, div.items, dark.divider_style));

    render.applyTheme(fx_dark, null);
    try std.testing.expectEqualStrings(fx_dark.divider_style, miniswe.tui.theme.divider_style);
}
