//! CONTRATO unit:litellm-response-model — clon de
//! minisweagent/models/litellm_response_model.py (LitellmResponseModel):
//! request al endpoint /responses con input (NO messages) y
//! tools=[BASH_TOOL_RESPONSE_API], aplanado stateless de objetos
//! {"object":"response"} en _prepare_messages_for_api, mensaje devuelto = dump
//! del response + extra SIN clave "response" (delta vs chat), persistencia de
//! costo+response SOLO en FormatError, costo por tokens de usage, hint de
//! AuthenticationError y serialize con model_type exacto.
//! Transporte HTTP inyectable (mismo `Transport` del cliente litellm del clon).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;
const litellm = miniswe.models.litellm;
const litellm_response = miniswe.models.litellm_response;

const RESP_WITH_FUNCTION_CALL =
    \\{"id":"resp_1","object":"response","created":0,"model":"fake","status":"completed",
    \\ "output":[
    \\   {"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"vamos"}]},
    \\   {"type":"function_call","id":"call_r1","call_id":"call_r1","name":"bash","arguments":"{\"command\": \"echo hi\"}"}
    \\ ],
    \\ "usage":{"input_tokens":10,"output_tokens":5}}
;

const RESP_NO_FUNCTION_CALL =
    \\{"id":"resp_2","object":"response","created":0,"model":"fake","status":"completed",
    \\ "output":[{"type":"message","id":"msg_2","role":"assistant","content":[{"type":"output_text","text":"solo texto"}]}],
    \\ "usage":{"input_tokens":10,"output_tokens":5}}
;

const FakeTransport = struct {
    calls: usize = 0,
    bodies: std.ArrayList([]const u8) = .empty,
    requests: std.ArrayList(litellm.Request) = .empty,
    statuses: []const u16,
    responses: []const []const u8,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        try self.bodies.append(alloc, try alloc.dupe(u8, req.body));
        try self.requests.append(alloc, req);
        const i = self.calls - 1;
        return .{ .status = self.statuses[i], .body = self.responses[i] };
    }

    fn transport(self: *FakeTransport) litellm.Transport {
        return .{ .ctx = self, .call = call };
    }
};

fn noopSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

fn makeModel(a: std.mem.Allocator, fr: *FakeTransport) !*litellm_response.LitellmResponseModel {
    return litellm_response.LitellmResponseModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
}

// ---------- request: endpoint /responses con input + tools ----------

test "query: request a /responses con input (sin messages) y tools=[BASH_TOOL_RESPONSE_API]" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_WITH_FUNCTION_CALL} };
    const m = try makeModel(a, &fr);
    var ib = exceptions.InterruptBuffer{};

    const msg = try m.query(a, &[_]std.json.Value{}, &ib);

    try std.testing.expectEqual(@as(usize, 1), fr.calls);
    // endpoint responses, NO chat/completions
    try std.testing.expect(std.mem.endsWith(u8, fr.requests.items[0].url, "/responses"));
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try std.testing.expectEqualStrings("gpt-test", helpers.str(body.object.get("model").?));
    // input en lugar de messages
    try std.testing.expect(body.object.get("input") != null);
    try std.testing.expect(body.object.get("messages") == null);
    // tools con el formato plano del Responses API (name al frente, sin 'function')
    const tool = body.object.get("tools").?.array.items[0];
    try std.testing.expectEqualStrings("function", helpers.str(tool.object.get("type").?));
    try std.testing.expectEqualStrings("bash", helpers.str(tool.object.get("name").?));
    try std.testing.expect(tool.object.get("function") == null);

    // mensaje devuelto: dump completo del response + extra con actions/cost/timestamp
    try std.testing.expectEqualStrings("response", helpers.str(msg.object.get("object").?));
    const extra = msg.object.get("extra").?;
    const acts = extra.object.get("actions").?;
    try std.testing.expectEqual(@as(usize, 1), acts.array.items.len);
    try std.testing.expectEqualStrings("echo hi", helpers.str(acts.array.items[0].object.get("command").?));
    try std.testing.expectEqualStrings("call_r1", helpers.str(acts.array.items[0].object.get("tool_call_id").?));
    try std.testing.expect(extra.object.get("cost") != null);
    try std.testing.expect(extra.object.get("timestamp").? == .float);
    // DELTA vs chat: el mensaje normal NO lleva la response duplicada en extra
    try std.testing.expect(extra.object.get("response") == null);
    litellm.clearRegisteredCostsForTests();
}

// ---------- aplanado stateless ----------

test "prepareMessagesForApi: aplana objetos response a sus output items sin extra" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_WITH_FUNCTION_CALL} };
    const m = try makeModel(a, &fr);

    const src = try helpers.parseJson(a,
        \\[
        \\  {"role":"system","content":"sys","extra":{"x":1}},
        \\  {"role":"user","content":"u1","extra":{"y":2}},
        \\  {"object":"response","status":"completed","output":[
        \\    {"type":"message","role":"assistant","content":[{"type":"output_text","text":"r"}],"extra":{"z":3}},
        \\    {"type":"function_call","call_id":"call_r1","name":"bash","arguments":"{}"}
        \\  ],"extra":{"actions":[],"cost":1.0}}
        \\]
    );
    const out = try m.prepareMessagesForApi(a, src.array.items);
    // system y user pasan sin 'extra'; el response se aplana a DOS items
    try std.testing.expectEqual(@as(usize, 4), out.len);
    try std.testing.expectEqualStrings("system", helpers.str(out[0].object.get("role").?));
    try std.testing.expect(out[0].object.get("extra") == null);
    try std.testing.expect(out[1].object.get("extra") == null);
    // items del output, en orden, sin 'extra' cada uno
    try std.testing.expectEqualStrings("message", helpers.str(out[2].object.get("type").?));
    try std.testing.expect(out[2].object.get("extra") == null);
    try std.testing.expectEqualStrings("function_call", helpers.str(out[3].object.get("type").?));
    try std.testing.expectEqualStrings("call_r1", helpers.str(out[3].object.get("call_id").?));
    // el objeto response en sí ya no aparece
    for (out) |o| try std.testing.expect(o.object.get("object") == null or !std.mem.eql(u8, helpers.str(o.object.get("object").?), "response"));
}

test "query: el historial se aplana dentro del request (input contiene los items)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_WITH_FUNCTION_CALL} };
    const m = try makeModel(a, &fr);
    var ib = exceptions.InterruptBuffer{};

    const history = [_]std.json.Value{
        try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"u1\",\"extra\":{\"a\":1}}"),
        try helpers.parseJson(a,
            \\{"object":"response","status":"completed","output":[
            \\  {"type":"message","role":"assistant","content":[{"type":"output_text","text":"r"}]},
            \\  {"type":"function_call","call_id":"call_r1","name":"bash","arguments":"{\"command\": \"ls\"}"}
            \\ ],"extra":{"actions":[],"cost":1.0}}
        ),
    };
    _ = try m.query(a, &history, &ib);

    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    const input = body.object.get("input").?.array.items;
    // user sin extra, luego los DOS items aplanados del response (no el objeto response)
    try std.testing.expectEqual(@as(usize, 3), input.len);
    try std.testing.expectEqualStrings("user", helpers.str(input[0].object.get("role").?));
    try std.testing.expect(input[0].object.get("extra") == null);
    try std.testing.expectEqualStrings("message", helpers.str(input[1].object.get("type").?));
    try std.testing.expectEqualStrings("function_call", helpers.str(input[2].object.get("type").?));
    litellm.clearRegisteredCostsForTests();
}

// ---------- costo por tokens (usage del response) ----------

test "query: costo desde la tabla de registro con input/output tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    try litellm.registerCosts(a,
        \\[{"model_name":"paid/model","input_cost_per_token":0.001,"output_cost_per_token":0.002}]
    );
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_WITH_FUNCTION_CALL} };
    const m = try litellm_response.LitellmResponseModel.init(a, .{ .model_name = "paid/model" }, null, .{
        .transport = fr.transport(),
        .sleep_fn = noopSleep,
    });
    var ib = exceptions.InterruptBuffer{};
    const msg = try m.query(a, &[_]std.json.Value{}, &ib);
    // 10*0.001 + 5*0.002 = 0.02
    try std.testing.expectApproxEqAbs(@as(f64, 0.02), helpers.f64v(msg.object.get("extra").?.object.get("cost").?), 1e-9);
    litellm.clearRegisteredCostsForTests();
}

// ---------- FormatError: persistencia de costo + response ----------

test "query: sin function_call -> FormatError con costo y response persistidos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_NO_FUNCTION_CALL} };
    const m = try makeModel(a, &fr);
    var ib = exceptions.InterruptBuffer{};
    const r = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.FormatError, r);
    const interrupt = ib.take().?;
    const fe = interrupt.messages[0];
    // formato Responses API del mensaje de error: input_text
    try std.testing.expectEqualStrings("message", helpers.str(fe.object.get("type").?));
    try std.testing.expectEqualStrings("user", helpers.str(fe.object.get("role").?));
    const text = fe.object.get("content").?.array.items[0];
    try std.testing.expectEqualStrings("input_text", helpers.str(text.object.get("type").?));
    try std.testing.expectEqualStrings(
        "No tool calls found in the response. Every response MUST include at least one tool call.",
        helpers.str(text.object.get("text").?),
    );
    // en el camino de error SÍ se persiste la response completa
    const extra = fe.object.get("extra").?;
    try std.testing.expectEqualStrings("FormatError", helpers.str(extra.object.get("interrupt_type").?));
    try std.testing.expect(extra.object.get("cost") != null);
    try std.testing.expectEqualStrings("resp_2", helpers.str(extra.object.get("response").?.object.get("id").?));
    litellm.clearRegisteredCostsForTests();
}

// ---------- finish_reason desde status (truncado max_output_tokens) ----------

test "finishReason: status completed y incomplete/max_output_tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    const RESP_INCOMPLETE =
        \\{"id":"resp_3","object":"response","status":"incomplete",
        \\ "incomplete_details":{"reason":"max_output_tokens"},
        \\ "output":[],"usage":{"input_tokens":1,"output_tokens":1}}
    ;
    var fr = FakeTransport{
        .statuses = &.{
            200, // completed con toolcall (para template del error)
            200, // incomplete (sin toolcalls -> FormatError con finish_reason=length)
        },
        .responses = &.{ RESP_WITH_FUNCTION_CALL, RESP_INCOMPLETE },
    };
    const m = try litellm_response.LitellmResponseModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
        .format_error_template = "FR={{finish_reason}}",
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};
    // 1a llamada: response completo con function_call (consume la primera)
    _ = try m.query(a, &[_]std.json.Value{}, &ib);
    // 2a llamada: incomplete sin toolcalls -> FormatError con finish_reason=length
    const r = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.FormatError, r);
    const interrupt = ib.take().?;
    const text = interrupt.messages[0].object.get("content").?.array.items[0];
    // status incomplete + reason max_output_tokens -> "length" (issue #894)
    try std.testing.expectEqualStrings("FR=length", helpers.str(text.object.get("text").?));
    litellm.clearRegisteredCostsForTests();
}

// ---------- auth hint y serialize ----------

test "AuthenticationError lleva el sufijo de ayuda de mini-extra" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{ .statuses = &.{401}, .responses = &.{"{\"error\":{\"message\":\"bad key\"}}"} };
    const m = try makeModel(a, &fr);
    var ib = exceptions.InterruptBuffer{};
    const r = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.AuthenticationError, r);
    try std.testing.expect(std.mem.indexOf(
        u8,
        m.lastAuthErrorText(),
        " You can permanently set your API key with `mini-extra config set KEY VALUE`.",
    ) != null);
    litellm.clearRegisteredCostsForTests();
}

test "serialize: model_type de LitellmResponseModel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_WITH_FUNCTION_CALL} };
    const m = try makeModel(a, &fr);
    const s = try m.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.models.litellm_response_model.LitellmResponseModel",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("model_type").?),
    );
}

// ---------- observaciones: delega en format_toolcall_observation_messages ----------

test "formatObservationMessages: function_call_output con call_id del action" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_WITH_FUNCTION_CALL} };
    const m = try makeModel(a, &fr);
    const message = try helpers.parseJson(a,
        \\{"object":"response","extra":{"actions":[{"command":"ls","tool_call_id":"call_r1"}]}}
    );
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"file1\n","returncode":0,"exception_info":""}
    )};
    const msgs = try m.formatObservationMessages(a, message, &outputs, null);
    try std.testing.expectEqual(@as(usize, 1), msgs.len);
    try std.testing.expectEqualStrings("function_call_output", helpers.str(msgs[0].object.get("type").?));
    try std.testing.expectEqualStrings("call_r1", helpers.str(msgs[0].object.get("call_id").?));
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(msgs[0].object.get("output").?), "file1") != null);
}
