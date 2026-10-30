//! CONTRATO unit:root — src/miniswe.zig: versión (2.4.6), dir de config global
//! (MSWEA_GLOBAL_CONFIG_DIR o default de plataforma), carga del .env global
//! estilo python-dotenv y flag MSWEA_SILENT_STARTUP. Espejo de minisweagent/__init__.py.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");

test "la versión del clon es la de mini-swe-agent 2.4.6" {
    try std.testing.expectEqualStrings("2.4.6", miniswe.version);
}

test "banner de arranque: prefijo y url de migración exactos" {
    try std.testing.expectEqualStrings("This is mini-swe-agent version ", miniswe.STARTUP_BANNER_PREFIX);
    try std.testing.expectEqualStrings("https://klieret.short.gy/mini-v2-migration", miniswe.MIGRATION_URL);
}

test "globalConfigDir: MSWEA_GLOBAL_CONFIG_DIR tiene prioridad absoluta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_CONFIG_DIR", "/tmp/mi-dir-global" }});
    try std.testing.expectEqualStrings("/tmp/mi-dir-global", try miniswe.globalConfigDir(a, &env));
}

test "globalConfigDir: default de plataforma termina en mini-swe-agent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{});
    const dir = try miniswe.globalConfigDir(a, &env);
    try std.testing.expect(std.mem.endsWith(u8, dir, "mini-swe-agent"));
}

test "globalConfigFile: .env dentro del dir global" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_CONFIG_DIR", "/tmp/mi-dir-global" }});
    const f = try miniswe.globalConfigFile(a, &env);
    try std.testing.expectEqualStrings("/tmp/mi-dir-global/.env", f);
}

test "loadGlobalDotenv: parsea KEY=VALUE, export y comillas; sin override por defecto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const env_path = try std.fmt.allocPrint(a, "{s}/.env", .{rel});
    try helpers.writeFile(a, env_path,
        \\# comentario
        \\PLAIN=uno
        \\export EXPORTED=dos
        \\QUOTED="hola mundo"
        \\SINGLE='comillas simples'
        \\EXISTING=del_archivo
        \\
    );
    var env = try helpers.makeEnv(a, &[_][2][]const u8{ .{ "EXISTING", "del_host" }, .{ "OTRA", "x" } });
    // sin override: las variables ya presentes no se pisan
    try miniswe.loadGlobalDotenv(a, env_path, &env, false);
    try std.testing.expectEqualStrings("uno", env.get("PLAIN").?);
    try std.testing.expectEqualStrings("dos", env.get("EXPORTED").?);
    try std.testing.expectEqualStrings("hola mundo", env.get("QUOTED").?);
    try std.testing.expectEqualStrings("comillas simples", env.get("SINGLE").?);
    try std.testing.expectEqualStrings("del_host", env.get("EXISTING").?);
    try std.testing.expectEqualStrings("x", env.get("OTRA").?);
    // con override: el archivo gana
    try miniswe.loadGlobalDotenv(a, env_path, &env, true);
    try std.testing.expectEqualStrings("del_archivo", env.get("EXISTING").?);
}

test "loadGlobalDotenv: quita comentarios en linea en valores planos y entrecomillados" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const env_path = try std.fmt.allocPrint(a, "{s}/.env", .{rel});
    try helpers.writeFile(a, env_path,
        \\PLAIN=clave_sin_comillas # comentario final
        \\QUOTED="clave \"con\" comillas" # otro comentario
        \\SINGLE='clave single' # comentario single
        \\WITH_HASH=https://example.com/api#anchor # esto no corta el anchor
    );
    var env = try helpers.makeEnv(a, &[_][2][]const u8{});
    try miniswe.loadGlobalDotenv(a, env_path, &env, true);
    try std.testing.expectEqualStrings("clave_sin_comillas", env.get("PLAIN").?);
    try std.testing.expectEqualStrings("clave \"con\" comillas", env.get("QUOTED").?);
    try std.testing.expectEqualStrings("clave single", env.get("SINGLE").?);
    try std.testing.expectEqualStrings("https://example.com/api#anchor", env.get("WITH_HASH").?);
}

test "silentStartup: true solo si MSWEA_SILENT_STARTUP es no vacío" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env_on = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_SILENT_STARTUP", "1" }});
    try std.testing.expect(miniswe.silentStartup(&env_on));
    var env_off = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_SILENT_STARTUP", "" }});
    try std.testing.expect(!miniswe.silentStartup(&env_off));
    var env_empty = try helpers.makeEnv(a, &[_][2][]const u8{});
    try std.testing.expect(!miniswe.silentStartup(&env_empty));
}

test "re-exports de módulos núcleo disponibles en la raíz" {
    _ = miniswe.serialize;
    _ = miniswe.exceptions;
    _ = miniswe.yaml;
    _ = miniswe.template;
    _ = miniswe.config;
    _ = miniswe.message;
    _ = miniswe.models;
    _ = miniswe.environments;
    _ = miniswe.agents;
    _ = miniswe.Model;
    _ = miniswe.Environment;
    _ = miniswe.log;
    _ = miniswe.run.mini;
    _ = miniswe.run.hello_world;
    _ = miniswe.run.mini_extra;
    _ = miniswe.run.batch_progress;
    _ = miniswe.run.swebench;
    _ = miniswe.run.swebench_single;
    _ = miniswe.run.config;
    _ = miniswe.models.actions_toolcall_response;
    _ = miniswe.models.providers;
    _ = miniswe.utf8safe;
}
