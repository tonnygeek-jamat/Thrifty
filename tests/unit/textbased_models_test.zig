//! CONTRATO unit:textbased-models — clon de
//! minisweagent/models/litellm_textbased_model.py (LitellmTextbasedModel) y
//! minisweagent/models/openrouter_textbased_model.py (OpenRouterTextbasedModel
//! via el motor de providers del clon): requests SIN clave `tools`, parseo por
//! action_regex sobre el content (```mswea_bash_command```), template default
//! de format_error con {{actions|length}}, finish_reason como template kwarg,
//! observaciones role=user, y serialize con model_type exacto.
//! Espejo de tests/models/test_litellm_textbased_model.py y
//! tests/models/test_openrouter_textbased_model.py del upstream.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;
const litellm = miniswe.models.litellm;
const providers = miniswe.models.providers;

const RESP_WITH_ACTION =
    \\{"id":"chatcmpl-1","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"Pensando...\n\n```mswea_bash_command\necho test\n```"},"finish_reason":"stop"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5}}
;

const RESP_NO_ACTION =
    \\{"id":"chatcmpl-2","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"sin bloques de accion"},"finish_reason":"stop"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5}}
;

const RESP_TWO_ACTIONS =
    \\{"id":"chatcmpl-3","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"```mswea_bash_command\necho a\n```\n```mswea_bash_command\necho b\n```"},"finish_reason":"stop"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5}}
;

const RESP_LENGTH =
    \\{"id":"chatcmpl-4","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"corto"},"finish_reason":"length"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5}}
;

const RESP_NULL_CONTENT =
    \\{"id":"chatcmpl-5","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":null},"finish_reason":"stop"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5}}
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

fn makeTextbased(a: std.mem.Allocator, fr: *FakeTransport) !*litellm.LitellmTextbasedModel {
    return litellm.LitellmTextbasedModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
        .model_kwargs = try helpers.parseJson(a, "{\"temperature\":0.3}"),
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
}

// ---------- LitellmTextbasedModel: request SIN tools ----------

test "LitellmTextbasedModel: body con messages y SIN tools; parse por regex" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_WITH_ACTION} };
    const m = try makeTextbased(a, &fr);
    var ib = exceptions.InterruptBuffer{};

    const msg = try m.query(a, &[_]std.json.Value{}, &ib);

    try std.testing.expectEqual(@as(usize, 1), fr.calls);
    try std.testing.expect(std.mem.endsWith(u8, fr.requests.items[0].url, "/chat/completions"));
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try std.testing.expectEqualStrings("gpt-test", helpers.str(body.object.get("model").?));
    try std.testing.expect(body.object.get("messages") != null);
    // DELTA textbased: no se envían tools
    try std.testing.expect(body.object.get("tools") == null);
    try std.testing.expectEqual(@as(f64, 0.3), helpers.f64v(body.object.get("temperature").?));

    // parse: una acción, SIN tool_call_id (textbased)
    try std.testing.expectEqualStrings("assistant", helpers.str(msg.object.get("role").?));
    const extra = msg.object.get("extra").?;
    const acts = extra.object.get("actions").?;
    try std.testing.expectEqual(@as(usize, 1), acts.array.items.len);
    try std.testing.expectEqualStrings("echo test", helpers.str(acts.array.items[0].object.get("command").?));
    try std.testing.expect(acts.array.items[0].object.get("tool_call_id") == null);
    // hereda query de LitellmModel: response persistida en el mensaje normal
    try std.testing.expect(extra.object.get("response") != null);
    try std.testing.expect(extra.object.get("cost") != null);
    litellm.clearRegisteredCostsForTests();
}

// ---------- errores de formato con el template default textbased ----------

test "FormatError default: 'found 0 actions' / 'found 2 actions' con content null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{ .statuses = &.{ 200, 200, 200 }, .responses = &.{ RESP_NO_ACTION, RESP_TWO_ACTIONS, RESP_NULL_CONTENT } };
    const m = try makeTextbased(a, &fr);
    var ib = exceptions.InterruptBuffer{};

    // sin bloque
    const r1 = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.FormatError, r1);
    try std.testing.expectEqualStrings(
        "Please always provide EXACTLY ONE action in triple backticks, found 0 actions.",
        helpers.str(ib.take().?.messages[0].object.get("content").?),
    );

    // dos bloques
    const r2 = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.FormatError, r2);
    try std.testing.expectEqualStrings(
        "Please always provide EXACTLY ONE action in triple backticks, found 2 actions.",
        helpers.str(ib.take().?.messages[0].object.get("content").?),
    );

    // content null se trata como "" (response.choices[0].message.content or "")
    const r3 = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.FormatError, r3);
    try std.testing.expectEqualStrings(
        "Please always provide EXACTLY ONE action in triple backticks, found 0 actions.",
        helpers.str(ib.take().?.messages[0].object.get("content").?),
    );
    litellm.clearRegisteredCostsForTests();
}

test "FormatError con finish_reason expuesto al template (issue #894)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_LENGTH} };
    const m = try litellm.LitellmTextbasedModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
        .format_error_template = "{% if finish_reason == \"length\" %}TRUNCADO{% else %}MAL{% endif %}",
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};
    const r = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.FormatError, r);
    try std.testing.expectEqualStrings("TRUNCADO", helpers.str(ib.take().?.messages[0].object.get("content").?));
    litellm.clearRegisteredCostsForTests();
}

// ---------- defaults de config y template vars ----------

test "defaults textbased: action_regex y format_error_template en template vars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_WITH_ACTION} };
    const m = try makeTextbased(a, &fr);
    const vars = try m.getTemplateVars(a);
    try std.testing.expectEqualStrings(
        "```mswea_bash_command\\s*\\n(.*?)\\n```",
        helpers.str(vars.object.get("action_regex").?),
    );
    try std.testing.expectEqualStrings(
        "Please always provide EXACTLY ONE action in triple backticks, found {{actions|length}} actions.",
        helpers.str(vars.object.get("format_error_template").?),
    );
}

test "serialize: model_type de LitellmTextbasedModel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_WITH_ACTION} };
    const m = try makeTextbased(a, &fr);
    const s = try m.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.models.litellm_textbased_model.LitellmTextbasedModel",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("model_type").?),
    );
}

// ---------- observaciones textbased: role=user ----------

test "formatObservationMessages: mensajes user con el template renderizado" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .statuses = &.{200}, .responses = &.{RESP_WITH_ACTION} };
    const m = try makeTextbased(a, &fr);
    const message = try helpers.parseJson(a,
        \\{"role":"assistant","content":"x","extra":{"actions":[{"command":"echo test"}]}}
    );
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"salida\n","returncode":0,"exception_info":""}
    )};
    const msgs = try m.formatObservationMessages(a, message, &outputs, null);
    try std.testing.expectEqual(@as(usize, 1), msgs.len);
    try std.testing.expectEqualStrings("user", helpers.str(msgs[0].object.get("role").?));
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(msgs[0].object.get("content").?), "salida") != null);
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(msgs[0].object.get("content").?), "<returncode>0</returncode>") != null);
}

// ---------- OpenRouterTextbasedModel (motor ProviderModel del clon) ----------

test "OpenRouterTextbasedModel: URL/headers correctos, body con usage.include y SIN tools" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "OPENROUTER_API_KEY", "or-key-1" },
        .{ "MSWEA_COST_TRACKING", "ignore_errors" },
    });
    var fr = FakeTransport{ .statuses = &.{ 200, 200 }, .responses = &.{ RESP_WITH_ACTION, RESP_NO_ACTION } };
    const m = try providers.ProviderModel.init(a, .{
        .spec_name = "openrouter_textbased",
        .model_name = "openai/gpt-x",
    }, &env, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};

    const msg = try m.query(a, &[_]std.json.Value{}, &ib);

    // URL chat/completions de openrouter
    try std.testing.expectEqualStrings(
        "https://openrouter.ai/api/v1/chat/completions",
        fr.requests.items[0].url,
    );
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try std.testing.expectEqualStrings("gpt-x", helpers.str(body.object.get("model").?));
    // textbased: SIN tools pero CON usage.include (heredado de OpenRouterModel)
    try std.testing.expect(body.object.get("tools") == null);
    try std.testing.expect(body.object.get("usage").?.object.get("include").? == .bool);
    try std.testing.expect(helpers.boolv(body.object.get("usage").?.object.get("include").?));

    // parse por regex: una acción sin tool_call_id
    const acts = msg.object.get("extra").?.object.get("actions").?;
    try std.testing.expectEqual(@as(usize, 1), acts.array.items.len);
    try std.testing.expectEqualStrings("echo test", helpers.str(acts.array.items[0].object.get("command").?));

    // error de formato con el template default textbased
    const r2 = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.FormatError, r2);
    try std.testing.expectEqualStrings(
        "Please always provide EXACTLY ONE action in triple backticks, found 0 actions.",
        helpers.str(ib.take().?.messages[0].object.get("content").?),
    );

    // serialize con model_type del textbased de openrouter
    const s = try m.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.models.openrouter_textbased_model.OpenRouterTextbasedModel",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("model_type").?),
    );
    litellm.clearRegisteredCostsForTests();
}
