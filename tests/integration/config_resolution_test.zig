//! CONTRATO integration:config-resolution — resolución real contra filesystem:
//! orden candidatos (ruta explícita > MSWEA_CONFIG_DIR > builtin), merge de
//! varios specs y UTF-8. Espejo de tests/config/test_init.py (fs parts).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const config = miniswe.config;
const serialize = miniswe.serialize;

test "ruta explícita existente gana sobre MSWEA_CONFIG_DIR y builtin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();
    const dir_a = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp_a.sub_path[0..]});
    const dir_b = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp_b.sub_path[0..]});
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/mini.yaml", .{dir_a}), "agent: {cost_limit: 1.0}\n");
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/mini.yaml", .{dir_b}), "agent: {cost_limit: 2.0}\n");

    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIG_DIR", dir_b }});
    // spec explícito apunta a dir_a
    const spec = try std.fmt.allocPrint(a, "{s}/mini.yaml", .{dir_a});
    const got = try config.getConfigPath(a, spec, &env);
    try std.testing.expectEqualStrings(spec, got);
    // sin ruta explícita, gana el env dir (dir_b) antes que el builtin
    const got2 = try config.getConfigPath(a, "mini", &env);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/mini.yaml", .{dir_b}), got2);
}

test "getConfigFromSpec('mini') == getConfigFromSpec('builtin:mini.yaml')" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIG_DIR", "/nonexistent-dir-xyz" }});
    const by_stem = try config.getConfigFromSpec(a, "mini", &env);
    const by_builtin = try config.getConfigFromSpec(a, "builtin:mini.yaml", &env);
    try helpers.expectJsonEq(by_stem, by_builtin);
}

test "merge de varios specs: mini.yaml + override kv (modo yolo)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIG_DIR", "/nonexistent-dir-xyz" }});
    const specs = [_][]const u8{ "mini", "agent.mode=yolo", "model.model_kwargs.temperature=0" };
    var configs: [specs.len]?std.json.Value = undefined;
    for (specs, 0..) |spec, i| {
        configs[i] = try config.getConfigFromSpec(a, spec, &env);
    }
    const merged = try serialize.recursiveMerge(a, &configs);
    const agent = merged.object.get("agent").?;
    try std.testing.expectEqualStrings("yolo", helpers.str(agent.object.get("mode").?));
    try std.testing.expectEqual(@as(f64, 3.0), helpers.f64v(agent.object.get("cost_limit").?));
    try std.testing.expect(agent.object.get("system_template") != null);
    try std.testing.expectEqual(@as(i64, 0), helpers.i64v(merged.object.get("model").?.object.get("model_kwargs").?.object.get("temperature").?));
}

test "YAML con UTF-8 se lee bien (em dash)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const file_path = try std.fmt.allocPrint(a, "{s}/unicode.yaml", .{rel});
    try helpers.writeFile(a, file_path, "system_template: a — b\n");
    const v = try config.getConfigFromSpec(a, file_path, null);
    try std.testing.expectEqualStrings("a — b", helpers.str(v.object.get("system_template").?));
}

test "YAML vacío devuelve null (como yaml.safe_load(''))" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const file_path = try std.fmt.allocPrint(a, "{s}/vacio.yaml", .{rel});
    try helpers.writeFile(a, file_path, "");
    const v = try config.getConfigFromSpec(a, file_path, null);
    try std.testing.expect(v == .null);
}

test "todos los configs builtin parsean sin error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIG_DIR", "/nonexistent-dir-xyz" }});
    for (config.builtinConfigNames()) |name| {
        const v = try config.getConfigFromSpec(a, name, &env);
        _ = v;
    }
}
