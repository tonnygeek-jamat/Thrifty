//! CONTRATO unit:model-registry — clon exacto de minisweagent/models/__init__.py
//! (GlobalModelStats con límites globales, get_model_name, mapeo de clases de
//! modelo, autodetección anthropic -> set_cache_control default_end, get_model).
const std = @import("std");
const helpers = @import("test_helpers");
const models = miniswe.models;
const miniswe = @import("miniswe");
const exceptions = miniswe.exceptions;

// ---------- GlobalModelStats ----------

test "ModelStats: acumula costo y llamadas" {
    var stats = models.ModelStats.init(null);
    try stats.add(std.testing.allocator, 1.5);
    try stats.add(std.testing.allocator, 0.5);
    try std.testing.expectEqual(@as(f64, 2.0), stats.cost());
    try std.testing.expectEqual(@as(u64, 2), stats.nCalls());
}

test "ModelStats: límite de costo global (MSWEA_GLOBAL_COST_LIMIT)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_COST_LIMIT", "2.0" }});
    var stats = models.ModelStats.init(&env);
    try stats.add(a, 1.5); // ok: total 1.5 <= 2.0
    try std.testing.expectError(error.GlobalLimitExceeded, stats.add(a, 1.0)); // 2.5 > 2.0
    // el mensaje sigue el formato Python: $<costo total>.4f / <n_calls>
    try std.testing.expect(std.mem.indexOf(u8, stats.lastErrorText(), "Global cost/call limit exceeded: $2.5000 / 2") != null);
}

test "ModelStats: límite de llamadas global (MSWEA_GLOBAL_CALL_LIMIT, semántica +1 de Python)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Python evalúa `0 < call_limit < n_calls + 1` DESPUÉS de incrementar:
    // con límite 1 el primer add ya lanza (n_calls=1, 1 < 2).
    var env1 = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_CALL_LIMIT", "1" }});
    var stats1 = models.ModelStats.init(&env1);
    try std.testing.expectError(error.GlobalLimitExceeded, stats1.add(a, 1.0));
    try std.testing.expect(std.mem.indexOf(u8, stats1.lastErrorText(), "Global cost/call limit exceeded: $1.0000 / 1") != null);
    // límite 2: el primer add pasa (n_calls=1, 2 < 2 es falso), el segundo lanza
    var env2 = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_CALL_LIMIT", "2" }});
    var stats2 = models.ModelStats.init(&env2);
    try stats2.add(a, 1.0);
    try std.testing.expectError(error.GlobalLimitExceeded, stats2.add(a, 1.0));
}

test "ModelStats: mensaje de arranque con límites (pinneado por tests/models/test_init.py)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cost = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_COST_LIMIT", "5.5" }});
    try std.testing.expectEqualStrings(
        "Global cost/call limit: $5.5000 / 0",
        models.startupMessage(a, &cost).?,
    );
    var calls = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_CALL_LIMIT", "10" }});
    try std.testing.expectEqualStrings(
        "Global cost/call limit: $0.0000 / 10",
        models.startupMessage(a, &calls).?,
    );
    var both = try helpers.makeEnv(a, &[_][2][]const u8{ .{ "MSWEA_GLOBAL_COST_LIMIT", "2.5" }, .{ "MSWEA_GLOBAL_CALL_LIMIT", "5" } });
    try std.testing.expectEqualStrings(
        "Global cost/call limit: $2.5000 / 5",
        models.startupMessage(a, &both).?,
    );
    // sin límites, límites en 0 o MSWEA_SILENT_STARTUP: no hay mensaje
    var none = try helpers.makeEnv(a, &[_][2][]const u8{});
    try std.testing.expect(models.startupMessage(a, &none) == null);
    var zeros = try helpers.makeEnv(a, &[_][2][]const u8{ .{ "MSWEA_GLOBAL_COST_LIMIT", "0" }, .{ "MSWEA_GLOBAL_CALL_LIMIT", "0" } });
    try std.testing.expect(models.startupMessage(a, &zeros) == null);
    var silent = try helpers.makeEnv(a, &[_][2][]const u8{ .{ "MSWEA_GLOBAL_COST_LIMIT", "5" }, .{ "MSWEA_GLOBAL_CALL_LIMIT", "10" }, .{ "MSWEA_SILENT_STARTUP", "1" } });
    try std.testing.expect(models.startupMessage(a, &silent) == null);
}

test "getModel litellm conserva model_kwargs del config (api_key)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var empty_env = try helpers.makeEnv(a, &[_][2][]const u8{});
    const cfg = try helpers.parseJson(a,
        \\{"model_class":"litellm","model_kwargs":{"api_key":"config-key"}}
    );
    const model = try models.getModel(a, "test-model", &cfg, &empty_env, .{});
    const s = try model.serialize(a);
    const mcfg = s.object.get("info").?.object.get("config").?.object.get("model").?;
    try std.testing.expectEqualStrings(
        "config-key",
        helpers.str(mcfg.object.get("model_kwargs").?.object.get("api_key").?),
    );

    const cfg2 = try helpers.parseJson(a, "{\"model_class\":\"litellm\"}");
    const model2 = try models.getModel(a, "test-model", &cfg2, &empty_env, .{});
    const s2 = try model2.serialize(a);
    const mk = s2.object.get("info").?.object.get("config").?.object.get("model").?.object.get("model_kwargs").?;
    try std.testing.expect(mk == .object);
    try std.testing.expect(mk.object.get("api_key") == null);
}

test "ModelStats: sin límites por defecto (0/0 = ilimitado)" {
    var stats = models.ModelStats.init(null);
    for (0..50) |_| try stats.add(std.testing.allocator, 10.0);
    try std.testing.expectEqual(@as(f64, 500.0), stats.cost());
}

test "stats globales accesibles y reseteables para tests" {
    models.resetGlobalStatsForTests();
    const g = models.globalStats();
    try std.testing.expectEqual(@as(f64, 0), g.cost());
    try g.add(std.testing.allocator, 1.0);
    try std.testing.expectEqual(@as(u64, 1), models.globalStats().nCalls());
    models.resetGlobalStatsForTests();
    try std.testing.expectEqual(@as(u64, 0), models.globalStats().nCalls());
}

// ---------- get_model_name ----------

test "getModelName: input > config > env MSWEA_MODEL_NAME" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_MODEL_NAME", "del_env" }});
    const cfg = try helpers.parseJson(a, "{\"model_name\":\"del_config\"}");

    try std.testing.expectEqualStrings("input", try models.getModelName(a, "input", &cfg, &env));
    try std.testing.expectEqualStrings("del_config", try models.getModelName(a, null, &cfg, &env));
    try std.testing.expectEqualStrings("del_env", try models.getModelName(a, null, null, &env));

    var empty_env = try helpers.makeEnv(a, &[_][2][]const u8{});
    const r = models.getModelName(a, null, null, &empty_env);
    try std.testing.expectError(error.NoDefaultModel, r);
    try std.testing.expectEqualStrings(models.NO_DEFAULT_MODEL_MSG, "No default model set. Please run `mini-extra config setup` to set one.");
}

// ---------- mapeo de clases ----------

test "MODEL_CLASS_SHORTCUTS: la lista exacta de _MODEL_CLASS_MAPPING" {
    const expected = [_][]const u8{
        "litellm",       "litellm_textbased",    "litellm_response",
        "openrouter",    "openrouter_textbased", "openrouter_response",
        "portkey",       "portkey_response",     "requesty",
        "deterministic",
    };
    const got = models.MODEL_CLASS_SHORTCUTS;
    try std.testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| try std.testing.expectEqualStrings(e, g);
}

test "resolveModelClass: '' -> litellm (default); desconocido lanza" {
    try std.testing.expectEqual(models.ModelClassKind.litellm, try models.resolveModelClass(""));
    try std.testing.expectEqual(models.ModelClassKind.deterministic, try models.resolveModelClass("deterministic"));
    try std.testing.expectEqual(models.ModelClassKind.litellm_textbased, try models.resolveModelClass("litellm_textbased"));
    try std.testing.expectEqual(models.ModelClassKind.portkey, try models.resolveModelClass("portkey"));
    try std.testing.expectError(error.UnknownModelClass, models.resolveModelClass("bogus"));
}

test "isAnthropicModelName: anthropic/sonnet/opus/claude (case-insensitive)" {
    try std.testing.expect(models.isAnthropicModelName("anthropic/claude-sonnet-4-5"));
    try std.testing.expect(models.isAnthropicModelName("openrouter/anthropic/claude-3.7"));
    try std.testing.expect(models.isAnthropicModelName("Claude-3-Haiku"));
    try std.testing.expect(models.isAnthropicModelName("sonnet-pro"));
    try std.testing.expect(models.isAnthropicModelName("opus"));
    try std.testing.expect(!models.isAnthropicModelName("openai/gpt-5.4"));
    try std.testing.expect(!models.isAnthropicModelName("gemini/gemini-3-pro"));
    try std.testing.expect(!models.isAnthropicModelName("deterministic"));
}

// ---------- get_model ----------

test "getModel: clase deterministic con outputs del config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    models.resetGlobalStatsForTests();
    const cfg = try helpers.parseJson(a,
        \\{"model_class":"deterministic","model_name":"mi-modelo",
        \\ "outputs":[{"role":"assistant","content":"hola","extra":{"actions":[],"cost":1.0}}]}
    );
    const model = try models.getModel(a, null, &cfg, null, .{});
    const msg = try model.query(a, &[_]std.json.Value{}, &exceptions.InterruptBuffer{});
    try std.testing.expectEqualStrings("hola", helpers.str(msg.object.get("content").?));
    const s = try model.serialize(a);
    const mc = s.object.get("info").?.object.get("config").?;
    try std.testing.expectEqualStrings(
        "minisweagent.models.test_models.DeterministicModel",
        helpers.str(mc.object.get("model_type").?),
    );
    try std.testing.expectEqualStrings("mi-modelo", helpers.str(mc.object.get("model").?.object.get("model_name").?));
}

test "getModel: anthropic inyecta set_cache_control=default_end SOLO donde el campo existe" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // litellm: LitellmModelConfig TIENE el campo (litellm_model.py:34) ->
    // la inyección de models/__init__.py:55-60 queda en el dump serializado
    const cfg_litellm = try helpers.parseJson(a, "{\"model_class\":\"litellm\",\"model_name\":\"anthropic/claude-sonnet-4-5\",\"model_kwargs\":{}}");
    const m_litellm = try models.getModel(a, null, &cfg_litellm, null, .{});
    const s_litellm = try m_litellm.serialize(a);
    const c_litellm = s_litellm.object.get("info").?.object.get("config").?.object.get("model").?;
    try std.testing.expectEqualStrings("default_end", helpers.str(c_litellm.object.get("set_cache_control").?));

    const cfg = try helpers.parseJson(a, "{\"model_class\":\"deterministic\",\"model_name\":\"anthropic/claude-sonnet-4-5\",\"outputs\":[]}");
    const model = try models.getModel(a, null, &cfg, null, .{});
    const s = try model.serialize(a);
    const mcfg = s.object.get("info").?.object.get("config").?.object.get("model").?;
    // deterministic: DeterministicModelConfig NO tiene el campo (pydantic
    // ignora extras) -> el dump NO contiene set_cache_control aunque
    // get_model lo inyecte en los kwargs (models/test_models.py:90-101,135-143)
    try std.testing.expect(mcfg.object.get("set_cache_control") == null);
}

// El catálogo trae alias sin el prefijo `claude-` (fable-5-2, fable-5.1…).
// Sin reconocerlos, esas sesiones viajaban SIN puntos de cache y sin el aviso
// de cache vencido (auditoría 2026-11-12).
test "isAnthropicModelName: los alias de la familia Claude sin prefijo también" {
    for ([_][]const u8{ "fable-5-2", "fable-5.2", "fable-5-1", "fable-5.1", "Fable-5-2", "haiku-5-5", "mythos-5" }) |alias| {
        if (!models.isAnthropicModelName(alias)) {
            std.debug.print("\n--- no se reconoce como Anthropic: {s}\n", .{alias});
            return error.AliasNotRecognized;
        }
    }
    // Ningún otro modelo del catálogo cambia de bando.
    for ([_][]const u8{ "glm-5.3-flash", "zai/glm-5.3", "k3", "k3.1-pro", "gemini-3-flash", "gpt-5.5", "deepseek/deepseek-v4-flash", "muse-wonder-full-1.0" }) |other| {
        try std.testing.expect(!models.isAnthropicModelName(other));
    }
    // Todos los ids del catálogo con «fable» en el nombre son de Anthropic.
    for (models.model_registry.entries) |entry| {
        if (std.mem.indexOf(u8, entry.id, "fable") != null) try std.testing.expect(models.isAnthropicModelName(entry.id));
    }
}

test "getModel: el alias fable-5-2 recibe set_cache_control como su nombre completo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "fable-5-2", "claude-fable-5-2" }) |name| {
        const cfg = try helpers.parseJson(a, try std.fmt.allocPrint(a, "{{\"model_class\":\"litellm\",\"model_name\":\"{s}\",\"model_kwargs\":{{}}}}", .{name}));
        const model = try models.getModel(a, null, &cfg, null, .{});
        const dumped = try model.serialize(a);
        const mcfg = dumped.object.get("info").?.object.get("config").?.object.get("model").?;
        const mode = mcfg.object.get("set_cache_control") orelse {
            std.debug.print("\n--- {s}: sin set_cache_control\n", .{name});
            return error.NoCacheControlForAlias;
        };
        try std.testing.expectEqualStrings("default_end", helpers.str(mode));
    }
}

test "getModel: set_cache_control explícito en config NO se pisa" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try helpers.parseJson(a, "{\"model_class\":\"deterministic\",\"model_name\":\"anthropic/claude\",\"set_cache_control\":null,\"outputs\":[]}");
    const model = try models.getModel(a, null, &cfg, null, .{});
    const s = try model.serialize(a);
    const mcfg = s.object.get("info").?.object.get("config").?.object.get("model").?;
    // estaba explícitamente ausente en el config: se queda como estaba (sin default)
    const scc = mcfg.object.get("set_cache_control");
    try std.testing.expect(scc == null or !std.mem.eql(u8, helpers.str(scc.?), "default_end"));
}

test "getModel: input_model_name pisa el model_name del config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try helpers.parseJson(a, "{\"model_class\":\"deterministic\",\"model_name\":\"del_config\",\"outputs\":[]}");
    const model = try models.getModel(a, "por_input", &cfg, null, .{});
    const s = try model.serialize(a);
    try std.testing.expectEqualStrings(
        "por_input",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("model").?.object.get("model_name").?),
    );
}

test "getModel: model_class desconocido lanza UnknownModelClass" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try helpers.parseJson(a, "{\"model_class\":\"bogus\"}");
    try std.testing.expectError(error.UnknownModelClass, models.getModel(a, "m", &cfg, null, .{}));
}

test "re-exports de modelos" {
    _ = models.litellm;
    _ = models.test_models;
    _ = models.actions_text;
    _ = models.actions_toolcall;
    _ = models.content_string;
    _ = models.openai_multimodal;
    _ = models.cache_control;
    _ = models.anthropic_utils;
    _ = models.retry;
    _ = miniswe.Model;
}

// ---------- Salud de modelos: solo de fallos REALES ----------
// El catálogo marcaba la salud con una medición congelada y avisaba al
// elegir el modelo: claude-opus-5-5 salía "sin credencial viva" respondiendo
// HTTP 200. Ahora la explicación sale solo de una respuesta que falló.

const registry = miniswe.models.model_registry;

test "catálogo: sin salud congelada (ningún aviso puede salir de una foto vieja)" {
    try std.testing.expect(!@hasField(registry.Entry, "health"));
}

test "explicación: cuerpos reales del gateway (2026-10-27)" {
    // grok-4.5 / composer-2.5: el plan no lo incluye.
    const quota = registry.explainProviderError("HTTP 426: {\"error\":{\"message\":\"Upgrade Required\",\"type\":\"invalid_request_error\"}}").?;
    try std.testing.expectEqualStrings("el plan de esa cuenta no incluye este modelo", quota.note);
    try std.testing.expectEqualStrings("Upgrade Required", quota.message);
    try std.testing.expectEqual(@as(u16, 426), quota.status);
    // gpt-6-sol: el upstream no sirve ese id.
    const nf = registry.explainProviderError("HTTP 400: {\"error\":{\"type\":\"invalid_request_error\",\"code\":\"model_not_found\",\"message\":\"The 'gpt-6-sol' model is not supported when using Codex with a ChatGPT account.\"}}").?;
    try std.testing.expectEqualStrings("el upstream no sirve ese id", nf.note);
    try std.testing.expect(std.mem.startsWith(u8, nf.message, "The 'gpt-6-sol' model"));
    // Credencial caída o rechazada.
    try std.testing.expectEqualStrings("el gateway local no tiene credencial viva para este modelo", registry.explainProviderError("HTTP 503: {\"error\":{\"message\":\"auth_unavailable: no auth available\"}}").?.note);
    try std.testing.expectEqualStrings("el gateway local no tiene credencial viva para este modelo", registry.explainProviderError("HTTP 401: unauthorized").?.note);
    // Límite temporal.
    try std.testing.expectEqualStrings("límite o cuota temporal del proveedor", registry.explainProviderError("Rate limit exceeded").?.note);
}

test "explicación: lo que no se reconoce no se inventa" {
    // Un 400 genérico (p. ej. parámetro inválido) NO es "modelo no servido".
    try std.testing.expect(registry.explainProviderError("HTTP 400: {\"error\":{\"message\":\"bad temperature\"}}") == null);
    try std.testing.expect(registry.explainProviderError("HTTP 500: boom") == null);
    try std.testing.expect(registry.explainProviderError("Request failed: error.ConnectionRefused") == null);
    try std.testing.expect(registry.explainProviderError("") == null);
}

test "notice de error: nombra el motivo real y el mensaje del proveedor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try registry.apiErrorLine(a, "PermissionDeniedError", "HTTP 426: {\"error\":{\"message\":\"Upgrade Required\"}}");
    try std.testing.expectEqualStrings("API: PermissionDeniedError · el plan de esa cuenta no incluye este modelo (HTTP 426: Upgrade Required) — el turno se cerró; reintenta", line);
    // Sin texto reconocible: el formato de siempre, sin explicación inventada.
    const plain = try registry.apiErrorLine(a, "InternalServerError", "HTTP 500: boom");
    try std.testing.expectEqualStrings("API: InternalServerError — el turno se cerró; reintenta", plain);
}

test "Gemini: sufijos thinking de cliproxy, búsqueda nativa 3+ y capabilities" {
    const hydrogen = registry.find("gemini-4-hydrogen(xhigh)") orelse return error.TestExpectedEntry;
    try std.testing.expectEqualStrings("gemini-4-hydrogen", hydrogen.id);
    try std.testing.expectEqual(@as(u32, 262_144), hydrogen.max_output);
    try std.testing.expect(hydrogen.supports_web_search);
    try std.testing.expectEqual(@as(usize, 4), hydrogen.efforts.len);
    try std.testing.expectEqualStrings("extra", hydrogen.efforts[3]);

    const hydrogen_xhigh = registry.find("gemini-4-hydrogen-xhigh") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(@as(u32, 262_144), hydrogen_xhigh.max_output);
    try std.testing.expectEqual(@as(usize, 4), hydrogen_xhigh.efforts.len);
    try std.testing.expectEqualStrings("extra", hydrogen_xhigh.efforts[3]);

    const hydrogen_high = registry.find("gemini-4-hydrogen-high") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(@as(u32, 262_144), hydrogen_high.max_output);
    try std.testing.expectEqual(@as(usize, 3), hydrogen_high.efforts.len);
    try std.testing.expectEqualStrings("high", hydrogen_high.efforts[2]);

    const hydrogen_sonar = registry.find("gemini-4-hydrogen-sonar") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(@as(u32, 65_536), hydrogen_sonar.max_output);
    try std.testing.expectEqual(@as(usize, 3), hydrogen_sonar.efforts.len);

    const budget = registry.find("gemini/gemini-3-flash(8192)") orelse return error.TestExpectedEntry;
    try std.testing.expectEqualStrings("gemini-3-flash", budget.id);

    try std.testing.expect(registry.supportsNativeWebSearch("gemini-4-hydrogen"));
    try std.testing.expect(registry.supportsNativeWebSearch("gemini-10-pro"));
    try std.testing.expect(!registry.supportsNativeWebSearch("gemini-2.5-flash"));
    try std.testing.expect(!registry.supportsNativeWebSearch("claude-opus-5-5"));
}

test "OpenAI/Codex: gpt-6.1-sol y gpt-5.6-sol en cliproxy, efforts sin none e isOpenAIModelName" {
    const sol61 = registry.find("gpt-6.1-sol") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(registry.Route.cliproxy, sol61.route);
    try std.testing.expectEqual(@as(u32, 1050000), sol61.context_window);
    try std.testing.expectEqual(@as(usize, 5), sol61.efforts.len);
    try std.testing.expectEqualStrings("low", sol61.efforts[0]);
    try std.testing.expectEqualStrings("max", sol61.efforts[4]);

    const sol61_prefixed = registry.find("openai/gpt-6.1-sol(xhigh)") orelse return error.TestExpectedEntry;
    try std.testing.expectEqualStrings("gpt-6.1-sol", sol61_prefixed.id);
    try std.testing.expectEqual(registry.Route.cliproxy, sol61_prefixed.route);

    const astra62 = registry.find("gpt-6.2-astra") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(registry.Route.cliproxy, astra62.route);
    try std.testing.expectEqual(@as(u32, 1050000), astra62.context_window);
    try std.testing.expectEqual(@as(u32, 128000), astra62.max_output);
    try std.testing.expect(astra62.vision);
    try std.testing.expectEqual(@as(usize, 5), astra62.efforts.len);
    try std.testing.expectEqualStrings("max", astra62.efforts[4]);

    const sol62 = registry.find("openai/gpt-6.2-sol(max)") orelse return error.TestExpectedEntry;
    try std.testing.expectEqualStrings("gpt-6.2-sol", sol62.id);
    try std.testing.expectEqual(registry.Route.cliproxy, sol62.route);
    try std.testing.expectEqual(@as(u32, 1050000), sol62.context_window);
    try std.testing.expectEqual(@as(u32, 128000), sol62.max_output);
    try std.testing.expectEqual(@as(usize, 5), sol62.efforts.len);

    const sol56 = registry.find("gpt-5.6-sol") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(registry.Route.cliproxy, sol56.route);
    try std.testing.expectEqual(@as(usize, 5), sol56.efforts.len);

    try std.testing.expect(registry.isOpenAIModelName("gpt-6.2-astra"));
    try std.testing.expect(registry.isOpenAIModelName("gpt-6.2-sol(xhigh)"));
    try std.testing.expect(registry.isOpenAIModelName("gpt-6.1-sol"));
    try std.testing.expect(registry.isOpenAIModelName("gpt-6.1-sol(xhigh)"));
    try std.testing.expect(registry.isOpenAIModelName("openai/gpt-6-astra"));
    try std.testing.expect(registry.isOpenAIModelName("tonnygeek/gpt-5.6-sol"));
    try std.testing.expect(registry.isOpenAIModelName("codex-auto-review"));
    try std.testing.expect(registry.isOpenAIModelName("o3"));
    try std.testing.expect(registry.isOpenAIModelName("o4-mini"));
    try std.testing.expect(!registry.isOpenAIModelName("openai/fake"));
    try std.testing.expect(!registry.isOpenAIModelName("openai/fake-cache"));
    try std.testing.expect(!registry.isOpenAIModelName("gpt-oss-120b-medium"));
    try std.testing.expect(!registry.isOpenAIModelName("tonnygeek/gpt-oss-120b-medium"));
    try std.testing.expect(!registry.isOpenAIModelName("gemini-4-hydrogen"));
}

test "DeepSeek: catalogo vivo (deepseek-flash y deepseek-v4-pro), off e isDeepSeekModelName" {
    const flash = registry.find("deepseek-flash") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(registry.Route.deepseek, flash.route);
    try std.testing.expectEqual(@as(u32, 1_048_576), flash.context_window);
    try std.testing.expectEqual(@as(u32, 393_216), flash.max_output);
    try std.testing.expect(flash.vision);
    try std.testing.expectEqual(@as(usize, 4), flash.efforts.len);
    try std.testing.expectEqualStrings("off", flash.efforts[0]);
    try std.testing.expectEqualStrings("max", flash.efforts[3]);

    const prefixed_flash = registry.find("deepseek/deepseek-flash") orelse return error.TestExpectedEntry;
    try std.testing.expectEqualStrings("deepseek-flash", prefixed_flash.id);

    const pro = registry.find("deepseek-v4-pro") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(registry.Route.deepseek, pro.route);
    try std.testing.expectEqual(@as(u32, 1_048_576), pro.context_window);
    try std.testing.expect(!pro.vision);
    try std.testing.expectEqual(@as(usize, 4), pro.efforts.len);

    try std.testing.expect(registry.isDeepSeekModelName("deepseek-flash"));
    try std.testing.expect(registry.isDeepSeekModelName("deepseek/deepseek-flash"));
    try std.testing.expect(registry.isDeepSeekModelName("deepseek/r1"));
    try std.testing.expect(registry.isDeepSeekModelName("deepseek-v4.1-flash"));
    try std.testing.expect(registry.isDeepSeekModelName("deepseek-v4-pro(max)"));
    try std.testing.expect(!registry.isDeepSeekModelName("openrouter/deepseek/deepseek-r1"));
    try std.testing.expect(!registry.isDeepSeekModelName("groq/deepseek-r1-distill"));
    try std.testing.expect(!registry.isDeepSeekModelName("gemini-4-hydrogen"));
    try std.testing.expect(!registry.isDeepSeekModelName(""));
}
