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
    t.inline_code_open = "\x1b[38;5;216m";
    t.task_completed_open = "\x1b[38;5;78m";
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
    t.inline_code_open = "\x1b[38;5;130m";
    t.task_completed_open = "\x1b[38;5;28m";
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
