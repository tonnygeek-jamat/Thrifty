//! CONTRATO integration:usage-cache — cadena completa del split de cache
//! (CONTRATO_CACHE_TOKENS.md), sin mocks del lado TUI:
//!
//!   LitellmModel (transporte HTTP fake)
//!     → msg.extra (prompt_tokens total + cached_tokens)
//!     → ThriftyApp.cumulativeTokens
//!     → renderContext().statusline
//!     → renderFooter() (pipeline fx real: planFooterPaint + composeFooterFrame)
//!
//! Antes del fix el footer imprimía `cached 0 0% · uncached <todo el prompt>`
//! aunque el proveedor reportara cache: `app.zig:1367` nunca proyectaba
//! `cached_tokens` y `litellm.zig:514` no persistía el dato.
//!
//! Hallazgo del propio contrato (visible sólo de punta a punta): el uso viaja
//! en el mensaje que devolvió la llamada, y en el camino FormatError ese
//! mensaje lleva rol `user` (el template realimentado). La agregación cuenta
//! llamadas facturadas (`extra.prompt_tokens`), no roles — igual que
//! `registerMsgCost` cobra `extra.cost`.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");

const tui = miniswe.tui;
const litellm = miniswe.models.litellm;

const RESP_TOOLCALL_WITH_CACHE =
    \\{"id":"chatcmpl-1","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"corro el comando",
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash",
    \\     "arguments":"{\"command\":\"true\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":16384,"completion_tokens":800,
    \\   "prompt_tokens_details":{"cached_tokens":12288}}}
;

const RESP_TOOLCALL_WITHOUT_CACHE =
    \\{"id":"chatcmpl-2","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"corro el comando",
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash",
    \\     "arguments":"{\"command\":\"true\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":37100,"completion_tokens":1700}}
;

/// Respuesta sin tool calls: el arnés la trata como FormatError y realimenta el
/// template, así que el mensaje facturado llega al historial con rol `user`.
const RESP_TEXT_ONLY_WITH_CACHE =
    \\{"id":"chatcmpl-3","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"listo"},"finish_reason":"stop"}],
    \\ "usage":{"prompt_tokens":16384,"completion_tokens":800,
    \\   "prompt_tokens_details":{"cached_tokens":12288}}}
;

/// Miss declarado sin total de prompt: la banda uncached debe seguir diciendo
/// lo que se pagó como entrada fresca (test de Maka "keeps the ledger
/// cacheMiss as a floor for records that reported no prompt total").
const RESP_MISS_ONLY =
    \\{"id":"chatcmpl-4","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"corro el comando",
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash",
    \\     "arguments":"{\"command\":\"true\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"completion_tokens":100,"prompt_cache_miss_tokens":500}}
;

/// Prompt por debajo de 1000 tokens: la ventana no debe leer `0k`.
const RESP_SMALL_PROMPT =
    \\{"id":"chatcmpl-5","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"corro el comando",
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash",
    \\     "arguments":"{\"command\":\"true\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":800,"completion_tokens":100}}
;

const FakeTransport = struct {
    response: []const u8,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        _ = alloc;
        _ = req;
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        return .{ .status = 200, .body = self.response };
    }

    fn transport(self: *FakeTransport) litellm.Transport {
        return .{ .ctx = self, .call = call };
    }
};

fn noopSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

/// Un turno completo sobre el modelo real con transporte fake.
fn runTurn(
    alloc: std.mem.Allocator,
    response: []const u8,
    opts: tui.app.Options,
) !*tui.app.ThriftyApp {
    const fr = try alloc.create(FakeTransport);
    fr.* = .{ .response = response };
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
        .model_kwargs = try helpers.parseJson(alloc, "{\"drop_params\":true}"),
    }, null, .{ .transport = fr.transport(), .sleep_fn = noopSleep });

    var o = opts;
    o.model = model.interface();
    // 120 columnas: el badge completo (con la ventana) cabe sin degradar.
    o.cols = 120;
    o.rows = 24;
    o.model_label = "fake-cache";

    const app = try tui.app.ThriftyApp.init(alloc, o);
    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    return app;
}

fn env(alloc: std.mem.Allocator) !miniswe.environments.Environment {
    return .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = "/tmp" }) };
}

fn footerContains(alloc: std.mem.Allocator, app: *tui.app.ThriftyApp, needle: []const u8) !bool {
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    for (frame.rows.items) |row| {
        if (std.mem.indexOf(u8, row.text.items, needle) != null) return true;
    }
    return false;
}

/// `extra` del mensaje facturado (con `prompt_tokens`), sea cual sea su rol.
fn billedExtras(app: *tui.app.ThriftyApp) ?std.json.Value {
    for (app.messages.items) |m| {
        if (m != .object) continue;
        const extra = m.object.get("extra") orelse continue;
        if (extra != .object) continue;
        if (extra.object.get("prompt_tokens") == null) continue;
        return extra;
    }
    return null;
}

test "el uso con cache llega del modelo al footer con la banda real" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var app = try runTurn(alloc, RESP_TOOLCALL_WITH_CACHE, .{
        .cwd = "/tmp",
        .step_limit = 1,
        .env = try env(alloc),
    });
    defer app.deinit();

    // 1) Ingesta: el extra persistido por el modelo lleva el split completo.
    const extra = billedExtras(app) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 16384), helpers.i64v(extra.object.get("prompt_tokens").?));
    try std.testing.expectEqual(@as(i64, 12288), helpers.i64v(extra.object.get("cached_tokens").?));
    try std.testing.expectEqual(@as(i64, 800), helpers.i64v(extra.object.get("completion_tokens").?));

    // 2) Agregación + proyección: el split sobrevive hasta el statusline.
    const sl = app.renderContext().statusline;
    try std.testing.expectEqual(@as(u64, 12288), sl.cached_tokens);
    try std.testing.expectEqual(@as(u64, 4096), sl.uncached_tokens);
    try std.testing.expectEqual(@as(u64, 800), sl.output_tokens);

    // 3) Footer fx real: la banda cacheada sale en pantalla.
    //    (Sin segmento `ctx`: el statusline del cascarón ya publica la
    //    ventana — `context_in_statusline = true` — y el badge no la repite.)
    try std.testing.expect(try footerContains(
        alloc,
        app,
        "cached 12.3k 75% · uncached 4.1k · out 800",
    ));
    // Sin ventana conocida el statusline publica sólo lo usado: ningún
    // denominador inventado.
    try std.testing.expect(!try footerContains(alloc, app, "/200k"));
}

test "un proveedor sin cache deja toda la entrada en la banda uncached (fx)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var app = try runTurn(alloc, RESP_TOOLCALL_WITHOUT_CACHE, .{
        .cwd = "/tmp",
        .step_limit = 1,
        .env = try env(alloc),
    });
    defer app.deinit();

    const sl = app.renderContext().statusline;
    try std.testing.expectEqual(@as(u64, 0), sl.cached_tokens);
    try std.testing.expectEqual(@as(u64, 37100), sl.uncached_tokens);

    // fx (commit b59ef8ea): un turno sin cache se lee `cached 0 0%` porque es
    // lo que el proveedor cobró; el dato honesto es la banda uncached entera.
    try std.testing.expect(try footerContains(
        alloc,
        app,
        "cached 0 0% · uncached 37.1k · out 1.7k",
    ));
}

test "un turno FormatError factura el uso una sola vez (mensaje con rol user)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var app = try runTurn(alloc, RESP_TEXT_ONLY_WITH_CACHE, .{
        .cwd = "/tmp",
        .format_error_limit = 1,
    });
    defer app.deinit();

    // El mensaje facturado no es `assistant` (es el template realimentado) y
    // la narración sintetizada NO duplica su `extra`: la llamada cuenta una vez.
    const totals = app.cumulativeTokens();
    try std.testing.expectEqual(@as(u64, 16384), totals.prompt);
    try std.testing.expectEqual(@as(u64, 800), totals.completion);
    try std.testing.expectEqual(@as(u64, 12288), totals.cached);

    try std.testing.expect(try footerContains(alloc, app, "cached 12.3k 75%"));
}

test "el miss declarado sin total de prompt alimenta la banda uncached (Maka)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var app = try runTurn(alloc, RESP_MISS_ONLY, .{
        .cwd = "/tmp",
        .step_limit = 1,
        .env = try env(alloc),
    });
    defer app.deinit();

    const totals = app.cumulativeTokens();
    try std.testing.expectEqual(@as(u64, 0), totals.prompt);
    try std.testing.expectEqual(@as(u64, 500), totals.cache_miss);
    try std.testing.expectEqual(@as(u64, 500), totals.uncached());

    try std.testing.expect(try footerContains(
        alloc,
        app,
        "cached 0 0% · uncached 500 · out 100",
    ));
}

test "la ventana se mide contra la última llamada y usa el total real" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Dos llamadas con el mismo payload: la sesión suma 32.768 de prompt, pero
    // el contexto ocupado es el de la última llamada (16.384).
    var app = try runTurn(alloc, RESP_TOOLCALL_WITH_CACHE, .{
        .cwd = "/tmp",
        .step_limit = 2,
        .env = try env(alloc),
        .context_window = 1_000_000, // GLM-5.3: 1M verificado
    });
    defer app.deinit();

    try std.testing.expectEqual(@as(u64, 16384), app.contextTokens());
    try std.testing.expectEqual(@as(u64, 32_768), app.cumulativeTokens().prompt);

    const sl = app.renderContext().statusline;
    try std.testing.expectEqual(@as(u64, 16384), sl.context_used);
    try std.testing.expectEqual(@as(?u32, 1_000_000), sl.context_total);

    // Statusline del cascarón: usados de la última llamada sobre la ventana real.
    // Gramática compacta: `1M`, no `1000k`.
    try std.testing.expect(try footerContains(alloc, app, "16.4k/1M 1%"));
}

test "una entrada por debajo de 1000 tokens no se lee como '0k'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var app = try runTurn(alloc, RESP_SMALL_PROMPT, .{
        .cwd = "/tmp",
        .step_limit = 1,
        .env = try env(alloc),
        .context_window = 200_000,
    });
    defer app.deinit();

    try std.testing.expectEqual(@as(u64, 800), app.contextTokens());
    // El badge dice `<1%` cuando el porcentaje redondea a cero (regla del fork),
    // pero nunca `0k` para 800 tokens.
    try std.testing.expect(try footerContains(alloc, app, "800/200k <1%"));
    try std.testing.expect(!try footerContains(alloc, app, "0k/"));
}

test "Gemini: STOP en mayúsculas, <thought>, grounding y SAFETY sin quemar reintentos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // 1) finish_reason="STOP" + <thought> + thought_signature + groundingMetadata
    const gem_resp =
        \\{"id":"g1","object":"chat.completion","created":1,"model":"gemini-4-hydrogen",
        \\ "choices":[{"index":0,"message":{"role":"assistant",
        \\   "content":"<thought>buscando dato</thought>Gemini 4 Hydrogen salió en noviembre.",
        \\   "extra_content":{"google":{"thought_signature":"sig_final"}}},
        \\   "groundingMetadata":{"groundingChunks":[{"web":{"uri":"https://ai.google.dev/gemini","title":"Gemini Docs"}}]},
        \\   "finish_reason":"STOP"}],
        \\ "usage":{"prompt_tokens":8192,"completion_tokens":120,"prompt_tokens_details":{"cached_tokens":6000}}}
    ;
    var app = try runTurn(alloc, gem_resp, .{ .cwd = "/tmp" });
    defer app.deinit();

    // Cierre conversacional en 1 paso, sin reintentos FormatError.
    try std.testing.expectEqual(@as(usize, 1), app.steps_used);
    try std.testing.expect(!app.turn_failed);
    const transcript = try app.transcriptTextForTesting(alloc);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "Gemini 4 Hydrogen salió en noviembre.") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "Sources") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "https://ai.google.dev/gemini") != null);

    // Historial: msg.content NO mutado con los enlaces (preserva prefijo cacheado),
    // <thought> separado a reasoning_content, y thought_signature conservado.
    const last_msg = app.messages.items[app.messages.items.len - 1];
    try std.testing.expectEqualStrings("assistant", helpers.str(last_msg.object.get("role").?));
    try std.testing.expectEqualStrings("Gemini 4 Hydrogen salió en noviembre.", helpers.str(last_msg.object.get("content").?));
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(last_msg.object.get("content").?), "Sources") == null);
    try std.testing.expectEqualStrings("buscando dato", helpers.str(last_msg.object.get("reasoning_content").?));
    try std.testing.expectEqualStrings("sig_final", helpers.str(last_msg.object.get("extra_content").?.object.get("google").?.object.get("thought_signature").?));
    try std.testing.expect(try footerContains(alloc, app, "cached 6k 73%"));

    // 2) finish_reason="SAFETY": corta el turno limpio en 1 paso sin gastar format_error_limit.
    const safety_resp =
        \\{"id":"g2","object":"chat.completion","created":1,"model":"gemini-4-hydrogen",
        \\ "choices":[{"index":0,"message":{"role":"assistant","content":null},"finish_reason":"SAFETY"}],
        \\ "usage":{"prompt_tokens":1000,"completion_tokens":0}}
    ;
    var safety_app = try runTurn(alloc, safety_resp, .{ .cwd = "/tmp", .format_error_limit = 3 });
    defer safety_app.deinit();
    try std.testing.expectEqual(@as(usize, 1), safety_app.steps_used);
    const safety_t = try safety_app.transcriptTextForTesting(alloc);
    try std.testing.expect(std.mem.indexOf(u8, safety_t, "respuesta interrumpida por filtro del proveedor (finish_reason: SAFETY)") != null);
}
