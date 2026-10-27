//! CONTRATO e2e:mini-extra-cli — el binario `mini-extra`: listado de
//! subcomandos (config/inspect/swebench/swebench-single/programbench),
//! `config set`/`config unset` sobre el .env del dir global.
const std = @import("std");
const helpers = @import("test_helpers");

const Outcome = struct { code: u8, stdout: []const u8, stderr: []const u8 };

const OUTPUTS_JSON =
    "[{\"role\":\"assistant\",\"content\":\"r1\",\"extra\":{\"actions\":[{\"command\":\"echo hello\"}],\"cost\":1.0}}," ++
    "{\"role\":\"assistant\",\"content\":\"r2\",\"extra\":{\"actions\":[{\"command\":\"echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\"}],\"cost\":1.0}}]";

fn runExtra(alloc: std.mem.Allocator, extra_bin: []const u8, global_dir: []const u8, args: []const []const u8) !Outcome {
    var env = try helpers.processEnv(alloc);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", global_dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, extra_bin);
    try argv.appendSlice(alloc, args);
    const r = try helpers.runChild(alloc, argv.items, &env);
    return .{ .code = r.code, .stdout = r.stdout, .stderr = r.stderr };
}

test "mini-extra sin args: lista los subcomandos y sale 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    const res = try runExtra(a, "zig-out/bin/mini-extra", tmp_abs, &.{});
    try std.testing.expectEqual(@as(u8, 0), res.code);
    for ([_][]const u8{ "config", "inspect", "swebench", "swebench-single", "programbench" }) |sub| {
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, sub) != null);
    }
}

test "mini-extra -h: misma ayuda" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const res = try runExtra(a, "zig-out/bin/mini-extra", tmp_abs, &.{"-h"});
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "config") != null);
}

test "mini-extra config set/unset escribe el .env del dir global" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const extra_bin = "zig-out/bin/mini-extra";
    const env_path = try std.fmt.allocPrint(a, "{s}/.env", .{tmp_abs});

    // set — python-dotenv set_key escribe el valor ENTRE COMILLAS SIMPLES
    const r1 = try runExtra(a, extra_bin, tmp_abs, &.{ "config", "set", "MSWEA_FOO", "bar" });
    try std.testing.expectEqual(@as(u8, 0), r1.code);
    const f1 = try helpers.readFileAlloc(a, env_path);
    try std.testing.expect(std.mem.indexOf(u8, f1, "MSWEA_FOO='bar'") != null);

    // set de otro key conserva el primero
    const r2 = try runExtra(a, extra_bin, tmp_abs, &.{ "config", "set", "MSWEA_MODEL_NAME", "test-model" });
    try std.testing.expectEqual(@as(u8, 0), r2.code);
    const f2 = try helpers.readFileAlloc(a, env_path);
    try std.testing.expect(std.mem.indexOf(u8, f2, "MSWEA_FOO='bar'") != null);
    try std.testing.expect(std.mem.indexOf(u8, f2, "MSWEA_MODEL_NAME='test-model'") != null);

    // unset elimina la entrada completa
    const r3 = try runExtra(a, extra_bin, tmp_abs, &.{ "config", "unset", "MSWEA_FOO" });
    try std.testing.expectEqual(@as(u8, 0), r3.code);
    const f3 = try helpers.readFileAlloc(a, env_path);
    try std.testing.expect(std.mem.indexOf(u8, f3, "MSWEA_FOO") == null);
    try std.testing.expect(std.mem.indexOf(u8, f3, "MSWEA_MODEL_NAME='test-model'") != null);
}

test "mini-extra config edit invoca $EDITOR sobre el .env" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const extra_bin = "zig-out/bin/mini-extra";

    // EDITOR=/bin/echo: mini-extra debe invocarlo pasando la ruta del .env,
    // así que la ruta del .env aparece en la salida estándar del hijo.
    var env = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "PATH", "/usr/bin:/bin:/usr/sbin:/sbin" },
        .{ "MSWEA_GLOBAL_CONFIG_DIR", tmp_abs },
        .{ "MSWEA_SILENT_STARTUP", "1" },
        .{ "EDITOR", "/bin/echo" },
    });
    const argv = [_][]const u8{ extra_bin, "config", "edit" };
    const r = try helpers.runChild(a, &argv, &env);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, ".env") != null);
}

test "mini-extra con subcomando desconocido imprime la ayuda y sale 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const res = try runExtra(a, "zig-out/bin/mini-extra", tmp_abs, &.{"subcomando-bogus"});
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "config") != null);
}

test "mini-extra sin args: docstring con 'central entry point' (primera línea)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const res = try runExtra(a, "zig-out/bin/mini-extra", tmp_abs, &.{});
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "central entry point for all extra commands") != null);
}

test "mini-extra config --help lista setup/set/unset/edit (dispatch a la subapp)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const res = try runExtra(a, "zig-out/bin/mini-extra", tmp_abs, &.{ "config", "--help" });
    try std.testing.expectEqual(@as(u8, 0), res.code);
    for ([_][]const u8{ "setup", "set", "unset", "edit" }) |cmd| {
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, cmd) != null);
    }
}

test "mini-extra inspect (alias i) --help sale 0 con sus flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    // alias corto y largo
    const by_alias = try runExtra(a, "zig-out/bin/mini-extra", tmp_abs, &.{ "i", "--help" });
    try std.testing.expectEqual(@as(u8, 0), by_alias.code);
    const by_name = try runExtra(a, "zig-out/bin/mini-extra", tmp_abs, &.{ "inspector", "--help" });
    try std.testing.expectEqual(@as(u8, 0), by_name.code);
    try std.testing.expect(std.mem.indexOf(u8, by_name.stdout, "--reasoning") != null);
}

test "mini-extra swebench --help y swebench-single --help (flags de benchmarks)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const sb = try runExtra(a, "zig-out/bin/mini-extra", tmp_abs, &.{ "swebench", "--help" });
    try std.testing.expectEqual(@as(u8, 0), sb.code);
    for ([_][]const u8{ "--subset", "--split", "--slice", "--filter", "--shuffle", "-w" }) |flag| {
        try std.testing.expect(std.mem.indexOf(u8, sb.stdout, flag) != null);
    }
    const single = try runExtra(a, "zig-out/bin/mini-extra", tmp_abs, &.{ "swebench-single", "--help" });
    try std.testing.expectEqual(@as(u8, 0), single.code);
    try std.testing.expect(std.mem.indexOf(u8, single.stdout, "--instance") != null);
}

test "mini-extra programbench --help sale 0 con sus flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const res = try runExtra(a, "zig-out/bin/mini-extra", tmp_abs, &.{ "programbench", "--help" });
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "--slice") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "--filter") != null);
}

test "mini sin MSWEA_CONFIGURED: corre el wizard de setup y luego la tarea (gate de primera vez)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const global_dir = try std.fmt.allocPrint(a, "{s}/global", .{tmp_abs});
    const out = try std.fmt.allocPrint(a, "{s}/first.traj.json", .{tmp_abs});

    // entorno SIN MSWEA_CONFIGURED
    var env = try helpers.processEnv(a);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", global_dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");

    // stdin alimenta: 1) modelo default del wizard 2) nombre de api key (vacío: se salta)
    // 3) la tarea del prompt multilinea (hasta EOF)
    const argv = [_][]const u8{
        "zig-out/bin/mini",
        "--agent-class",
        "default",
        "-m",
        "test-model",
        "-c",
        "model.model_class=deterministic",
        "-c",
        "model.outputs=" ++ OUTPUTS_JSON,
        "-c",
        "agent.system_template=S",
        "-c",
        "agent.instance_template=T",
        "-o",
        out,
    };
    const res = try helpers.runChildWithStdin(a, &argv, &env, "mi-modelo\n\nrun the task\n");
    if (res.code != 0) std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
    try std.testing.expectEqual(@as(u8, 0), res.code);
    // el wizard corrió y terminó
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "Config finished.") != null);
    // el .env global quedó configurado (formato dotenv citado)
    const env_file = try helpers.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/.env", .{global_dir}));
    try std.testing.expect(std.mem.indexOf(u8, env_file, "MSWEA_MODEL_NAME='mi-modelo'") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_file, "MSWEA_CONFIGURED='true'") != null);
    // y después del wizard la corrida completó normalmente
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, out));
    try std.testing.expectEqualStrings(
        "Submitted",
        helpers.str(data.object.get("info").?.object.get("exit_status").?),
    );
}

test "mini-extra inspect: BadParameter por path inexistente o dir vacío (sin TUI)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const global_dir = try std.fmt.allocPrint(a, "{s}/g", .{tmp_abs});

    // path inexistente: "Error: Path '<path>' does not exist" y salida != 0
    const missing = try std.fmt.allocPrint(a, "{s}/no-existe", .{tmp_abs});
    const r1 = try runExtra(a, "zig-out/bin/mini-extra", global_dir, &.{ "inspect", missing });
    try std.testing.expect(r1.code != 0);
    const combined1 = try std.fmt.allocPrint(a, "{s}{s}", .{ r1.stdout, r1.stderr });
    try std.testing.expect(std.mem.indexOf(
        u8,
        combined1,
        try std.fmt.allocPrint(a, "Error: Path '{s}' does not exist", .{missing}),
    ) != null);

    // dir vacío: "No trajectory files found in '<path>'" y salida != 0
    const empty_dir = try std.fmt.allocPrint(a, "{s}/vacio", .{tmp_abs});
    try helpers.makeDir(a, empty_dir);
    const r2 = try runExtra(a, "zig-out/bin/mini-extra", global_dir, &.{ "inspect", empty_dir });
    try std.testing.expect(r2.code != 0);
    const combined2 = try std.fmt.allocPrint(a, "{s}{s}", .{ r2.stdout, r2.stderr });
    try std.testing.expect(std.mem.indexOf(
        u8,
        combined2,
        try std.fmt.allocPrint(a, "No trajectory files found in '{s}'", .{empty_dir}),
    ) != null);
}
