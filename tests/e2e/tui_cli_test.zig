//! CONTRATO e2e:tui-cli (v2, endurecido) — superficie del binario NUEVO
//! mini-tui (el cascarón fx alojando al agente de Thrifty). No toca ningún
//! contrato existente: los binarios mini/mini-swe-agent/mini-extra/mini-e/
//! mini-hello-world quedan intactos.
//!
//! v2 (PLAN_TUI.md §3.8 y §4) AÑADE la regresión del bug de saltos de línea:
//! el binario actual emite "\n" literales (backslash + n) en 13 sitios; el
//! help debe tener saltos REALES y ninguna secuencia backslash-n.
const std = @import("std");
const helpers = @import("test_helpers");

test "mini-tui --help imprime uso y sale 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    var env = try helpers.processEnv(a);
    try env.put("HOME", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");

    const argv = [_][]const u8{ "zig-out/bin/mini-tui", "--help" };
    const res = try helpers.runChild(a, &argv, &env);
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "mini-tui") != null);
}

test "mini-tui sin TTY muere con NotATerminal y exit 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    var env = try helpers.processEnv(a);
    try env.put("HOME", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");

    const argv = [_][]const u8{"zig-out/bin/mini-tui"};
    // stdin vacío desde un archivo: el hijo ve EOF inmediato y jamás un TTY.
    const res = try helpers.runChildWithStdin(a, &argv, &env, "");
    try std.testing.expectEqual(@as(u8, 1), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "NotATerminal") != null);
}

test "regresión \\n literal: --help imprime saltos de línea reales" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    var env = try helpers.processEnv(a);
    try env.put("HOME", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");

    const argv = [_][]const u8{ "zig-out/bin/mini-tui", "--help" };
    const res = try helpers.runChild(a, &argv, &env);
    try std.testing.expectEqual(@as(u8, 0), res.code);

    // El bug (PLAN_TUI.md §3.8): los textos usaban "\\n" literal en los
    // strings de Zig, así que el terminal mostraba backslash-n. El help
    // corregido tiene líneas de verdad (>= 3 saltos) y NINGUNA secuencia
    // literal backslash-n.
    try std.testing.expect(std.mem.count(u8, res.stdout, "\n") >= 3);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\\n") == null);
}

test "--version y los flags incompletos explican el error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.processEnv(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try env.put("HOME", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");

    const version = try helpers.runChild(a, &.{ "zig-out/bin/mini-tui", "--version" }, &env);
    try std.testing.expectEqual(@as(u8, 0), version.code);
    try std.testing.expect(std.mem.indexOf(u8, version.stdout, "thrifty ") != null);

    const missing = try helpers.runChild(a, &.{ "zig-out/bin/mini-tui", "-m" }, &env);
    try std.testing.expectEqual(@as(u8, 2), missing.code);
    try std.testing.expect(
        std.mem.indexOf(u8, missing.stderr, "necesita el nombre del modelo") != null or
            std.mem.indexOf(u8, missing.stdout, "necesita el nombre del modelo") != null,
    );

    const unknown = try helpers.runChild(a, &.{ "zig-out/bin/mini-tui", "--wat" }, &env);
    try std.testing.expectEqual(@as(u8, 2), unknown.code);
    try std.testing.expect(
        std.mem.indexOf(u8, unknown.stderr, "opción desconocida: --wat") != null or
            std.mem.indexOf(u8, unknown.stdout, "opción desconocida: --wat") != null,
    );

    // `--opt=valor` llega al arranque del TUI (y ahí muere por falta de TTY,
    // no por opción desconocida).
    const inline_model = try helpers.runChildWithStdin(
        a,
        &.{ "zig-out/bin/mini-tui", "--model=zai/glm-5.3-flash" },
        &env,
        "",
    );
    try std.testing.expectEqual(@as(u8, 1), inline_model.code);
    try std.testing.expect(std.mem.indexOf(u8, inline_model.stderr, "NotATerminal") != null);
}

test "sessions export produce markdown seguro y JSON completo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const sessions = try std.fmt.allocPrint(a, "{s}/sessions", .{dir});
    const json_path = try std.fmt.allocPrint(a, "{s}/session.json", .{dir});

    const tui = @import("miniswe").tui;
    const history = tui.session_history;
    var store = try history.Store.open(a, sessions);
    defer store.close(a);
    const body = "{\"role\":\"user\",\"content\":\"hola \\u001b[2J\"}";
    try store.write(.{
        .meta = .{
            .id = "export12",
            .cwd = dir,
            .title = "export",
            .model = "fake/model",
            .effort = "auto",
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .message_count = 1,
            .user_turns = 1,
        },
        .create = true,
        .from = 0,
        .roles = &.{"user"},
        .bodies = &.{body},
    });

    var env = try helpers.processEnv(a);
    try env.put("HOME", dir);
    try env.put("THRIFTY_SESSIONS_DIR", sessions);
    const markdown = try helpers.runChild(a, &.{ "zig-out/bin/mini-tui", "sessions", "export", "export12" }, &env);
    try std.testing.expectEqual(@as(u8, 0), markdown.code);
    try std.testing.expect(std.mem.indexOf(u8, markdown.stdout, "# Thrifty session export12") != null);
    try std.testing.expect(std.mem.indexOf(u8, markdown.stdout, "hola \\x1b[2J") != null);
    try std.testing.expect(std.mem.indexOf(u8, markdown.stdout, "\x1b[2J") == null);

    const json = try helpers.runChild(a, &.{ "zig-out/bin/mini-tui", "sessions", "export", "export12", "--json", json_path }, &env);
    try std.testing.expectEqual(@as(u8, 0), json.code);
    const exported = try helpers.readFileAlloc(a, json_path);
    try std.testing.expect(std.mem.indexOf(u8, exported, "\"id\":\"export12\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, exported, "\"user_turns\":1") != null);
}
