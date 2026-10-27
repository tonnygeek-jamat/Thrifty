//! CONTRATO unit:providers — clon de la capa de modelos alternativos:
//! minisweagent/models/openrouter_model.py (+textbased/response),
//! requesty_model.py, portkey_model.py y portkey_response_model.py.
//! Decisión de diseño (PLAN.md): todos hablan el protocolo OpenAI via el
//! cliente litellm del clon; este contrato fija los DELTAS exactos por
//! proveedor (URLs, headers, usage.include, fuente de costo, abort lists,
//! mensajes de error exactos y requisitos de init).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const providers = miniswe.models.providers;

// ---------- tabla de especificaciones ----------

test "openrouter: URL chat/completions, Bearer OPENROUTER_API_KEY, usage.include" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const spec = try providers.specFor("openrouter");
    try std.testing.expectEqualStrings("https://openrouter.ai/api/v1/chat/completions", spec.base_url);
    try std.testing.expectEqualStrings("OPENROUTER_API_KEY", spec.auth_env);
    try std.testing.expect(spec.auth_style == .bearer);
    try std.testing.expect(spec.usage_include);
    try std.testing.expect(spec.cost_source == .usage_cost);
    try std.testing.expect(!spec.requires_key_at_init);
    try std.testing.expect(spec.extra_headers.len == 0);
    _ = a;
}

test "openrouter_response: URL /responses y SIN usage.include ni cache control" {
    const spec = try providers.specFor("openrouter_response");
    try std.testing.expectEqualStrings("https://openrouter.ai/api/v1/responses", spec.base_url);
    try std.testing.expect(!spec.usage_include);
    // flattening stateless: sin reorder de thinking ni cache control
    try std.testing.expect(!spec.applies_cache_control);
}

test "openrouter_textbased: sin tools en el payload; regex y template default de texto" {
    const spec = try providers.specFor("openrouter_textbased");
    try std.testing.expect(!spec.sends_tools);
    try std.testing.expectEqualStrings(
        "```mswea_bash_command\\s*\\n(.*?)\\n```",
        spec.default_action_regex.?,
    );
    try std.testing.expectEqualStrings(
        "Please always provide EXACTLY ONE action in triple backticks, found {{actions|length}} actions.",
        spec.default_format_error_template.?,
    );
}

test "requesty: URL propia, headers HTTP-Referer y X-Title, SIN usage.include" {
    const spec = try providers.specFor("requesty");
    try std.testing.expectEqualStrings("https://router.requesty.ai/v1/chat/completions", spec.base_url);
    try std.testing.expectEqualStrings("REQUESTY_API_KEY", spec.auth_env);
    try std.testing.expect(!spec.usage_include);
    try std.testing.expect(!spec.requires_key_at_init);
    // los dos headers extra INCONDICIONALES (en requesty, NO en openrouter)
    var found_referer = false;
    var found_title = false;
    for (spec.extra_headers) |h| {
        if (std.mem.eql(u8, h.name, "HTTP-Referer")) {
            try std.testing.expectEqualStrings("https://github.com/SWE-agent/mini-swe-agent", h.value);
            found_referer = true;
        }
        if (std.mem.eql(u8, h.name, "X-Title")) {
            try std.testing.expectEqualStrings("mini-swe-agent", h.value);
            found_title = true;
        }
    }
    try std.testing.expect(found_referer and found_title);
    // sin campo cost_tracking: el costo cero es error SIEMPRE (retryable)
    try std.testing.expect(!spec.has_cost_tracking);
}

test "portkey: PORTKEY_API_KEY requerido al init; portkey_response sin provider" {
    const spec = try providers.specFor("portkey");
    try std.testing.expect(spec.requires_key_at_init);
    try std.testing.expectEqualStrings("PORTKEY_API_KEY", spec.auth_env);
    try std.testing.expect(spec.has_cost_tracking);
    const spec_r = try providers.specFor("portkey_response");
    try std.testing.expect(spec_r.requires_key_at_init);
    try std.testing.expect(spec_r.cost_source == .token_table_strict_positive);
    // portkey_response NO tiene opción provider
    try std.testing.expect(spec_r.supports_provider == false);
    try std.testing.expect(spec.supports_provider);
}

test "spec de atajo desconocido lanza UnknownProvider" {
    try std.testing.expectError(error.UnknownProvider, providers.specFor("bogus"));
}

// ---------- mensajes de error exactos ----------

test "authErrorText: hint mini-extra config set con el env var del proveedor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const openrouter = try providers.authErrorText(a, "openrouter");
    try std.testing.expect(std.mem.indexOf(u8, openrouter, "Authentication failed.") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        openrouter,
        "You can permanently set your API key with `mini-extra config set OPENROUTER_API_KEY YOUR_KEY`.",
    ) != null);
    const requesty = try providers.authErrorText(a, "requesty");
    try std.testing.expect(std.mem.indexOf(
        u8,
        requesty,
        "You can permanently set your API key with `mini-extra config set REQUESTY_API_KEY YOUR_KEY`.",
    ) != null);
}

test "zeroCostErrorText: openrouter vs requesty (requesty sin escape hatch)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const or_text = try providers.zeroCostErrorText(a, "openrouter", "mi/modelo");
    try std.testing.expect(std.mem.startsWith(
        u8,
        or_text,
        "No valid cost information available from OpenRouter API for model mi/modelo",
    ));
    try std.testing.expect(std.mem.indexOf(u8, or_text, "MSWEA_COST_TRACKING='ignore_errors'") != null);

    // requesty: mensaje exacto, SIN cost_tracking escape (excepción retryable)
    const rq_text = try providers.zeroCostErrorText(a, "requesty", "mi/modelo");
    try std.testing.expectEqualStrings(
        "No cost information available from Requesty API for model mi/modelo. Cost tracking is required but not provided by the API response.",
        rq_text,
    );
}

test "portkeyApiKeyErrorText: mensaje exacto de init sin PORTKEY_API_KEY" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msg = try providers.portkeyApiKeyErrorText(a);
    try std.testing.expect(std.mem.startsWith(u8, msg, "Portkey API key is required."));
    try std.testing.expect(std.mem.indexOf(u8, msg, "Set it via the PORTKEY_API_KEY environment variable.") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        msg,
        "You can permanently set it with `mini-extra config set PORTKEY_API_KEY YOUR_KEY`.",
    ) != null);
}

// ---------- client init de portkey ----------

test "portkeyClientConfig: virtual_key (env) gana sobre provider (config)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // sin virtual key: provider del config se envía
    var env1 = try helpers.makeEnv(a, &[_][2][]const u8{.{ "PORTKEY_API_KEY", "pk-1" }});
    const cfg1 = try helpers.parseJson(a, "{\"provider\":\"anthropic\"}");
    const c1 = try providers.portkeyClientConfig(a, cfg1, &env1);
    try std.testing.expectEqualStrings("pk-1", c1.api_key);
    try std.testing.expect(c1.virtual_key == null);
    try std.testing.expectEqualStrings("anthropic", c1.provider.?);

    // con virtual key: el provider NO se envía
    var env2 = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "PORTKEY_API_KEY", "pk-1" },
        .{ "PORTKEY_VIRTUAL_KEY", "vk-1" },
    });
    const cfg2 = try helpers.parseJson(a, "{\"provider\":\"anthropic\"}");
    const c2 = try providers.portkeyClientConfig(a, cfg2, &env2);
    try std.testing.expectEqualStrings("vk-1", c2.virtual_key.?);
    try std.testing.expect(c2.provider == null);
}

// ---------- abort lists por clase ----------

test "abort lists: openrouter/requesty abortan en auth; portkey en TypeError/ValueError" {
    try std.testing.expect(providers.isAbortError("openrouter", error.AuthenticationError));
    try std.testing.expect(!providers.isAbortError("openrouter", error.RateLimitError));
    try std.testing.expect(!providers.isAbortError("openrouter", error.ApiError));
    try std.testing.expect(providers.isAbortError("requesty", error.AuthenticationError));
    // requesty: su error de costo cero es RETRYABLE (no está en abort)
    try std.testing.expect(!providers.isAbortError("requesty", error.ApiError));
    // portkey (ambos): sin abort de auth; TypeError/ValueError sí abortan
    try std.testing.expect(!providers.isAbortError("portkey", error.AuthenticationError));
    try std.testing.expect(providers.isAbortError("portkey", error.TypeError));
    try std.testing.expect(providers.isAbortError("portkey", error.ValueError));
    try std.testing.expect(providers.isAbortError("portkey_response", error.ValueError));
}

// ===========================================================================
// Motor a nivel modelo (ProviderModel): query real contra Transport falso.
// Espejo de tests/models/test_openrouter_model.py y test_portkey_model.py.
// ===========================================================================

const litellm = miniswe.models.litellm;
const exceptions = miniswe.exceptions;

const RESP_OK =
    \\{"id":"chatcmpl-1","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":null,
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{\"command\": \"echo hi\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5,"cost":0.5}}
;

const RESP_ZERO_COST =
    \\{"id":"chatcmpl-2","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":null,
    \\   "tool_calls":[{"id":"call_2","type":"function","function":{"name":"bash","arguments":"{\"command\": \"ls\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5,"cost":0.0}}
;

const RESP_PORTKEY_TOKENS =
    \\{"id":"chatcmpl-3","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":null,
    \\   "tool_calls":[{"id":"call_3","type":"function","function":{"name":"bash","arguments":"{\"command\": \"pwd\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":50,"completion_tokens":40,"total_tokens":100}}
;

const RESP_PORTKEY_NULL_PROMPT =
    \\{"id":"chatcmpl-4","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":null,
    \\   "tool_calls":[{"id":"call_4","type":"function","function":{"name":"bash","arguments":"{\"command\": \"ls\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":null,"completion_tokens":5,"total_tokens":5}}
;

const RESP_RESPONSE_API =
    \\{"id":"resp_1","object":"response","created":0,"model":"fake","status":"completed",
    \\ "output":[{"type":"function_call","id":"call_r1","call_id":"call_r1","name":"bash","arguments":"{\"command\": \"echo hi\"}"}],
    \\ "usage":{"input_tokens":10,"output_tokens":5}}
;

const ModelTransport = struct {
    calls: usize = 0,
    network_failures: usize = 0,
    bodies: std.ArrayList([]const u8) = .empty,
    requests: std.ArrayList(litellm.Request) = .empty,
    statuses: []const u16,
    responses: []const []const u8,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        const self: *ModelTransport = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.network_failures >= self.calls) return error.NetworkError;
        try self.bodies.append(alloc, try alloc.dupe(u8, req.body));
        try self.requests.append(alloc, req);
        const i = self.calls - self.network_failures - 1;
        return .{ .status = self.statuses[i], .body = self.responses[i] };
    }

    fn transport(self: *ModelTransport) litellm.Transport {
        return .{ .ctx = self, .call = call };
    }
};

fn noopSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

// ---------- openrouter model-level ----------

test "ProviderModel openrouter: query con tools+usage.include; costo desde usage.cost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "OPENROUTER_API_KEY", "or-key-1" },
        .{ "MSWEA_COST_TRACKING", "ignore_errors" },
    });
    var fr = ModelTransport{ .statuses = &.{200}, .responses = &.{RESP_OK} };
    const m = try providers.ProviderModel.init(a, .{
        .spec_name = "openrouter",
        .model_name = "openai/gpt-x",
    }, &env, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};

    const msg = try m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectEqual(@as(usize, 1), fr.calls);
    try std.testing.expectEqualStrings("https://openrouter.ai/api/v1/chat/completions", fr.requests.items[0].url);
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    // tools PRESENTE en el chat de openrouter (openrouter_model.py:72)
    try std.testing.expectEqualStrings(
        "bash",
        helpers.str(body.object.get("tools").?.array.items[0].object.get("function").?.object.get("name").?),
    );
    try std.testing.expect(helpers.boolv(body.object.get("usage").?.object.get("include").?));
    // costo directo de usage.cost
    try std.testing.expectEqual(@as(f64, 0.5), helpers.f64v(msg.object.get("extra").?.object.get("cost").?));
    // mensaje = choices[0].message + extra (con response completa y timestamp)
    try std.testing.expectEqualStrings("assistant", helpers.str(msg.object.get("role").?));
    try std.testing.expect(msg.object.get("extra").?.object.get("response") != null);
    try std.testing.expect(msg.object.get("extra").?.object.get("timestamp").? == .float);
}

test "ProviderModel openrouter: costo cero estricto lanza; ignore_errors devuelve 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "OPENROUTER_API_KEY", "or-key-1" }});
    var fr = ModelTransport{ .statuses = &.{200}, .responses = &.{RESP_ZERO_COST} };
    const m = try providers.ProviderModel.init(a, .{
        .spec_name = "openrouter",
        .model_name = "openai/gpt-x",
    }, &env, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};
    const r = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.CostCalculationError, r);
    try std.testing.expect(std.mem.startsWith(u8, m.lastCostError(), "No valid cost information available from OpenRouter API for model openai/gpt-x"));

    var env2 = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "OPENROUTER_API_KEY", "or-key-1" },
        .{ "MSWEA_COST_TRACKING", "ignore_errors" },
    });
    var fr2 = ModelTransport{ .statuses = &.{200}, .responses = &.{RESP_ZERO_COST} };
    const m2 = try providers.ProviderModel.init(a, .{
        .spec_name = "openrouter",
        .model_name = "openai/gpt-x",
    }, &env2, .{ .transport = fr2.transport(), .sleep_fn = noopSleep });
    var ib2 = exceptions.InterruptBuffer{};
    const msg2 = try m2.query(a, &[_]std.json.Value{}, &ib2);
    try std.testing.expectEqual(@as(f64, 0), helpers.f64v(msg2.object.get("extra").?.object.get("cost").?));
}

test "ProviderModel openrouter: textos de error exactos (429/500/red) y 401 aborta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "OPENROUTER_API_KEY", "or-key-1" },
        .{ "MSWEA_COST_TRACKING", "ignore_errors" },
    });

    // 429 se reintenta y luego funciona; el texto del error queda registrado
    var fr = ModelTransport{ .statuses = &.{ 429, 200 }, .responses = &.{ "{}", RESP_OK } };
    const m = try providers.ProviderModel.init(a, .{
        .spec_name = "openrouter",
        .model_name = "openai/gpt-x",
    }, &env, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};
    _ = try m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectEqual(@as(usize, 2), fr.calls);
    try std.testing.expectEqualStrings("Rate limit exceeded", m.lastProviderErrorText());

    // 500: "HTTP {status}: {body}"
    var fr2 = ModelTransport{ .statuses = &.{ 500, 200 }, .responses = &.{ "{\"error\":\"boom\"}", RESP_OK } };
    const m2 = try providers.ProviderModel.init(a, .{
        .spec_name = "openrouter",
        .model_name = "openai/gpt-x",
    }, &env, .{ .transport = fr2.transport(), .sleep_fn = noopSleep });
    var ib2 = exceptions.InterruptBuffer{};
    _ = try m2.query(a, &[_]std.json.Value{}, &ib2);
    try std.testing.expectEqualStrings("HTTP 500: {\"error\":\"boom\"}", m2.lastProviderErrorText());

    // fallo de red: "Request failed: ..." (requests.exceptions.RequestException)
    var fr3 = ModelTransport{ .network_failures = 1, .statuses = &.{200}, .responses = &.{RESP_OK} };
    const m3 = try providers.ProviderModel.init(a, .{
        .spec_name = "openrouter",
        .model_name = "openai/gpt-x",
    }, &env, .{ .transport = fr3.transport(), .sleep_fn = noopSleep });
    var ib3 = exceptions.InterruptBuffer{};
    _ = try m3.query(a, &[_]std.json.Value{}, &ib3);
    try std.testing.expect(std.mem.startsWith(u8, m3.lastProviderErrorText(), "Request failed: "));

    // 401 aborta de inmediato (sin reintento) con error de autenticación
    var fr4 = ModelTransport{ .statuses = &.{401}, .responses = &.{"{\"error\":\"nope\"}"} };
    const m4 = try providers.ProviderModel.init(a, .{
        .spec_name = "openrouter",
        .model_name = "openai/gpt-x",
    }, &env, .{ .transport = fr4.transport(), .sleep_fn = noopSleep });
    var ib4 = exceptions.InterruptBuffer{};
    const r4 = m4.query(a, &[_]std.json.Value{}, &ib4);
    try std.testing.expectError(error.AuthenticationError, r4);
    try std.testing.expectEqual(@as(usize, 1), fr4.calls);
}

// ---------- portkey model-level: override de nombre litellm + reconciliación ----------

test "ProviderModel portkey: init sin PORTKEY_API_KEY lanza ValueError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{});
    var fr = ModelTransport{ .statuses = &.{}, .responses = &.{} };
    const r = providers.ProviderModel.init(a, .{
        .spec_name = "portkey",
        .model_name = "mi/modelo",
    }, &env, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    try std.testing.expectError(error.ValueError, r);
}

test "ProviderModel portkey: body lleva tools; costo usa litellm_model_name_override" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    try litellm.registerCosts(a,
        \\[{"model_name":"override/model","input_cost_per_token":0.001,"output_cost_per_token":0.002}]
    );
    var env = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "PORTKEY_API_KEY", "pk-1" },
        .{ "MSWEA_COST_TRACKING", "ignore_errors" },
    });
    var fr = ModelTransport{ .statuses = &.{200}, .responses = &.{RESP_PORTKEY_TOKENS} };
    const m = try providers.ProviderModel.init(a, .{
        .spec_name = "portkey",
        .model_name = "portkey/modelo",
        .litellm_model_name_override = "override/model",
        .provider = "anthropic",
    }, &env, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};

    const msg = try m.query(a, &[_]std.json.Value{}, &ib);

    // el body SIEMPRE usa el model_name del config (el override es solo para costo)
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try std.testing.expectEqualStrings("modelo", helpers.str(body.object.get("model").?));
    try std.testing.expectEqualStrings(
        "bash",
        helpers.str(body.object.get("tools").?.array.items[0].object.get("function").?.object.get("name").?),
    );
    // reconciliación de tokens (portkey_model.py:186-194): total 100, prompt 50,
    // completion 40 -> 100-50-40 != 0 -> prompt = 100 - 40 = 60
    // costo = 60*0.001 + 40*0.002 = 0.14 con la tabla del OVERRIDE
    try std.testing.expectApproxEqAbs(@as(f64, 0.14), helpers.f64v(msg.object.get("extra").?.object.get("cost").?), 1e-9);

    // config serializado expone provider y litellm_model_name_override
    const s = try m.serialize(a);
    const mc = s.object.get("info").?.object.get("config").?.object.get("model").?;
    try std.testing.expectEqualStrings("anthropic", helpers.str(mc.object.get("provider").?));
    try std.testing.expectEqualStrings("override/model", helpers.str(mc.object.get("litellm_model_name_override").?));
    litellm.clearRegisteredCostsForTests();
}

test "ProviderModel portkey: prompt_tokens null se trata como 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    try litellm.registerCosts(a,
        \\[{"model_name":"pk/model","input_cost_per_token":0.001,"output_cost_per_token":0.002}]
    );
    var env = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "PORTKEY_API_KEY", "pk-1" },
        .{ "MSWEA_COST_TRACKING", "ignore_errors" },
    });
    var fr = ModelTransport{ .statuses = &.{200}, .responses = &.{RESP_PORTKEY_NULL_PROMPT} };
    const m = try providers.ProviderModel.init(a, .{
        .spec_name = "portkey",
        .model_name = "pk/model",
    }, &env, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};
    const msg = try m.query(a, &[_]std.json.Value{}, &ib);
    // prompt null -> 0; total 5 - 0 - 5 == 0 -> sin reconciliación; 0*0.001 + 5*0.002 = 0.01
    try std.testing.expectApproxEqAbs(@as(f64, 0.01), helpers.f64v(msg.object.get("extra").?.object.get("cost").?), 1e-9);
    litellm.clearRegisteredCostsForTests();
}

// ---------- portkey_response / openrouter_response: formato Responses API ----------

test "ProviderModel portkey_response: endpoint /responses con input+tools; costo strict positivo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    try litellm.registerCosts(a,
        \\[{"model_name":"pk/resp","input_cost_per_token":0.001,"output_cost_per_token":0.002}]
    );
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "PORTKEY_API_KEY", "pk-1" }});
    var fr = ModelTransport{ .statuses = &.{200}, .responses = &.{RESP_RESPONSE_API} };
    const m = try providers.ProviderModel.init(a, .{
        .spec_name = "portkey_response",
        .model_name = "pk/resp",
    }, &env, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};

    const msg = try m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expect(std.mem.endsWith(u8, fr.requests.items[0].url, "/responses"));
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try std.testing.expect(body.object.get("input") != null);
    try std.testing.expect(body.object.get("messages") == null);
    try std.testing.expectEqualStrings("bash", helpers.str(body.object.get("tools").?.array.items[0].object.get("name").?));
    // costo estricto > 0 desde la tabla de tokens: 10*0.001 + 5*0.002
    try std.testing.expectApproxEqAbs(@as(f64, 0.02), helpers.f64v(msg.object.get("extra").?.object.get("cost").?), 1e-9);
    // mensaje normal = dump del response, SIN response duplicada en extra
    try std.testing.expectEqualStrings("response", helpers.str(msg.object.get("object").?));
    try std.testing.expect(msg.object.get("extra").?.object.get("response") == null);
    litellm.clearRegisteredCostsForTests();
}

test "ProviderModel portkey_response: costo cero lanza salvo ignore_errors (devuelve 0)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    const RESP_NO_TOKENS =
        \\{"id":"resp_2","object":"response","status":"completed","output":[
        \\ {"type":"function_call","call_id":"c1","name":"bash","arguments":"{\"command\": \"ls\"}"}],
        \\ "usage":{"input_tokens":0,"output_tokens":0}}
    ;
    // SIN MSWEA_COST_TRACKING: assert cost > 0 falla -> RuntimeError
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "PORTKEY_API_KEY", "pk-1" }});
    var fr = ModelTransport{ .statuses = &.{200}, .responses = &.{RESP_NO_TOKENS} };
    const m = try providers.ProviderModel.init(a, .{
        .spec_name = "portkey_response",
        .model_name = "desconocido/resp",
    }, &env, .{ .transport = fr.transport(), .sleep_fn = noopSleep });
    var ib = exceptions.InterruptBuffer{};
    const r = m.query(a, &[_]std.json.Value{}, &ib);
    try std.testing.expectError(error.CostCalculationError, r);
    try std.testing.expect(std.mem.startsWith(u8, m.lastCostError(), "Error calculating cost for model desconocido/resp"));

    // CON ignore_errors: costo 0 aceptado (portkey_response_model.py:137-145)
    var env2 = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "PORTKEY_API_KEY", "pk-1" },
        .{ "MSWEA_COST_TRACKING", "ignore_errors" },
    });
    var fr2 = ModelTransport{ .statuses = &.{200}, .responses = &.{RESP_NO_TOKENS} };
    const m2 = try providers.ProviderModel.init(a, .{
        .spec_name = "portkey_response",
        .model_name = "desconocido/resp",
    }, &env2, .{ .transport = fr2.transport(), .sleep_fn = noopSleep });
    var ib2 = exceptions.InterruptBuffer{};
    const msg2 = try m2.query(a, &[_]std.json.Value{}, &ib2);
    try std.testing.expectEqual(@as(f64, 0), helpers.f64v(msg2.object.get("extra").?.object.get("cost").?));
    litellm.clearRegisteredCostsForTests();
}

test "Response API specs: formatMessage input_text y aplanado stateless" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "PORTKEY_API_KEY", "pk-1" },
        .{ "OPENROUTER_API_KEY", "or-key-1" },
    });
    var fr = ModelTransport{ .statuses = &.{200}, .responses = &.{RESP_RESPONSE_API} };
    const m = try providers.ProviderModel.init(a, .{
        .spec_name = "portkey_response",
        .model_name = "pk/resp",
    }, &env, .{ .transport = fr.transport(), .sleep_fn = noopSleep });

    // format_message (portkey_response_model.py:148-156 / openrouter_response_model.py:112-120)
    const msg = try m.formatMessage(a, .{ .role = "user", .content = "hola" });
    try std.testing.expectEqualStrings("message", helpers.str(msg.object.get("type").?));
    try std.testing.expectEqualStrings("user", helpers.str(msg.object.get("role").?));
    const items = msg.object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("input_text", helpers.str(items[0].object.get("type").?));
    try std.testing.expectEqualStrings("hola", helpers.str(items[0].object.get("text").?));
    try std.testing.expect(msg.object.get("extra") == null);

    // extra truthy se conserva; content no-string pasa tal cual
    const msg2 = try m.formatMessage(a, .{ .role = "user", .content = "x", .extra = try helpers.parseJson(a, "{\"k\":1}") });
    try std.testing.expect(msg2.object.get("extra") != null);
    const msg3 = try m.formatMessage(a, .{ .role = "user", .content = try helpers.parseJson(a, "[{\"type\":\"input_text\",\"text\":\"ya\"}]") });
    try std.testing.expectEqual(@as(usize, 1), msg3.object.get("content").?.array.items.len);

    // aplanado (portkey_response_model.py:82-94 / openrouter_response_model.py:70-83)
    const src = try helpers.parseJson(a,
        \\[
        \\  {"role":"user","content":"u1","extra":{"a":1}},
        \\  {"object":"response","output":[
        \\    {"type":"message","role":"assistant","content":[{"type":"output_text","text":"r"}],"extra":{"z":3}},
        \\    {"type":"function_call","call_id":"c1","name":"bash","arguments":"{}"}
        \\  ],"extra":{"actions":[]}}
        \\]
    );
    const out = try m.prepareMessagesForApi(a, src.array.items);
    try std.testing.expectEqual(@as(usize, 3), out.len);
    try std.testing.expectEqualStrings("user", helpers.str(out[0].object.get("role").?));
    try std.testing.expect(out[0].object.get("extra") == null);
    try std.testing.expectEqualStrings("message", helpers.str(out[1].object.get("type").?));
    try std.testing.expect(out[1].object.get("extra") == null);
    try std.testing.expectEqualStrings("function_call", helpers.str(out[2].object.get("type").?));

    // openrouter_response: hereda el costo ESTRICTO de OpenRouterModel
    // (openrouter_response_model.py no sobreescribe _calculate_cost;
    // openrouter_model.py:119-130): sin usage.cost y sin ignore_errors el
    // query FALLA con RuntimeError aunque el body no pida usage.include.
    const env_strict = try helpers.makeEnv(a, &[_][2][]const u8{.{ "OPENROUTER_API_KEY", "or-key-1" }});
    var fr2 = ModelTransport{ .statuses = &.{200}, .responses = &.{RESP_RESPONSE_API} };
    const m2 = try providers.ProviderModel.init(a, .{
        .spec_name = "openrouter_response",
        .model_name = "openai/gpt-x",
    }, &env_strict, .{ .transport = fr2.transport(), .sleep_fn = noopSleep });
    const msg_or = try m2.formatMessage(a, .{ .role = "user", .content = "hola" });
    try std.testing.expectEqualStrings("input_text", helpers.str(msg_or.object.get("content").?.array.items[0].object.get("type").?));
    var ib2 = exceptions.InterruptBuffer{};
    const r2 = m2.query(a, &[_]std.json.Value{}, &ib2);
    try std.testing.expectError(error.CostCalculationError, r2);
    try std.testing.expect(std.mem.startsWith(
        u8,
        m2.lastCostError(),
        "No valid cost information available from OpenRouter API for model openai/gpt-x",
    ));

    // con ignore_errors el query pasa: body con input+tools y SIN usage.include
    const env_ign = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "OPENROUTER_API_KEY", "or-key-1" },
        .{ "MSWEA_COST_TRACKING", "ignore_errors" },
    });
    var fr3 = ModelTransport{ .statuses = &.{200}, .responses = &.{RESP_RESPONSE_API} };
    const m3 = try providers.ProviderModel.init(a, .{
        .spec_name = "openrouter_response",
        .model_name = "openai/gpt-x",
    }, &env_ign, .{ .transport = fr3.transport(), .sleep_fn = noopSleep });
    var ib3 = exceptions.InterruptBuffer{};
    const msg_ign = try m3.query(a, &[_]std.json.Value{}, &ib3);
    try std.testing.expectEqual(@as(f64, 0), helpers.f64v(msg_ign.object.get("extra").?.object.get("cost").?));
    const body3 = try helpers.parseJson(a, fr3.bodies.items[0]);
    try std.testing.expect(body3.object.get("usage") == null);
    try std.testing.expect(body3.object.get("tools") != null);
}
