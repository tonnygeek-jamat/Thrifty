//! CONTRATO unit:tui-interrupt — Esc y steering con el turno en vuelo.
//!
//! Esc (un solo toque, como pi) cancela YA: corta el comando en curso, cierra
//! el turno y deja el historial válido (cada tool_call con su resultado) para
//! seguir conversando. Lo que estaba en la cola vuelve al composer (pi/maka).
//! Enter con el turno en vuelo ENCOLA el mensaje (contrato prompt-queue,
//! registro #59): espera a la vista y sale al cerrar el turno. Un segundo
//! Enter con el composer vacío es «enviar ya», el STEERING de siempre: el
//! mensaje entra al historial en el siguiente boundary de herramientas, antes
//! del próximo request, sin saltarse comandos (pi, maka y fx coinciden),
//! envuelto en <user_steering>.
const std = @import("std");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
const root = @import("miniswe");
const testing = std.testing;

fn toolcallReplyMulti(alloc: std.mem.Allocator, cmds: []const []const u8) !std.json.Value {
    var calls = std.json.Array.init(alloc);
    var actions = std.json.Array.init(alloc);
    for (cmds, 0..) |cmd, index| {
        const id = try std.fmt.allocPrint(alloc, "call_{d}", .{index});
        var function: std.json.ObjectMap = .empty;
        try function.put(alloc, "name", .{ .string = "bash" });
        try function.put(alloc, "arguments", .{ .string = try std.fmt.allocPrint(alloc, "{{\"command\":\"{s}\"}}", .{cmd}) });
        var call: std.json.ObjectMap = .empty;
        try call.put(alloc, "id", .{ .string = id });
        try call.put(alloc, "type", .{ .string = "function" });
        try call.put(alloc, "function", .{ .object = function });
        try calls.append(.{ .object = call });
        var act: std.json.ObjectMap = .empty;
        try act.put(alloc, "command", .{ .string = cmd });
        try act.put(alloc, "tool_call_id", .{ .string = id });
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
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

fn roleOf(v: std.json.Value) []const u8 {
    if (v != .object) return "";
    const r = v.object.get("role") orelse return "";
    return if (r == .string) r.string else "";
}

fn textOf(v: std.json.Value) []const u8 {
    if (v != .object) return "";
    const c = v.object.get("content") orelse return "";
    return if (c == .string) c.string else "";
}

/// Resultado de herramienta: role "tool" (toolcall) o el mensaje de
/// observación del modelo de texto (lleva returncode en extra).
fn isObservation(v: std.json.Value) bool {
    if (std.mem.eql(u8, roleOf(v), "tool")) return true;
    if (v != .object) return false;
    const x = v.object.get("extra") orelse return false;
    return x == .object and x.object.get("returncode") != null;
}

/// Texto visible + exception_info de una observación.
fn observationMentions(alloc: std.mem.Allocator, v: std.json.Value, needle: []const u8) bool {
    if (std.mem.indexOf(u8, textOf(v), needle) != null) return true;
    _ = alloc;
    const x = v.object.get("extra") orelse return false;
    if (x != .object) return false;
    const info = x.object.get("exception_info") orelse return false;
    return info == .string and std.mem.indexOf(u8, info.string, needle) != null;
}

fn nowMs() i64 {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    const ts = std.Io.Clock.awake.now(t.io());
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

/// Hook de sondeo: cuando el comando está corriendo, "teclea" bytes.
const TypeWhileRunning = struct {
    app: *app_mod.ThriftyApp = undefined,
    bytes: []const u8,
    sent: bool = false,
    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (!self.sent and self.app.command_pending.load(.acquire)) {
            self.sent = true;
            self.app.handleTurnInput(self.bytes);
        }
        return false;
    }
};

test "Esc en vuelo mata el comando y deja el historial válido" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var hook = TypeWhileRunning{ .bytes = "\x1b" };
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReplyMulti(alloc, &.{ "sleep 30", "echo nunca" }),
            // El turno cancelado NO pide otro reply: este lo consume el
            // turno siguiente.
            try finalReply(alloc, "sigo con contexto"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{ .timeout = 120 }) },
        .cancel_hook = TypeWhileRunning.poll,
    });
    defer app.deinit();
    hook.app = app;
    app.opts.cancel_ctx = &hook;

    const start = nowMs();
    for ("tarea larga") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const elapsed = nowMs() - start;

    // El sleep 30 se mató: el turno cerró en segundos, no en 30.
    try testing.expect(elapsed < 8_000);
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "■ Cancelled") != null);
    try testing.expect(std.mem.indexOf(u8, t, "sigo con contexto") == null);
    // La fila del comando cortado dice "interrupted", no "exit -1".
    try testing.expect(std.mem.indexOf(u8, t, "· interrupted") != null);
    try testing.expect(std.mem.indexOf(u8, t, "exit -1") == null);

    // Historial: user, assistant(2 tool calls), tool(call_0), tool(call_1).
    const msgs = app.messages.items;
    var tool_results: usize = 0;
    var saw_interrupted = false;
    var saw_not_run = false;
    for (msgs) |m| {
        if (!isObservation(m)) continue;
        tool_results += 1;
        if (observationMentions(alloc, m, "interrupted by the user")) saw_interrupted = true;
        if (observationMentions(alloc, m, "Not run")) saw_not_run = true;
    }
    try testing.expectEqual(@as(usize, 2), tool_results);
    try testing.expect(saw_interrupted);
    try testing.expect(saw_not_run);

    // La conversación sigue: el siguiente turno usa el siguiente reply.
    app.opts.cancel_hook = null;
    for ("y ahora?") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const t2 = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t2, "sigo con contexto") != null);
}

test "Esc desnudo cancela; flechas y paste no" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();
    app.thinking = true;

    // Flechas (CSI y SS3): ni cancelan ni ensucian el composer.
    app.handleTurnInput("\x1b[A\x1b[B\x1bOC");
    try testing.expect(!app.cancel_requested);
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);

    // Paste con salto de línea: texto literal, sin encolar steering.
    app.handleTurnInput("\x1b[200~uno\rdos\x1b[201~");
    try testing.expect(!app.cancel_requested);
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
    try testing.expectEqualStrings("uno\ndos", app.composer.edit_state.input.items);

    // Esc desnudo: cancela con UN toque.
    app.handleTurnInput("\x1b");
    try testing.expect(app.cancel_requested);
}

test "Esc devuelve la cola de steering al composer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();
    app.thinking = true;
    app.handleTurnInput("primero\r");
    app.handleTurnInput("segundo\r");
    app.handleTurnInput("borrador");
    try testing.expectEqual(@as(usize, 2), app.steeringCountForTesting());
    app.handleTurnInput("\x1b");
    try testing.expect(app.cancel_requested);
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
    try testing.expectEqualStrings("primero\n\nsegundo\n\nborrador", app.composer.edit_state.input.items);
}

test "steering: el mensaje entra en el boundary de herramientas y el turno sigue" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var hook = TypeWhileRunning{ .bytes = "usa python mejor\r\r" };
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReplyMulti(alloc, &.{ "sleep 1; echo paso1", "echo paso1b" }),
            try toolcallReplyMulti(alloc, &.{"echo paso2"}),
            try finalReply(alloc, "listo con python"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
        .cancel_hook = TypeWhileRunning.poll,
    });
    defer app.deinit();
    hook.app = app;
    app.opts.cancel_ctx = &hook;

    for ("haz la tarea") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const msgs = app.messages.items;
    // Orden: user, assistant(2 calls), tool, tool, user(steering), assistant, tool, assistant final.
    var steer_index: ?usize = null;
    for (msgs, 0..) |m, i| {
        if (std.mem.eql(u8, roleOf(m), "user") and std.mem.indexOf(u8, textOf(m), "usa python mejor") != null) {
            try testing.expect(steer_index == null); // una sola vez
            steer_index = i;
        }
    }
    const si = steer_index orelse return error.SteeringNoInyectado;
    try testing.expect(std.mem.indexOf(u8, textOf(msgs[si]), "<user_steering>") != null);
    // Ningún comando se saltó: los dos resultados del primer paso van ANTES.
    try testing.expect(isObservation(msgs[si - 1]));
    try testing.expect(isObservation(msgs[si - 2]));
    try testing.expect(std.mem.indexOf(u8, textOf(msgs[si - 2]), "paso1") != null);
    // Y el turno siguió: hubo un request después del steering.
    try testing.expectEqualStrings("assistant", roleOf(msgs[si + 1]));
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "usa python mejor") != null);
    try testing.expect(std.mem.indexOf(u8, t, "listo con python") != null);
    // El usuario ve su mensaje, no el envoltorio.
    try testing.expect(std.mem.indexOf(u8, t, "<user_steering>") == null);
}

const litellm = root.models.litellm;

const RESP_RM =
    \\{"id":"c1","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":null,
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{\"command\": \"echo ruta-vieja\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5}}
;

const RESP_FINAL =
    \\{"id":"c2","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"listo con python"},"finish_reason":"stop"}],
    \\ "usage":{"prompt_tokens":12,"completion_tokens":3}}
;

/// Transporte que en la primera llamada "piensa" think_ms (o hasta que la
/// bandera de abort se levanta) y en las siguientes contesta al instante.
/// Los bodies se copian con page_allocator: corre en el hilo del query.
const ThinkingTransport = struct {
    calls: usize = 0,
    /// El primer request ya está dentro del transporte (en vuelo).
    in_flight: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    think_ms: usize = 20_000,
    bodies: [4][]const u8 = .{ "", "", "", "" },
    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        _ = alloc;
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.calls < self.bodies.len) self.bodies[self.calls] = try std.heap.page_allocator.dupe(u8, req.body);
        self.calls += 1;
        if (self.calls == 1) {
            self.in_flight.store(true, .release);
            var waited: usize = 0;
            while (waited < self.think_ms) : (waited += 10) {
                if (req.cancel) |c| if (c.load(.acquire)) return error.Aborted;
                var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
                std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(10), .awake) catch {};
            }
            return .{ .status = 200, .body = RESP_RM };
        }
        return .{ .status = 200, .body = RESP_FINAL };
    }
    fn deinit(self: *@This()) void {
        for (self.bodies) |b| if (b.len > 0) std.heap.page_allocator.free(b);
    }
};

/// Hook de sondeo: con el request del modelo en vuelo (ya dentro del
/// transporte, no antes), "teclea" bytes.
const TypeWhileThinking = struct {
    app: *app_mod.ThriftyApp = undefined,
    transport: *ThinkingTransport,
    bytes: []const u8,
    sent: bool = false,
    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (!self.sent and self.transport.in_flight.load(.acquire)) {
            self.sent = true;
            self.app.handleTurnInput(self.bytes);
        }
        return false;
    }
};

test "steering mientras el modelo piensa: corta la respuesta y la vuelve a pedir con el mensaje (fx)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tt = ThinkingTransport{};
    defer tt.deinit();
    const m = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
    }, null, .{ .transport = .{ .ctx = &tt, .call = ThinkingTransport.call } });
    var hook = TypeWhileThinking{ .transport = &tt, .bytes = "usa python mejor\r\r" };
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .model = .{ .litellm = m },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
        .cancel_hook = TypeWhileThinking.poll,
    });
    defer app.deinit();
    hook.app = app;
    app.opts.cancel_ctx = &hook;

    const start = nowMs();
    for ("haz la tarea") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const elapsed = nowMs() - start;

    // El primer request "pensaba" 20 s: se cortó en cuanto llegó el steer.
    try testing.expect(elapsed < 5_000);
    try testing.expectEqual(@as(usize, 2), tt.calls);
    // El request cortado no llevaba el steer; el nuevo sí, envuelto.
    try testing.expect(std.mem.indexOf(u8, tt.bodies[0], "usa python mejor") == null);
    try testing.expect(std.mem.indexOf(u8, tt.bodies[1], "usa python mejor") != null);
    try testing.expect(std.mem.indexOf(u8, tt.bodies[1], "user_steering") != null);
    // La respuesta cortada no ejecutó nada ni quedó en el historial.
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "ruta-vieja") == null);
    try testing.expect(std.mem.indexOf(u8, t, "listo con python") != null);
    try testing.expect(std.mem.indexOf(u8, t, "■ Cancelled") == null);
    // El turno no quedó marcado como abortado para lo que sigue.
    try testing.expect(!app.cancel_requested);
    try testing.expect(!app.ib.aborted());
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
}

test "un slash command en la cola no corta al modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // El modelo "piensa" 800 ms: sin corte, el request los cumple enteros.
    var tt = ThinkingTransport{ .think_ms = 800 };
    defer tt.deinit();
    const m = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
    }, null, .{ .transport = .{ .ctx = &tt, .call = ThinkingTransport.call } });
    var hook = TypeWhileThinking{ .transport = &tt, .bytes = "/usage\r" };
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .model = .{ .litellm = m },
        .cancel_hook = TypeWhileThinking.poll,
    });
    defer app.deinit();
    hook.app = app;
    app.opts.cancel_ctx = &hook;

    const start = nowMs();
    for ("haz la tarea") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const elapsed = nowMs() - start;

    // Un solo request y completo: el slash se ejecuta al cerrar el turno,
    // nunca viaja al modelo ni le corta la respuesta.
    try testing.expect(hook.sent);
    try testing.expect(elapsed >= 700);
    try testing.expectEqual(@as(usize, 1), tt.calls);
    try testing.expect(std.mem.indexOf(u8, tt.bodies[0], "/usage") == null);
}
