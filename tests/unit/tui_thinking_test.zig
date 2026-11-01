//! CONTRATO unit:tui-thinking — vista previa del razonamiento en vivo.
//!
//! - El request pide streaming (`stream: true` + `include_usage`) SOLO si la
//!   UI está mirando (`ReasoningTap.listening`) y `model_kwargs.stream` no lo
//!   apaga; sin nadie mirando el body es el de siempre.
//! - La respuesta SSE se arma en el MISMO JSON de chat.completion que manda
//!   un request normal: reasoning, contenido, tool calls fragmentadas, uso.
//! - Si el proveedor rechaza el streaming (400), se repite sin él y el
//!   modelo no vuelve a pedirlo.
//! - La vista previa: cola de las últimas líneas (máx. 4), texto limpio
//!   (sin markdown ni controles), "…" si hay texto oculto, nunca más ancha
//!   que la terminal.
//! - En el TUI: filas "│ …" bajo "• Thinking", que no encogen mientras se
//!   piensa y desaparecen al terminar; `/thinking [on|off]` y
//!   `agent.show_thinking` lo apagan.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;
const litellm = miniswe.models.litellm;
const sse = miniswe.models.sse_stream;
const preview = miniswe.tui.thinking_preview;
const app_mod = miniswe.tui.app;
const display_width = miniswe.tui.display_width;
const testing = std.testing;

// ---------- SSE → chat.completion ----------

const SSE_TOOLCALL =
    "data: {\"id\":\"chatcmpl-s\",\"object\":\"chat.completion.chunk\",\"created\":7,\"model\":\"fake\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"Primero \"},\"finish_reason\":null}]}\n\n" ++
    ": keep-alive\n\n" ++
    "data: {\"id\":\"chatcmpl-s\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"leo el archivo.\"}}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-s\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Voy a \"}}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-s\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"listar.\"}}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-s\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"\"}}]}}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-s\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"command\\\": \"}}]}}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-s\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"echo hi\\\"}\"}}]}}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-s\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-s\",\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5}}\n\n" ++
    "data: [DONE]\n\n";

fn objGet(v: std.json.Value, key: []const u8) std.json.Value {
    return v.object.get(key) orelse std.debug.panic("falta «{s}»", .{key});
}

fn expectCompletion(v: std.json.Value) !void {
    try testing.expectEqualStrings("chat.completion", objGet(v, "object").string);
    try testing.expectEqualStrings("chatcmpl-s", objGet(v, "id").string);
    try testing.expectEqualStrings("fake", objGet(v, "model").string);
    const choice = objGet(v, "choices").array.items[0];
    try testing.expectEqualStrings("tool_calls", objGet(choice, "finish_reason").string);
    const msg = objGet(choice, "message");
    try testing.expectEqualStrings("assistant", objGet(msg, "role").string);
    try testing.expectEqualStrings("Voy a listar.", objGet(msg, "content").string);
    try testing.expectEqualStrings("Primero leo el archivo.", objGet(msg, "reasoning_content").string);
    const calls = objGet(msg, "tool_calls").array.items;
    try testing.expectEqual(@as(usize, 1), calls.len);
    try testing.expectEqualStrings("call_1", objGet(calls[0], "id").string);
    try testing.expectEqualStrings("function", objGet(calls[0], "type").string);
    const func = objGet(calls[0], "function");
    try testing.expectEqualStrings("bash", objGet(func, "name").string);
    try testing.expectEqualStrings("{\"command\": \"echo hi\"}", objGet(func, "arguments").string);
    const usage = objGet(v, "usage");
    try testing.expectEqual(@as(i64, 10), objGet(usage, "prompt_tokens").integer);
    try testing.expectEqual(@as(i64, 5), objGet(usage, "completion_tokens").integer);
}

test "SSE: reconoce un cuerpo en streaming y deja pasar el JSON de siempre" {
    try testing.expect(sse.looksLikeSse("data: {\"a\":1}\n\n"));
    try testing.expect(sse.looksLikeSse("\r\n: keep-alive\n\ndata: [DONE]\n\n"));
    try testing.expect(sse.looksLikeSse("event: message\ndata: {}\n\n"));
    try testing.expect(!sse.looksLikeSse("{\"choices\":[]}"));
    try testing.expect(!sse.looksLikeSse("  [1,2]"));
    try testing.expect(!sse.looksLikeSse(""));
}

test "SSE: los deltas se arman en el chat.completion de un request normal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const body = try sse.assembleBody(alloc, SSE_TOOLCALL);
    try expectCompletion(try helpers.parseJson(alloc, body));
}

const Collected = struct {
    text: std.ArrayList(u8) = .empty,
    alloc: std.mem.Allocator,

    fn push(ctx: *anyopaque, bytes: []const u8) void {
        const self: *Collected = @ptrCast(@alignCast(ctx));
        self.text.appendSlice(self.alloc, bytes) catch unreachable;
    }
};

test "SSE: cortado byte a byte da lo mismo y el razonamiento llega en vivo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var got = Collected{ .alloc = alloc };
    var asm_ = sse.Assembler.init(alloc, .{ .ctx = &got, .push = Collected.push });
    // Antes de terminar el stream, el hook ya vio el primer pedazo.
    const first_end = std.mem.indexOf(u8, SSE_TOOLCALL, "\n\n").? + 2;
    for (SSE_TOOLCALL[0..first_end]) |b| try asm_.feed(&.{b});
    try testing.expectEqualStrings("Primero ", got.text.items);
    for (SSE_TOOLCALL[first_end..]) |b| try asm_.feed(&.{b});
    try testing.expectEqualStrings("Primero leo el archivo.", got.text.items);
    try expectCompletion(try asm_.finish());
}

test "SSE: CRLF, `reasoning` de OpenRouter y nombre repetido en cada chunk" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const raw =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"pienso\"}}]}\r\n\r\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c9\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}}]}\r\n\r\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"bash\"}}]},\"finish_reason\":\"tool_calls\"}]}\r\n\r\n" ++
        "data: [DONE]\r\n\r\n";
    const v = try helpers.parseJson(alloc, try sse.assembleBody(alloc, raw));
    const msg = objGet(objGet(v, "choices").array.items[0], "message");
    try testing.expectEqualStrings("pienso", objGet(msg, "reasoning").string);
    // Sin deltas de contenido, content es null como en la respuesta normal.
    try testing.expect(objGet(msg, "content") == .null);
    const func = objGet(objGet(msg, "tool_calls").array.items[0], "function");
    try testing.expectEqualStrings("bash", objGet(func, "name").string);
    try testing.expectEqualStrings("function", objGet(objGet(msg, "tool_calls").array.items[0], "type").string);
}

test "SSE: un evento de error se devuelve como el cuerpo de error del proveedor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const raw =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"a medias\"}}]}\n\n" ++
        "data: {\"error\":{\"message\":\"overloaded\",\"code\":\"1305\"}}\n\n";
    const v = try helpers.parseJson(alloc, try sse.assembleBody(alloc, raw));
    try testing.expectEqualStrings("overloaded", objGet(objGet(v, "error"), "message").string);
    try testing.expect(v.object.get("choices") == null);
}

// ---------- el modelo: cuándo pide streaming ----------

const RESP_JSON =
    \\{"id":"chatcmpl-1","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":null,
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{\"command\": \"echo hi\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5}}
;

const FakeTransport = struct {
    calls: usize = 0,
    bodies: std.ArrayList([]const u8) = .empty,
    taps: std.ArrayList(bool) = .empty,
    statuses: []const u16,
    responses: []const []const u8,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        try self.bodies.append(alloc, try alloc.dupe(u8, req.body));
        try self.taps.append(alloc, req.reasoning != null);
        const i = self.calls - 1;
        return .{ .status = self.statuses[i], .body = self.responses[i] };
    }

    fn transport(self: *FakeTransport) litellm.Transport {
        return .{ .ctx = self, .call = call };
    }
};

fn noopSleep(_: ?*anyopaque, _: f64) void {}

fn makeModel(a: std.mem.Allocator, fr: *FakeTransport, kwargs: []const u8) !*litellm.LitellmModel {
    return litellm.LitellmModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
        .model_kwargs = try helpers.parseJson(a, kwargs),
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
}

fn userMsgs(a: std.mem.Allocator) ![]const std.json.Value {
    const msgs = try a.alloc(std.json.Value, 1);
    msgs[0] = try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"hola\"}");
    return msgs;
}

fn firstCommand(msg: std.json.Value) []const u8 {
    const actions = objGet(objGet(msg, "extra"), "actions").array.items;
    return objGet(actions[0], "command").string;
}

test "modelo: con la UI mirando pide streaming y arma la respuesta SSE" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{SSE_TOOLCALL} };
    const m = try makeModel(a, &fr, "{\"temperature\":0.5}");
    var ib = exceptions.InterruptBuffer{};
    ib.reasoning.setListening(true);

    const msg = try m.query(a, try userMsgs(a), &ib);
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try testing.expect(objGet(body, "stream").bool);
    try testing.expect(objGet(objGet(body, "stream_options"), "include_usage").bool);
    try testing.expect(fr.taps.items[0]);
    try testing.expectEqualStrings("echo hi", firstCommand(msg));
    try testing.expectEqualStrings("Primero leo el archivo.", objGet(msg, "reasoning_content").string);
    const extra = objGet(msg, "extra");
    try testing.expectEqualStrings("chat.completion", objGet(objGet(extra, "response"), "object").string);
}

test "modelo: sin nadie mirando el body es el de siempre (sin stream)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_JSON} };
    const m = try makeModel(a, &fr, "{\"temperature\":0.5}");
    var ib = exceptions.InterruptBuffer{};

    const msg = try m.query(a, try userMsgs(a), &ib);
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try testing.expect(body.object.get("stream") == null);
    try testing.expect(body.object.get("stream_options") == null);
    try testing.expect(!fr.taps.items[0]);
    try testing.expectEqualStrings("echo hi", firstCommand(msg));
}

test "modelo: model_kwargs.stream=false apaga el streaming aunque la UI mire" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_JSON} };
    const m = try makeModel(a, &fr, "{\"stream\":false}");
    var ib = exceptions.InterruptBuffer{};
    ib.reasoning.setListening(true);

    _ = try m.query(a, try userMsgs(a), &ib);
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try testing.expect(!objGet(body, "stream").bool);
    try testing.expect(body.object.get("stream_options") == null);
    try testing.expect(!fr.taps.items[0]);
}

test "modelo: un servidor JSON aunque se pidió streaming sigue funcionando" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_JSON} };
    const m = try makeModel(a, &fr, "{}");
    var ib = exceptions.InterruptBuffer{};
    ib.reasoning.setListening(true);
    try testing.expectEqualStrings("echo hi", firstCommand(try m.query(a, try userMsgs(a), &ib)));
}

test "modelo: si el proveedor rechaza el streaming se repite sin él y no lo vuelve a pedir" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{
        .statuses = &.{ 400, 200, 200 },
        .responses = &.{ "{\"error\":{\"message\":\"Unrecognized request argument: stream_options\"}}", RESP_JSON, RESP_JSON },
    };
    const m = try makeModel(a, &fr, "{}");
    var ib = exceptions.InterruptBuffer{};
    ib.reasoning.setListening(true);

    try testing.expectEqualStrings("echo hi", firstCommand(try m.query(a, try userMsgs(a), &ib)));
    try testing.expectEqual(@as(usize, 2), fr.calls);
    try testing.expect(objGet(try helpers.parseJson(a, fr.bodies.items[0]), "stream").bool);
    try testing.expect((try helpers.parseJson(a, fr.bodies.items[1])).object.get("stream") == null);

    _ = try m.query(a, try userMsgs(a), &ib);
    try testing.expectEqual(@as(usize, 3), fr.calls);
    try testing.expect((try helpers.parseJson(a, fr.bodies.items[2])).object.get("stream") == null);
}

test "modelo: un 400 que no era del streaming sigue siendo error y no apaga nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = "{\"error\":{\"message\":\"messages: invalid role\"}}";
    var fr = FakeTransport{ .statuses = &.{ 400, 400, 200 }, .responses = &.{ bad, bad, SSE_TOOLCALL } };
    const m = try makeModel(a, &fr, "{}");
    var ib = exceptions.InterruptBuffer{};
    ib.reasoning.setListening(true);

    try testing.expectError(error.UnsupportedParamsError, m.query(a, try userMsgs(a), &ib));
    _ = try m.query(a, try userMsgs(a), &ib);
    try testing.expect(objGet(try helpers.parseJson(a, fr.bodies.items[2]), "stream").bool);
}

// ---------- ReasoningTap ----------

test "tap: guarda la cola, avisa si recortó y no parte un carácter" {
    var tap = exceptions.ReasoningTap{};
    var out: [exceptions.ReasoningTap.capacity]u8 = undefined;
    tap.append("hola ");
    tap.append("mundo");
    var snap = tap.snapshot(&out);
    try testing.expectEqualStrings("hola mundo", snap.text);
    try testing.expect(!snap.truncated);

    // Llenar de "é" (2 bytes) más allá de la capacidad con un byte impar
    // delante: la cola nunca empieza a mitad de un carácter.
    tap.reset();
    tap.append("x");
    var i: usize = 0;
    while (i < exceptions.ReasoningTap.capacity) : (i += 1) tap.append("é");
    tap.append("FIN");
    snap = tap.snapshot(&out);
    try testing.expect(snap.truncated);
    try testing.expect(snap.text.len <= exceptions.ReasoningTap.capacity);
    try testing.expect(std.unicode.utf8ValidateSlice(snap.text));
    try testing.expect(std.mem.endsWith(u8, snap.text, "éFIN"));

    tap.reset();
    snap = tap.snapshot(&out);
    try testing.expectEqualStrings("", snap.text);
    try testing.expect(!snap.truncated);
}

// ---------- filas de la vista previa ----------

test "preview: texto corto es una fila, sin elipsis" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try preview.tailRows(arena.allocator(), "Leo el archivo.", false, 60, 4);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("Leo el archivo.", rows[0]);
}

test "preview: texto largo muestra solo la cola con «…» y nunca excede el ancho" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 40) : (i += 1) try text.print(alloc, "palabra{d} ", .{i});
    try text.appendSlice(alloc, "ULTIMA.");
    const rows = try preview.tailRows(alloc, text.items, false, 30, 4);
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expect(std.mem.startsWith(u8, rows[0], "…"));
    try testing.expect(std.mem.endsWith(u8, rows[3], "ULTIMA."));
    for (rows) |r| try testing.expect(display_width.visibleWidth(r) <= 30);
    // Cortes por palabra: ninguna fila empieza o termina con espacio.
    for (rows[1..]) |r| {
        try testing.expect(r[0] != ' ');
        try testing.expect(r[r.len - 1] != ' ');
    }
}

test "preview: la cola recortada del tap también lleva «…» aunque quepa" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try preview.tailRows(arena.allocator(), "resto del razonamiento", true, 60, 4);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("…resto del razonamiento", rows[0]);
}

test "preview: sin markdown, sin líneas en blanco y sin secuencias de escape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const raw = "## Plan\n\n**Primero** reviso `getConfigPath`.\n\n\n> nota\x1b[31m roja\x07\n\tfin   con   espacios  ";
    const rows = try preview.tailRows(arena.allocator(), raw, false, 80, 4);
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqualStrings("Plan", rows[0]);
    try testing.expectEqualStrings("Primero reviso getConfigPath.", rows[1]);
    try testing.expectEqualStrings("nota [31m roja", rows[2]);
    try testing.expectEqualStrings("fin con espacios", rows[3]);
    for (rows) |r| try testing.expect(std.mem.indexOfScalar(u8, r, 0x1b) == null);
}

test "preview: palabras más largas que el ancho se parten sin romper UTF-8" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try preview.tailRows(arena.allocator(), "ñññññññññññññññññññññññññ", false, 10, 4);
    try testing.expectEqual(@as(usize, 3), rows.len);
    for (rows) |r| {
        try testing.expect(std.unicode.utf8ValidateSlice(r));
        try testing.expect(display_width.visibleWidth(r) <= 10);
    }
}

test "preview: cuántas filas según el tamaño de la terminal" {
    try testing.expectEqual(@as(usize, 4), preview.maxRows(40, 110));
    try testing.expectEqual(@as(usize, 4), preview.maxRows(20, 80));
    try testing.expectEqual(@as(usize, 2), preview.maxRows(14, 80));
    try testing.expectEqual(@as(usize, 0), preview.maxRows(10, 80));
    try testing.expectEqual(@as(usize, 0), preview.maxRows(40, 44));
}

// ---------- el TUI ----------

const Row = struct { row: u16, text: []const u8 };

/// Filas que pintó un frame (CUP + EL + texto), sin estilos.
fn frameRows(alloc: std.mem.Allocator, bytes: []const u8) ![]Row {
    var rows: std.ArrayList(Row) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, i, "\x1b[")) |at| {
        var j = at + 2;
        var row: u16 = 0;
        while (j < bytes.len and std.ascii.isDigit(bytes[j])) : (j += 1) row = row * 10 + (bytes[j] - '0');
        if (std.mem.startsWith(u8, bytes[j..], ";1H\x1b[2K")) {
            const start = j + ";1H\x1b[2K".len;
            const next = std.mem.indexOfPos(u8, bytes, start, ";1H\x1b[2K") orelse bytes.len;
            // El texto llega hasta el próximo CUP (retrocede a su "\x1b[").
            var end = next;
            if (next < bytes.len) {
                end = std.mem.lastIndexOf(u8, bytes[start..next], "\x1b[").? + start;
            }
            try rows.append(alloc, .{ .row = row, .text = try stripAnsi(alloc, bytes[start..end]) });
            i = end;
        } else i = at + 2;
    }
    return rows.items;
}

fn stripAnsi(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and !(s[i] >= 0x40 and s[i] <= 0x7e)) : (i += 1) {}
            i += 1;
            continue;
        }
        try out.append(alloc, s[i]);
        i += 1;
    }
    return out.items;
}

fn rowWith(rows: []const Row, needle: []const u8) ?Row {
    var found: ?Row = null;
    for (rows) |r| {
        if (std.mem.indexOf(u8, r.text, needle) != null) found = r;
    }
    return found;
}

fn previewRows(alloc: std.mem.Allocator, rows: []const Row) ![]Row {
    var out: std.ArrayList(Row) = .empty;
    for (rows) |r| {
        if (std.mem.startsWith(u8, r.text, "  │")) try out.append(alloc, r);
    }
    return out.items;
}

/// Pinta un frame completo (el log de frames se vacía antes) y devuelve
/// sus filas.
fn paintRows(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp) ![]Row {
    app.frame.clearRetainingCapacity();
    try app.paintFrameForTesting();
    return frameRows(alloc, app.frame.items);
}

fn thinkingApp(alloc: std.mem.Allocator, rows: u16, cols: u16, show: bool) !*app_mod.ThriftyApp {
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .rows = rows,
        .cols = cols,
        .model_label = "gpt-5.1",
        .show_thinking = show,
    });
    app.thinking = true;
    return app;
}

const LONG_REASONING =
    "The failing test calls parseConfig with an empty path.\n\n" ++
    "So getConfigPath falls through to the builtin yaml, which is wrong because " ++
    "MSWEA_CONFIG_DIR should win over the builtin defaults when it is set. " ++
    "I should check whether the env var is read before cwd and then grep for getConfigPath " ++
    "to see every caller. ULTIMA-FRASE.";

test "TUI: las últimas líneas del razonamiento van bajo «• Thinking»" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try thinkingApp(alloc, 30, 80, true);
    defer app.deinit();
    try testing.expect(app.ib.reasoning.isListening());

    app.ib.reasoning.append(LONG_REASONING);
    const rows = try paintRows(alloc, app);
    const thinking = rowWith(rows, "Thinking") orelse return error.NoThinkingRow;
    const prev = try previewRows(alloc, rows);
    try testing.expectEqual(@as(usize, 4), prev.len);
    for (prev, 0..) |r, k| {
        try testing.expectEqual(thinking.row + 1 + @as(u16, @intCast(k)), r.row);
        try testing.expect(display_width.visibleWidth(r.text) < 80);
    }
    try testing.expect(std.mem.indexOf(u8, prev[0].text, "│ …") != null);
    try testing.expect(std.mem.endsWith(u8, prev[3].text, "ULTIMA-FRASE."));
    // El razonamiento no se escribe en el documento.
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(alloc), "ULTIMA-FRASE") == null);
}

test "TUI: crece con el texto, no encoge mientras piensa y desaparece al terminar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try thinkingApp(alloc, 30, 80, true);
    defer app.deinit();

    // Sin razonamiento todavía: solo «• Thinking», como siempre.
    try testing.expectEqual(@as(usize, 0), (try previewRows(alloc, try paintRows(alloc, app))).len);

    app.ib.reasoning.append("Leo el archivo de configuración.");
    const one = try previewRows(alloc, try paintRows(alloc, app));
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expect(std.mem.indexOf(u8, one[0].text, "Leo el archivo de configuración.") != null);

    app.ib.reasoning.append(LONG_REASONING);
    try testing.expectEqual(@as(usize, 4), (try previewRows(alloc, try paintRows(alloc, app))).len);

    // Un reintento vacía el tap: la banda conserva su alto (sin brincos).
    app.ib.reasoning.reset();
    app.ib.reasoning.append("otra vez");
    const kept = try previewRows(alloc, try paintRows(alloc, app));
    try testing.expectEqual(@as(usize, 4), kept.len);
    try testing.expect(std.mem.indexOf(u8, kept[0].text, "otra vez") != null);

    // Fin del query: ni filas de vista previa ni el texto.
    app.thinking = false;
    const after = try paintRows(alloc, app);
    try testing.expectEqual(@as(usize, 0), (try previewRows(alloc, after)).len);
    try testing.expect(rowWith(after, "otra vez") == null);
}

test "TUI: terminal chica muestra 2 filas; angosta o con /thinking off, ninguna" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const small = try thinkingApp(alloc, 14, 80, true);
    defer small.deinit();
    small.ib.reasoning.append(LONG_REASONING);
    try testing.expectEqual(@as(usize, 2), (try previewRows(alloc, try paintRows(alloc, small))).len);

    const narrow = try thinkingApp(alloc, 30, 40, true);
    defer narrow.deinit();
    narrow.ib.reasoning.append(LONG_REASONING);
    try testing.expectEqual(@as(usize, 0), (try previewRows(alloc, try paintRows(alloc, narrow))).len);

    const off = try thinkingApp(alloc, 30, 80, false);
    defer off.deinit();
    try testing.expect(!off.ib.reasoning.isListening());
    off.ib.reasoning.append(LONG_REASONING);
    try testing.expectEqual(@as(usize, 0), (try previewRows(alloc, try paintRows(alloc, off))).len);
}

fn typeText(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
}

test "/thinking on|off prende y apaga la vista previa (y el streaming)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"r"}, .rows = 24, .cols = 80, .show_thinking = true });
    defer app.deinit();

    try typeText(app, "/thinking off\r");
    try testing.expect(!app.show_thinking);
    try testing.expect(!app.ib.reasoning.isListening());
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(alloc), "thinking off") != null);

    try typeText(app, "/thinking on\r");
    try testing.expect(app.show_thinking);
    try testing.expect(app.ib.reasoning.isListening());
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(alloc), "thinking on") != null);

    // Sin argumento alterna; un argumento raro no cambia nada.
    try typeText(app, "/thinking\r");
    try testing.expect(!app.show_thinking);
    try typeText(app, "/thinking quizá\r");
    try testing.expect(!app.show_thinking);
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(alloc), "usa /thinking [on|off]") != null);

    try testing.expect(app.slash_registry.lookup("/thinking") != null);
}

test "agent.show_thinking: encendido por defecto, el yaml lo apaga" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const AgentConfig = miniswe.agents.default.AgentConfig;
    try testing.expect((try AgentConfig.fromValue(alloc, try helpers.parseJson(alloc, "{}"))).show_thinking);
    try testing.expect(!(try AgentConfig.fromValue(alloc, try helpers.parseJson(alloc, "{\"show_thinking\":false}"))).show_thinking);
    try testing.expect((try AgentConfig.fromValue(alloc, try helpers.parseJson(alloc, "{\"show_thinking\":true}"))).show_thinking);
}
