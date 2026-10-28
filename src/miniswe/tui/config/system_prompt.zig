//! System prompt de la TUI.
//!
//! El `system_template` del YAML es el de mini-swe-agent ("You are a helpful
//! assistant that can interact with a computer."): sirve al flujo batch,
//! donde `instance_template` trae la tarea y las reglas. La TUI no usa
//! instance_template, así que con esa sola frase el modelo no sabe dónde
//! está, que del otro lado hay una persona ni qué cierra su turno: un saludo
//! se volvía una exploración del repo de varias llamadas.
//!
//! Este prompt cuesta ~200 tokens de prefijo fijo (lo que el cache reusa) y
//! cada línea evita un paso desperdiciado. Medido contra glm-5.3-flash con el
//! request real de la TUI: charla sin tools 8/8 (antes 5/8) y tareas con
//! tools 10/10 (igual que antes: no lo vuelve conversador en el vibecoding).
//!
//! `agent.tui_system_template` en el YAML lo reemplaza. El YAML del usuario
//! sustituye al builtin completo, por eso el de fábrica vive aquí y no en
//! mini.yaml: si viviera allá, un config propio lo perdería sin avisar.
const std = @import("std");
const template = @import("../../template.zig");

pub const default_template =
    \\You are Thrifty, a coding agent in the user's terminal, working in {{cwd}} ({{system}}{% if locale %}, user locale {{locale}}{% endif %}).
    \\
    \\Judge what each message asks for:
    \\- Greetings, small talk, thanks or general questions: reply briefly and directly, without tools.
    \\- Questions about this project: check the code before answering.
    \\- Tasks: carry them out end to end (inspect, edit the files, run or test the result) without asking about routine steps; if details are missing, pick sensible defaults and say which.
    \\- If you can't tell what the user means, ask one short question; don't search the code to decode it.
    \\
    \\Each command runs in a fresh shell in that directory (cd doesn't persist){% if timeout %} and is killed after {{timeout}} s{% endif %}. Read files by line range and keep output small.{% if system == "Darwin" %} On macOS use sed -i ''.{% endif %}
    \\
    \\A reply without tool calls ends your turn: give the answer, or what changed and how you verified it, in the user's language.
    \\
;

/// Etiqueta de idioma de una variable de locale: "es_MX.UTF-8" → "es_MX".
/// C/POSIX (y vacío) no dicen nada del usuario.
pub fn localeOf(value: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, value, ".@") orelse value.len;
    const tag = value[0..end];
    if (std.mem.eql(u8, tag, "C") or std.mem.eql(u8, tag, "POSIX")) return "";
    return tag;
}

/// Locale del usuario con la precedencia de POSIX: LC_ALL, LC_MESSAGES, LANG.
/// Con una palabra suelta ("kiovole") el modelo no puede adivinar el idioma;
/// con el locale contesta en el del usuario.
pub fn localeFromVars(vars: std.json.ObjectMap) []const u8 {
    for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |key| {
        const v = vars.get(key) orelse continue;
        if (v != .string) continue;
        const tag = localeOf(v.string);
        if (tag.len > 0) return tag;
    }
    return "";
}

/// Renderiza `custom` (o el de fábrica) con las variables del entorno local
/// (`LocalEnvironment.getTemplateVars`: cwd, system, timeout, variables de
/// proceso) más `locale`. Todo es fijo durante la sesión: el prefijo del
/// cache queda byte-estable.
pub fn render(alloc: std.mem.Allocator, custom: ?[]const u8, vars: std.json.Value) ![]const u8 {
    var obj: std.json.ObjectMap = if (vars == .object) try vars.object.clone(alloc) else .empty;
    if (obj.get("locale") == null) {
        try obj.put(alloc, "locale", .{ .string = localeFromVars(obj) });
    }
    return template.render(alloc, custom orelse default_template, .{ .object = obj });
}
