//! CONTRATO unit:litellm-model — clon de minisweagent/models/litellm_model.py
//! (LitellmModel): request OpenAI chat-completions con tools=[BASH_TOOL],
//! preparación de mensajes (sin extra, thinking reordenado, cache control),
//! cálculo de costo con tabla de registro, persistencia de costo+response en
//! FormatError, abort exceptions y reintentos. Transporte HTTP inyectable.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;
const litellm = miniswe.models.litellm;
const cache_control = miniswe.models.cache_control;

const RESP_WITH_TOOLCALL =
    \\{"id":"chatcmpl-1","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":null,
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{\"command\": \"echo hi\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5}}
;

const RESP_TEXT_ONLY =
    \\{"id":"chatcmpl-2","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"solo texto, sin tool calls"},"finish_reason":"stop"}],
    \\ "usage":{"prompt_tokens":1,"completion_tokens":1}}
;

const FakeTransport = struct {
    calls: usize = 0,
    bodies: std.ArrayList([]const u8),
    statuses: []const u16,
    responses: []const []const u8,
    requests: std.ArrayList(litellm.Request) = .empty,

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

fn makeModel(a: std.mem.Allocator, fr: *FakeTransport) !*litellm.LitellmModel {
    return litellm.LitellmModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
        .model_kwargs = try helpers.parseJson(a, "{\"temperature\":0.5,\"drop_params\":true}"),
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
}

// ---------- clasificación de errores HTTP ----------

test "classifyHttpError: mapeo de status a ApiError" {
    try std.testing.expectEqual(litellm.ApiError.unsupported_params_error, litellm.classifyHttpError(400));
    try std.testing.expectEqual(litellm.ApiError.authentication_error, litellm.classifyHttpError(401));
    try std.testing.expectEqual(litellm.ApiError.permission_denied_error, litellm.classifyHttpError(403));
    try std.testing.expectEqual(litellm.ApiError.not_found_error, litellm.classifyHttpError(404));
    try std.testing.expectEqual(litellm.ApiError.timeout_error, litellm.classifyHttpError(408));
    try std.testing.expectEqual(litellm.ApiError.context_window_exceeded_error, litellm.classifyHttpError(413));
    try std.testing.expectEqual(litellm.ApiError.rate_limit_error, litellm.classifyHttpError(429));
    // 426 Upgrade Required (cliproxy: el plan no incluye el modelo) es
    // definitivo: antes caía en internal_server_error y se reintentaba 10
    // veces con espera (~4 min de "Thinking" para un grok sin cuota).
    try std.testing.expectEqual(litellm.ApiError.permission_denied_error, litellm.classifyHttpError(426));
    try std.testing.expectEqual(litellm.ApiError.internal_server_error, litellm.classifyHttpError(500));
    try std.testing.expectEqual(litellm.ApiError.internal_server_error, litellm.classifyHttpError(503));
}

test "isAbortError: la lista de abort_exceptions de LitellmModel" {
    try std.testing.expect(litellm.isAbortError(.unsupported_params_error));
    try std.testing.expect(litellm.isAbortError(.not_found_error));
    try std.testing.expect(litellm.isAbortError(.permission_denied_error));
    try std.testing.expect(litellm.isAbortError(.context_window_exceeded_error));
    try std.testing.expect(litellm.isAbortError(.authentication_error));
    // estos SÍ se reintentan
    try std.testing.expect(!litellm.isAbortError(.rate_limit_error));
    try std.testing.expect(!litellm.isAbortError(.internal_server_error));
    try std.testing.expect(!litellm.isAbortError(.timeout_error));
    try std.testing.expect(!litellm.isAbortError(.api_connection_error));
}

// ---------- URLs y headers ----------

test "providerBaseUrl: prefijos conocidos; override por env" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{});
    try std.testing.expectEqualStrings("https://api.openai.com/v1", litellm.providerBaseUrl("openai/gpt-5", &env));
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1", litellm.providerBaseUrl("anthropic/claude-sonnet-4-5", &env));
    try std.testing.expectEqualStrings("https://openrouter.ai/api/v1", litellm.providerBaseUrl("openrouter/qwen/qwq", &env));
    var env2 = try helpers.makeEnv(a, &[_][2][]const u8{.{ "OPENAI_API_BASE", "http://localhost:1234" }});
    try std.testing.expectEqualStrings("http://localhost:1234", litellm.providerBaseUrl("openai/gpt-5", &env2));
}

test "chatCompletionsUrl y authHeaders" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "https://api.openai.com/v1/chat/completions",
        try litellm.chatCompletionsUrl(a, "https://api.openai.com/v1"),
    );
    try std.testing.expectEqualStrings(
        "http://localhost:1234/v1/chat/completions",
        try litellm.chatCompletionsUrl(a, "http://localhost:1234/v1/"),
    );
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "OPENAI_API_KEY", "sk-test-123" }});
    const h1 = try litellm.authHeaders(a, "openai/gpt-5", &env);
    var found_auth = false;
    for (h1) |h| {
        if (std.mem.eql(u8, h.name, "authorization")) {
            try std.testing.expectEqualStrings("Bearer sk-test-123", h.value);
            found_auth = true;
        }
    }
    try std.testing.expect(found_auth);

    var env2 = try helpers.makeEnv(a, &[_][2][]const u8{.{ "ANTHROPIC_API_KEY", "sk-ant-9" }});
    const h2 = try litellm.authHeaders(a, "anthropic/claude-3", &env2);
    var found_key = false;
    var found_version = false;
    for (h2) |h| {
        if (std.mem.eql(u8, h.name, "x-api-key")) {
            try std.testing.expectEqualStrings("sk-ant-9", h.value);
            found_key = true;
        }
        if (std.mem.eql(u8, h.name, "anthropic-version")) {
            try std.testing.expectEqualStrings("2023-06-01", h.value);
            found_version = true;
        }
    }
    try std.testing.expect(found_key and found_version);
}

// ---------- tabla de costos ----------

test "registerCosts / registeredCostFor / clear" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer litellm.clearRegisteredCostsForTests();
    try litellm.registerCosts(a,
        \\[{"model_name":"mi/modelo","input_cost_per_token":0.001,"output_cost_per_token":0.002}]
    );
    const e = litellm.registeredCostFor("mi/modelo").?;
    try std.testing.expectEqual(@as(f64, 0.001), e.input_cost_per_token);
    try std.testing.expectEqual(@as(f64, 0.002), e.output_cost_per_token);
    try std.testing.expect(litellm.registeredCostFor("otro/modelo") == null);
}

test "el costo usa el precio de lectura de cache, no el input fresco" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    defer litellm.clearRegisteredCostsForTests();
    try litellm.registerCosts(a,
        \\[{"model_name":"cache-test","input_cost_per_token":0.001,
        \\  "output_cost_per_token":0.002,"cache_input_cost_per_token":0.0001}]
    );
    const entry = litellm.registeredCostFor("cache-test").?;
    const cost = litellm.tokenCost(entry, .{
        .prompt = 10_000,
        .cached = 8_000,
        .completion = 100,
    });
    // 2k frescos + 8k cache + 100 salida.
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), cost, 0.000001);
    const no_cache_price = litellm.CostEntry{
        .input_cost_per_token = 0.001,
        .output_cost_per_token = 0.002,
    };
    const conservative = litellm.tokenCost(no_cache_price, .{
        .prompt = 10_000,
        .cached = 8_000,
        .completion = 100,
    });
    // Sin descuento declarado se cobra cache como input: nunca subreportar.
    try std.testing.expectApproxEqAbs(@as(f64, 10.2), conservative, 0.000001);
}

test "litellm_model_registry: carga la tabla desde archivo en el init (litellm_model.py:61-62)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer litellm.clearRegisteredCostsForTests();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const reg_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/registry.json", .{tmp.sub_path[0..]});
    try helpers.writeFile(a, reg_path,
        \\[{"model_name":"test/registry-model","input_cost_per_token":0.001,"output_cost_per_token":0.002}]
    );

    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_WITH_TOOLCALL} };
    const m = try litellm.LitellmModel.init(a, .{
        .model_name = "test/registry-model",
        .litellm_model_registry = reg_path,
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    // el registro del archivo quedó cargado (register_model de litellm)
    try std.testing.expect(litellm.registeredCostFor("test/registry-model") != null);
    var ib = exceptions.InterruptBuffer{};
    const msg = try m.query(a, &[_]std.json.Value{}, &ib);
    // 10*0.001 + 5*0.002 = 0.02, modo estricto (sin ignore_errors)
    try std.testing.expectApproxEqAbs(@as(f64, 0.02), helpers.f64v(msg.object.get("extra").?.object.get("cost").?), 1e-9);
}

test "LITELLM_MODEL_REGISTRY_PATH: default por env (litellm_model.py:32)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer litellm.clearRegisteredCostsForTests();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const reg_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/registry-env.json", .{tmp.sub_path[0..]});
    try helpers.writeFile(a, reg_path,
        \\[{"model_name":"env/model","input_cost_per_token":0.5,"output_cost_per_token":0.0}]
    );

    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "LITELLM_MODEL_REGISTRY_PATH", reg_path }});
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_WITH_TOOLCALL} };
    const m = try litellm.LitellmModel.init(a, .{ .model_name = "env/model" }, &env, .{
        .transport = fr.transport(),
        .sleep_fn = noopSleep,
    });
    try std.testing.expect(litellm.registeredCostFor("env/model") != null);
    var ib = exceptions.InterruptBuffer{};
    const msg = try m.query(a, &[_]std.json.Value{}, &ib);
    // 10*0.5 + 5*0.0 = 5.0
    try std.testing.expectApproxEqAbs(@as(f64, 5.0), helpers.f64v(msg.object.get("extra").?.object.get("cost").?), 1e-9);
}

// ---------- query ----------

test "query: request con model/messages(sin extra)/tools/bash y model_kwargs; mensaje de vuelta completo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{
        .bodies = .empty,
        .statuses = &.{200},
        .responses = &.{RESP_WITH_TOOLCALL},
    };
    const m = try makeModel(a, &fr);
    var ib = exceptions.InterruptBuffer{};

    const messages = [_]std.json.Value{
        try helpers.parseJson(a, "{\"role\":\"system\",\"content\":\"sys\"}"),
        try helpers.parseJson(a,
            \\{"role":"assistant","content":"hola","tool_calls":[],"extra":{"actions":[],"cost":1.0,"response":{}}}
        ),
    };
    const msg = try m.query(a, &messages, &ib);

    // request: body JSON con model, messages sin 'extra', tools con bash, kwargs fusionados
    try std.testing.expectEqual(@as(usize, 1), fr.calls);
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try std.testing.expectEqualStrings("gpt-test", helpers.str(body.object.get("model").?));
    const sent = body.object.get("messages").?.array.items;
    try std.testing.expect(sent[1].object.get("extra") == null);
    try std.testing.expectEqualStrings("hola", helpers.str(sent[1].object.get("content").?));
    try std.testing.expectEqualStrings(
        "bash",
        helpers.str(body.object.get("tools").?.array.items[0].object.get("function").?.object.get("name").?),
    );
    try std.testing.expectEqual(@as(f64, 0.5), helpers.f64v(body.object.get("temperature").?));
    // upstream litellm consume drop_params: no llega a la API
    try std.testing.expect(body.object.get("drop_params") == null);
    // url del request al proveedor
    try std.testing.expect(std.mem.endsWith(u8, fr.requests.items[0].url, "/chat/completions"));

    // mensaje devuelto: actions parseadas + response persistida + cost + timestamp
    try std.testing.expectEqualStrings("assistant", helpers.str(msg.object.get("role").?));
    const extra = msg.object.get("extra").?;
    const acts = extra.object.get("actions").?;
    try std.testing.expectEqual(@as(usize, 1), acts.array.items.len);
    try std.testing.expectEqualStrings("echo hi", helpers.str(acts.array.items[0].object.get("command").?));
    try std.testing.expectEqualStrings("call_1", helpers.str(acts.array.items[0].object.get("tool_call_id").?));
    try std.testing.expect(extra.object.get("response") != null);
    try std.testing.expect(extra.object.get("cost").? == .float);
    try std.testing.expect(extra.object.get("timestamp").? == .float);
}

test "query: costo calculado desde la tabla de registro" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    try litellm.registerCosts(a,
        \\[{"model_name":"paid/model","input_cost_per_token":0.001,"output_cost_per_token":0.002}]
    );
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_WITH_TOOLCALL} };
    const m = try litellm.LitellmModel.init(a, .{ .model_name = "paid/model" }, null, .{
        .transport = fr.transport(),
        .sleep_fn = noopSleep,
    });
    var ib = exceptions.InterruptBuffer{};
    const msg = try m.query(a, &[_]std.json.Value{}, &ib);
    // 10*0.001 + 5*0.002 = 0.02
    try std.testing.expectApproxEqAbs(@as(f64, 0.02), helpers.f64v(msg.object.get("extra").?.object.get("cost").?), 1e-9);
    litellm.clearRegisteredCostsForTests();
}

test "costo: modelo sin registro lanza CostCalculationError salvo ignore_errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_WITH_TOOLCALL} };
    const strict = try litellm.LitellmModel.init(a, .{ .model_name = "desconocido/model" }, null, .{
        .transport = fr.transport(),
        .sleep_fn = noopSleep,
    });
    const resp = try helpers.parseJson(a, RESP_WITH_TOOLCALL);
    try std.testing.expectError(error.CostCalculationError, strict.calculateCost(a, resp));
    try std.testing.expect(std.mem.startsWith(u8, strict.lastCostError(), "Error calculating cost for model desconocido/model"));
    try std.testing.expect(std.mem.indexOf(u8, strict.lastCostError(), "perhaps it's not registered?") != null);

    const lax = try litellm.LitellmModel.init(a, .{ .model_name = "desconocido/model", .cost_tracking = "ignore_errors" }, null, .{
        .transport = fr.transport(),
        .sleep_fn = noopSleep,
    });
    try std.testing.expectEqual(@as(f64, 0), try lax.calculateCost(a, resp));
    litellm.clearRegisteredCostsForTests();
}

test "query: respuesta sin tool_calls -> FormatError con costo y response persistidos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_TEXT_ONLY} };
    const m = try makeModel(a, &fr);
    var ib = exceptions.InterruptBuffer{};
    const r = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.FormatError, r);
    const interrupt = ib.take().?;
    const fe = interrupt.messages[0];
    try std.testing.expectEqualStrings("user", helpers.str(fe.object.get("role").?));
    // template default "{{ error }}" -> el mensaje exacto
    try std.testing.expectEqualStrings(
        "No tool calls found in the response. Every response MUST include at least one tool call.",
        helpers.str(fe.object.get("content").?),
    );
    const extra = fe.object.get("extra").?;
    try std.testing.expectEqualStrings("FormatError", helpers.str(extra.object.get("interrupt_type").?));
    // la llamada fue facturada antes del parseo: costo y respuesta persistidos
    try std.testing.expect(extra.object.get("cost") != null);
    try std.testing.expect(extra.object.get("response") != null);
    try std.testing.expectEqualStrings("solo texto, sin tool calls", helpers.str(extra.object.get("response").?.object.get("choices").?.array.items[0].object.get("message").?.object.get("content").?));
    litellm.clearRegisteredCostsForTests();
}

test "prepareMessagesForApi: quita extra, reordena thinking y aplica cache_control" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_WITH_TOOLCALL} };
    const m = try litellm.LitellmModel.init(a, .{
        .model_name = "anthropic/claude-test",
        .cost_tracking = "ignore_errors",
        .set_cache_control = "default_end",
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });

    const src = try helpers.parseJson(a,
        \\[
        \\  {"role":"user","content":"u1"},
        \\  {"role":"assistant","content":[{"type":"text","text":"r"},{"type":"thinking","thinking":"t"}],"extra":{"x":1}},
        \\  {"role":"user","content":"u2"}
        \\]
    );
    const out = try m.prepareMessagesForApi(a, src.array.items);
    // sin 'extra'
    for (out) |o| try std.testing.expect(o.object.get("extra") == null);
    // thinking reordenado al frente en assistant
    const content = out[1].object.get("content").?;
    try std.testing.expectEqualStrings("thinking", helpers.str(content.array.items[0].object.get("type").?));
    // cache control solo en el último (default_end)
    const last = out[2].object.get("content").?;
    try std.testing.expect(last == .array);
    try std.testing.expect(last.array.items[0].object.get("cache_control") != null);
    try std.testing.expect(out[0].object.get("content").? == .string);
    litellm.clearRegisteredCostsForTests();
}

test "prepareMessagesForApi: el system prompt del arnés lleva su propio cache_control" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_WITH_TOOLCALL} };
    const m = try litellm.LitellmModel.init(a, .{
        .model_name = "anthropic/claude-test",
        .cost_tracking = "ignore_errors",
        .set_cache_control = "default_end",
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });

    const src = try helpers.parseJson(a, "[{\"role\":\"system\",\"content\":\"reglas del arnés\"},{\"role\":\"user\",\"content\":\"u1\"}]");
    const out = try m.prepareMessagesForApi(a, src.array.items);
    try std.testing.expectEqual(@as(usize, 2), out.len);
    // Cabeza: el system prompt gana su punto de cache.
    const head = out[0].object.get("content").?;
    try std.testing.expect(head == .array);
    try std.testing.expect(head.array.items[0].object.get("cache_control") != null);
    // Cola: como siempre.
    const tail = out[1].object.get("content").?;
    try std.testing.expect(tail == .array);
    try std.testing.expect(tail.array.items[0].object.get("cache_control") != null);
    litellm.clearRegisteredCostsForTests();
}

test "reintentos: 500 se reintenta; 401 aborta de inmediato" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    // dos 500 y luego éxito
    var fr = FakeTransport{
        .bodies = .empty,
        .statuses = &.{ 500, 500, 200 },
        .responses = &.{ "{}", "{}", RESP_WITH_TOOLCALL },
    };
    const m = try makeModel(a, &fr);
    var ib = exceptions.InterruptBuffer{};
    const msg = try m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectEqualStrings("echo hi", helpers.str(msg.object.get("extra").?.object.get("actions").?.array.items[0].object.get("command").?));
    try std.testing.expectEqual(@as(usize, 3), fr.calls);

    // 401: abort sin reintento
    var fr2 = FakeTransport{ .bodies = .empty, .statuses = &.{401}, .responses = &.{"{\"error\":\"bad key\"}"} };
    const m2 = try makeModel(a, &fr2);
    var ib2 = exceptions.InterruptBuffer{};
    const r2 = m2.query(a, &[_]std.json.Value{}, &ib2);
    try std.testing.expectError(error.AuthenticationError, r2);
    try std.testing.expectEqual(@as(usize, 1), fr2.calls);
    litellm.clearRegisteredCostsForTests();
}

test "AuthenticationError lleva el sufijo de ayuda de mini-extra (litellm_model.py)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{401}, .responses = &.{"{\"error\":{\"message\":\"bad key\"}}"} };
    const m = try makeModel(a, &fr);
    var ib = exceptions.InterruptBuffer{};
    const r = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.AuthenticationError, r);
    // Python: e.message += " You can permanently set your API key with `mini-extra config set KEY VALUE`."
    const hint = m.lastAuthErrorText();
    try std.testing.expect(std.mem.indexOf(
        u8,
        hint,
        " You can permanently set your API key with `mini-extra config set KEY VALUE`.",
    ) != null);
    litellm.clearRegisteredCostsForTests();
}

test "interface() y defaults de templates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("{{ error }}", litellm.DEFAULT_FORMAT_ERROR_TEMPLATE);
    try std.testing.expectEqualStrings(
        "{% if output.exception_info %}<exception>{{output.exception_info}}</exception>\n{% endif %}<returncode>{{output.returncode}}</returncode>\n<output>\n{{output.output}}</output>",
        litellm.DEFAULT_OBSERVATION_TEMPLATE,
    );
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_WITH_TOOLCALL} };
    const m = try makeModel(a, &fr);
    const iface = m.interface();
    _ = try iface.serialize(a);
    _ = try iface.getTemplateVars(a);
    const vars = try iface.getTemplateVars(a);
    try std.testing.expectEqualStrings("openai/gpt-test", helpers.str(vars.object.get("model_name").?));
    litellm.clearRegisteredCostsForTests();
}

test "serialize: model_type de LitellmModel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_WITH_TOOLCALL} };
    const m = try makeModel(a, &fr);
    const s = try m.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.models.litellm_model.LitellmModel",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("model_type").?),
    );
    litellm.clearRegisteredCostsForTests();
}

test "search_tool=grepy manda DOS tools: bash y Grepy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_WITH_TOOLCALL} };
    var model = try litellm.LitellmModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
        .search_tool = .grepy,
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    const msgs = [_]std.json.Value{try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"hola\"}")};
    var ib = exceptions.InterruptBuffer{};
    _ = try model.query(a, &msgs, &ib);
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    const tools = body.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), tools.len);
    try std.testing.expectEqualStrings("bash", helpers.str(tools[0].object.get("function").?.object.get("name").?));
    try std.testing.expectEqualStrings("Grepy", helpers.str(tools[1].object.get("function").?.object.get("name").?));
}

test "search_tool=bash explicito sigue mandando UN solo tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_WITH_TOOLCALL} };
    var model = try litellm.LitellmModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    const msgs = [_]std.json.Value{try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"hola\"}")};
    var ib = exceptions.InterruptBuffer{};
    _ = try model.query(a, &msgs, &ib);
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try std.testing.expectEqual(@as(usize, 1), body.object.get("tools").?.array.items.len);
}

// ---------- effort: tiene que VIAJAR en el request ----------
// Bug real: la fábrica del TUI ponía reasoning_effort en el nivel superior de
// la config y nadie lo leía; el request a cliproxy no lo llevaba. Opus 5-5
// "xhigh" respondía en 1.7 s / 87 tokens; con reasoning_effort=xhigh tarda
// 24.7 s / 3094 tokens (medido contra el gateway real).

test "effort: configWithReasoningEffort lo pone en model_kwargs sin mutar la config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try helpers.parseJson(a, "{\"model_class\":\"litellm\",\"model_kwargs\":{\"temperature\":0.5}}");
    const cfg = try miniswe.models.configWithReasoningEffort(a, base, "xhigh");
    try std.testing.expectEqualStrings("xhigh", helpers.str(cfg.object.get("model_kwargs").?.object.get("reasoning_effort").?));
    try std.testing.expectEqual(@as(f64, 0.5), helpers.f64v(cfg.object.get("model_kwargs").?.object.get("temperature").?));
    // Nada en el nivel superior (ahí nadie lo lee).
    try std.testing.expect(cfg.object.get("reasoning_effort") == null);
    // La config original queda intacta.
    try std.testing.expect(base.object.get("model_kwargs").?.object.get("reasoning_effort") == null);
    // auto = dejar el default del proveedor: se quita.
    const auto = try miniswe.models.configWithReasoningEffort(a, cfg, "auto");
    try std.testing.expect(auto.object.get("model_kwargs").?.object.get("reasoning_effort") == null);
    // Sin model_kwargs previos también funciona.
    const bare = try miniswe.models.configWithReasoningEffort(a, try helpers.parseJson(a, "{}"), "low");
    try std.testing.expectEqualStrings("low", helpers.str(bare.object.get("model_kwargs").?.object.get("reasoning_effort").?));
}

test "effort: el request al gateway lleva reasoning_effort" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var fr = FakeTransport{ .bodies = .empty, .statuses = &.{200}, .responses = &.{RESP_WITH_TOOLCALL} };
    var env = try helpers.makeEnv(a, &[_][2][]const u8{ .{ "MSWEA_COST_TRACKING", "ignore_errors" }, .{ "MSWEA_SEARCH_TOOL", "bash" } });
    const base = try helpers.parseJson(a, "{\"model_class\":\"litellm\",\"cost_tracking\":\"ignore_errors\"}");
    const cfg = try miniswe.models.configWithReasoningEffort(a, base, "xhigh");
    const model = try miniswe.models.getModel(a, "claude-opus-5-5", &cfg, &env, .{});
    switch (model) {
        .litellm => |lm| lm.runtime = .{ .transport = fr.transport(), .sleep_fn = noopSleep },
        else => return error.TestUnexpectedResult,
    }
    var ib = exceptions.InterruptBuffer{};
    const messages = [_]std.json.Value{try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"hola\"}")};
    _ = try model.query(a, &messages, &ib);
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try std.testing.expectEqualStrings("xhigh", helpers.str(body.object.get("reasoning_effort").?));
}

test "model_kwargs: api_base/api_key/num_retries viajan y reasoning_content se conserva" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const response =
        \\{"id":"x","object":"chat.completion","created":0,"model":"fake",
        \\ "choices":[{"index":0,"message":{"role":"assistant","content":"visible","reasoning_content":"privado","tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{\"command\":\"echo hi\"}"}}]},"finish_reason":"tool_calls"}],
        \\ "usage":{"prompt_tokens":10,"completion_tokens":5}}
    ;
    var fr = FakeTransport{
        .bodies = .empty,
        .statuses = &.{200},
        .responses = &.{response},
    };
    const m = try litellm.LitellmModel.init(a, .{
        .model_name = "gemini/fake",
        .cost_tracking = "ignore_errors",
        .model_kwargs = try helpers.parseJson(
            a,
            "{\"api_base\":\"http://127.0.0.1:20162/v1/\",\"api_key\":\"custom-key\",\"num_retries\":2,\"temperature\":0.2}",
        ),
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};
    const msg = try m.query(a, &[_]std.json.Value{}, &ib);

    try std.testing.expectEqualStrings(
        "http://127.0.0.1:20162/v1/chat/completions",
        fr.requests.items[0].url,
    );
    try std.testing.expectEqualStrings("Bearer custom-key", fr.requests.items[0].headers[0].value);
    try std.testing.expect(std.mem.indexOf(u8, fr.bodies.items[0], "\"api_base\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, fr.bodies.items[0], "\"api_key\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, fr.bodies.items[0], "\"num_retries\"") == null);
    const sent_body = try helpers.parseJson(a, fr.bodies.items[0]);
    try std.testing.expectApproxEqAbs(
        @as(f64, 0.2),
        helpers.f64v(sent_body.object.get("temperature").?),
        1e-9,
    );
    try std.testing.expectEqualStrings("privado", helpers.str(msg.object.get("reasoning_content").?));
    try std.testing.expectEqualStrings("visible", helpers.str(msg.object.get("content").?));
}

test "model_kwargs: num_retries limita los intentos de reintentos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fr = FakeTransport{
        .bodies = .empty,
        .statuses = &.{ 500, 200 },
        .responses = &.{ RESP_WITH_TOOLCALL, RESP_WITH_TOOLCALL },
    };
    const m = try litellm.LitellmModel.init(a, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
        .model_kwargs = try helpers.parseJson(a, "{\"num_retries\":1}"),
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};
    try std.testing.expectError(error.InternalServerError, m.query(a, &[_]std.json.Value{}, &ib));
    try std.testing.expectEqual(@as(usize, 1), fr.calls);
}

test "quota 429: solo los codigos de cuota abortan, no cualquier 1113 en el body" {
    try std.testing.expect(litellm.isZaiQuotaExhausted("{\"error\":{\"code\":1113,\"message\":\"quota\"}}"));
    try std.testing.expect(litellm.isZaiQuotaExhausted("{\"error\":{\"type\":\"1308\",\"message\":\"plan window\"}}"));
    try std.testing.expect(litellm.isZaiQuotaExhausted("{\"error\":{\"message\":\"insufficient_quota\"}}"));
    try std.testing.expect(!litellm.isZaiQuotaExhausted("{\"id\":\"request-1113\",\"error\":{\"code\":1302}}"));
    try std.testing.expect(!litellm.isZaiQuotaExhausted("{\"error\":{\"message\":\"rate limit\"}}"));
}
