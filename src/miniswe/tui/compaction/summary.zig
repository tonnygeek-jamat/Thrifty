//! Cómo se le pide al modelo que resuma el historial viejo.
//!
//! Tres caminos, mismo contrato de salida:
//!
//! - `buildDirective` + prefijo reusado (el camino normal): la directiva entra
//!   como ÚLTIMO mensaje de usuario después del prefijo literal de la
//!   conversación. Así la llamada es un prefijo genuino de la petición anterior
//!   y el proveedor la cobra a precio de cache-hit (misma metodología que el
//!   harness de DeepSeek), en vez de entrada nueva.
//! - `transcriptRequest`: respaldo cuando el prefijo no cabe en la ventana.
//!   Se manda una transcripción comprimida: usuarios y respuestas finales van
//!   literales (recortados); los resultados de herramientas sólo dejan una
//!   muestra. Si no cabe en el presupuesto, se tiran PRIMERO las salidas de
//!   herramientas y se conserva la cronología (input-fit de Maka): reemplazar
//!   el payload mantiene válido cada par tool-call/resultado.
//! - `deterministicDigest`: resumen sin modelo, para cuando la llamada falla o
//!   no hay modelo disponible. Nunca deja la sesión sin contexto.
const std = @import("std");
const budget = @import("budget.zig");
const slice = @import("slice.zig");
const ledger_mod = @import("ledger.zig");
const utf8safe = @import("../../utf8safe.zig");

/// Instrucción fija del turno de resumen. Deliberadamente corta: el resumen es
/// una llamada facturada, no una segunda conversación.
pub const prompt_prefix =
    "Resume la conversación anterior para que otra sesión pueda continuarla sin verla.\n" ++
    "No uses herramientas. No hagas preguntas. Responde sólo con el resumen.\n" ++
    "Cita la evidencia con los handles M# (peticiones) y T# (tool calls) que aparecen en la transcripción.\n" ++
    "Formato exacto, en markdown, máximo 40 líneas:\n" ++
    "## Objetivo\n## Decisiones\n## Archivos y comandos tocados\n## Estado actual\n## Pendientes\n";

pub const update_prefix =
    "Actualiza el resumen existente con lo ocurrido después. Conserva lo que sigue vigente, " ++
    "corrige lo que cambió y añade lo nuevo. Responde sólo con el resumen completo.\n";

/// En inglés, como el resto de los marcadores que viajan al modelo: con un
/// usuario que escribe en inglés, un marcador en español lo arrastraba de
/// idioma contra la regla «in the user's language» del system prompt.
pub const truncated_marker = "[output omitted to fit the compaction budget]";

/// Encabezado de la cola cuando ni la transcripción recortada cabe: lo que
/// viaja al modelo, igual que `truncated_marker`.
pub const earlier_omitted_marker = "[…earlier part omitted…]\n";

/// Separador entre la directiva y la transcripción del camino de respaldo.
pub const transcript_marker = "\n--- TRANSCRIPCIÓN ---\n";

fn userMessage(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "role", .{ .string = "user" });
    try obj.put(alloc, "content", .{ .string = text });
    return .{ .object = obj };
}

/// Instrucción del turno de resumen SIN la transcripción: es el último mensaje
/// de la petición cuando el prefijo se reusa, y el encabezado de la
/// transcripción cuando no cabe.
pub fn buildDirective(
    alloc: std.mem.Allocator,
    previous: []const u8,
    instruction: ?[]const u8,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, prompt_prefix);
    if (previous.len > 0) {
        try out.appendSlice(alloc, "\n--- RESUMEN ANTERIOR ---\n");
        try out.appendSlice(alloc, previous);
        try out.appendSlice(alloc, "\n");
        try out.appendSlice(alloc, update_prefix);
    }
    if (instruction) |guide| {
        if (guide.len > 0) {
            try out.appendSlice(alloc, "\n--- INSTRUCCIÓN DEL USUARIO ---\n");
            try out.appendSlice(alloc, guide);
            try out.appendSlice(alloc, "\n");
        }
    }
    return out.items;
}

/// Petición que reusa el prefijo de la conversación: los mismos mensajes que
/// ya vio el proveedor y la directiva como petición nueva al final.
pub fn appendDirective(
    alloc: std.mem.Allocator,
    prefix: []const std.json.Value,
    directive: []const u8,
) ![]const std.json.Value {
    const out = try alloc.alloc(std.json.Value, prefix.len + 1);
    @memcpy(out[0..prefix.len], prefix);
    out[prefix.len] = try userMessage(alloc, directive);
    return out;
}

/// Petición de respaldo: un solo mensaje de usuario con la directiva y la
/// transcripción comprimida.
pub fn transcriptRequest(
    alloc: std.mem.Allocator,
    directive: []const u8,
    transcript: []const u8,
) ![]const std.json.Value {
    const text = try std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ directive, transcript_marker, transcript });
    const out = try alloc.alloc(std.json.Value, 1);
    out[0] = try userMessage(alloc, text);
    return out;
}

pub const BuildOptions = struct {
    /// Presupuesto de entrada del turno de resumen, en tokens.
    max_input_tokens: usize = budget.default_summary_input_tokens,
    /// Recorte de cada mensaje del usuario.
    user_chars: usize = 400,
    /// Recorte de cada respuesta final del assistant.
    assistant_chars: usize = 600,
    /// Recorte de cada resultado de herramienta.
    tool_chars: usize = 200,
    /// Recorte del argumento de cada tool call.
    call_chars: usize = 120,
};

fn toolCallSummary(msg: std.json.Value, max_chars: usize, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
    if (msg != .object) return;
    const calls_value = msg.object.get("tool_calls") orelse return;
    const calls = switch (calls_value) {
        .array => |a| a,
        else => return,
    };
    for (calls.items) |call| {
        if (call != .object) continue;
        const fn_obj = call.object.get("function") orelse continue;
        if (fn_obj != .object) continue;
        const name = fn_obj.object.get("name") orelse continue;
        if (name != .string) continue;
        try out.appendSlice(alloc, "  $ ");
        try out.appendSlice(alloc, name.string);
        if (fn_obj.object.get("arguments")) |args| {
            if (args == .string and args.string.len > 0) {
                const clipped = clip(args.string, max_chars);
                try out.appendSlice(alloc, " ");
                try out.appendSlice(alloc, clipped);
                if (clipped.len < args.string.len) try out.appendSlice(alloc, "…");
            }
        }
        try out.appendSlice(alloc, "\n");
    }
}

fn clip(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    return text[0..utf8safe.backwardBoundary(text, limit)];
}

fn tailSliceWithMarker(alloc: std.mem.Allocator, trimmed: []const u8, max_input_tokens: usize) ![]const u8 {
    const max_chars = max_input_tokens *| 4;
    if (trimmed.len <= max_chars) return trimmed;
    const head = earlier_omitted_marker;
    if (max_chars <= head.len) return alloc.dupe(u8, clip(head, max_chars));
    const raw_keep_from = trimmed.len - (max_chars - head.len);
    const keep_from = utf8safe.forwardBoundary(trimmed, raw_keep_from);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, head);
    try out.appendSlice(alloc, trimmed[keep_from..]);
    return out.toOwnedSlice(alloc);
}

/// Transcripción comprimida del tramo que se va a compactar.
/// `include_tool_outputs = false` es el modo de emergencia (input-fit): se
/// conservan llamadas y cronología, se tiran las salidas.
pub fn buildTranscript(
    alloc: std.mem.Allocator,
    messages: []const std.json.Value,
    options: BuildOptions,
    include_tool_outputs: bool,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    for (messages) |msg| {
        switch (slice.roleOf(msg)) {
            .user => {
                const text = try slice.collectContentText(alloc, msg);
                defer alloc.free(text);
                if (text.len == 0) continue;
                const clipped = clip(text, options.user_chars);
                try out.appendSlice(alloc, "U: ");
                try out.appendSlice(alloc, clipped);
                if (clipped.len < text.len) try out.appendSlice(alloc, "…");
                try out.appendSlice(alloc, "\n");
            },
            .assistant => {
                const text = try slice.collectContentText(alloc, msg);
                defer alloc.free(text);
                if (text.len > 0) {
                    const clipped = clip(text, options.assistant_chars);
                    try out.appendSlice(alloc, "A: ");
                    try out.appendSlice(alloc, clipped);
                    if (clipped.len < text.len) try out.appendSlice(alloc, "…");
                    try out.appendSlice(alloc, "\n");
                }
                try toolCallSummary(msg, options.call_chars, &out, alloc);
            },
            .tool => {
                if (!include_tool_outputs) {
                    try out.appendSlice(alloc, "  -> ");
                    try out.appendSlice(alloc, truncated_marker);
                    try out.appendSlice(alloc, "\n");
                    continue;
                }
                const text = try slice.collectContentText(alloc, msg);
                defer alloc.free(text);
                if (text.len == 0) continue;
                const clipped = clip(text, options.tool_chars);
                try out.appendSlice(alloc, "  -> ");
                try out.appendSlice(alloc, clipped);
                if (clipped.len < text.len) try out.appendSlice(alloc, "…");
                try out.appendSlice(alloc, "\n");
            },
            .other => {},
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Transcripción que respeta el presupuesto de entrada: primero completa,
/// luego sin salidas de herramientas, luego recortada por la cabeza.
pub fn buildBoundedTranscript(
    alloc: std.mem.Allocator,
    messages: []const std.json.Value,
    options: BuildOptions,
) ![]const u8 {
    const full = try buildTranscript(alloc, messages, options, true);
    if (budget.estimateTextTokens(full) <= options.max_input_tokens) return full;

    const trimmed = try buildTranscript(alloc, messages, options, false);
    if (budget.estimateTextTokens(trimmed) <= options.max_input_tokens) return trimmed;

    // Nada más que recortar sin perder cronología: se queda la cola, que es la
    // evidencia más reciente.
    return tailSliceWithMarker(alloc, trimmed, options.max_input_tokens);
}

/// Render del ledger CON handles (`M1`, `T3`): la transcripción que ve el
/// modelo del resumen, para que pueda citar evidencia verificable.
pub fn renderLedger(
    alloc: std.mem.Allocator,
    ledger: ledger_mod.Ledger,
    _: BuildOptions,
    include_tool_outputs: bool,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (ledger.entries) |entry| {
        switch (entry.kind) {
            .turn, .call => {
                try out.appendSlice(alloc, entry.handle);
                try out.appendSlice(alloc, " ");
                try out.appendSlice(alloc, entry.text);
                try out.appendSlice(alloc, "\n");
            },
            .reply => {
                try out.appendSlice(alloc, entry.text);
                try out.appendSlice(alloc, "\n");
            },
            .result => {
                if (!include_tool_outputs) {
                    try out.appendSlice(alloc, "  ");
                    try out.appendSlice(alloc, truncated_marker);
                    try out.appendSlice(alloc, "\n");
                    continue;
                }
                try out.appendSlice(alloc, "  ");
                try out.appendSlice(alloc, entry.text);
                try out.appendSlice(alloc, "\n");
            },
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Igual que `buildBoundedTranscript` pero con handles del ledger. Devuelve
/// también el ledger usado, para poder verificarlo después (`lint.zig`).
pub fn buildBoundedHandledTranscript(
    alloc: std.mem.Allocator,
    messages: []const std.json.Value,
    options: BuildOptions,
) !struct { text: []const u8, ledger: ledger_mod.Ledger } {
    const ledger = try ledger_mod.build(alloc, messages, .{
        .user_chars = options.user_chars,
        .assistant_chars = options.assistant_chars,
        .call_chars = options.call_chars,
        .result_chars = options.tool_chars,
    });
    const full = try renderLedger(alloc, ledger, options, true);
    if (budget.estimateTextTokens(full) <= options.max_input_tokens) {
        return .{ .text = full, .ledger = ledger };
    }
    const trimmed = try renderLedger(alloc, ledger, options, false);
    if (budget.estimateTextTokens(trimmed) <= options.max_input_tokens) {
        return .{ .text = trimmed, .ledger = ledger };
    }
    return .{ .text = try tailSliceWithMarker(alloc, trimmed, options.max_input_tokens), .ledger = ledger };
}

/// Recortes por mensaje, del más generoso al más corto.
const ClipLevel = struct { user: usize, assistant: usize, call: usize, result: usize };

/// La escalera de la transcripción ajustada. El último peldaño es el recorte
/// de siempre (`BuildOptions` por defecto).
const clip_ladder = [_]ClipLevel{
    .{ .user = 8_000, .assistant = 8_000, .call = 2_000, .result = 4_000 },
    .{ .user = 4_000, .assistant = 4_000, .call = 1_000, .result = 1_500 },
    .{ .user = 2_000, .assistant = 2_000, .call = 400, .result = 600 },
    .{ .user = 1_000, .assistant = 1_200, .call = 200, .result = 300 },
};

/// Transcripción con handles que APROVECHA el presupuesto: usa el recorte
/// más generoso con el que el texto completo cabe en `max_input_tokens` y, si
/// ninguno cabe, cae a `buildBoundedHandledTranscript` (recorte de siempre,
/// luego sin salidas, luego la cola).
///
/// El recorte fijo de siempre (200 caracteres por resultado) dejaba un tramo
/// de 40K tokens en menos de 2K: sobraba casi todo el presupuesto y el modelo
/// resumía a ciegas. Desde que el resumen va por transcripción cada vez que
/// el cache del proveedor no puede dar el prefijo literal, esa es la vista
/// que el modelo tiene de casi todas las compactaciones.
pub fn buildFittedHandledTranscript(
    alloc: std.mem.Allocator,
    messages: []const std.json.Value,
    max_input_tokens: usize,
) !struct { text: []const u8, ledger: ledger_mod.Ledger } {
    for (clip_ladder) |level| {
        const ledger = try ledger_mod.build(alloc, messages, .{
            .user_chars = level.user,
            .assistant_chars = level.assistant,
            .call_chars = level.call,
            .result_chars = level.result,
        });
        const full = try renderLedger(alloc, ledger, .{}, true);
        if (budget.estimateTextTokens(full) <= max_input_tokens) {
            return .{ .text = full, .ledger = ledger };
        }
    }
    const bounded = try buildBoundedHandledTranscript(alloc, messages, .{ .max_input_tokens = max_input_tokens });
    return .{ .text = bounded.text, .ledger = bounded.ledger };
}

pub fn unwrapUserText(text: []const u8) []const u8 {
    const open_prefix = "<user_steering>\n";
    const close_tag = "\n</user_steering>";
    if (std.mem.startsWith(u8, text, open_prefix) and std.mem.endsWith(u8, text, close_tag)) {
        const inner = text[open_prefix.len .. text.len - close_tag.len];
        if (std.mem.indexOf(u8, inner, "\n\n")) |sep| {
            return std.mem.trim(u8, inner[sep + 2 ..], " \t\r\n");
        }
        return std.mem.trim(u8, inner, " \t\r\n");
    }
    return std.mem.trim(u8, text, " \t\r\n");
}

/// Resumen sin modelo: garantiza que la sesión nunca se quede sin contexto
/// aunque la llamada de resumen falle.
pub fn deterministicDigest(alloc: std.mem.Allocator, messages: []const std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "## Peticiones del usuario\n");
    var requests: usize = 0;
    for (messages) |msg| {
        if (!slice.isRealUserTurn(msg)) continue;
        const raw = try slice.collectContentText(alloc, msg);
        defer alloc.free(raw);
        const text = unwrapUserText(raw);
        if (text.len == 0) continue;
        requests += 1;
        const clipped = clip(text, 160);
        try out.appendSlice(alloc, "- ");
        try out.appendSlice(alloc, clipped);
        if (clipped.len < text.len) try out.appendSlice(alloc, "…");
        try out.appendSlice(alloc, "\n");
        if (requests >= 12) {
            try out.appendSlice(alloc, "- (más peticiones omitidas)\n");
            break;
        }
    }
    if (requests == 0) try out.appendSlice(alloc, "- (sin peticiones registradas)\n");
    try out.appendSlice(alloc, "\n## Trabajo intermedio\n");
    var calls: usize = 0;
    for (messages) |msg| {
        if (msg != .object) continue;
        const tool_calls = msg.object.get("tool_calls") orelse continue;
        switch (tool_calls) {
            .array => |a| calls += a.items.len,
            else => {},
        }
    }
    var line_buf: [96]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "- {d} tool calls en {d} mensajes\n", .{ calls, messages.len }) catch "";
    try out.appendSlice(alloc, line);
    return out.toOwnedSlice(alloc);
}

/// Encabezado del tramo que se agrega al resumen vigente cuando no hay modelo.
pub const fallback_heading = "## Tramo posterior (resumen automático, sin modelo)\n";

/// Resumen de respaldo de una pasada. Recompactar sin modelo NO puede tirar el
/// resumen anterior: el digest de un tramo de puros pasos sólo cuenta tool
/// calls, y con eso solo la sesión perdería de qué iba el trabajo. El resumen
/// vigente se conserva y el digest del tramo nuevo entra debajo.
pub fn fallbackSummary(
    alloc: std.mem.Allocator,
    previous: []const u8,
    messages: []const std.json.Value,
) ![]const u8 {
    const digest = try deterministicDigest(alloc, messages);
    const kept = std.mem.trim(u8, previous, " \t\r\n");
    if (kept.len == 0) return digest;
    return std.fmt.allocPrint(alloc, "{s}\n\n{s}{s}", .{ kept, fallback_heading, digest });
}

/// Quita cercas de código y espacios del resumen del modelo. Un resumen que
/// llegó vacío no se acepta: devolver "" obliga al fallback determinista.
pub fn cleanModelSummary(raw: []const u8) []const u8 {
    var text = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, text, "```")) {
        const first_newline = std.mem.indexOfScalar(u8, text, '\n') orelse return text;
        text = text[first_newline + 1 ..];
        if (std.mem.lastIndexOf(u8, text, "```")) |end| text = text[0..end];
        text = std.mem.trim(u8, text, " \t\r\n");
    }
    return text;
}

test "transcripción: conserva usuarios literales y resume herramienta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    var user: std.json.ObjectMap = .empty;
    try user.put(a, "role", .{ .string = "user" });
    try user.put(a, "content", .{ .string = "arregla el bug" });
    try items.append(a, .{ .object = user });

    var tool: std.json.ObjectMap = .empty;
    try tool.put(a, "role", .{ .string = "tool" });
    const big_output = try a.alloc(u8, 700);
    @memset(big_output, 's');
    try tool.put(a, "content", .{ .string = big_output });
    try items.append(a, .{ .object = tool });

    const text = try buildTranscript(a, items.items, .{}, true);
    try std.testing.expect(std.mem.indexOf(u8, text, "U: arregla el bug") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "-> sss") != null);
}

test "transcripción: sin salidas de herramienta mantiene la cronología" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    var tool: std.json.ObjectMap = .empty;
    try tool.put(a, "role", .{ .string = "tool" });
    try tool.put(a, "content", .{ .string = "payload enorme" });
    try items.append(a, .{ .object = tool });

    const text = try buildTranscript(a, items.items, .{}, false);
    try std.testing.expect(std.mem.indexOf(u8, text, payload: {
        break :payload truncated_marker;
    }) != null);
}

test "digest determinista: lista peticiones y cuenta tool calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    var user: std.json.ObjectMap = .empty;
    try user.put(a, "role", .{ .string = "user" });
    try user.put(a, "content", .{ .string = "primera petición" });
    try items.append(a, .{ .object = user });

    // Format error user message should be ignored
    var fe: std.json.ObjectMap = .empty;
    try fe.put(a, "role", .{ .string = "user" });
    try fe.put(a, "content", .{ .string = "Tool call error: missing argument" });
    try items.append(a, .{ .object = fe });

    // Steering user message should be unwrapped
    var steering: std.json.ObjectMap = .empty;
    try steering.put(a, "role", .{ .string = "user" });
    try steering.put(a, "content", .{ .string = "<user_steering>\nApply this live update from the user...\n\nusa zig en vez de c\n</user_steering>" });
    try items.append(a, .{ .object = steering });

    const digest = try deterministicDigest(a, items.items);
    try std.testing.expect(std.mem.indexOf(u8, digest, "primera petición") != null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "Tool call error") == null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "usa zig en vez de c") != null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "tool calls") != null);
}

test "limpieza: quita cercas y rechaza vacío" {
    try std.testing.expectEqualStrings("hola", cleanModelSummary("```markdown\nhola\n```"));
    try std.testing.expectEqualStrings("hola", cleanModelSummary("  hola \n"));
    try std.testing.expectEqualStrings("", cleanModelSummary("   \n "));
}

test "presupuesto de entrada: cae a sin-salidas y luego a la cola" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    var index: usize = 0;
    while (index < 20) : (index += 1) {
        var tool: std.json.ObjectMap = .empty;
        try tool.put(a, "role", .{ .string = "tool" });
        const payload = try a.alloc(u8, 2000);
        @memset(payload, 'z');
        try tool.put(a, "content", .{ .string = payload });
        try items.append(a, .{ .object = tool });
    }
    const bounded = try buildBoundedTranscript(a, items.items, .{ .max_input_tokens = 50 });
    try std.testing.expect(budget.estimateTextTokens(bounded) <= 60);
}
