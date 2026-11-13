//! CONTRATO unit:tui-multitask — el paso de herramientas con varias llamadas.
//!
//! Lo que fija este contrato:
//! - Cada tool_call recibe exactamente UN resultado y en su posición, corra
//!   sola o en un grupo paralelo, termine bien, falle, se cancele o entregue.
//! - Una entrega vacía pide el resumen una sola vez y nada de lo que el
//!   modelo puso después del submit se ejecuta (con multitask o sin él).
//! - Lo que un grupo paralelo deja en el historial vive en la memoria del
//!   historial, nunca en la arena del hilo que lo corrió.
const std = @import("std");
const miniswe = @import("miniswe");
const app_mod = miniswe.tui.app;
const test_models = miniswe.models.test_models;
const testing = std.testing;

fn toolcallReplyMulti(alloc: std.mem.Allocator, cmds: []const []const u8) !std.json.Value {
    var calls = std.json.Array.init(alloc);
    var actions = std.json.Array.init(alloc);
    for (cmds, 0..) |cmd, index| {
        const id = try std.fmt.allocPrint(alloc, "call_{d}", .{index});
        var args: std.json.ObjectMap = .empty;
        try args.put(alloc, "command", .{ .string = cmd });
        var function: std.json.ObjectMap = .empty;
        try function.put(alloc, "name", .{ .string = "bash" });
        try function.put(alloc, "arguments", .{ .string = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = args }, .{}) });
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

/// App con modelo toolcall determinista (las observaciones son mensajes
/// `tool` con su tool_call_id) y bash local de verdad.
fn appWith(alloc: std.mem.Allocator, replies: []const std.json.Value, opts: app_mod.Options) !*app_mod.ThriftyApp {
    const model = try test_models.DeterministicToolcallModel.init(alloc, .{ .outputs = replies });
    var o = opts;
    o.model = model.interface();
    if (o.env == null) o.env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .timeout = 60 }) };
    return app_mod.ThriftyApp.init(alloc, o);
}

fn send(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn strField(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const f = v.object.get(key) orelse return "";
    return if (f == .string) f.string else "";
}

/// Resultados de herramienta (role "tool") con ese tool_call_id.
fn toolResultsFor(app: *app_mod.ThriftyApp, id: []const u8) usize {
    var n: usize = 0;
    for (app.messages.items) |msg| {
        if (!std.mem.eql(u8, strField(msg, "role"), "tool")) continue;
        if (std.mem.eql(u8, strField(msg, "tool_call_id"), id)) n += 1;
    }
    return n;
}

/// Contenido del (único) resultado de ese tool_call_id.
fn toolResultText(app: *app_mod.ThriftyApp, id: []const u8) []const u8 {
    for (app.messages.items) |msg| {
        if (!std.mem.eql(u8, strField(msg, "role"), "tool")) continue;
        if (std.mem.eql(u8, strField(msg, "tool_call_id"), id)) return strField(msg, "content");
    }
    return "";
}

fn tmpPath(alloc: std.mem.Allocator, tmp: *testing.TmpDir) ![]u8 {
    return std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
}

fn exists(path: []const u8) bool {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    std.Io.Dir.cwd().access(threaded.io(), path, .{}) catch return false;
    return true;
}

fn writeFile(path: []const u8, text: []const u8) !void {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    try std.Io.Dir.cwd().writeFile(threaded.io(), .{ .sub_path = path, .data = text });
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn expectMissing(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("\n--- sobra: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedContains;
    }
}

// ---------------------------------------------------------------------------
// Entrega vacía (regresión de 3551cbd): el reintento vuelve al modelo YA.
// ---------------------------------------------------------------------------

fn emptySubmitThenCommand(multitask: bool) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const marker = try std.fmt.allocPrint(alloc, "{s}/after_submit", .{try tmpPath(alloc, &tmp)});

    const app = try appWith(alloc, &.{
        try toolcallReplyMulti(alloc, &.{
            "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT",
            try std.fmt.allocPrint(alloc, "touch {s}", .{marker}),
        }),
        try finalReply(alloc, "Hecho: el commit quedó, el push no."),
    }, .{ .multitask = multitask });
    defer app.deinit();

    try send(app, "cierra la tarea");

    // Lo que venía después del submit no corrió...
    try testing.expect(!exists(marker));
    // ...y cada tool_call tiene UN resultado (antes: dos, uno contradictorio).
    try testing.expectEqual(@as(usize, 1), toolResultsFor(app, "call_0"));
    try testing.expectEqual(@as(usize, 1), toolResultsFor(app, "call_1"));
    try expectContains(toolResultText(app, "call_0"), "final answer is empty");
    try expectContains(toolResultText(app, "call_1"), "not executed");
    // El reintento llegó al modelo y su resumen es la respuesta final.
    const t = try app.transcriptTextForTesting(alloc);
    try expectContains(t, "el push no");
    try testing.expectEqual(@as(usize, 2), app.stepsUsed());
}

test "entrega vacía seguida de otro comando: un resultado por llamada y nada corre tras el submit (multitask)" {
    try emptySubmitThenCommand(true);
}

test "entrega vacía seguida de otro comando: un resultado por llamada y nada corre tras el submit (secuencial)" {
    try emptySubmitThenCommand(false);
}

test "entrega vacía sola: el echo recibe un único resultado con el pedido de resumen" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try appWith(alloc, &.{
        try toolcallReplyMulti(alloc, &.{"echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"}),
        try finalReply(alloc, "Resumen para el usuario."),
    }, .{});
    defer app.deinit();

    try send(app, "termina");

    try testing.expectEqual(@as(usize, 1), toolResultsFor(app, "call_0"));
    try expectContains(toolResultText(app, "call_0"), "final answer is empty");
    try expectContains(try app.transcriptTextForTesting(alloc), "Resumen para el usuario.");
}

// ---------------------------------------------------------------------------
// Grupo paralelo: un resultado por llamada, en su posición, con memoria propia.
// ---------------------------------------------------------------------------

/// Último mensaje assistant del historial (la respuesta del turno).
fn lastAssistantContent(app: *app_mod.ThriftyApp) []const u8 {
    var i = app.messages.items.len;
    while (i > 0) {
        i -= 1;
        const msg = app.messages.items[i];
        if (std.mem.eql(u8, strField(msg, "role"), "assistant")) return strField(msg, "content");
    }
    return "";
}

/// Un argumento de 2 MiB supera ARG_MAX: el spawn de ESE comando falla
/// (SpawnFailed) y los demás del grupo corren normal. `echo` lo deja en el
/// grupo de lectura.
fn hugeEcho(alloc: std.mem.Allocator) ![]const u8 {
    const filler = try alloc.alloc(u8, 2 * 1024 * 1024);
    @memset(filler, 'x');
    return std.fmt.allocPrint(alloc, "echo {s}", .{filler});
}

test "grupo paralelo: cada lectura vuelve a su tool_call, en orden" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(alloc, &tmp);
    const names = [_][]const u8{ "a", "b", "c" };
    var cmds: [3][]const u8 = undefined;
    for (names, 0..) |n, i| {
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}.txt", .{ dir, n });
        try writeFile(path, try std.fmt.allocPrint(alloc, "CONTENIDO-{s}\n", .{n}));
        cmds[i] = try std.fmt.allocPrint(alloc, "cat {s}", .{path});
    }
    const app = try appWith(alloc, &.{ try toolcallReplyMulti(alloc, &cmds), try finalReply(alloc, "leídos") }, .{});
    defer app.deinit();

    try send(app, "lee los tres");

    for (names, 0..) |n, i| {
        const id = try std.fmt.allocPrint(alloc, "call_{d}", .{i});
        try testing.expectEqual(@as(usize, 1), toolResultsFor(app, id));
        try expectContains(toolResultText(app, id), try std.fmt.allocPrint(alloc, "CONTENIDO-{s}", .{n}));
    }
    try expectContains(try app.transcriptTextForTesting(alloc), "leídos");
}

test "entrega dentro de un grupo paralelo: la respuesta vive en el historial y los hermanos dicen lo que hicieron" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(alloc, &tmp);
    const sub = try std.fmt.allocPrint(alloc, "{s}/sub.txt", .{dir});
    const other = try std.fmt.allocPrint(alloc, "{s}/other.txt", .{dir});
    try writeFile(sub, "COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\nRespuesta final desde el grupo paralelo\n");
    try writeFile(other, "OTRO-CONTENIDO\n");
    const app = try appWith(alloc, &.{
        try toolcallReplyMulti(alloc, &.{
            try std.fmt.allocPrint(alloc, "cat {s}", .{sub}),
            try std.fmt.allocPrint(alloc, "cat {s}", .{other}),
        }),
        try finalReply(alloc, "esto NO debe consumirse"),
    }, .{});
    defer app.deinit();

    try send(app, "entrega");

    // Con MallocScribble la arena liberada del hilo queda en 'U': la
    // respuesta tiene que estar copiada en la memoria del historial.
    try expectContains(lastAssistantContent(app), "Respuesta final desde el grupo paralelo");
    try expectContains(try app.transcriptTextForTesting(alloc), "Respuesta final desde el grupo paralelo");
    // El hermano SÍ corrió: su resultado es el real, no "not executed".
    try testing.expectEqual(@as(usize, 1), toolResultsFor(app, "call_0"));
    try testing.expectEqual(@as(usize, 1), toolResultsFor(app, "call_1"));
    try expectContains(toolResultText(app, "call_1"), "OTRO-CONTENIDO");
    try expectMissing(try app.transcriptTextForTesting(alloc), "esto NO debe consumirse");
}

test "un comando que falla en el grupo no borra lo que sus hermanos sí leyeron" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(alloc, &tmp);
    const a = try std.fmt.allocPrint(alloc, "{s}/a.txt", .{dir});
    const b = try std.fmt.allocPrint(alloc, "{s}/b.txt", .{dir});
    try writeFile(a, "A-CONTENIDO\n");
    try writeFile(b, "B-CONTENIDO\n");
    const app = try appWith(alloc, &.{
        try toolcallReplyMulti(alloc, &.{
            try std.fmt.allocPrint(alloc, "cat {s}", .{a}),
            try hugeEcho(alloc),
            try std.fmt.allocPrint(alloc, "cat {s}", .{b}),
        }),
        try finalReply(alloc, "esto NO debe consumirse"),
    }, .{});
    defer app.deinit();

    try send(app, "lee");

    for ([_][]const u8{ "call_0", "call_1", "call_2" }) |id| {
        try testing.expectEqual(@as(usize, 1), toolResultsFor(app, id));
    }
    try expectContains(toolResultText(app, "call_0"), "A-CONTENIDO");
    try expectContains(toolResultText(app, "call_1"), "SpawnFailed");
    // Antes: el error del 2º pisaba la lectura real del 3º.
    try expectContains(toolResultText(app, "call_2"), "B-CONTENIDO");
    // Un error de ejecución sigue cerrando el turno con aviso (como en serie).
    try expectContains(try app.transcriptTextForTesting(alloc), "SpawnFailed");
    try expectMissing(try app.transcriptTextForTesting(alloc), "esto NO debe consumirse");
}

/// Esc 300 ms después de que arranca el grupo: lo rápido ya se leyó y el
/// grupo sigue esperando el FIFO (que nadie escribe).
const EscWhileGroupRuns = struct {
    app: *app_mod.ThriftyApp = undefined,
    running_since_ms: ?i64 = null,
    fired: bool = false,
    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.fired or !self.app.command_pending.load(.acquire)) return false;
        const now = nowMs();
        const since = self.running_since_ms orelse blk: {
            self.running_since_ms = now;
            break :blk now;
        };
        if (now - since < 300) return false;
        self.fired = true;
        return true;
    }
};

fn nowMs() i64 {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    const ts = std.Io.Clock.awake.now(t.io());
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

test "Esc con un hueco en el grupo: ninguna salida cae en el tool_call de otro" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(alloc, &tmp);
    const b = try std.fmt.allocPrint(alloc, "{s}/b.txt", .{dir});
    const fifo = try std.fmt.allocPrint(alloc, "{s}/never.fifo", .{dir});
    try writeFile(b, "B-CONTENIDO\n");
    const env = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .timeout = 60 });
    _ = try env.execute(alloc, try commandValue(alloc, try std.fmt.allocPrint(alloc, "mkfifo {s}", .{fifo})), "", null, &miniswe.exceptions.InterruptBuffer{});
    var hook = EscWhileGroupRuns{};
    const app = try appWith(alloc, &.{
        try toolcallReplyMulti(alloc, &.{
            try hugeEcho(alloc),
            try std.fmt.allocPrint(alloc, "cat {s}", .{b}),
            try std.fmt.allocPrint(alloc, "cat {s}", .{fifo}),
        }),
        try finalReply(alloc, "sigo con contexto"),
    }, .{ .env = .{ .local = env }, .cancel_hook = EscWhileGroupRuns.poll, .cancel_ctx = &hook });
    defer app.deinit();
    hook.app = app;

    try send(app, "lee");

    for ([_][]const u8{ "call_0", "call_1", "call_2" }) |id| {
        try testing.expectEqual(@as(usize, 1), toolResultsFor(app, id));
    }
    // Antes: la lectura de b.txt quedaba en call_0 (el que falló).
    try expectMissing(toolResultText(app, "call_0"), "B-CONTENIDO");
    try expectContains(toolResultText(app, "call_0"), "SpawnFailed");
    try expectContains(toolResultText(app, "call_1"), "B-CONTENIDO");
    try expectMissing(toolResultText(app, "call_2"), "B-CONTENIDO");
    try expectContains(try app.transcriptTextForTesting(alloc), "■ Cancelled");
}

fn commandValue(alloc: std.mem.Allocator, cmd: []const u8) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", .{ .string = cmd });
    return .{ .object = o };
}

// ---------------------------------------------------------------------------
// El ejecutor del grupo (parallel_execution.Group), sin la TUI.
// ---------------------------------------------------------------------------

const pe = miniswe.tui.parallel_execution;

fn localEnv(alloc: std.mem.Allocator) !miniswe.environments.Environment {
    return .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .timeout = 30 }) };
}

fn runGroup(group: *pe.Group) void {
    while (true) {
        group.pump();
        if (group.done()) break;
        group.wait(50);
    }
    group.join();
}

fn completedOutput(attempt: pe.Attempt) []const u8 {
    return switch (attempt) {
        .completed => |c| strField(c.out, "output"),
        else => "",
    };
}

test "Group: resultados por índice y copiados a la memoria del dueño" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var attempts: [3]pe.Attempt = undefined;
    {
        var group = try pe.Group.init(alloc, try localEnv(alloc), "", &.{ "sleep 0.2; echo uno", "echo dos", "echo tres" }, 8);
        defer group.deinit(alloc);
        runGroup(&group);
        for (&attempts, 0..) |*a, i| a.* = try group.attempt(alloc, i);
    }
    // Ya liberadas las arenas de los hilos, las salidas siguen enteras.
    try expectContains(completedOutput(attempts[0]), "uno");
    try expectContains(completedOutput(attempts[1]), "dos");
    try expectContains(completedOutput(attempts[2]), "tres");
}

test "Group: un spawn que falla con hermanos en vuelo se reintenta; sin nadie en vuelo, falla ese slot" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        var group = try pe.Group.init(alloc, try localEnv(alloc), "", &.{ "sleep 0.2; echo uno", "echo dos" }, 8);
        defer group.deinit(alloc);
        group.failed_spawns_for_testing = .{ .first = 1, .count = 1 };
        runGroup(&group);
        try expectContains(completedOutput(try group.attempt(alloc, 0)), "uno");
        try expectContains(completedOutput(try group.attempt(alloc, 1)), "dos");
    }
    {
        var group = try pe.Group.init(alloc, try localEnv(alloc), "", &.{ "echo uno", "echo dos" }, 8);
        defer group.deinit(alloc);
        group.failed_spawns_for_testing = .{ .first = 0, .count = 99 };
        runGroup(&group);
        for (0..2) |i| {
            const attempt = try group.attempt(alloc, i);
            try testing.expect(attempt == .failed);
        }
    }
}

test "Group: abortar antes de arrancar deja los slots como no corridos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var group = try pe.Group.init(alloc, try localEnv(alloc), "", &.{ "echo uno", "echo dos" }, 8);
    defer group.deinit(alloc);
    group.abort();
    runGroup(&group);
    for (0..2) |i| try testing.expect((try group.attempt(alloc, i)) == .cancelled);
}

/// Texto visible sin SGR (las filas llevan color dentro de la frase).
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

fn countOf(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, at, needle)) |i| {
        n += 1;
        at = i + needle.len;
    }
    return n;
}

test "/resume de una entrega hecha en un grupo: la respuesta aparece una vez y las filas no se repiten" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(alloc, &tmp);
    const sessions = try std.fmt.allocPrint(alloc, "{s}/sessions", .{dir});
    const sub = try std.fmt.allocPrint(alloc, "{s}/sub.txt", .{dir});
    const other = try std.fmt.allocPrint(alloc, "{s}/other.txt", .{dir});
    try writeFile(sub, "COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\nRespuesta restaurable\n");
    try writeFile(other, "OTRO\n");

    var id: []const u8 = "";
    {
        const app = try appWith(alloc, &.{
            try toolcallReplyMulti(alloc, &.{
                try std.fmt.allocPrint(alloc, "cat {s}", .{sub}),
                try std.fmt.allocPrint(alloc, "cat {s}", .{other}),
            }),
        }, .{ .sessions_dir = sessions });
        defer app.deinit();
        try send(app, "entrega");
        id = try alloc.dupe(u8, app.savedSessionId().?);
        _ = app.persistOnExit();
    }

    const app = try app_mod.ThriftyApp.init(alloc, .{ .sessions_dir = sessions });
    defer app.deinit();
    _ = try app.resumeSession(id, true);
    const t = try stripSgr(alloc, try app.transcriptTextForTesting(alloc));
    try testing.expectEqual(@as(usize, 1), countOf(t, "Respuesta restaurable"));
    try testing.expectEqual(@as(usize, 1), countOf(t, try std.fmt.allocPrint(alloc, "cat {s}", .{other})));
}

// ---------------------------------------------------------------------------
// El request: `parallel_tool_calls` como fx (solo donde el proveedor lo pide)
// y el interruptor de multitask llega de verdad al cable.
// ---------------------------------------------------------------------------

const litellm = miniswe.models.litellm;
const providers = miniswe.models.providers;

const RESP_JSON =
    \\{"id":"chatcmpl-1","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":null,
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{\"command\": \"echo hi\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5}}
;

const CaptureTransport = struct {
    bodies: std.ArrayList([]const u8) = .empty,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        const self: *CaptureTransport = @ptrCast(@alignCast(ctx));
        try self.bodies.append(alloc, try alloc.dupe(u8, req.body));
        return .{ .status = 200, .body = RESP_JSON };
    }

    fn runtime(self: *CaptureTransport) litellm.Runtime {
        return .{ .transport = .{ .ctx = self, .call = call }, .sleep_fn = noopSleep };
    }
};

fn noopSleep(_: ?*anyopaque, _: f64) void {}

fn envWith(alloc: std.mem.Allocator, key: []const u8) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(alloc);
    try env.put(key, "clave-de-prueba");
    return env;
}

fn userMsgs(alloc: std.mem.Allocator) ![]const std.json.Value {
    const msgs = try alloc.alloc(std.json.Value, 1);
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "user" });
    try m.put(alloc, "content", .{ .string = "hola" });
    msgs[0] = .{ .object = m };
    return msgs;
}

/// `parallel_tool_calls` del body capturado: null si no viaja.
fn parallelParam(alloc: std.mem.Allocator, body: []const u8) !?bool {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{});
    const v = parsed.object.get("parallel_tool_calls") orelse return null;
    return v.bool;
}

fn litellmBody(alloc: std.mem.Allocator, model_name: []const u8, key: []const u8, kwargs: std.json.Value, multitask: bool) ![]const u8 {
    var capture = CaptureTransport{};
    var env = try envWith(alloc, key);
    const m = try litellm.LitellmModel.init(alloc, .{
        .model_name = model_name,
        .cost_tracking = "ignore_errors",
        .model_kwargs = kwargs,
        .multitask = multitask,
    }, &env, capture.runtime());
    var ib = miniswe.exceptions.InterruptBuffer{};
    _ = try m.query(alloc, try userMsgs(alloc), &ib);
    return capture.bodies.items[0];
}

fn emptyObject() std.json.Value {
    return .{ .object = std.json.ObjectMap.empty };
}

test "request: con multitask, GLM y los demás no reciben parallel_tool_calls (como fx)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqual(@as(?bool, null), try parallelParam(alloc, try litellmBody(alloc, "zai/glm-5.3-flash", "GLM_API_KEY", emptyObject(), true)));
    try testing.expectEqual(@as(?bool, null), try parallelParam(alloc, try litellmBody(alloc, "openai/gpt-test", "OPENAI_API_KEY", emptyObject(), true)));
    try testing.expectEqual(@as(?bool, null), try parallelParam(alloc, try litellmBody(alloc, "gemini/gemini-3.8-flash", "GEMINI_API_KEY", emptyObject(), true)));
}

test "request: xai/ lo pide en true solo con multitask (el interruptor llega al cable)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqual(@as(?bool, true), try parallelParam(alloc, try litellmBody(alloc, "xai/grok-4.6", "XAI_API_KEY", emptyObject(), true)));
    try testing.expectEqual(@as(?bool, null), try parallelParam(alloc, try litellmBody(alloc, "xai/grok-4.6", "XAI_API_KEY", emptyObject(), false)));
}

test "request: model_kwargs.parallel_tool_calls siempre manda" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var off: std.json.ObjectMap = .empty;
    try off.put(alloc, "parallel_tool_calls", .{ .bool = false });
    var on: std.json.ObjectMap = .empty;
    try on.put(alloc, "parallel_tool_calls", .{ .bool = true });
    try testing.expectEqual(@as(?bool, false), try parallelParam(alloc, try litellmBody(alloc, "xai/grok-4.6", "XAI_API_KEY", .{ .object = off }, true)));
    try testing.expectEqual(@as(?bool, true), try parallelParam(alloc, try litellmBody(alloc, "zai/glm-5.3-flash", "GLM_API_KEY", .{ .object = on }, false)));
}

test "request: getModel sin opciones (los CLIs batch) no pide paralelo ni para xai" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var capture = CaptureTransport{};
    var env = try envWith(alloc, "XAI_API_KEY");
    var cfg_obj: std.json.ObjectMap = .empty;
    try cfg_obj.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
    const cfg: std.json.Value = .{ .object = cfg_obj };
    const model = try miniswe.models.getModel(alloc, "xai/grok-4.6", &cfg, &env, .{});
    model.litellm.runtime = capture.runtime();
    var ib = miniswe.exceptions.InterruptBuffer{};
    _ = try model.query(alloc, try userMsgs(alloc), &ib);
    try testing.expectEqual(@as(?bool, null), try parallelParam(alloc, capture.bodies.items[0]));
}

test "request: OpenRouter con un modelo de xAI lo pide solo con multitask" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]bool{ true, false }) |multitask| {
        var capture = CaptureTransport{};
        var env = try envWith(alloc, "OPENROUTER_API_KEY");
        const m = try providers.ProviderModel.init(alloc, .{
            .spec_name = "openrouter",
            .model_name = "x-ai/grok-4.6",
            .cost_tracking = "ignore_errors",
            .multitask = multitask,
        }, &env, capture.runtime());
        var ib = miniswe.exceptions.InterruptBuffer{};
        _ = m.query(alloc, try userMsgs(alloc), &ib) catch {};
        try testing.expect(capture.bodies.items.len > 0);
        const expected: ?bool = if (multitask) true else null;
        try testing.expectEqual(expected, try parallelParam(alloc, capture.bodies.items[0]));
    }
}

test "THRIFTY_MULTITASK: on/off en sus formas comunes; lo que no se entiende no apaga nada" {
    for ([_][]const u8{ "1", "true", "on", "yes", "ON", " True " }) |v| {
        try testing.expectEqual(@as(?bool, true), pe.parseSwitch(v));
    }
    for ([_][]const u8{ "0", "false", "off", "no", "OFF" }) |v| {
        try testing.expectEqual(@as(?bool, false), pe.parseSwitch(v));
    }
    for ([_][]const u8{ "", "enabled", "2", "si" }) |v| {
        try testing.expectEqual(@as(?bool, null), pe.parseSwitch(v));
    }
}

// ---------------------------------------------------------------------------
// Admisión al grupo: el mismo criterio que el camino de un comando. Nada de
// lo que pide aprobación, escribe, ejecuta otro programa o se queda colgado
// entra en un grupo paralelo.
// ---------------------------------------------------------------------------

/// Lo que la auditoría encontró colándose al grupo, y sus primos.
const never_in_group = [_][]const u8{
    // Lo que el guard destructivo marca, escrito con comillas o escapes.
    "find . -name '*.tmp' '-delete'",
    "find . -name x -del\\ete",
    "find . -name x \"-delete\"",
    "find . -name '*.tmp' -delete",
    "find . -execdir rm {} +",
    // Opciones que ejecutan otro programa o escriben.
    "rg --pre ./x.sh pat",
    "rg --pre=cat pat .",
    "rg --hostname-bin=./x pat",
    "git grep -Otouch pattern",
    "git grep --open-files-in-pager=vim x",
    "git -C . grep -Orm pat",
    "git diff --ext-diff",
    "git log --output=out.txt",
    "git -c core.pager=x log",
    "sort --compress-program=sh big.txt",
    "sort --compress-prog=touch x",
    "sort -uo out.txt in.txt",
    "sort -o out in",
    "uniq - out.txt",
    "uniq in out",
    "file -C -m magic",
    "tree -o out.txt",
    "xxd in.bin out.txt",
    // Esperas sin fin.
    "tail -fn 100 log",
    "tail -qf log",
    "tail -Fn 5 log",
    "tail --follow=name log",
    "tail --fol log",
    "tail -100f log",
    "tail -5F log",
    "tail +10f log",
    // Prefijos de entorno que cambian qué se ejecuta.
    "GIT_EXTERNAL_DIFF=rm git diff",
    "PATH=. cat a",
    "LD_PRELOAD=x cat f",
    "DYLD_INSERT_LIBRARIES=x cat f",
    "GIT_CONFIG_PARAMETERS=x git log",
    "PAGER=sh git log",
    // Binarios del repo con nombre de herramienta.
    "./cat a.txt",
    "scripts/ls -la",
    "./git status",
    "node_modules/.bin/rg foo",
    "cat a | ./tr a b",
    "/tmp/cat a",
    // Escrituras y sustituciones.
    "cat <> newfile",
    "cat a > b",
    "cat a >> b",
    "cat a 2> err.log",
    "cat a | tee b",
    "echo $(rm x)",
    "echo `rm x`",
    "cat <(ls)",
    "(cat a)",
    "{ cat a; }",
    "cat a & rm b",
    "cat a &",
    "cat list | xargs rm",
    // La entrega del arnés, también escapada.
    "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT",
    "echo COMPLETE_TASK_AND\\_SUBMIT_FINAL_OUTPUT",
};

/// Lecturas de verdad, incluidas las que el tokenizador viejo rechazaba por
/// un `|`, `;` o `>` entre comillas.
const always_in_group = [_][]const u8{
    "cat foo.zig",
    "head -n 20 src/main.zig",
    "tail -n 50 log.txt",
    "tail -n +1 log.txt",
    "grep -rn 'pattern' src/",
    "grep -E 'foo|bar' src/a.zig",
    "grep -n '>' a.zig",
    "grep -n 'a;b' a.zig",
    "rg 'fn (\\w+)\\(' src",
    "rg -n foo .",
    "ls -la",
    "find . -name '*.zig' -type f",
    "wc -l README.md",
    "git status",
    "git diff HEAD~1",
    "git log -n 5 --oneline",
    "git show HEAD",
    "git -C sub status",
    "git grep -n -o foo",
    "git ls-files",
    "echo 'hello world'",
    "echo \"a > b\"",
    "pwd",
    "cat foo.txt | grep bar | wc -l",
    "sort -u foo.txt",
    "sort -k2 -t, foo.csv",
    "uniq foo.txt",
    "LC_ALL=C grep x f",
    "PAGER=cat git log -n 3",
    "/usr/bin/grep x f",
    "/bin/cat a",
    "cat < a.txt",
    "grep x <<< \"$texto\"",
    "file src/main.zig",
};

test "admisión: nada que escriba, ejecute otro programa, se cuelgue o pida aprobación entra al grupo" {
    for (never_in_group) |cmd| {
        if (pe.isReadOnlyBashCommand(cmd)) {
            std.debug.print("\n--- se coló al grupo: «{s}»\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
}

test "admisión: las lecturas siguen entrando al grupo (con comillas incluidas)" {
    for (always_in_group) |cmd| {
        if (!pe.isReadOnlyBashCommand(cmd)) {
            std.debug.print("\n--- lectura rechazada: «{s}»\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
}

test "admisión: un comando que el guard marca nunca va al grupo, aunque el clasificador no lo vea" {
    // El grupo y la confirmación no pueden discrepar: el clasificador
    // consulta al guard. Si un día alguien amplía la lista de lecturas, lo
    // destructivo sigue yendo solo y pidiendo aprobación.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][]const u8{ "find . -name x -delete", "git reset --hard", "rm -rf x" }) |cmd| {
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "command", .{ .string = cmd });
        try testing.expect(!pe.isReadOnlyAction(.{ .object = o }));
    }
}

const RejectHook = struct {
    calls: usize = 0,
    fn hook(ctx: *anyopaque, _: []const u8) bool {
        const self: *RejectHook = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return false;
    }
};

test "modo confirmación: un find '-delete' entre lecturas pide aprobación y, rechazado, no borra nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(alloc, &tmp);
    const victim = try std.fmt.allocPrint(alloc, "{s}/basura.tmp", .{dir});
    try writeFile(victim, "no me borres\n");
    try writeFile(try std.fmt.allocPrint(alloc, "{s}/a.txt", .{dir}), "A\n");
    var hook = RejectHook{};
    const app = try appWith(alloc, &.{
        try toolcallReplyMulti(alloc, &.{
            try std.fmt.allocPrint(alloc, "cat {s}/a.txt", .{dir}),
            try std.fmt.allocPrint(alloc, "find {s} -name '*.tmp' '-delete'", .{dir}),
            try std.fmt.allocPrint(alloc, "cat {s}/a.txt", .{dir}),
        }),
        try finalReply(alloc, "listo"),
    }, .{ .confirm_mode = true, .confirm_hook = RejectHook.hook, .confirm_ctx = &hook });
    defer app.deinit();

    try send(app, "limpia");

    try testing.expectEqual(@as(usize, 1), hook.calls);
    try testing.expect(exists(victim));
    try expectContains(toolResultText(app, "call_1"), "rejected by user");
}

// ---------------------------------------------------------------------------
// Espera por evento: un comando rápido no paga un sueño fijo.
// ---------------------------------------------------------------------------

fn medianMs(samples: []i64) i64 {
    std.mem.sort(i64, samples, {}, std.sort.asc(i64));
    return samples[samples.len / 2];
}

test "espera por evento: el entorno devuelve un comando rápido sin el sueño fijo de 20 ms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const env = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .timeout = 30 });
    var samples: [7]i64 = undefined;
    for (&samples) |*sample| {
        const start = nowMs();
        _ = try env.execute(alloc, try commandValue(alloc, "true"), "", null, &miniswe.exceptions.InterruptBuffer{});
        sample.* = nowMs() - start;
    }
    const median = medianMs(&samples);
    if (median >= 15) {
        std.debug.print("\n--- mediana {d} ms\n", .{median});
        return error.TestUnexpectedResult;
    }
}

test "espera por evento: la TUI recoge un comando rápido sin el sueño fijo de 90 ms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try appWith(alloc, &.{}, .{});
    defer app.deinit();
    var samples: [7]i64 = undefined;
    for (&samples) |*sample| {
        const start = nowMs();
        const outcome = try app.executeCommandLiveForTesting("true");
        try testing.expect(outcome.err == null);
        sample.* = nowMs() - start;
    }
    const median = medianMs(&samples);
    if (median >= 45) {
        std.debug.print("\n--- mediana {d} ms\n", .{median});
        return error.TestUnexpectedResult;
    }
}

// ---------------------------------------------------------------------------
// Las lecturas como las escriben los modelos: `cd X && …`, cadenas de
// lecturas, `2>/dev/null`, `nl | sed -n`, awk de solo impresión.
// ---------------------------------------------------------------------------

const reads_as_models_write_them = [_][]const u8{
    "cd /repo && grep -n foo a.zig",
    "cd src && ls -la",
    "cd /repo && git diff --stat",
    "nl -ba src/a.zig | sed -n '10,40p'",
    "sed -n '1,80p' a.zig",
    "sed -n '/fn main/,/^}/p' a.zig",
    "sed -n -e '1p' -e '5p' a.zig",
    "sed -n '$p' a.zig",
    "sed 's/foo/bar/g' a.zig",
    "sed -E 's#a/b#c#2' a.zig",
    "grep -rn foo src 2>/dev/null | head -20",
    "ls nope 2>/dev/null || echo none",
    "cat a.txt; echo ---; cat b.txt",
    "cat a.txt\ncat b.txt\n",
    "git status --short 2>&1 | head",
    "awk '{print $1}' a.txt",
    "awk -F: '{print $1, $NF}' /etc/passwd",
    "awk 'NR==5' a.txt",
    "find . -name '*.zig' 2>/dev/null | wc -l",
    "test -f a.txt && cat a.txt",
    "[ -d src ] && ls src",
    "cd /tmp",
    "head -n 5 a b >/dev/null 2>&1",
    // De las sesiones reales: comparaciones, regex con | y @, git que lista.
    "awk 'NR>=410 && NR<=430 {printf \"%d: %s\\n\", NR, $0}' a.ts",
    "awk '/@keyframes fade-in-right/,/^  }/' src/index.css",
    "awk '/aside|w-60/' src/a.tsx | head",
    "awk '$3 > 100 { print $1 }' data.txt",
    "awk '{ print $1/2 }' n.txt",
    "awk '{ print \"a > b | c\" }' f",
    "git branch -a --contains origin/feature 2>&1 | head -10",
    "git branch --show-current",
    "git branch -vv",
    "git remote -v | head -3",
    "git remote get-url origin",
    "git stash list",
    "git worktree list",
    "git reflog -n 20",
};

const still_never_in_group = [_][]const u8{
    "cd /repo && rm -rf x",
    "cat a; rm b",
    "ls && touch x",
    "cat a || mv a b",
    "cd x; cat a & rm b",
    "sed -i 's/a/b/' f",
    "sed -i.bak 's/a/b/' f",
    "sed --in-place 's/a/b/' f",
    "sed -n 'w out.txt' f",
    "sed 's/a/b/w out.txt' f",
    "sed 's/a/b/e' f",
    "sed '1e rm x' f",
    "sed -f script.sed f",
    "sed 'r /etc/passwd' f",
    "sed -n",
    "awk '{print > \"out\"}' f",
    "awk '{system(\"rm x\")}' f",
    "awk -i inplace '{print}' f",
    "awk -f prog.awk f",
    "awk '{ \"date\" | getline d }' f",
    "cat a > /tmp/x",
    "cat a 2> /tmp/err",
    "cat a >& out.txt",
    "cat a &> out.txt",
    "grep x f > out 2>&1",
    "printf -v PATH '%s' /tmp/evil; cat a",
    "PATH=/tmp/evil; cat a",
    "cd bin && ./tool",
    "awk '{ print $1 > \"out\" }' f",
    "awk '{ print $1 >> \"out\" }' f",
    "awk '{ print | \"sort\" }' f",
    "awk '{ printf(\"%s\\n\", $0) > \"/tmp/x\" }' f",
    "git branch nueva",
    "git branch -d vieja",
    "git branch -D vieja",
    "git branch -m a b",
    "git branch --set-upstream-to=origin/x",
    "git remote add x url",
    "git remote set-url origin url",
    "git stash",
    "git stash pop",
    "git worktree add ../x",
    "git reflog expire --all",
    "git fetch origin",
};

test "ampliación: las lecturas con cd, cadenas, /dev/null, sed -n, nl y awk entran al grupo" {
    for (reads_as_models_write_them) |cmd| {
        if (!pe.isReadOnlyBashCommand(cmd)) {
            std.debug.print("\n--- lectura rechazada: «{s}»\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
}

test "ampliación: una cadena con una sola escritura, sed que escribe o ejecuta, o awk que redirige, sigue fuera" {
    for (still_never_in_group) |cmd| {
        if (pe.isReadOnlyBashCommand(cmd)) {
            std.debug.print("\n--- se coló al grupo: «{s}»\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
    // Y lo que ya estaba fuera sigue fuera con la ampliación.
    for (never_in_group) |cmd| {
        if (pe.isReadOnlyBashCommand(cmd)) {
            std.debug.print("\n--- se coló al grupo: «{s}»\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
}

test "ampliación: dos lecturas con cd en un mismo paso corren en grupo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(alloc, &tmp);
    try writeFile(try std.fmt.allocPrint(alloc, "{s}/a.txt", .{dir}), "linea-a\n");
    const fifo = try std.fmt.allocPrint(alloc, "{s}/gate.fifo", .{dir});
    const env = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .timeout = 20 });
    _ = try env.execute(alloc, try commandValue(alloc, try std.fmt.allocPrint(alloc, "mkfifo {s}", .{fifo})), "", null, &miniswe.exceptions.InterruptBuffer{});
    // El 1º se queda leyendo un FIFO que nadie escribe. En serie, el Esc lo
    // corta y el 2º nunca corre ("Not run"); en grupo, el 2º ya leyó
    // cuando llega el Esc. Que call_1 traiga su línea prueba el grupo.
    var hook = EscWhileGroupRuns{};
    const app = try appWith(alloc, &.{
        try toolcallReplyMulti(alloc, &.{
            try std.fmt.allocPrint(alloc, "cd {s} && cat gate.fifo", .{dir}),
            try std.fmt.allocPrint(alloc, "cd {s} && sed -n '1p' a.txt", .{dir}),
        }),
        try finalReply(alloc, "sigo"),
    }, .{ .env = .{ .local = env }, .cancel_hook = EscWhileGroupRuns.poll, .cancel_ctx = &hook });
    defer app.deinit();
    hook.app = app;

    const start = nowMs();
    try send(app, "lee");
    try testing.expect(nowMs() - start < 10_000);
    try expectContains(toolResultText(app, "call_1"), "linea-a");
}

// ---------------------------------------------------------------------------
// Tope: un grupo nunca corre más de `max_in_flight` comandos a la vez, y la
// tabla de limpieza de procrun (la que mata los grupos si la TUI muere)
// cubre un grupo lleno con margen para otros procesos.
// ---------------------------------------------------------------------------

const procrun = miniswe.procrun;

const PeakSampler = struct {
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    peak: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn run(self: *PeakSampler) void {
        while (!self.stop.load(.acquire)) {
            const live = procrun.liveGroupCount();
            if (live > self.peak.load(.acquire)) self.peak.store(live, .release);
            var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
            std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(5), .awake) catch {};
        }
    }
};

test "Group: con 20 comandos nunca hay más de max_in_flight procesos vivos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var cmds: [20][]const u8 = undefined;
    for (&cmds) |*c| c.* = "sleep 0.3";
    var sampler = PeakSampler{};
    const thread = try std.Thread.spawn(.{}, PeakSampler.run, .{&sampler});
    {
        var group = try pe.Group.init(alloc, try localEnv(alloc), "", &cmds, pe.max_in_flight);
        defer group.deinit(alloc);
        runGroup(&group);
        for (0..cmds.len) |i| try testing.expect((try group.attempt(alloc, i)) == .completed);
    }
    sampler.stop.store(true, .release);
    thread.join();
    try testing.expect(sampler.peak.load(.acquire) <= pe.max_in_flight);
    try testing.expect(sampler.peak.load(.acquire) >= 2);
}

fn sleeper(alloc: std.mem.Allocator) void {
    const env = miniswe.environments.local.LocalEnvironment.init(alloc, .{ .timeout = 30 }) catch return;
    var o: std.json.ObjectMap = .empty;
    o.put(alloc, "command", .{ .string = "sleep 0.8" }) catch return;
    _ = env.execute(alloc, .{ .object = o }, "", null, &miniswe.exceptions.InterruptBuffer{}) catch {};
}

test "procrun: un grupo lleno más otros procesos siguen anotados para la limpieza" {
    const extra = 4;
    var threads: [pe.max_in_flight + extra]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, sleeper, .{std.heap.c_allocator});
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(400), .awake) catch {};
    const live = procrun.liveGroupCount();
    for (threads) |th| th.join();
    // Antes la tabla tenía 8 lugares: el resto quedaba sin limpieza.
    try testing.expectEqual(@as(usize, pe.max_in_flight + extra), live);
}

// ---------------------------------------------------------------------------
// La nota del primer turno: solo con multitask y para modelos de tool calls,
// y dice qué califica (con Grepy, la búsqueda va por Grepy, no por grep).
// ---------------------------------------------------------------------------

const system_prompt = miniswe.tui.system_prompt;

fn noteWith(alloc: std.mem.Allocator, multitask: ?bool, grepy: ?bool) ![]const u8 {
    var vars: std.json.ObjectMap = .empty;
    try vars.put(alloc, "cwd", .{ .string = "/repo" });
    try vars.put(alloc, "system", .{ .string = "Darwin" });
    if (multitask) |m| try vars.put(alloc, "multitask", .{ .bool = m });
    if (grepy) |g| try vars.put(alloc, "grepy", .{ .bool = g });
    return system_prompt.environmentNote(alloc, .{ .object = vars });
}

test "nota: sin la variable multitask no se agrega nada (como antes del commit)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try expectMissing(try noteWith(alloc, null, null), "parallel");
    try expectMissing(try noteWith(alloc, false, null), "parallel");
}

test "nota: con multitask dice qué corre en paralelo y que lo que escribe va solo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const note = try noteWith(alloc, true, false);
    try expectContains(note, "run in parallel");
    try expectContains(note, "sed -n");
    try expectContains(note, "grep");
    try expectContains(note, "writes runs alone");
}

test "nota: con Grepy la búsqueda va por Grepy, no por grep en bash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const note = try noteWith(alloc, true, true);
    try expectContains(note, "grepy");
    try expectMissing(note, " grep,");
}

test "Model.returnsToolCalls: sí para el modelo de tool calls, no para el de texto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = try envWith(alloc, "OPENAI_API_KEY");
    var tool_cfg_obj: std.json.ObjectMap = .empty;
    try tool_cfg_obj.put(alloc, "model_class", .{ .string = "litellm" });
    const tool_cfg: std.json.Value = .{ .object = tool_cfg_obj };
    var text_cfg_obj: std.json.ObjectMap = .empty;
    try text_cfg_obj.put(alloc, "model_class", .{ .string = "litellm_textbased" });
    const text_cfg: std.json.Value = .{ .object = text_cfg_obj };
    const tool_model = try miniswe.models.getModel(alloc, "openai/gpt-test", &tool_cfg, &env, .{});
    const text_model = try miniswe.models.getModel(alloc, "openai/gpt-test", &text_cfg, &env, .{});
    try testing.expect(tool_model.returnsToolCalls());
    try testing.expect(!text_model.returnsToolCalls());
}

test "dos búsquedas Grepy de una respuesta corren en grupo y se pintan como Grepy" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // El parser deja el comando traducido en "command" y la etiqueta en
    // "grepy": la admisión mira la etiqueta (metadato del arnés), no el texto.
    var reply = try toolcallReplyMulti(alloc, &.{ "echo GREPY-UNO", "echo GREPY-DOS" });
    const acts = reply.object.get("extra").?.object.get("actions").?.array.items;
    try acts[0].object.put(alloc, "grepy", .{ .string = "exact 'uno'" });
    try acts[1].object.put(alloc, "grepy", .{ .string = "concept 'dos'" });
    try testing.expectEqual(pe.GroupKind.read_only, pe.leadingParallelGroup(acts).kind);
    try testing.expectEqual(@as(usize, 2), pe.leadingParallelGroup(acts).len);
    const app = try appWith(alloc, &.{ reply, try finalReply(alloc, "busqué") }, .{});
    defer app.deinit();

    try send(app, "busca");

    const t = try stripSgr(alloc, try app.transcriptTextForTesting(alloc));
    try expectContains(t, "● Grepy exact 'uno'");
    try expectContains(t, "● Grepy concept 'dos'");
    try expectMissing(t, "Ran echo GREPY");
    try expectContains(toolResultText(app, "call_0"), "GREPY-UNO");
    try expectContains(toolResultText(app, "call_1"), "GREPY-DOS");
}

test "Group.slotVisualStatus expone estados pending, completed y cancelled sin carreras" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const env = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .timeout = 10 });
    const single = [_][]const u8{"echo alfa"};
    var g_ok = try miniswe.tui.parallel_execution.Group.init(alloc, .{ .local = env }, ".", &single, 1);
    defer g_ok.deinit(alloc);

    try testing.expectEqual(miniswe.tui.parallel_execution.SlotVisualStatus.pending, g_ok.slotVisualStatus(0));
    try testing.expectEqual(miniswe.tui.parallel_execution.SlotVisualStatus.pending, g_ok.slotVisualStatus(99));
    g_ok.pump();
    g_ok.join();
    try testing.expectEqual(miniswe.tui.parallel_execution.SlotVisualStatus.completed, g_ok.slotVisualStatus(0));

    const pair = [_][]const u8{ "echo uno", "echo dos" };
    var g_abort = try miniswe.tui.parallel_execution.Group.init(alloc, .{ .local = env }, ".", &pair, 1);
    defer g_abort.deinit(alloc);

    g_abort.abort();
    g_abort.pump();
    g_abort.join();
    try testing.expectEqual(miniswe.tui.parallel_execution.SlotVisualStatus.cancelled, g_abort.slotVisualStatus(0));
    try testing.expectEqual(miniswe.tui.parallel_execution.SlotVisualStatus.cancelled, g_abort.slotVisualStatus(1));
}
