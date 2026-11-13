//! Tema de la TUI de Thrifty: el de fx (tx-dark / tx-light) con color en lo
//! que fx deja en grises dentro de la respuesta del asistente.
//!
//! Solo cambian los slots que el presentador de markdown y el resaltador ya
//! leen en vivo de `shared_theme.current()`: código en línea, la marca de
//! tarea hecha y la paleta de sintaxis (que también colorea los comandos de
//! las filas de herramientas). El resto (divisor, hint, tarjeta del usuario,
//! enlaces…) queda byte a byte igual a fx, así que `fx_dark`/`fx_light` y
//! sus pines siguen intactos: este tema solo se activa desde la app.
const shared_theme = @import("theme.zig");

pub const thrifty_dark: shared_theme.Theme = blk: {
    var t = shared_theme.fx_dark;
    t.name = "thrifty-dark";
    t.divider_style = "\x1b[38;5;60m";
    t.hint_style = "\x1b[38;5;252m";
    t.statusline_style = "\x1b[38;5;246m";
    t.tag_style = "\x1b[1;38;5;81m";
    t.subtitle_style = "\x1b[1;38;5;141m";
    t.system_notice_label_style = "\x1b[1;38;5;81m";
    t.system_notice_text_style = "\x1b[38;5;252m";
    t.dim_style = "\x1b[38;5;244m";
    t.warning_style = "\x1b[38;5;214m";
    t.green_style = "\x1b[38;5;78m";
    t.red_style = "\x1b[38;5;203m";
    t.diff_added_style = "\x1b[38;5;114m";
    t.diff_removed_style = "\x1b[38;5;203m";
    t.approval_button_active_style = "\x1b[48;5;81m\x1b[38;5;16m\x1b[1m";
    t.approval_button_inactive_style = "\x1b[48;5;237m\x1b[38;5;250m";
    t.selected_completion_style = "\x1b[1;38;5;81m";
    t.permission_auto_style = "\x1b[38;5;81m";
    t.user_card_marker_style = "\x1b[38;5;81m";
    t.user_card_accent_style = "\x1b[38;5;141m";
    t.inline_code_open = "\x1b[38;5;216m";
    t.task_completed_open = "\x1b[38;5;78m";
    t.tool_stdout_style = "\x1b[38;5;248m";
    t.tool_stderr_style = "\x1b[38;5;203m";
    t.link_style = "\x1b[38;5;81m";
    t.syntax = .{
        .keyword_style = "\x1b[38;5;141m",
        .string_style = "\x1b[38;5;150m",
        .number_style = "\x1b[38;5;216m",
        .comment_style = "\x1b[38;5;244m",
        .function_style = "\x1b[38;5;81m",
        .variable_style = "\x1b[38;5;180m",
        .operator_style = "\x1b[38;5;248m",
    };
    break :blk t;
};

pub const thrifty_light: shared_theme.Theme = blk: {
    var t = shared_theme.fx_light;
    t.name = "thrifty-light";
    t.divider_style = "\x1b[38;5;146m";
    t.hint_style = "\x1b[38;5;238m";
    t.statusline_style = "\x1b[38;5;242m";
    t.tag_style = "\x1b[1;38;5;31m";
    t.subtitle_style = "\x1b[1;38;5;97m";
    t.system_notice_label_style = "\x1b[1;38;5;31m";
    t.system_notice_text_style = "\x1b[38;5;238m";
    t.dim_style = "\x1b[38;5;244m";
    t.warning_style = "\x1b[38;5;166m";
    t.green_style = "\x1b[38;5;28m";
    t.red_style = "\x1b[38;5;160m";
    t.diff_added_style = "\x1b[38;5;28m";
    t.diff_removed_style = "\x1b[38;5;160m";
    t.approval_button_active_style = "\x1b[48;5;31m\x1b[38;5;255m\x1b[1m";
    t.approval_button_inactive_style = "\x1b[48;5;253m\x1b[38;5;240m";
    t.selected_completion_style = "\x1b[1;38;5;31m";
    t.permission_auto_style = "\x1b[38;5;31m";
    t.user_card_marker_style = "\x1b[38;5;31m";
    t.user_card_accent_style = "\x1b[38;5;97m";
    t.inline_code_open = "\x1b[38;5;130m";
    t.task_completed_open = "\x1b[38;5;28m";
    t.tool_stdout_style = "\x1b[38;5;242m";
    t.tool_stderr_style = "\x1b[38;5;160m";
    t.link_style = "\x1b[38;5;31m";
    t.syntax = .{
        .keyword_style = "\x1b[38;5;97m",
        .string_style = "\x1b[38;5;28m",
        .number_style = "\x1b[38;5;130m",
        .comment_style = "\x1b[38;5;245m",
        .function_style = "\x1b[38;5;31m",
        .variable_style = "\x1b[38;5;94m",
        .operator_style = "\x1b[38;5;241m",
    };
    break :blk t;
};

pub fn builtin(light: bool) shared_theme.Theme {
    return if (light) thrifty_light else thrifty_dark;
}
