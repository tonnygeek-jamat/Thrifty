//! CONTRATO unit:config — espejo exacto de minisweagent/config/__init__.py
//! (get_config_path, _key_value_spec_to_nested_dict, get_config_from_spec)
//! + configs builtin embebidas (default.yaml, mini.yaml, mini_textbased.yaml,
//! benchmarks/*.yaml). Espejo de tests/config/test_init.py.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const config = miniswe.config;

// ---------- _key_value_spec_to_nested_dict ----------

test "kv spec: valor string simple y con comillas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"key\":\"value\"}"),
        try config.keyValueSpecToNestedDict(a, "key=value"),
    );
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"key\":\"value\"}"),
        try config.keyValueSpecToNestedDict(a, "key=\"value\""),
    );
}

test "kv spec: claves anidadas por puntos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"agent\":{\"mode\":\"yolo\"}}"),
        try config.keyValueSpecToNestedDict(a, "agent.mode=yolo"),
    );
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"a\":{\"b\":{\"c\":\"value\"}}}"),
        try config.keyValueSpecToNestedDict(a, "a.b.c=value"),
    );
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"a\":{\"b\":{\"c\":{\"d\":{\"e\":\"value\"}}}}}"),
        try config.keyValueSpecToNestedDict(a, "a.b.c.d.e=value"),
    );
}

test "kv spec: enteros, negativos y cero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"count\":42}"), try config.keyValueSpecToNestedDict(a, "count=42"));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"value\":-10}"), try config.keyValueSpecToNestedDict(a, "value=-10"));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"value\":0}"), try config.keyValueSpecToNestedDict(a, "value=0"));
}

test "kv spec: flotantes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"temperature\":0.7}"), try config.keyValueSpecToNestedDict(a, "temperature=0.7"));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"value\":-3.14}"), try config.keyValueSpecToNestedDict(a, "value=-3.14"));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"value\":0.0}"), try config.keyValueSpecToNestedDict(a, "value=0.0"));
}

test "kv spec: booleans y null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"enabled\":true}"), try config.keyValueSpecToNestedDict(a, "enabled=true"));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"enabled\":false}"), try config.keyValueSpecToNestedDict(a, "enabled=false"));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"value\":null}"), try config.keyValueSpecToNestedDict(a, "value=null"));
}

test "kv spec: listas y dicts JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"tags\":[\"a\",\"b\",\"c\"]}"), try config.keyValueSpecToNestedDict(a, "tags=[\"a\",\"b\",\"c\"]"));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"numbers\":[1,2,3]}"), try config.keyValueSpecToNestedDict(a, "numbers=[1,2,3]"));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"config\":{\"key\":\"value\"}}"), try config.keyValueSpecToNestedDict(a, "config={\"key\":\"value\"}"));
}

test "kv spec: anidados con valores tipados y ejemplo real de modelo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"model\":{\"max_tokens\":1000}}"),
        try config.keyValueSpecToNestedDict(a, "model.max_tokens=1000"),
    );
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"model\":{\"temperature\":0.5}}"),
        try config.keyValueSpecToNestedDict(a, "model.temperature=0.5"),
    );
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"agent\":{\"verbose\":true}}"),
        try config.keyValueSpecToNestedDict(a, "agent.verbose=true"),
    );
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"model\":{\"model_name\":\"anthropic/claude-sonnet-4-5-20250929\"}}"),
        try config.keyValueSpecToNestedDict(a, "model.model_name=anthropic/claude-sonnet-4-5-20250929"),
    );
}

test "kv spec: string vacío y con espacios" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"key\":\"\"}"), try config.keyValueSpecToNestedDict(a, "key=\"\""));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"message\":\"hello world\"}"), try config.keyValueSpecToNestedDict(a, "message=\"hello world\""));
}

test "kv spec: clave vacía lanza InvalidConfigSpec con 'empty config key'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "=value", "model..name=value", "model.=value" }) |spec| {
        try std.testing.expectError(error.InvalidConfigSpec, config.keyValueSpecToNestedDict(a, spec));
        try std.testing.expect(std.mem.indexOf(u8, config.keyValueSpecProblem(spec).?, "empty config key") != null);
    }
    try std.testing.expect(config.keyValueSpecProblem("a.b=c") == null);
}

// ---------- get_config_from_spec ----------

test "getConfigFromSpec: usa kv spec cuando hay '='" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"agent\":{\"mode\":\"yolo\"}}"),
        try config.getConfigFromSpec(a, "agent.mode=yolo", null),
    );
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"model\":{\"max_tokens\":500}}"),
        try config.getConfigFromSpec(a, "model.max_tokens=500", null),
    );
}

test "getConfigFromSpec: carga YAML del filesystem" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const file_path = try std.fmt.allocPrint(a, "{s}/test.yaml", .{rel});
    try helpers.writeFile(a, file_path, "key: value\nnumber: 42\n");
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"key\":\"value\",\"number\":42}"),
        try config.getConfigFromSpec(a, file_path, null),
    );
}

test "getConfigFromSpec: builtin 'mini' carga mini.yaml embebido" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try config.getConfigFromSpec(a, "mini", null);
    try std.testing.expect(v == .object);
    const agent = v.object.get("agent").?;
    try std.testing.expectEqualStrings("confirm", helpers.str(agent.object.get("mode").?));
    try std.testing.expectEqual(@as(f64, 3.0), helpers.f64v(agent.object.get("cost_limit").?));
    try std.testing.expect(agent.object.get("system_template") != null);
    try std.testing.expect(v.object.get("model").?.object.get("observation_template") != null);
    try std.testing.expect(v.object.get("environment").?.object.get("env") != null);
}

// ---------- get_config_path ----------

test "getConfigPath: añade sufijo .yaml y resuelve ruta explícita existente" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const file_path = try std.fmt.allocPrint(a, "{s}/mycfg.yaml", .{rel});
    try helpers.writeFile(a, file_path, "x: 1\n");
    // sin sufijo -> prueba con .yaml
    const spec_no_ext = try std.fmt.allocPrint(a, "{s}/mycfg", .{rel});
    const got = try config.getConfigPath(a, spec_no_ext, null);
    try std.testing.expectEqualStrings(file_path, got);
    // con sufijo directo
    const got2 = try config.getConfigPath(a, file_path, null);
    try std.testing.expectEqualStrings(file_path, got2);
}

test "getConfigPath: MSWEA_CONFIG_DIR es el segundo candidato" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const file_path = try std.fmt.allocPrint(a, "{s}/other.yaml", .{rel});
    try helpers.writeFile(a, file_path, "x: 1\n");
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIG_DIR", rel }});
    const got = try config.getConfigPath(a, "other", &env);
    try std.testing.expectEqualStrings(file_path, got);
}

test "getConfigPath: fallback a builtin con prefijo builtin:" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // sin MSWEA_CONFIG_DIR y sin archivo en cwd, "mini" cae al builtin
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIG_DIR", "/nonexistent-dir-xyz" }});
    try std.testing.expectEqualStrings("builtin:mini.yaml", try config.getConfigPath(a, "mini", &env));
    try std.testing.expectEqualStrings("builtin:default.yaml", try config.getConfigPath(a, "default", &env));
    try std.testing.expectEqualStrings(
        "builtin:benchmarks/swebench.yaml",
        try config.getConfigPath(a, "swebench", &env),
    );
}

test "getConfigPath: todos los configs builtin son encontrables por su stem" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIG_DIR", "/nonexistent-dir-xyz" }});
    const names = config.builtinConfigNames();
    // el conjunto EXACTO de configs builtin, en orden estable
    // (config/*.yaml + config/benchmarks/*.yaml de la fuente Python)
    const expected = [_][]const u8{
        "default.yaml",                     "mini.yaml",
        "mini_textbased.yaml",              "benchmarks/programbench.yaml",
        "benchmarks/swebench.yaml",         "benchmarks/swebench_backticks.yaml",
        "benchmarks/swebench_modal.yaml",   "benchmarks/swebench_xml.yaml",
    };
    try std.testing.expectEqual(expected.len, names.len);
    for (expected, names) |e, g| try std.testing.expectEqualStrings(e, g);
    for (names) |name| {
        // stem: basename sin .yaml (benchmarks/swebench.yaml -> swebench)
        const basename = if (std.mem.lastIndexOfScalar(u8, name, '/')) |i| name[i + 1 ..] else name;
        const stem = basename[0 .. basename.len - 5];
        _ = try config.getConfigPath(a, stem, &env);
    }
}

test "getConfigPath: inexistente lanza ConfigFileNotFound y describe los candidatos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIG_DIR", "/nonexistent-dir-xyz" }});
    try std.testing.expectError(error.ConfigFileNotFound, config.getConfigPath(a, "zzz-no-existe", &env));
    const desc = try config.describeConfigSearch(a, "zzz-no-existe", &env);
    try std.testing.expect(std.mem.indexOf(u8, desc, "Could not find config file for zzz-no-existe") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc, "/nonexistent-dir-xyz") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc, "zzz-no-existe.yaml") != null);
}

test "builtinConfigSource: fuente embebida para todos los configs" {
    const names = config.builtinConfigNames();
    for (names) |name| {
        const src = config.builtinConfigSource(name);
        try std.testing.expect(src != null);
        try std.testing.expect(src.?.len > 0);
    }
    try std.testing.expect(config.builtinConfigSource("no-existe.yaml") == null);
}
