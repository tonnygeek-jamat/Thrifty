//! CONTRATO unit:usage-cache — proyección del cache al statusline del
//! cascarón y al badge de uso del footer (CONTRATO_CACHE_TOKENS.md).
//!
//! Referencia: fork tx de fx. `app_render_runtime.zig:899-905` arma las
//! bandas así:
//!
//!     const cached = @min(app.session_cached_input_tokens, app.session_input_tokens);
//!     items.cached_tokens = cached;
//!     items.uncached_tokens = app.session_input_tokens - cached;
//!
//! con el comentario explícito de que un proveedor que no reporta cache deja
//! TODA la entrada en la banda uncached ("which is what it charged for"). Por
//! eso un turno frío se lee `cached 0 0%` en fx (commit b59ef8ea) y este
//! contrato lo pinea igual: el 0 es correcto, el bug de Thrifty era no leer
//! nunca el campo de cache.
const std = @import("std");
const miniswe = @import("miniswe");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
const ui_render = tui.render;
const testing = std.testing;

/// Mensaje con el `extra` que persiste el modelo (litellm.zig).
fn message(alloc: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "role", .{ .string = role });
    try obj.put(alloc, "content", .{ .string = content });
    return .{ .object = obj };
}

/// `cached == null` reproduce un mensaje de versión vieja (sin el campo).
fn billedMessage(
    alloc: std.mem.Allocator,
    role: []const u8,
    prompt: i64,
    completion: i64,
    cached: ?i64,
) !std.json.Value {
    return billedMessageWithMiss(alloc, role, prompt, completion, cached, null);
}

fn billedMessageWithMiss(
    alloc: std.mem.Allocator,
    role: []const u8,
    prompt: i64,
    completion: i64,
    cached: ?i64,
    cache_miss: ?i64,
) !std.json.Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "prompt_tokens", .{ .integer = prompt });
    try extra.put(alloc, "completion_tokens", .{ .integer = completion });
    if (cached) |c| try extra.put(alloc, "cached_tokens", .{ .integer = c });
    if (cache_miss) |m| try extra.put(alloc, "cache_miss_tokens", .{ .integer = m });

    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = role });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

/// Mensaje sin `extra`: system prompt, prompt del usuario, observación de bash.
fn plainMessage(alloc: std.mem.Allocator, role: []const u8) !std.json.Value {
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = role });
    try m.put(alloc, "content", .{ .string = "texto sin facturación" });
    return .{ .object = m };
}

fn appWith(alloc: std.mem.Allocator, messages: []const std.json.Value) !*app_mod.ThriftyApp {
    var app = try app_mod.ThriftyApp.init(alloc, .{});
    for (messages) |m| try app.messages.append(alloc, m);
    return app;
}

// ---------------------------------------------------------------------------
// Agregación
// ---------------------------------------------------------------------------

test "cumulativeTokens agrega prompt, completion y cached de cada llamada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try billedMessage(alloc, "assistant", 1000, 250, 750),
        try billedMessage(alloc, "assistant", 500, 50, 400),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    const totals = app.cumulativeTokens();
    try testing.expectEqual(@as(u64, 1500), totals.prompt);
    try testing.expectEqual(@as(u64, 300), totals.completion);
    try testing.expectEqual(@as(u64, 1150), totals.cached);
    try testing.expectEqual(@as(u64, 350), totals.uncached()); // 1500 - 1150
}

test "retro-compat: un extra sin cached_tokens suma cached=0" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try billedMessage(alloc, "assistant", 37100, 1700, null),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    const totals = app.cumulativeTokens();
    try testing.expectEqual(@as(u64, 37100), totals.prompt);
    try testing.expectEqual(@as(u64, 0), totals.cached);
}

test "el uso se agrega por llamada facturada, sin importar el rol del mensaje" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // El arnés adjunta el uso al mensaje que devolvió la llamada. En el
    // camino FormatError ese mensaje lleva rol `user` (el template que se
    // realimenta) y `registerMsgCost` ya lo cobra sin mirar el rol: la
    // agregación de tokens sigue la misma regla.
    const msgs = [_]std.json.Value{
        try plainMessage(alloc, "system"),
        try plainMessage(alloc, "user"),
        try billedMessage(alloc, "assistant", 1000, 250, 750),
        try billedMessage(alloc, "user", 500, 50, 400),
        try plainMessage(alloc, "tool"),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    const totals = app.cumulativeTokens();
    try testing.expectEqual(@as(u64, 1500), totals.prompt);
    try testing.expectEqual(@as(u64, 300), totals.completion);
    try testing.expectEqual(@as(u64, 1150), totals.cached);
}

test "un mensaje sin prompt_tokens no aporta al badge" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try plainMessage(alloc, "system"),
        try plainMessage(alloc, "user"),
        try billedMessage(alloc, "assistant", 1000, 250, null),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    const totals = app.cumulativeTokens();
    try testing.expectEqual(@as(u64, 1000), totals.prompt);
    try testing.expectEqual(@as(u64, 0), totals.cached);
}

// ---------------------------------------------------------------------------
// Proyección al statusline (renderContext), espejo de fx
// ---------------------------------------------------------------------------

test "renderContext proyecta cached/uncached/out y el total del contexto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try billedMessage(alloc, "assistant", 1000, 250, 750),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    const sl = app.renderContext().statusline;
    try testing.expectEqual(@as(u64, 750), sl.cached_tokens);
    try testing.expectEqual(@as(u64, 250), sl.uncached_tokens); // I2/I3
    try testing.expectEqual(@as(u64, 250), sl.output_tokens);
    // La ventana mide OCUPACIÓN (prompt de la última llamada), no la suma con
    // la salida ni el acumulado de la sesión.
    try testing.expectEqual(@as(u64, 1000), sl.context_used);
    try testing.expectEqual(@as(?u32, null), sl.context_total);
    // fx: `statusline_context` default false; la ventana la publica el badge
    // (gramática compacta) y el statusline no la repite.
    try testing.expect(!sl.context_in_statusline);
}

test "renderContext sin cache reportado deja toda la entrada en uncached" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try billedMessage(alloc, "assistant", 37100, 1700, null),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    const sl = app.renderContext().statusline;
    try testing.expectEqual(@as(u64, 0), sl.cached_tokens);
    try testing.expectEqual(@as(u64, 37100), sl.uncached_tokens);
}

test "renderContext publica el cached sin clampear al prompt (Maka)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Un proveedor que itemiza el cache sin total de prompt deja el cache por
    // encima del input; Maka lo publica tal cual en vez de borrarlo.
    const msgs = [_]std.json.Value{
        try billedMessage(alloc, "assistant", 100, 1, 250),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    const sl = app.renderContext().statusline;
    try testing.expectEqual(@as(u64, 250), sl.cached_tokens);
    try testing.expectEqual(@as(u64, 0), sl.uncached_tokens);
}

test "renderContext usa el miss declarado como piso de la banda uncached (Maka)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Registro con miss pero sin total de prompt: la banda sigue diciendo lo
    // que se pagó como entrada fresca.
    const msgs = [_]std.json.Value{
        try billedMessageWithMiss(alloc, "assistant", 0, 100, null, 500),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    const totals = app.cumulativeTokens();
    try testing.expectEqual(@as(u64, 500), totals.cache_miss);
    const sl = app.renderContext().statusline;
    try testing.expectEqual(@as(u64, 0), sl.cached_tokens);
    try testing.expectEqual(@as(u64, 500), sl.uncached_tokens);
    try testing.expectEqual(@as(u64, 100), sl.output_tokens);
}

// ---------------------------------------------------------------------------
// Badge del footer (verbatim del fork: `cached 0 0%` es un turno frío real)
// ---------------------------------------------------------------------------

test "badge con cache publica la banda y su porcentaje real" {
    var buf: [160]u8 = undefined;
    const badge = ui_render.buildUsageBadge(.{
        .cached_tokens = 12288,
        .uncached_tokens = 4096,
        .output_tokens = 800,
        .context_used = 17184,
        .context_total = 200_000,
    }, 120, &buf);
    try testing.expectEqualStrings(
        "cached 12.3k 75% · uncached 4.1k · out 800 · ctx 17.2k/200k 8%",
        badge,
    );
}

test "badge en turno frío: caché 0 es el dato, no un fallo (fx b59ef8ea)" {
    var buf: [160]u8 = undefined;
    const badge = ui_render.buildUsageBadge(.{
        .cached_tokens = 0,
        .uncached_tokens = 37100,
        .output_tokens = 1700,
        .context_used = 38800,
        .context_total = 200_000,
    }, 120, &buf);
    try testing.expectEqualStrings(
        "cached 0 0% · uncached 37.1k · out 1.7k · ctx 38.8k/200k 19%",
        badge,
    );
}

test "badge sin ninguna entrada sólo publica la salida" {
    var buf: [160]u8 = undefined;
    try testing.expectEqualStrings(
        "out 1.2M",
        ui_render.buildUsageBadge(.{ .output_tokens = 1_234_567 }, 80, &buf),
    );
}

test "badge con cached por encima del input: 100% y el dato tal cual (Maka)" {
    var buf: [160]u8 = undefined;
    const badge = ui_render.buildUsageBadge(.{
        .cached_tokens = 250,
        .uncached_tokens = 0,
        .output_tokens = 1,
    }, 120, &buf);
    try testing.expectEqualStrings("cached 250 100% · uncached 0 · out 1", badge);
}

// ---------------------------------------------------------------------------
// Ventana de contexto: ocupación ACTUAL y denominador real (o ninguno)
// ---------------------------------------------------------------------------

test "contextTokens es el prompt de la última llamada, no la suma de la sesión" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try billedMessage(alloc, "assistant", 40_000, 500, 30_000),
        try billedMessage(alloc, "assistant", 41_200, 300, 30_500),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    // La suma de la sesión vive en las bandas; la ventana se mide contra la
    // llamada más reciente (fx: total_input_tokens = último input).
    try testing.expectEqual(@as(u64, 81_200), app.cumulativeTokens().prompt);
    try testing.expectEqual(@as(u64, 41_200), app.contextTokens());
}

test "sin ventana conocida no se publica denominador (no se inventa 200k)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try billedMessage(alloc, "assistant", 17_184, 800, 12_288),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    const sl = app.renderContext().statusline;
    try testing.expectEqual(@as(u64, 17_184), sl.context_used);
    try testing.expectEqual(@as(?u32, null), sl.context_total);
}

test "con ventana configurada el total es el real del modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var app = try app_mod.ThriftyApp.init(alloc, .{ .context_window = 1_048_576 });
    defer app.deinit();
    try app.messages.append(alloc, try billedMessage(alloc, "assistant", 17_184, 800, 12_288));

    const sl = app.renderContext().statusline;
    try testing.expectEqual(@as(u64, 17_184), sl.context_used);
    try testing.expectEqual(@as(?u32, 1_048_576), sl.context_total);
}

test "contextTokens ignora mensajes sin facturación" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try billedMessage(alloc, "assistant", 9_000, 100, null),
        try plainMessage(alloc, "tool"),
        try plainMessage(alloc, "user"),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    try testing.expectEqual(@as(u64, 9_000), app.contextTokens());
}

// ---------------------------------------------------------------------------
// Ventanas VERIFICADAS (docs.z.ai + models.dev), no estimadas
// ---------------------------------------------------------------------------

test "glm-5.3-flash tiene 1M de contexto, con o sin prefijo de proveedor" {
    const cw = miniswe.models.context_windows;
    // docs.z.ai (GLM-5.3: "1M-token context window") + models.dev
    // (`zai/glm-5.3-flash` → limit.context 1.000.000).
    try testing.expectEqual(@as(?u32, 1_000_000), cw.lookup("zai/glm-5.3-flash"));
    try testing.expectEqual(@as(?u32, 1_000_000), cw.lookup("GLM-5.3-Flash"));
    try testing.expectEqual(@as(?u32, 1_000_000), cw.lookup("zai-org/GLM-5.3"));
    try testing.expectEqual(@as(?u32, 1_000_000), cw.lookup("glm-5.3-flashx"));
}

test "sin cifra verificada no se inventa denominador" {
    const cw = miniswe.models.context_windows;
    try testing.expectEqual(@as(?u32, null), cw.lookup("openai/gpt-4o"));
    // El catálogo portado de Maka SÍ trae la familia GLM completa: donde antes
    // no había cifra verificada ahora hay fuente (models.dev vía Maka).
    try testing.expectEqual(@as(?u32, 200_000), cw.lookup("zai/glm-5.1"));
    // Lo que sigue sin fuente no se inventa.
    try testing.expectEqual(@as(?u32, null), cw.lookup("zai/modelo-inexistente-xyz"));
    try testing.expectEqual(@as(?u32, null), cw.lookup(""));
}

// ---------------------------------------------------------------------------
// /usage como instrumento: sesión y ÚLTIMA llamada
//
// El badge del footer ya publica la banda acumulada, pero es un promedio de la
// sesión: después de compactar no dice si ESA petición pegó al cache. La
// tarjeta de /usage expone las dos: el acumulado y la última llamada facturada,
// que es la que mide si el prefijo se reusó.
// ---------------------------------------------------------------------------

test "/usage publica la banda de cache de la sesión y la de la última llamada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try message(alloc, "user", "hola"),
        try billedMessage(alloc, "assistant", 20_000, 10, 0),
        try message(alloc, "user", "otra"),
        try billedMessage(alloc, "assistant", 24_000, 10, 16_000),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    for ("/usage") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const text = try app.transcriptTextForTesting(alloc);
    // Sesión: cached 16k sobre 44k de entrada total → 36%.
    try testing.expect(std.mem.indexOf(u8, text, "cached 16k 36% · fresh 28k") != null);
    // Última llamada: 16k de 24k → 67%.
    try testing.expect(std.mem.indexOf(u8, text, "last call ↑24k ↓10 · cached 16k 67%") != null);
}

test "/usage sin llamadas no inventa bandas de cache" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{};
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    for ("/usage") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const text = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, text, "0 calls") != null);
    // Una tasa sobre nada no es cero: es desconocida (Maka).
    try testing.expect(std.mem.indexOf(u8, text, "cached") == null);
    try testing.expect(std.mem.indexOf(u8, text, "last call") == null);
}

// ---------------------------------------------------------------------------
// /usage: la serie historica de hit por llamada
//
// El acumulado promedia y `last call` mira solo la ultima peticion. La serie
// responde la tercera pregunta: cuando empezo a pegar el cache. Se deriva del
// historial ya facturado, asi que no consulta al modelo ni toca el prefijo.
// ---------------------------------------------------------------------------

test "/usage dibuja la serie de hit por llamada (0% -> 67% -> 80%)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try billedMessage(alloc, "assistant", 20_000, 10, 0),
        try billedMessage(alloc, "assistant", 24_000, 10, 16_000),
        try billedMessage(alloc, "assistant", 20_000, 10, 16_000),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    for ("/usage") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const text = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, text, "cache hit \u{2581}\u{2586}\u{2587} 0%\u{2192}80%") != null);
}

test "/usage con una sola llamada no inventa flecha ni relleno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try billedMessage(alloc, "assistant", 20_000, 10, 16_000),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    for ("/usage") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const text = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, text, "cache hit \u{2587} 80%") != null);
}

test "usageCardText pinta barra visual de cache hit manteniendo contratos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msgs = [_]std.json.Value{
        try billedMessage(alloc, "assistant", 10_000, 200, 8_000),
    };
    var app = try appWith(alloc, &msgs);
    defer app.deinit();

    const card = try app.usageCardText(alloc);
    try testing.expect(std.mem.indexOf(u8, card, "cached 8k 80% · fresh 2k") != null);
    try testing.expect(std.mem.indexOf(u8, card, "█") != null);
    try testing.expect(std.mem.indexOf(u8, card, "░") != null);
}

test "buildSessionStatusLine muestra indexing_label sólo cuando está presente" {
    var buf_on: [200]u8 = undefined;
    const with_idx = ui_render.buildSessionStatusLine(
        "openai/gpt-5",
        .auto,
        false,
        .{ .indexing_label = "grepy indexing" },
        100,
        &buf_on,
    );
    try testing.expect(std.mem.indexOf(u8, with_idx, "grepy indexing") != null);

    var buf_off: [200]u8 = undefined;
    const without_idx = ui_render.buildSessionStatusLine(
        "openai/gpt-5",
        .auto,
        false,
        .{},
        100,
        &buf_off,
    );
    try testing.expect(std.mem.indexOf(u8, without_idx, "grepy indexing") == null);
}
