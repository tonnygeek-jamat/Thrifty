//! CONTRATO unit:tui-auto-retry — reintento automático del paso y comandos
//! sin el límite de 30 s (plan «reintentos persistentes», 2026-11-09).
//!
//! - autoRetryDelayS: base × 1, 2, 4, 8 y luego × 20, recortada a la ventana.
//! - autoRetryOptionsFromEnv: THRIFTY_AUTO_RETRY_WINDOW (8 h; 0 apaga) y
//!   THRIFTY_AUTO_RETRY_BASE_DELAY (15 s).
//! - isTransientFailure: la regla de la cola «; reintenta» (timeout,
//!   conexión, 5xx, 429 sin cuota); cuota, credencial, 4xx y URL inválida no.
//! - Comandos: la TUI no mata el bash del modelo (environment.tui_timeout, 0
//!   por defecto); el arnés pone su tope por llamada (clave `timeout`
//!   del dict), también en los grupos paralelos; la nota de entorno lo dice.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const app_mod = miniswe.tui.app;
const registry = miniswe.models.model_registry;
const sp = miniswe.tui.system_prompt;
const pe = miniswe.tui.parallel_execution;
const local = miniswe.environments.local;
const testing = std.testing;

test "autoRetryDelayS: 15 s → 30 s → 1 min → 2 min → 5 min y se queda en 5 min" {
    const expected = [_]u64{ 15, 30, 60, 120, 300, 300, 300 };
    for (expected, 1..) |want, attempt| {
        try testing.expectEqual(want, app_mod.autoRetryDelayS(15, @intCast(attempt), 1_000_000));
    }
    // Nunca pasa del final de la ventana.
    try testing.expectEqual(@as(u64, 7), app_mod.autoRetryDelayS(15, 5, 7));
    try testing.expectEqual(@as(u64, 0), app_mod.autoRetryDelayS(15, 1, 0));
    // Base 0: sin espera (contratos).
    try testing.expectEqual(@as(u64, 0), app_mod.autoRetryDelayS(0, 3, 100));
}

test "autoRetryOptionsFromEnv: 8 h y 15 s por defecto, 0 apaga, inválido cae al default" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var none = try helpers.makeEnv(a, &.{});
    const d = app_mod.autoRetryOptionsFromEnv(&none);
    try testing.expectEqual(@as(u32, 8 * 3600), d.window_s);
    try testing.expectEqual(@as(u32, 15), d.base_delay_s);
    var off = try helpers.makeEnv(a, &.{ .{ "THRIFTY_AUTO_RETRY_WINDOW", "0" }, .{ "THRIFTY_AUTO_RETRY_BASE_DELAY", "2" } });
    const o = app_mod.autoRetryOptionsFromEnv(&off);
    try testing.expectEqual(@as(u32, 0), o.window_s);
    try testing.expectEqual(@as(u32, 2), o.base_delay_s);
    var bad = try helpers.makeEnv(a, &.{ .{ "THRIFTY_AUTO_RETRY_WINDOW", "toda la noche" }, .{ "THRIFTY_AUTO_RETRY_BASE_DELAY", "-1" } });
    const b = app_mod.autoRetryOptionsFromEnv(&bad);
    try testing.expectEqual(@as(u32, 8 * 3600), b.window_s);
    try testing.expectEqual(@as(u32, 15), b.base_delay_s);
}

test "isTransientFailure: reintenta timeouts, conexión, 5xx y 429; no cuota, credencial, 4xx ni URL inválida" {
    const gw: registry.ErrorContext = .{};
    try testing.expect(registry.isTransientFailure("TimeoutError", "Timeout: sin respuesta en 600s", gw));
    try testing.expect(registry.isTransientFailure("TimeoutError", "Timeout: la respuesta superó el plazo total de 3600s", gw));
    try testing.expect(registry.isTransientFailure("ApiConnectionError", "Request failed: error.ConnectionRefused", gw));
    try testing.expect(registry.isTransientFailure("InternalServerError", "HTTP 503: {\"error\":{\"message\":\"overloaded\"}}", .{ .gateway = false }));
    try testing.expect(registry.isTransientFailure("RateLimitError", "HTTP 429: {\"error\":{\"message\":\"slow down\"}}", .{ .gateway = false }));
    // Definitivos: reintentar recarga la misma respuesta.
    try testing.expect(!registry.isTransientFailure("RateLimitError", "HTTP 429: {\"error\":{\"code\":\"1113\",\"message\":\"Insufficient balance\"}}", .{ .gateway = false }));
    try testing.expect(!registry.isTransientFailure("AuthenticationError", "HTTP 401: {\"error\":{\"message\":\"invalid api key\"}}", .{ .gateway = false, .key_env = "GLM_API_KEY" }));
    try testing.expect(!registry.isTransientFailure("BadRequestError", "HTTP 422: {\"error\":{\"message\":\"bad\"}}", gw));
    try testing.expect(!registry.isTransientFailure("ApiConnectionError", "URL inválida http://:x: error.InvalidPort", gw));
    try testing.expect(!registry.isTransientFailure("MissingApiKey", "falta KIMI_API_KEY para Kimi", gw));
}

test "apiErrorLineWithTail: mismo formato que apiErrorLineFor con la cola pedida" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try registry.apiErrorLineWithTail(a, "TimeoutError", "Timeout: sin respuesta en 600s", .{}, "reintento automático 2 en 30s");
    try testing.expectEqualStrings("API: TimeoutError (sin respuesta en 600s) — reintento automático 2 en 30s", line);
    const closed = try registry.apiErrorLineFor(a, "TimeoutError", "Timeout: sin respuesta en 600s", .{});
    try testing.expectEqualStrings("API: TimeoutError (sin respuesta en 600s) — el turno se cerró; reintenta", closed);
}

test "tuiTimeoutFromValue: sin clave no hay límite; environment.timeout (batch) no aplica" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = miniswe.environments;
    try testing.expectEqual(@as(u32, 0), env.tuiTimeoutFromValue(try helpers.parseJson(a, "{}")));
    try testing.expectEqual(@as(u32, 0), env.tuiTimeoutFromValue(try helpers.parseJson(a, "{\"timeout\":30}")));
    try testing.expectEqual(@as(u32, 120), env.tuiTimeoutFromValue(try helpers.parseJson(a, "{\"timeout\":30,\"tui_timeout\":120}")));
    try testing.expectEqual(@as(u32, 0), env.tuiTimeoutFromValue(try helpers.parseJson(a, "{\"tui_timeout\":0}")));
    try testing.expectEqual(@as(u32, 2), env.tuiTimeoutFromValue(try helpers.parseJson(a, "{\"tui_timeout\":1.5}")));
    try testing.expectEqual(@as(u32, 0), env.tuiTimeoutFromValue(try helpers.parseJson(a, "{\"tui_timeout\":-5}")));
    try testing.expectEqual(@as(u32, 0), env.tuiTimeoutFromValue(.null));
}

fn command(a: std.mem.Allocator, cmd: []const u8, timeout: ?i64) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "command", .{ .string = cmd });
    if (timeout) |t| try o.put(a, "timeout", .{ .integer = t });
    return .{ .object = o };
}

fn strField(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const f = v.object.get(key) orelse return "";
    return if (f == .string) f.string else "";
}

fn intField(v: std.json.Value, key: []const u8) i64 {
    if (v != .object) return 0;
    const f = v.object.get(key) orelse return 0;
    return if (f == .integer) f.integer else 0;
}

test "LocalEnvironment: con timeout 0 un comando de 2 s termina; la clave timeout del dict pone el tope de esa llamada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ib = miniswe.exceptions.InterruptBuffer{};
    const env = try local.LocalEnvironment.init(a, .{ .timeout = 0 });

    const slow = try env.execute(a, try command(a, "sleep 2; echo DESPERTE", null), "", null, &ib);
    try testing.expectEqual(@as(i64, 0), intField(slow, "returncode"));
    try testing.expect(std.mem.indexOf(u8, strField(slow, "output"), "DESPERTE") != null);

    const capped = try env.execute(a, try command(a, "sleep 5; echo NUNCA", 1), "", null, &ib);
    try testing.expectEqual(@as(i64, -1), intField(capped, "returncode"));
    try testing.expect(std.mem.indexOf(u8, strField(capped, "exception_info"), "timed out after 1 seconds") != null);
    try testing.expect(std.mem.indexOf(u8, strField(capped, "output"), "NUNCA") == null);

    // Un tope del dict sustituye al del entorno también hacia arriba.
    const env30 = try local.LocalEnvironment.init(a, .{ .timeout = 1 });
    const longer = try env30.execute(a, try command(a, "sleep 2; echo OK", 5), "", null, &ib);
    try testing.expectEqual(@as(i64, 0), intField(longer, "returncode"));
    // Un valor inválido (0 o negativo) se ignora: manda el del entorno.
    const ignored = try env30.execute(a, try command(a, "sleep 3; echo NO", 0), "", null, &ib);
    try testing.expectEqual(@as(i64, -1), intField(ignored, "returncode"));
}

fn runGroup(group: *pe.Group) void {
    while (true) {
        group.pump();
        if (group.done()) break;
        group.wait(50);
    }
    group.join();
}

test "Group: el tope por slot llega al entorno (Grepy lleva el del arnés; el bash, ninguno)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env: miniswe.environments.Environment = .{ .local = try local.LocalEnvironment.init(a, .{ .timeout = 0 }) };
    var group = try pe.Group.init(a, env, "", &.{ "sleep 3; echo CAPADO", "sleep 1.5; echo LIBRE" }, 8);
    defer group.deinit(a);
    group.slots[0].timeout_s = 1;
    runGroup(&group);
    const capped = try group.attempt(a, 0);
    const free = try group.attempt(a, 1);
    try testing.expect(capped == .completed and free == .completed);
    try testing.expect(std.mem.indexOf(u8, strField(capped.completed.out, "exception_info"), "timed out after 1 seconds") != null);
    try testing.expect(std.mem.indexOf(u8, strField(free.completed.out, "output"), "LIBRE") != null);
    try testing.expectEqual(@as(i64, 30), @as(i64, app_mod.harness_command_timeout_s));
}

test "nota de entorno sin límite: lo dice y explica cómo esperar y lanzar servidores" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try local.LocalEnvironment.init(a, .{ .cwd = "/tmp/proyecto", .timeout = 0 });
    const note = try sp.environmentNote(a, try env.getTemplateVars(a));
    try testing.expect(std.mem.indexOf(u8, note, "(cd doesn't persist). Read files by line range") != null);
    try testing.expect(std.mem.indexOf(u8, note, "Commands have no time limit") != null);
    try testing.expect(std.mem.indexOf(u8, note, "run sleep N and continue when it returns") != null);
    try testing.expect(std.mem.indexOf(u8, note, "nohup") != null);
    try testing.expect(std.mem.indexOf(u8, note, "killed after") == null);
    // Con un tope, la nota de siempre y sin la frase nueva.
    const capped = try local.LocalEnvironment.init(a, .{ .cwd = "/tmp/proyecto", .timeout = 45 });
    const note45 = try sp.environmentNote(a, try capped.getTemplateVars(a));
    try testing.expect(std.mem.indexOf(u8, note45, "killed after 45 s.") != null);
    try testing.expect(std.mem.indexOf(u8, note45, "no time limit") == null);
}

test "auto_retry_until_ms y compactación reflejan estado vivo en Thinking y footer" {
    const render = miniswe.tui.render;
    const thrifty = miniswe.tui.thrifty_theme;
    defer render.applyTheme(miniswe.tui.theme.palette.fx_dark, null);
    render.applyTheme(thrifty.builtin(false), null);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 24, .cols = 80 });
    defer app.deinit();

    var should_exit = false;
    const cb = app.callbacks(&should_exit);

    const now_ms = app_mod.ThriftyApp.nowMillisForTesting();
    app.auto_retry_until_ms = now_ms + 5_500;
    const plan_proj = app.footerPlannerInput().activity_projection;
    try testing.expect(plan_proj == .turn_thinking);
    try testing.expect(plan_proj.turn_thinking.tone == .warning);
    try cb.commit_frame(cb.ctx);
    const retry_wire = app.frameBytes();
    try testing.expect(std.mem.indexOf(u8, retry_wire, "reintento automático") != null);
    try testing.expect(std.mem.indexOf(u8, retry_wire, render.warning_style) != null);

    app.auto_retry_until_ms = 0;
    const op_id = app.compaction_progress.begin(.manual, null, now_ms);
    app.compaction_progress.running(op_id, .summary);
    try cb.commit_frame(cb.ctx);
    const compact_wire = app.frameBytes();
    try testing.expect(std.mem.indexOf(u8, compact_wire, "Compacting") != null);
    try testing.expect(std.mem.indexOf(u8, compact_wire, "summarizing context") != null);
}
