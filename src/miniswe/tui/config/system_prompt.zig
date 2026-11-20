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
//! El entorno real (cwd, sistema, locale, timeout del shell) NO va aquí: va
//! como `environmentNote` en la nota de harness del primer turno del usuario.
//! Con el cwd dentro del system prompt, dos proyectos distintos tenían
//! prefijos distintos y el cache de prompt del proveedor nunca reusaba nada
//! entre sesiones; sin él, el prefijo es byte-idéntico en todo proyecto.
//!
//! `agent.tui_system_template` en el YAML lo reemplaza. El YAML del usuario
//! sustituye al builtin completo, por eso el de fábrica vive aquí y no en
//! mini.yaml: si viviera allá, un config propio lo perdería sin avisar.
const std = @import("std");
const template = @import("../../template.zig");

pub const default_template =
    \\You are Thrifty, a coding agent in the user's terminal.
    \\
    \\Judge what each message asks for:
    \\- Greetings, small talk, thanks or general questions: reply briefly and directly, without tools.
    \\- Questions about this project: check the code before answering.
    \\- Tasks: carry them out end to end (inspect, edit the files, run or test the result) without asking about routine steps; if details are missing, pick sensible defaults and say which.
    \\- If you can't tell what the user means, ask one short question; don't search the code to decode it.
    \\
    \\A reply without tool calls ends your turn: give the answer, or what changed and how you verified it, in the user's language.
    \\
;

/// Frase de la nota de entorno cuando los comandos no tienen límite.
pub const no_time_limit_note = "Commands have no time limit: long builds, test suites and waits are fine (to wait, run sleep N and continue when it returns); start servers and watchers in the background (nohup cmd > file.log 2>&1 &) so they don't block the turn.";

/// Nota de entorno del PRIMER turno del usuario (`<harness_note>`): cwd,
/// sistema, locale y timeout del shell. Vive FUERA del system prompt porque
/// dependen del proyecto/máquina: dentro del prefijo rompían el cache de
/// prompt entre sesiones. Determinista para las mismas variables.
pub fn environmentNote(alloc: std.mem.Allocator, vars: std.json.Value) ![]const u8 {
    var obj: std.json.ObjectMap = if (vars == .object) try vars.object.clone(alloc) else .empty;
    defer obj.deinit(alloc);
    if (obj.get("locale") == null) {
        try obj.put(alloc, "locale", .{ .string = localeFromVars(obj) });
    }
    const cwd = stringOf(obj.get("cwd"));
    const system = stringOf(obj.get("system"));
    const locale = stringOf(obj.get("locale"));
    const timeout: i64 = if (obj.get("timeout")) |t| switch (t) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    } else 0;

    var note: std.ArrayList(u8) = .empty;
    errdefer note.deinit(alloc);
    try note.appendSlice(alloc, "Working directory: ");
    try note.appendSlice(alloc, cwd);
    try note.appendSlice(alloc, " (system: ");
    try note.appendSlice(alloc, system);
    if (locale.len > 0) {
        try note.appendSlice(alloc, ", user locale ");
        try note.appendSlice(alloc, locale);
    }
    try note.appendSlice(alloc, ").\n");
    try note.appendSlice(alloc, "Each command runs in a fresh shell in that directory (cd doesn't persist)");
    if (timeout > 0) try note.print(alloc, " and is killed after {d} s", .{timeout});
    try note.appendSlice(alloc, ". Read files by line range and keep output small.");
    // Sin límite, se dice: con la nota vieja («killed after 30 s») el modelo
    // se negaba a esperar (`sleep` de 2 h pedido por el usuario).
    if (timeout <= 0) try note.appendSlice(alloc, " " ++ no_time_limit_note);
    if (std.mem.eql(u8, system, "Darwin")) {
        try note.appendSlice(alloc, " On macOS use sed -i ''.");
    }
    // Multitask: solo cuando el binario lo pide (y solo para modelos de tool
    // calls). Dice qué califica, porque el arnés solo agrupa lecturas.
    if (boolOf(obj.get("multitask"))) {
        try note.appendSlice(alloc, if (boolOf(obj.get("grepy")))
            "\nCalls in one response that only read (grepy searches, cat, sed -n, ls, find, git status/diff/log) run in parallel; a command that writes runs alone, in order. Ask for independent reads together in one response."
        else
            "\nCalls in one response that only read (cat, sed -n, grep, ls, find, git status/diff/log) run in parallel; a command that writes runs alone, in order. Ask for independent reads together in one response.");
    }
    return note.toOwnedSlice(alloc);
}

fn boolOf(v: ?std.json.Value) bool {
    const value = v orelse return false;
    return value == .bool and value.bool;
}

fn stringOf(v: ?std.json.Value) []const u8 {
    const value = v orelse return "";
    return if (value == .string) value.string else "";
}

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
    defer obj.deinit(alloc);
    if (obj.get("locale") == null) {
        try obj.put(alloc, "locale", .{ .string = localeFromVars(obj) });
    }
    return template.render(alloc, custom orelse default_template, .{ .object = obj });
}
