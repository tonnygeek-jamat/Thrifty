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

    var env = try helpers.processEnv(a);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", "/tmp/mswea-e2e-tui-help");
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

    var env = try helpers.processEnv(a);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", "/tmp/mswea-e2e-tui-notty");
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

    var env = try helpers.processEnv(a);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", "/tmp/mswea-e2e-tui-help");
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
