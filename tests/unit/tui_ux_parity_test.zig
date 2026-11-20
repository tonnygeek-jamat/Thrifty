//! Contratos UX-paridad fx→Thrifty (PLAN_CARCASA post-entrega 6):
//! el BUCLE DEL AGENTE con estatus visible. fx muestra qué hace el agente
//! ("• Thinking", filas "● Ran <cmd>", bloque de salida compacto de fx con
//! gutter "│", hint ctrl+o y "│ exit code N") mientras
//! trabaja hasta la respuesta final. Thrifty ejecuta el mismo bucle con el
//! arnés propio (model.query → actions bash → environment.execute →
//! observación → repetir hasta respuesta final sin tool calls).
//!
//! Gramática visual (evidencia fx): fila de herramienta "● {tool}" (fx
//! runtime.zig:11320 "● {s}"), fila de comando con prefijo "$ " (fx
//! approval_ui.zig:362 "  $ "), salida como command_output atenuada,
//! respuesta final markdown + línea resumen "Ns (↑a ↓b)".

const std = @import("std");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
const root = @import("miniswe");
const session_history = tui.session_history;
const testing = std.testing;
const helpers = @import("test_helpers");

const BellSink = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *BellSink = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(std.testing.allocator, bytes) catch {};
    }
};

/// Texto visible sin SGR (las filas de fx llevan estilo dentro de la frase:
/// "● Ran " + comando en 245, por eso los pins comparan en plano).
fn stripSgr(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) i += 1;
            if (i < text.len) i += 1;
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn toolcallReply(alloc: std.mem.Allocator, cmd: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    try function.put(alloc, "arguments", .{ .string = try std.fmt.allocPrint(alloc, "{{\"command\":\"{s}\"}}", .{cmd}) });
    var call: std.json.ObjectMap = .empty;
    try call.put(alloc, "id", .{ .string = "call_1" });
    try call.put(alloc, "type", .{ .string = "function" });
    try call.put(alloc, "function", .{ .object = function });
    var calls = std.json.Array.init(alloc);
    try calls.append(.{ .object = call });
    var act: std.json.ObjectMap = .empty;
    try act.put(alloc, "command", .{ .string = cmd });
    try act.put(alloc, "tool_call_id", .{ .string = "call_1" });
    var actions = std.json.Array.init(alloc);
    try actions.append(.{ .object = act });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    try extra.put(alloc, "cost", .{ .float = 0.01 });
    try extra.put(alloc, "prompt_tokens", .{ .integer = 100 });
    try extra.put(alloc, "completion_tokens", .{ .integer = 20 });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "tool_calls", .{ .array = calls });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

/// Respuesta con N acciones bash en el MISMO paso (fx las agrupa en un
/// bloque con cabecera y árbol ├/└).
fn toolcallReplyMulti(alloc: std.mem.Allocator, cmds: []const []const u8) !std.json.Value {
    var calls = std.json.Array.init(alloc);
    var actions = std.json.Array.init(alloc);
    for (cmds, 0..) |cmd, index| {
        var function: std.json.ObjectMap = .empty;
        try function.put(alloc, "name", .{ .string = "bash" });
        try function.put(alloc, "arguments", .{ .string = try std.fmt.allocPrint(alloc, "{{\"command\":\"{s}\"}}", .{cmd}) });
        var call: std.json.ObjectMap = .empty;
        try call.put(alloc, "id", .{ .string = try std.fmt.allocPrint(alloc, "call_{d}", .{index}) });
        try call.put(alloc, "type", .{ .string = "function" });
        try call.put(alloc, "function", .{ .object = function });
        try calls.append(.{ .object = call });
        var act: std.json.ObjectMap = .empty;
        try act.put(alloc, "command", .{ .string = cmd });
        try act.put(alloc, "tool_call_id", .{ .string = try std.fmt.allocPrint(alloc, "call_{d}", .{index}) });
        try actions.append(.{ .object = act });
    }
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    try extra.put(alloc, "cost", .{ .float = 0.01 });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "tool_calls", .{ .array = calls });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

fn finalReply(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = text });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "cost", .{ .float = 0.01 });
    try extra.put(alloc, "prompt_tokens", .{ .integer = 50 });
    try extra.put(alloc, "completion_tokens", .{ .integer = 10 });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

/// Respuesta con tool call y contenido intermedio (preámbulo) para /verbose.
fn toolcallReplyWithContent(alloc: std.mem.Allocator, cmd: []const u8, content: []const u8) !std.json.Value {
    var value = try toolcallReply(alloc, cmd);
    try value.object.put(alloc, "content", .{ .string = content });
    return value;
}

test "un turno simple pinta la actividad de herramientas y la respuesta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo hola-desde-bash"),
            try finalReply(alloc, "ya revisé el bus"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    for ("revisa") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const t = try app.transcriptTextForTesting(alloc);
    const plain_t = try stripSgr(alloc, t);
    // fx pinta la actividad: la fila del comando aparece por defecto.
    try testing.expect(std.mem.indexOf(u8, plain_t, "● Ran echo hola-desde-bash") != null);
    // La salida tampoco invade el transcript (vive en el visor ctrl+o).
    try testing.expect(std.mem.indexOf(u8, t, "│ ") == null);
    // Respuesta final markdown + resumen del turno.
    try testing.expect(std.mem.indexOf(u8, t, "ya revisé el bus") != null);
    try testing.expect(std.mem.indexOf(u8, t, " (↑") != null);
    // Dos llamadas al modelo (tool call + final) consumen 2 pasos.
    try testing.expectEqual(@as(usize, 2), app.stepsUsed());
    // La conversación creció con la observación del arnés.
    try testing.expect(app.messages.items.len >= 4);
}

test "step_limit corta el bucle del agente" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo uno"),
            try toolcallReply(alloc, "echo dos"),
            try toolcallReply(alloc, "echo tres"),
        },
        .step_limit = 2,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    for ("task") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expectEqual(@as(usize, 2), app.stepsUsed());
}

test "la fila Thinking muestra elapsed y tokens acumulados del turno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{ try toolcallReply(alloc, "echo uno"), try finalReply(alloc, "listo") },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    for ("tarea") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    // El frame final ya no thinking, pero el label con datos debe haberse
    // generado en algún frame del turno (marcamos frameBytes por turno).
    // Contrato: thinkingLabel() produce la gramática exacta de fx.
    const label = try app.thinkingLabelForTesting(alloc);
    defer alloc.free(label);
    // Gramática fx (activity_status): la fase del turno proyecta el label
    // ("• Thinking"/"• Running" según la última actividad) con elapsed
    // humano y tokens compactos.
    try testing.expect(std.mem.startsWith(u8, label, "• "));
    try testing.expect(std.mem.indexOf(u8, label, " (") != null);
    try testing.expect(std.mem.indexOf(u8, label, "s)") != null);
    try testing.expect(std.mem.indexOf(u8, label, "(↑") != null);
    try testing.expect(std.mem.indexOf(u8, label, " ↓") != null);
}

test "un comando exitoso no pinta el exit code" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{ try toolcallReply(alloc, "echo hola-exit-cero"), try finalReply(alloc, "fin") },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();
    for ("/tools on") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    for ("tarea") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    const plain_t = try stripSgr(alloc, t);
    // Un comando exitoso queda en una fila limpia, sin exit code.
    try testing.expect(std.mem.indexOf(u8, plain_t, "● Ran echo hola-exit-cero") != null);
    try testing.expect(std.mem.indexOf(u8, plain_t, "exit code") == null);
}

test "la entrega por COMPLETE_TASK se renderiza como respuesta final" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT Encontre 3 bugs en el repo"),
            try finalReply(alloc, "esto NO debe aparecer"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    for ("encuentra bugs") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const t = try app.transcriptTextForTesting(alloc);
    // El echo de submit es plumbing del arnés: NO se pinta.
    try testing.expect(std.mem.indexOf(u8, t, "COMPLETE_TASK") == null);
    // La entrega del arnés es la respuesta final renderizada.
    try testing.expect(std.mem.indexOf(u8, t, "Encontre 3 bugs en el repo") != null);
    // El segundo reply del modelo determinista NO debe consumirse: el turno
    // terminó con la entrega (steps_used == 1).
    try testing.expectEqual(@as(usize, 1), app.stepsUsed());
    // El resumen del turno se pinta aunque la submission sea vacía (fx).
    try testing.expect(std.mem.indexOf(u8, t, " (↑") != null);
}

test "Ctrl+C en vuelo cancela el turno con notice de fx" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const Hook = struct {
        fired: bool = false,
        fn poll(ctx: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fired) return false;
            self.fired = true;
            return true;
        }
    };
    var hook = Hook{};
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo lento"),
            try finalReply(alloc, "no debe llegar"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
        .cancel_hook = Hook.poll,
        .cancel_ctx = &hook,
    });
    defer app.deinit();

    for ("tarea larga") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const t = try app.transcriptTextForTesting(alloc);
    // Gramática exacta de fx (lifecycleTerminalLine .cancelled): marker ■ +
    // "Cancelled" + follow-up, en la clase turn_cancellation.
    try testing.expect(std.mem.indexOf(u8, t, "■ Cancelled · What should Thrifty do differently?") != null);
    // El turno se cerró en el primer punto de cancelación (en vuelo o antes
    // del comando): el segundo reply NUNCA se consume y steps queda <= 1.
    try testing.expect(app.stepsUsed() <= 1);
    try testing.expect(std.mem.indexOf(u8, t, "no debe llegar") == null);
}

test "un error de query no mata la TUI: notice y turno cerrado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Una sola respuesta: el segundo turno agota el modelo (NoMoreOutputs).
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{try finalReply(alloc, "primera respuesta")},
    });
    defer app.deinit();

    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    // Segundo turno: el query falla (NoMoreOutputs) — NO debe propagarse.
    for ("otra") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "primera respuesta") != null);
    // Notice visible del error, TUI viva (sin exit) y transcript sane.
    try testing.expect(std.mem.indexOf(u8, t, "API:") != null);
    try testing.expect(!app.exitRequested());
}

test "lo tecleado durante un turno entra al composer y el enter se difiere" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{try finalReply(alloc, "respuesta diferida")},
    });
    defer app.deinit();

    // Turno en vuelo: llegan teclas del usuario (y un enter).
    // fx steering: el enter mueve el mensaje a la cola de steering (con
    // preview en el footer) y libera el composer.
    app.thinking = true;
    app.handleTurnInput("hola en vuelo");
    app.handleTurnInput("\r");
    app.thinking = false;
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());

    // El commit siguiente (event loop) envía la cola en el boundary.
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "hola en vuelo") != null);
    try testing.expect(std.mem.indexOf(u8, t, "respuesta diferida") != null);
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
}

test "step_limit 0 significa SIN LÍMITE (semántica mini-swe-agent)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // 3 replies con tool calls y step_limit = 0: TODOS deben ejecutarse
    // (antes el 0 se malinterpretaba como límite inmediato/por defecto).
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo uno"),
            try toolcallReply(alloc, "echo dos"),
            try toolcallReply(alloc, "echo tres"),
        },
        .step_limit = 0,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();
    for ("/tools on") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    for ("task") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    const plain_t = try stripSgr(alloc, t);
    try testing.expectEqual(@as(usize, 3), app.stepsUsed());
    try testing.expect(std.mem.indexOf(u8, plain_t, "● Ran echo uno") != null);
    try testing.expect(std.mem.indexOf(u8, plain_t, "● Ran echo dos") != null);
    try testing.expect(std.mem.indexOf(u8, plain_t, "● Ran echo tres") != null);
}

test "al cortar por step_limit se pinta el exit (no silencio)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo uno"),
            try toolcallReply(alloc, "echo dos"),
            try toolcallReply(alloc, "echo tres"),
        },
        .step_limit = 2,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    for ("task") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "LimitsExceeded") != null);
    try testing.expectEqual(@as(usize, 2), app.stepsUsed());
}

test "cost_limit del config corta el turno como default.py" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Cada reply declara cost 0.01; límite 0.015: tras el primer reply el
    // costo (0.01) NO excede; original: para cuando cost >= limit.
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo uno"),
            try finalReply(alloc, "nunca"),
        },
        .cost_limit = 0.01,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    for ("task") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    // El primer reply corre (cost 0.01 llega al límite) y el segundo query
    // se corta con el exit del arnés.
    try testing.expect(std.mem.indexOf(u8, t, "LimitsExceeded") != null);
    try testing.expect(std.mem.indexOf(u8, t, "nunca") == null);
    try testing.expectEqual(@as(usize, 1), app.stepsUsed());
}

test "salida larga: una fila por comando y detalle completo en ctrl+o" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "seq 1 40"),
            try finalReply(alloc, "fin"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();
    for ("/tools on") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    for ("tarea") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const t = try app.transcriptTextForTesting(alloc);
    const plain_t = try stripSgr(alloc, t);
    // Fila compacta: el comando, sin cabecera/salida/exit.
    try testing.expect(std.mem.indexOf(u8, plain_t, "● Ran seq 1 40") != null);
    try testing.expect(std.mem.indexOf(u8, t, "│ ") == null);
    try testing.expect(std.mem.indexOf(u8, plain_t, "tool call") == null);

    // ctrl+o: detalle completo en pantalla alterna (fx full transcript).
    try app.ingestByte(0x0f);
    const open_delta = try alloc.dupe(u8, app.lastDeltaBytesForTesting());
    try testing.expect(std.mem.indexOf(u8, open_delta, "\x1b[?1049h") != null);
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "full detail · ctrl+o close") != null);
    // La salida completa (oculta en el transcript) sí vive en el visor.
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "│ 6") != null);

    // ctrl+o otra vez: cierra y restaura el scrollback nativo.
    try app.ingestByte(0x0f);
    const close_delta = try alloc.dupe(u8, app.lastDeltaBytesForTesting());
    try testing.expect(std.mem.indexOf(u8, close_delta, "\x1b[?1049l") != null);
}

test "un paso con dos comandos pinta una fila por comando" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReplyMulti(alloc, &.{ "echo uno", "echo dos" }),
            try finalReply(alloc, "fin"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();
    for ("/tools on") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    for ("tarea") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const t = try app.transcriptTextForTesting(alloc);
    const plain_t = try stripSgr(alloc, t);
    // Una fila por comando, sin cabecera ni salidas.
    try testing.expect(std.mem.indexOf(u8, plain_t, "● Ran echo uno") != null);
    try testing.expect(std.mem.indexOf(u8, plain_t, "● Ran echo dos") != null);
    try testing.expect(std.mem.indexOf(u8, plain_t, "tool call") == null);
    try testing.expect(std.mem.indexOf(u8, t, "│ ") == null);
}

test "un comando con exit != 0 muestra el exit en su fila" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "exit 3"),
            try finalReply(alloc, "fin"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();
    for ("/tools on") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    for ("tarea") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const t = try app.transcriptTextForTesting(alloc);
    const plain_t = try stripSgr(alloc, t);
    // El fallo sí es relevante: se anota el exit en la misma fila.
    try testing.expect(std.mem.indexOf(u8, plain_t, "● Ran exit 3") != null);
    try testing.expect(std.mem.indexOf(u8, plain_t, " · exit 3") != null);
}

test "/verbose muestra el razonamiento intermedio en dim" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReplyWithContent(alloc, "echo uno", "voy a revisar el bus"),
            try finalReply(alloc, "listo"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    // Sin /verbose el preámbulo no se pinta.
    for ("tarea") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const off_t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, off_t, "voy a revisar el bus") == null);

    // Con /verbose on sí (en dim).
    var app2 = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReplyWithContent(alloc, "echo uno", "voy a revisar el bus"),
            try finalReply(alloc, "listo"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app2.deinit();
    for ("/verbose on") |b| try app2.ingestByte(b);
    try app2.ingestByte('\r');
    for ("tarea") |b| try app2.ingestByte(b);
    try app2.ingestByte('\r');
    const on_t = try app2.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, on_t, "voy a revisar el bus") != null);
    try testing.expect(std.mem.indexOf(u8, on_t, "\x1b[2m") != null);
}

test "/resume lista y carga una sesión guardada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    // Sesión 1: un turno que se guarda al cerrar.
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"hola-resume"},
        .sessions_dir = dir,
    });
    defer app.deinit();
    for ("primera") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    // Sesión 2: /resume pinta el menú y enter carga la sesión.
    var app2 = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"x"},
        .rows = 24,
        .cols = 96,
        .sessions_dir = dir,
    });
    defer app2.deinit();
    for ("/resume") |b| try app2.ingestByte(b);
    try app2.ingestByte('\r');

    var frame = try app2.renderFooter();
    defer frame.deinit(alloc);
    var saw_sessions = false;
    for (frame.rows.items) |row| {
        if (std.mem.indexOf(u8, row.text.items, "Sessions 1") != null) saw_sessions = true;
    }
    try testing.expect(saw_sessions);

    try app2.ingestByte('\r');
    const t = try app2.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "sesión") != null);
    try testing.expect(app2.messages.items.len >= 2);
}

test "el menú slash aparece al escribir / y Tab completa el comando" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .rows = 24,
        .cols = 80,
    });
    defer app.deinit();

    for ("/he") |b| try app.ingestByte(b);
    // El footer reserva la banda del picker y pinta el comando filtrado.
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    var saw_help = false;
    for (frame.rows.items) |row| {
        if (std.mem.indexOf(u8, row.text.items, "/help") != null) saw_help = true;
    }
    try testing.expect(saw_help);

    // Tab completa el comando seleccionado (fx slash completion).
    try app.ingestByte('\t');
    try testing.expectEqualStrings("/help", app.composerTextForTesting());

    // Enter USA el comando (fx "enter use"): se pinta la tarjeta de /help.
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "/exit") != null);
}

test "esc cierra el menú slash (timeout del ESC desnudo)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .rows = 24,
        .cols = 80,
    });
    defer app.deinit();

    for ("/he") |b| try app.ingestByte(b);
    try app.ingestByte(0x1b);
    // El decodificador aguarda el timeout para distinguir un ESC desnudo de
    // una secuencia CSI/SS3; el tick del frame lo resuelve.
    const start = app_mod.ThriftyApp.nowMillisForTesting();
    while (app_mod.ThriftyApp.nowMillisForTesting() - start < 40) {}
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);

    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    var saw_help = false;
    for (frame.rows.items) |row| {
        if (std.mem.indexOf(u8, row.text.items, "/help") != null) saw_help = true;
    }
    try testing.expect(!saw_help);
}

test "un comando slash no cableado no se envía al modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .rows = 24,
        .cols = 80,
    });
    defer app.deinit();

    for ("/shell") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "todavía no está cableado") != null);
    // No consume un paso del modelo: el slash no es una pregunta.
    try testing.expectEqual(@as(usize, 0), app.stepsUsed());
}

const FakeModelFactory = struct {
    calls: usize = 0,
    last_effort: []const u8 = "",

    fn make(ctx: *anyopaque, alloc: std.mem.Allocator, name: []const u8, effort: []const u8) anyerror!root.Model {
        _ = name;
        const self: *FakeModelFactory = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last_effort = effort;
        const det = try root.models.test_models.DeterministicModel.init(alloc, .{ .outputs = &.{} });
        return det.interface();
    }
};

test "/model cambia el modelo real de la sesión" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var factory = FakeModelFactory{};
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .model_name = "zai/glm-5.3-flash",
        .model_label = "zai/glm-5.3-flash",
        .model_factory = .{ .ctx = &factory, .make = FakeModelFactory.make },
    });
    defer app.deinit();

    for ("/model zai/glm-5.3") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    try testing.expectEqual(@as(usize, 1), factory.calls);
    try testing.expectEqualStrings("zai/glm-5.3", app.renderContext().model);
}

test "/effort fija el reasoning effort y reconstruye el modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var factory = FakeModelFactory{};
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .model_name = "zai/glm-5.3",
        .model_label = "zai/glm-5.3",
        .model_factory = .{ .ctx = &factory, .make = FakeModelFactory.make },
    });
    defer app.deinit();

    for ("/effort high") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    try testing.expectEqual(@as(usize, 1), factory.calls);
    try testing.expectEqualStrings("high", factory.last_effort);
    try testing.expectEqualStrings("high", app.renderContext().effort.label());
}

test "el menú /model se pinta con el catálogo del arnés" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var factory = FakeModelFactory{};
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .rows = 24,
        .cols = 96,
        .model_name = "zai/glm-5.3-flash",
        .model_label = "zai/glm-5.3-flash",
        .model_factory = .{ .ctx = &factory, .make = FakeModelFactory.make },
    });
    defer app.deinit();

    for ("/model") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    var saw_model = false;
    for (frame.rows.items) |row| {
        if (std.mem.indexOf(u8, row.text.items, "glm-5.3") != null) saw_model = true;
    }
    try testing.expect(saw_model);
}

test "el picker @ filtra archivos del workspace y Tab inserta la ruta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .rows = 24,
        .cols = 96,
    });
    defer app.deinit();

    // El índice se construye con un walk del cwd (raíz del repo en tests).
    for ("abre @build") |b| try app.ingestByte(b);
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    var saw_build = false;
    for (frame.rows.items) |row| {
        if (std.mem.indexOf(u8, row.text.items, "build.zig") != null) saw_build = true;
    }
    try testing.expect(saw_build);

    // Tab inserta el token @ con la ruta elegida.
    try app.ingestByte('\t');
    try testing.expect(std.mem.indexOf(u8, app.composerTextForTesting(), "@build.zig") != null);
}

test "/tools muestra la actividad por defecto y la oculta con off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo uno"),
            try finalReply(alloc, "fin"),
            try toolcallReply(alloc, "echo dos"),
            try finalReply(alloc, "fin2"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    // Turno 1: por defecto la actividad de herramientas SÍ se pinta (fx).
    for ("tarea") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const t0 = try app.transcriptTextForTesting(alloc);
    const plain_t0 = try stripSgr(alloc, t0);
    try testing.expect(std.mem.indexOf(u8, plain_t0, "● Ran echo uno") != null);

    // /tools off + turno 2: la fila del comando ya no aparece.
    for ("/tools off") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    for ("otra") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const t1 = try app.transcriptTextForTesting(alloc);
    const plain_t1 = try stripSgr(alloc, t1);
    try testing.expect(std.mem.indexOf(u8, plain_t1, "● Ran echo dos") == null);
    try testing.expect(std.mem.indexOf(u8, plain_t1, "tools off") != null);
}

test "el mojibake doblemente codificado se repara al mostrar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"Â¡Hola! Ya verifiquÃ© el entorno."},
    });
    defer app.deinit();

    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "¡Hola! Ya verifiqué el entorno.") != null);
    try testing.expect(std.mem.indexOf(u8, t, "Â¡") == null);
}

/// Simula al proveedor zai/bigmodel: cada byte del UTF-8 original se lee como
/// Latin-1 y se vuelve a codificar, produciendo el mojibake que ve el usuario.
fn doubleEncodeForTesting(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |byte| {
        var buffer: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(@intCast(byte), &buffer);
        try out.appendSlice(alloc, buffer[0..len]);
    }
    return out.toOwnedSlice(alloc);
}

test "el mojibake se repara aunque el mensaje traiga caracteres fuera de Latin-1" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Caso real de la TUI: el hangul (아이유) convive con acentos doblemente
    // codificados; un solo carácter fuera de Latin-1 abortaba la reparación
    // completa y el mensaje entero quedaba en mojibake.
    const esperado = "IU (아이유) — “Good Day” – más 🎶 ¿Quién? artístico, ñandú.";
    const roto = try doubleEncodeForTesting(alloc, esperado);
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{roto} });
    defer app.deinit();

    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, esperado) != null);
    try testing.expect(std.mem.indexOf(u8, t, "Ã") == null);
    try testing.expect(std.mem.indexOf(u8, t, "â€") == null);
}

test "una imagen adjunta viaja al modelo como content-part base64" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // PNG mínimo (magic + cuerpo): basta para detectar el media type.
    const image_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/image.png", .{tmp.sub_path[0..]});
    try helpers.writeFile(alloc, image_path, "\x89PNG\r\n\x1a\n" ++ "cuerpo-de-prueba");

    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"veo un PNG"} });
    defer app.deinit();

    // `/image <ruta>` adjunta y deja el placeholder en el composer.
    const cmd = try std.fmt.allocPrint(alloc, "/image {s}", .{image_path});
    for (cmd) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expect(std.mem.indexOf(u8, app.composerTextForTesting(), "[Image #1]") != null);

    // Siguiente turno: el placeholder viaja en el texto y la imagen se manda
    // como content-part (data URL base64), no como texto plano.
    for ("¿qué ves?") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const content = try app.lastUserContentJsonForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, content, "\"image_url\"") != null);
    try testing.expect(std.mem.indexOf(u8, content, "data:image/png;base64,") != null);
    try testing.expect(std.mem.indexOf(u8, content, "\"type\": \"text\"") != null);
}

test "/image acepta rutas con espacios escapados" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/mi imagen.png", .{tmp.sub_path[0..]});
    try helpers.writeFile(alloc, image_path, "\x89PNG\r\n\x1a\n");

    var app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();
    var escaped: std.ArrayList(u8) = .empty;
    try escaped.appendSlice(alloc, "/image ");
    for (image_path) |byte| {
        if (byte == ' ') try escaped.appendSlice(alloc, "\\ ") else try escaped.append(alloc, byte);
    }
    for (escaped.items) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expect(std.mem.indexOf(u8, app.composerTextForTesting(), "[Image #1]") != null);
}

test "sin imágenes el mensaje de usuario sigue siendo texto plano" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"hola"} });
    defer app.deinit();

    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const content = try app.lastUserContentJsonForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, content, "image_url") == null);
    try testing.expect(std.mem.indexOf(u8, content, "\"hola\"") != null);
}

test "las imágenes de turnos viejos no se reenvían al modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/image.png", .{tmp.sub_path[0..]});
    try helpers.writeFile(alloc, image_path, "\x89PNG\r\n\x1a\n" ++ "cuerpo");

    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{ "uno", "dos" } });
    defer app.deinit();

    const cmd = try std.fmt.allocPrint(alloc, "/image {s}", .{image_path});
    for (cmd) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    for ("primera") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    // Turno 1: la imagen es la del mensaje vigente, así que viaja entera.
    const first = try app.queryMessagesJsonForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, first, "data:image/png;base64,") != null);

    // Turno 2: el base64 del turno anterior deja de arrastrarse.
    for ("segunda") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const second = try app.queryMessagesJsonForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, second, "data:image/png;base64,") == null);
    try testing.expect(std.mem.indexOf(u8, second, "[imagen omitida del contexto]") != null);
}

test "un modelo sin visión no recibe la imagen y avisa una sola vez" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/image.png", .{tmp.sub_path[0..]});
    try helpers.writeFile(alloc, image_path, "\x89PNG\r\n\x1a\n" ++ "cuerpo");

    // grok-composer-2.5-fast está declarado sin visión en el catálogo.
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"modelo-texto"},
        .model_name = "grok-composer-2.5-fast",
    });
    defer app.deinit();

    const attach = try std.fmt.allocPrint(alloc, "/image {s}", .{image_path});
    for (attach) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    for ("mira esto [Image #1]") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const content = try app.lastUserContentJsonForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, content, "image_url") == null);
    try testing.expect(std.mem.indexOf(u8, content, "data:image/png;base64,") == null);
    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "Este modelo no admite imágenes") != null);
    try testing.expect(std.mem.indexOf(u8, transcript, "la imagen no se enviará") != null);
}

test "errores de /theme y /image son comandos, no prompts al modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"NO-DEBE-IR-AL-MODELO"} });
    defer app.deinit();

    for ("/theme neón") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    for ("/image") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "/theme light|dark") != null);
    try testing.expect(std.mem.indexOf(u8, transcript, "usa /image <ruta>") != null);
    try testing.expect(std.mem.indexOf(u8, transcript, "NO-DEBE-IR-AL-MODELO") == null);
}

test "mensajes de error de /paste sin tocar el portapapeles" {
    const clipboard = tui.clipboard_image;
    try testing.expectEqualStrings(
        "portapapeles no soportado en esta plataforma: usa /image <ruta>",
        clipboard.clipboardErrorNotice(error.ClipboardUnavailable),
    );
    try testing.expectEqualStrings(
        "no hay una imagen en el portapapeles: cópiala o usa /image <ruta>",
        clipboard.clipboardErrorNotice(error.NoImageInClipboard),
    );
    try testing.expectEqualStrings(
        "formato no soportado (png, jpeg, gif, webp)",
        clipboard.clipboardErrorNotice(error.UnsupportedImage),
    );
    try testing.expectEqualStrings(
        tui.image_attachments.image_preparation_failed_notice,
        clipboard.clipboardErrorNotice(error.Unexpected),
    );
}

test "el menú slash no adivina prefijos ambiguos y deja espacio para args" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"NO"} });
    defer app.deinit();

    for ("/ren") |b| try app.ingestByte(b);
    try app.ingestByte('\t');
    try testing.expectEqualStrings("/rename ", app.composerTextForTesting());

    try app.ingestByte('\r');
    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "NO") == null);

    for ("/a") |b| try app.ingestByte(b);
    try app.ingestByte('\t');
    try testing.expectEqualStrings("/a", app.composerTextForTesting());
    try app.ingestByte('\r');
    const denied = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, denied, "todavía no está cableado") != null);
}

test "un prompt de solo espacios no consume un reply ni llama al modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"NO-DEBE-IR-AL-MODELO"} });
    defer app.deinit();

    for ("   \t\r\n   ") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "NO-DEBE-IR-AL-MODELO") == null);
    try testing.expectEqual(@as(usize, 0), app.stepsUsed());
}

test "barra invertida + Enter inserta salto de línea sin enviar el turno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"NO"} });
    defer app.deinit();

    for ("línea uno\\") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expectEqualStrings("línea uno\n", app.composerTextForTesting());

    for ("línea dos") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const sent = try app.lastUserContentJsonForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, sent, "línea uno\\nlínea dos") != null);
    try testing.expectEqual(@as(usize, 1), app.stepsUsed());
}

test "detección de comandos tolera espacios, tabs y mayúsculas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"NO"} });
    defer app.deinit();

    for (" /NEW \t") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "NO") == null);
    // Es un comando real, no el aviso de slash desconocido.
    try testing.expect(std.mem.indexOf(u8, transcript, "todavía no está cableado") == null);
    try testing.expectEqual(@as(usize, 0), app.stepsUsed());
}

test "un turno largo termina con BEL de notificación" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var sink = BellSink{};
    defer sink.bytes.deinit(testing.allocator);
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .frame_sink = .{ .ctx = &sink, .write = BellSink.write },
    });
    defer app.deinit();

    app.turn_started_s = root.fsutil.nowF64() - 11;
    app.endTurnStreamForTesting();
    try app.paintFrameForTesting();
    try testing.expect(std.mem.indexOfScalar(u8, sink.bytes.items, '\x07') != null);

    const before = sink.bytes.items.len;
    try app.paintFrameForTesting();
    try testing.expect(std.mem.indexOfScalar(u8, sink.bytes.items[@min(before, sink.bytes.items.len)..], '\x07') == null);
}

test "un comando que solo menciona COMPLETE_TASK no se oculta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "printf 'revisión de COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'; true"),
            try finalReply(alloc, "fin"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    for ("revisa") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT") != null);
    try testing.expect(std.mem.indexOf(u8, transcript, "fin") != null);
}

test "una respuesta sin tool calls se cierra como respuesta, sin reintento" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const actions_toolcall = root.models.actions_toolcall;

    // Productor real del arnés: sin tool calls => FormatError. El flag dice
    // que NO hubo ninguna tool call (frente a una tool call malformada).
    const parsed = try actions_toolcall.parseToolcallActions(alloc, &.{}, "template", null);
    const fe = switch (parsed) {
        .format_error => |value| value,
        .actions => return error.TestExpectedFormatError,
    };
    const fe_extra_src = fe.object.get("extra").?.object;
    try testing.expectEqual(false, fe_extra_src.get("has_tool_calls").?.bool);

    // litellm añade raw_content con el texto que el modelo SÍ produjo: eso es
    // la respuesta final, y el turno debe cerrar sin otra llamada.
    var good_extra: std.json.ObjectMap = .empty;
    var good_it = fe_extra_src.iterator();
    while (good_it.next()) |entry| try good_extra.put(alloc, entry.key_ptr.*, entry.value_ptr.*);
    try good_extra.put(alloc, "finish_reason", .{ .string = "stop" });
    try good_extra.put(alloc, "raw_content", .{ .string = "¡Hola! ¿En qué te ayudo?" });
    var good_msg: std.json.ObjectMap = .empty;
    try good_msg.put(alloc, "role", .{ .string = "user" });
    try good_msg.put(alloc, "content", fe.object.get("content").?);
    try good_msg.put(alloc, "extra", .{ .object = good_extra });
    const answer = app_mod.ThriftyApp.conversationalAnswerForTesting(.{ .object = good_msg });
    try testing.expect(answer != null);
    try testing.expectEqualStrings("¡Hola! ¿En qué te ayudo?", answer.?);

    // Un gateway incompleto no puede convertir texto truncado en final.
    for ([_]?[]const u8{ null, "length", "tool_calls" }) |finish_reason| {
        var extra: std.json.ObjectMap = .empty;
        var it = fe_extra_src.iterator();
        while (it.next()) |entry| try extra.put(alloc, entry.key_ptr.*, entry.value_ptr.*);
        if (finish_reason) |reason| try extra.put(alloc, "finish_reason", .{ .string = reason });
        try extra.put(alloc, "raw_content", .{ .string = "texto peligroso" });
        var msg: std.json.ObjectMap = .empty;
        try msg.put(alloc, "role", .{ .string = "user" });
        try msg.put(alloc, "content", fe.object.get("content").?);
        try msg.put(alloc, "extra", .{ .object = extra });
        try testing.expect(app_mod.ThriftyApp.conversationalAnswerForTesting(.{ .object = msg }) == null);
    }

    // Tool call malformada (bash sin "command"): has_tool_calls = true, así que
    // NO se acepta como respuesta y sigue el camino de reintento del arnés.
    const malformed_calls = try helpers.parseJson(
        alloc,
        "[{\"id\":\"1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]",
    );
    const parsed_bad = try actions_toolcall.parseToolcallActions(
        alloc,
        malformed_calls.array.items,
        "template",
        null,
    );
    const bad = switch (parsed_bad) {
        .format_error => |value| value,
        .actions => return error.TestExpectedFormatError,
    };
    const bad_extra_src = bad.object.get("extra").?.object;
    try testing.expectEqual(true, bad_extra_src.get("has_tool_calls").?.bool);
    var bad_extra: std.json.ObjectMap = .empty;
    var bad_it = bad_extra_src.iterator();
    while (bad_it.next()) |entry| try bad_extra.put(alloc, entry.key_ptr.*, entry.value_ptr.*);
    try bad_extra.put(alloc, "raw_content", .{ .string = "intenté ejecutar algo" });
    var bad_msg: std.json.ObjectMap = .empty;
    try bad_msg.put(alloc, "role", .{ .string = "user" });
    try bad_msg.put(alloc, "content", bad.object.get("content").?);
    try bad_msg.put(alloc, "extra", .{ .object = bad_extra });
    try testing.expect(app_mod.ThriftyApp.conversationalAnswerForTesting(.{ .object = bad_msg }) == null);
}

/// Pulsa ↓ (secuencia de flecha) en la app. La secuencia queda pendiente en el
/// decoder hasta que se compromete un frame, que es quien la resuelve.
fn pressDownForTesting(app: *app_mod.ThriftyApp) !void {
    for ("\x1b[B") |byte| try app.ingestByte(byte);
    var should_exit = false;
    const callbacks = app.callbacks(&should_exit);
    try callbacks.commit_frame(callbacks.ctx);
}

test "/model encadena al menú de effort del modelo elegido" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var factory = FakeModelFactory{};
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .model_name = "claude-fable-5",
        .model_label = "claude-fable-5",
        .model_factory = .{ .ctx = &factory, .make = FakeModelFactory.make },
    });
    defer app.deinit();

    // Abre el catálogo.
    for ("/model") |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');
    try testing.expect(app.modelPickerForTesting().open);
    try testing.expect(!app.modelPickerForTesting().effort_stage);

    // Enter elige el modelo y encadena el menú de niveles: auto + los 5 del
    // catálogo portado (low, medium, high, xhigh, max).
    try app.ingestByte('\r');
    const picker = app.modelPickerForTesting();
    try testing.expect(picker.open);
    try testing.expect(picker.effort_stage);
    try testing.expectEqual(@as(usize, 6), picker.item_count);
    try testing.expectEqualStrings("auto", app.modelPickerSelectionForTesting());

    // Baja hasta "max" y aplica.
    for (0..5) |_| try pressDownForTesting(app);
    try testing.expectEqualStrings("max", app.modelPickerSelectionForTesting());
    try app.ingestByte('\r');

    try testing.expect(!app.modelPickerForTesting().open);
    try testing.expectEqualStrings("max", app.renderContext().effort.label());
    try testing.expectEqualStrings("max", factory.last_effort);
}

test "/effort sin argumento abre el menú de niveles del modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var factory = FakeModelFactory{};
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .model_name = "claude-sonnet-5-5-high",
        .model_label = "claude-sonnet-5-5-high",
        .model_factory = .{ .ctx = &factory, .make = FakeModelFactory.make },
    });
    defer app.deinit();

    for ("/effort") |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');

    const picker = app.modelPickerForTesting();
    try testing.expect(picker.open);
    try testing.expect(picker.effort_stage);
    // Antigravity Sonnet 5.5 declara cinco niveles: auto + 5.
    try testing.expectEqual(@as(usize, 6), picker.item_count);
}

test "la respuesta del assistant va indentada, envuelta y con los párrafos separados" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const answer =
        "Primer párrafo de la respuesta, escrito en una sola tirada y con el suficiente texto como para necesitar más de una fila en la anchura del layout.\n" ++
        "\n" ++
        "Segundo párrafo, separado del primero por una línea en blanco del modelo.\n";
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{answer} });
    defer app.deinit();

    for ("hola") |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');

    const raw = try app.transcriptTextForTesting(alloc);
    const plain = try stripSgr(alloc, raw);

    // Gutter de 2 columnas en cada párrafo (fx: assistant_wrap.gutterWidth).
    try testing.expect(std.mem.indexOf(u8, plain, "  Primer párrafo") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "  Segundo párrafo") != null);
    // La línea en blanco del modelo sobrevive: los párrafos no se pegan.
    try testing.expect(std.mem.indexOf(u8, plain, "\n\n  Segundo párrafo") != null);

    // Nada del bloque de respuesta excede la anchura real del layout y toda
    // fila de continuación arranca con la sangría (nunca a columna cero).
    var lines = std.mem.splitScalar(u8, plain, '\n');
    var inside = false;
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "Primer párrafo") != null) inside = true;
        if (inside and line.len > 0) {
            // Bytes != columnas: se mide en caracteres (todo aquí es ancho 1).
            const columns = try std.unicode.utf8CountCodepoints(line);
            try testing.expect(std.mem.startsWith(u8, line, "  "));
            try testing.expect(columns <= app.shell.layout.cols);
        }
        if (std.mem.indexOf(u8, line, "Segundo párrafo") != null) inside = false;
    }
}

test "la fila de actividad dice qué comando corre, en qué fase y sin parpadeo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"r"} });
    defer app.deinit();

    app.stream = .{
        .active = true,
        .turn_started_ms = app_mod.ThriftyApp.nowMillisForTesting(),
        .phase = .running,
    };
    app.setActivityForTesting("npm test");

    const label = try app.thinkingLabelForTesting(alloc);
    try testing.expect(std.mem.startsWith(u8, label, "• Running · bash: npm test"));
    // Con una herramienta en vuelo el marcador no parpadea: es señal de vida.
    try testing.expect(app.thinkingMarkerVisible(app_mod.ThriftyApp.nowMillisForTesting()));

    // Al volver a esperar al modelo la fase (y la limpieza) se reflejan.
    app.stream.phase = .thinking;
    const thinking = try app.thinkingLabelForTesting(alloc);
    try testing.expect(std.mem.startsWith(u8, thinking, "• Thinking"));

    app.setActivityForTesting("");
    const bare = try app.thinkingLabelForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, bare, "Running") == null);
}

test "una llamada Grepy se pinta como Grepy, no como el comando traducido" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // El parser deja el comando real en "command" y la etiqueta en "grepy".
    var reply = try toolcallReply(alloc, "echo grepy-traducido");
    const acts = reply.object.get("extra").?.object.get("actions").?.array.items;
    try acts[0].object.put(alloc, "grepy", .{ .string = "concept 'toast popup'" });
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{ reply, try finalReply(alloc, "listo") },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    for ("busca") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const plain_t = try stripSgr(alloc, try app.transcriptTextForTesting(alloc));
    try testing.expect(std.mem.indexOf(u8, plain_t, "● Grepy concept 'toast popup'") != null);
    try testing.expect(std.mem.indexOf(u8, plain_t, "Ran echo grepy-traducido") == null);
}

// Sesión real (gcloud-tunnel-manager_app, glm-5.3-flash): commit + dmg y
// el modelo cerró con "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT" sin
// texto. El turno terminó en silencio: el usuario no supo que el push no
// se hizo. Una entrega vacía no puede cerrar el turno.

fn toolMessageContaining(app: *app_mod.ThriftyApp, needle: []const u8) bool {
    for (app.messages.items) |msg| {
        if (msg != .object) continue;
        const c = msg.object.get("content") orelse continue;
        if (c == .string and std.mem.indexOf(u8, c.string, needle) != null) return true;
    }
    return false;
}

test "entrega vacía: se pide el resumen al modelo y se muestra" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"),
            try finalReply(alloc, "Commit e2bd814 hecho; push NO: no hay remoto."),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    for ("commit y dmg") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const plain_t = try stripSgr(alloc, try app.transcriptTextForTesting(alloc));
    // El modelo recibió la instrucción (como respuesta del echo)...
    try testing.expect(toolMessageContaining(app, "final answer is empty"));
    // ...y su resumen es la respuesta final visible.
    try testing.expect(std.mem.indexOf(u8, plain_t, "push NO: no hay remoto") != null);
    try testing.expectEqual(@as(usize, 2), app.stepsUsed());
}

test "entrega vacía dos veces: el turno cierra con aviso, nunca en silencio" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"),
            try toolcallReply(alloc, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"),
            try finalReply(alloc, "esto NO debe consumirse"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    for ("tarea") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const plain_t = try stripSgr(alloc, try app.transcriptTextForTesting(alloc));
    try testing.expect(std.mem.indexOf(u8, plain_t, "sin respuesta final") != null);
    try testing.expect(std.mem.indexOf(u8, plain_t, "esto NO debe consumirse") == null);
    try testing.expectEqual(@as(usize, 2), app.stepsUsed());
}

test "preferencias e historial del composer se restauran con la sesión" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/sessions", .{tmp.sub_path[0..]});

    var saved_id: []const u8 = "";
    {
        const app = try app_mod.ThriftyApp.init(alloc, .{ .sessions_dir = sessions });
        defer app.deinit();
        for ("hola") |b| try app.ingestByte(b);
        try app.ingestByte('\r');
        for ("/verbose on") |b| try app.ingestByte(b);
        try app.ingestByte('\r');
        for ("/tools off") |b| try app.ingestByte(b);
        try app.ingestByte('\r');
        for ("/theme light") |b| try app.ingestByte(b);
        try app.ingestByte('\r');
        saved_id = try alloc.dupe(u8, app.savedSessionId().?);
    }

    const app = try app_mod.ThriftyApp.init(alloc, .{ .sessions_dir = sessions });
    defer app.deinit();
    try testing.expect(app.verboseForTesting());
    try testing.expect(!app.showToolsForTesting());
    try testing.expect(tui.render.is_light);
    _ = try app.resumeSession(saved_id, true);
    try testing.expect(app.composer.composer_history.count() >= 4);
    const first = app.composer.composer_history.entryText(0).?;
    try testing.expectEqualStrings("hola", first);
    tui.render.initTheme(false, null);
}

test "el guardado de sesión corre en worker de fondo y el drain aterriza la sesión" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/sessions", .{tmp.sub_path[0..]});

    var id: []const u8 = "";
    {
        const app = try app_mod.ThriftyApp.init(alloc, .{
            .sessions_dir = sessions,
            .system_prompt = "sistema",
            .replies = &.{"respuesta"},
        });
        defer app.deinit();
        for ("hola") |b| try app.ingestByte(b);
        try app.ingestByte('\r');
        // El submit mandó el guardado al worker: la creación cuenta como
        // guardada (el id va a existir en el commit) y NADA bloqueó la UI.
        id = try alloc.dupe(u8, app.savedSessionId().?);
        try testing.expectEqual(@as(usize, session_history.id_len), id.len);
        // La salida drena: la sesión queda completa y cargable.
        const exit = app.persistOnExit();
        try testing.expect(!exit.incomplete);
        try testing.expectEqualStrings(id, exit.id.?);
    }

    var store = try session_history.Store.open(alloc, sessions);
    defer store.close(alloc);
    var loaded = (try store.load(alloc, id)).?;
    defer loaded.deinit(alloc);
    // system + user + respuesta del turno determinista.
    try testing.expect(loaded.bodies.len >= 3);
    try testing.expectEqual(@as(u32, 1), loaded.meta.user_turns);
    // El turno del usuario viajó completo, con su nota de entorno si la trae.
    try testing.expect(std.mem.indexOf(u8, loaded.bodies[1], "hola") != null);
}

test "las imágenes guardadas se reconstruyen para el replay visual" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const content = try helpers.parseJson(
        alloc,
        "[{\"type\":\"text\",\"text\":\"mira\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,iVBORw0KGgo=\"}}]",
    );
    const restored = try app_mod.ThriftyApp.restoredImagesFromContentForTesting(alloc, content);
    try testing.expectEqual(@as(usize, 1), restored.len);
    try testing.expectEqualStrings("image/png", restored[0].media_type);
    try testing.expect(restored[0].inline_data != null);
    try testing.expectEqualStrings("\x89PNG\r\n\x1a\n", restored[0].inline_data.?);
}

test "el texto del modelo no puede emitir secuencias de terminal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const safe = try app_mod.ThriftyApp.sanitizeAssistantTerminalTextForTesting(
        alloc,
        "a\x1b]52;c;ssh\x1b\\b\x1b[2Jc",
    );
    try testing.expectEqualStrings("a\\x1b]52;c;ssh\\x1b\\b\\x1b[2Jc", safe);
}

test "styleDetailOutput colorea diffs y errores sin romper el prefijo del gutter" {
    const thrifty = tui.thrifty_theme;
    defer tui.render.applyTheme(tui.theme.palette.fx_dark, null);
    tui.render.applyTheme(thrifty.builtin(false), null);

    const raw_diff = try std.fmt.allocPrint(
        testing.allocator,
        "{s}│ 5 -old{s}\n{s}│ 6 +new{s}\n{s}│ 7   same{s}\n{s}│   ⋯{s}\n",
        .{
            tui.render.dim_style, tui.render.reset_style,
            tui.render.dim_style, tui.render.reset_style,
            tui.render.dim_style, tui.render.reset_style,
            tui.render.dim_style, tui.render.reset_style,
        },
    );
    defer testing.allocator.free(raw_diff);

    const styled_diff = try app_mod.ThriftyApp.styleDetailOutput(testing.allocator, "Update", raw_diff);
    defer testing.allocator.free(styled_diff);
    try testing.expect(std.mem.indexOf(u8, styled_diff, "│ 6") != null);
    try testing.expect(std.mem.indexOf(u8, styled_diff, tui.render.diff_removed_style) != null);
    try testing.expect(std.mem.indexOf(u8, styled_diff, tui.render.diff_added_style) != null);
    try testing.expect(std.mem.indexOf(u8, styled_diff, tui.render.tag_style) != null);

    const raw_cmd = try std.fmt.allocPrint(
        testing.allocator,
        "{s}│ error: boom{s}\n{s}│ ok{s}\n",
        .{
            tui.render.dim_style, tui.render.reset_style,
            tui.render.dim_style, tui.render.reset_style,
        },
    );
    defer testing.allocator.free(raw_cmd);

    const styled_cmd = try app_mod.ThriftyApp.styleDetailOutput(testing.allocator, "Ran", raw_cmd);
    defer testing.allocator.free(styled_cmd);
    try testing.expect(std.mem.indexOf(u8, styled_cmd, tui.render.red_style) != null);
    try testing.expect(std.mem.indexOf(u8, styled_cmd, "│ ok") != null);
}

test "formatCompactCommandRow colorea el bullet segun resultado manteniendo texto plano" {
    const thrifty = tui.thrifty_theme;
    defer tui.render.applyTheme(tui.theme.palette.fx_dark, null);
    tui.render.applyTheme(thrifty.builtin(false), null);

    const ok_row = try app_mod.ThriftyApp.formatCompactCommandRow(testing.allocator, "Ran ls", false, 0, false);
    defer testing.allocator.free(ok_row);
    try testing.expect(std.mem.startsWith(u8, ok_row, tui.render.green_style));
    const ok_plain = try stripSgr(testing.allocator, ok_row);
    defer testing.allocator.free(ok_plain);
    try testing.expectEqualStrings("● Ran ls\n", ok_plain);

    const fail_row = try app_mod.ThriftyApp.formatCompactCommandRow(testing.allocator, "Ran false", false, 2, false);
    defer testing.allocator.free(fail_row);
    try testing.expect(std.mem.startsWith(u8, fail_row, tui.render.red_style));
    const fail_plain = try stripSgr(testing.allocator, fail_row);
    defer testing.allocator.free(fail_plain);
    try testing.expectEqualStrings("● Ran false · exit 2\n", fail_plain);

    const grepy_empty_row = try app_mod.ThriftyApp.formatCompactCommandRow(testing.allocator, "Grepy pat", false, 1, true);
    defer testing.allocator.free(grepy_empty_row);
    try testing.expect(std.mem.startsWith(u8, grepy_empty_row, tui.render.green_style));
    const grepy_plain = try stripSgr(testing.allocator, grepy_empty_row);
    defer testing.allocator.free(grepy_plain);
    try testing.expectEqualStrings("● Grepy pat\n", grepy_plain);

    const int_row = try app_mod.ThriftyApp.formatCompactCommandRow(testing.allocator, "Ran sleep", true, -1, false);
    defer testing.allocator.free(int_row);
    try testing.expect(std.mem.startsWith(u8, int_row, tui.render.warning_style));
    const int_plain = try stripSgr(testing.allocator, int_row);
    defer testing.allocator.free(int_plain);
    try testing.expectEqualStrings("● Ran sleep · interrupted\n", int_plain);
}

test "isGrepyEmptyOutput: rc=1 vacío o solo notas Grepy/concept es neutro; error real sigue rojo" {
    try testing.expect(app_mod.ThriftyApp.isGrepyEmptyOutput(1, "  \n"));
    try testing.expect(app_mod.ThriftyApp.isGrepyEmptyOutput(1, "[Grepy: the query is not a valid regex ...; searched it as literal text (fixed: true).]\n"));
    try testing.expect(app_mod.ThriftyApp.isGrepyEmptyOutput(1, "[Grepy: concept (by meaning) suggests, best first:]\nsrc/a.ts:1-4\n"));
    try testing.expect(!app_mod.ThriftyApp.isGrepyEmptyOutput(1, "symbol not found"));
    try testing.expect(!app_mod.ThriftyApp.isGrepyEmptyOutput(2, "[Grepy: note]\n"));
    try testing.expect(!app_mod.ThriftyApp.isGrepyEmptyOutput(0, ""));
}

test "formatLiveCommandTelemetry distingue streaming, trabajo silencioso con CPU e inactividad total" {
    var b: [256]u8 = undefined;
    var child_buf: [64]u8 = @splat(0);
    @memcpy(child_buf[0.."gcloud.py logging".len], "gcloud.py logging");

    // < 1s: sin ruido visual
    const under_1s = app_mod.ThriftyApp.formatLiveCommandTelemetry(&b, .{
        .active = true,
        .started_ms = 10_000,
        .last_output_ms = 10_000,
        .last_cpu_ms = 10_000,
    }, 10_500, 120);
    try testing.expect(under_1s == null);

    // Recibiendo salida reciente
    const streaming = app_mod.ThriftyApp.formatLiveCommandTelemetry(&b, .{
        .active = true,
        .started_ms = 10_000,
        .last_output_ms = 21_500,
        .last_cpu_ms = 21_500,
        .output_bytes = 2048,
        .cpu_ns = 300_000_000,
        .child_name_len = "gcloud.py logging".len,
        .child_name_buf = child_buf,
    }, 22_000, 120).?;
    try testing.expectEqual(app_mod.ThriftyApp.LiveTelemetryTone.normal, streaming.tone);
    try testing.expect(std.mem.indexOf(u8, streaming.text, "cmd 12s") != null);
    try testing.expect(std.mem.indexOf(u8, streaming.text, "hijo: gcloud.py logging") != null);
    try testing.expect(std.mem.indexOf(u8, streaming.text, "recibiendo salida") != null);
    try testing.expect(std.mem.indexOf(u8, streaming.text, "2 KB") != null);

    // Silencioso en stdout pero la CPU avanzó recientemente -> trabajando sin imprimir
    const working_silent = app_mod.ThriftyApp.formatLiveCommandTelemetry(&b, .{
        .active = true,
        .started_ms = 10_000,
        .last_output_ms = 12_000,
        .last_cpu_ms = 485_000,
        .output_bytes = 293,
        .cpu_ns = 1_100_000_000,
        .child_name_len = "gcloud.py logging".len,
        .child_name_buf = child_buf,
    }, 488_000, 140).?;
    try testing.expectEqual(app_mod.ThriftyApp.LiveTelemetryTone.working_silent, working_silent.tone);
    try testing.expect(std.mem.indexOf(u8, working_silent.text, "trabajando") != null);
    try testing.expect(std.mem.indexOf(u8, working_silent.text, "CPU 1.1s") != null);
    try testing.expect(std.mem.indexOf(u8, working_silent.text, "sin salida 7m56s") != null);

    // Sin salida ni movimiento de CPU >= 15s -> advertencia clara de bloqueo/espera I/O
    @memcpy(child_buf[0.."mysql".len], "mysql");
    const stalled = app_mod.ThriftyApp.formatLiveCommandTelemetry(&b, .{
        .active = true,
        .started_ms = 10_000,
        .last_output_ms = 10_000,
        .last_cpu_ms = 10_000,
        .output_bytes = 0,
        .cpu_ns = 0,
        .child_name_len = "mysql".len,
        .child_name_buf = child_buf,
    }, 100_000, 140).?;
    try testing.expectEqual(app_mod.ThriftyApp.LiveTelemetryTone.stalled, stalled.tone);
    try testing.expect(std.mem.indexOf(u8, stalled.text, "hijo: mysql") != null);
    try testing.expect(std.mem.indexOf(u8, stalled.text, "sin salida ni CPU hace 1m30s") != null);
}

test "ctrl+o durante un comando en vuelo abre vista [LIVE] y Esc la cierra sin abortar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"r"} });
    defer app.deinit();
    try app.paintFrameForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/live.out", .{tmp.sub_path[0..]});
    try helpers.writeFile(alloc, log_path, "linea-1\nlinea-2\n");

    const now_ms = app_mod.ThriftyApp.nowMillisForTesting();
    var path_buf: [96]u8 = @splat(0);
    @memcpy(path_buf[0..log_path.len], log_path);
    var child_buf: [64]u8 = @splat(0);
    @memcpy(child_buf[0.."gcloud.py".len], "gcloud.py");

    app.stream = .{
        .active = true,
        .turn_started_ms = now_ms - 5_000,
        .phase = .running,
    };
    app.setActivityForTesting("gcloud logging read");
    app.command_pending.store(true, .release);
    app.live_command_text = "gcloud logging read --freshness=30d";
    app.live_command_progress.setForTesting(.{
        .active = true,
        .pid = 4242,
        .started_ms = now_ms - 5_000,
        .last_output_ms = now_ms - 4_000,
        .last_cpu_ms = now_ms - 1_000,
        .output_bytes = 16,
        .cpu_ns = 400_000_000,
        .out_path_len = log_path.len,
        .out_path_buf = path_buf,
        .child_name_len = "gcloud.py".len,
        .child_name_buf = child_buf,
    });
    defer {
        app.command_pending.store(false, .release);
        app.live_command_progress.reset();
        app.live_command_text = "";
    }

    // Mientras corre, las filas bajo Running muestran la telemetría viva.
    try app.paintFrameForTesting();
    const running_plain = try stripSgr(alloc, app.frameBytes());
    try testing.expect(std.mem.indexOf(u8, running_plain, "hijo: gcloud.py") != null);
    try testing.expect(std.mem.indexOf(u8, running_plain, "linea-2") != null);

    // ctrl+o durante ejecución abre la pantalla alterna con comando completo + salida viva.
    app.handleTurnInput("\x0f");
    try testing.expect(app.detail.open);
    const live_plain = try stripSgr(alloc, app.frameBytes());
    try testing.expect(std.mem.indexOf(u8, live_plain, "[LIVE") != null);
    try testing.expect(std.mem.indexOf(u8, live_plain, "$ gcloud logging read --freshness=30d") != null);
    try testing.expect(std.mem.indexOf(u8, live_plain, "linea-1") != null);

    // Primer Esc cierra el visor sin cancelar el comando en vuelo.
    app.handleTurnInput("\x1b");
    try testing.expect(!app.detail.open);
    try testing.expect(!app.cancel_requested);
    try testing.expect(std.mem.indexOf(u8, app.lastDeltaBytesForTesting(), "\x1b[?1049l") != null);

    // Segundo Esc (ya sin visor abierto) sí solicita cancelar el comando.
    app.handleTurnInput("\x1b");
    try testing.expect(app.cancel_requested);
}
