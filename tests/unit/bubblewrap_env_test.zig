//! CONTRATO unit:bubblewrap-env - entorno bubblewrap (extra/bubblewrap.py):
//! wrapper_args exactos de upstream, buildCommand determinista, execute via
//! un ejecutable falso (/bin/echo) que refleja el argv, serialize y registro.
//! swerex/contree requieren dependencias externas: error exacto.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const bubblewrap = miniswe.environments.bubblewrap;
const environments = miniswe.environments;

test "DEFAULT_WRAPPER_ARGS: lista exacta de upstream bubblewrap.py" {
    const expected = [_][]const u8{
        "--unshare-user-try",
        "--ro-bind",
        "/usr",
        "/usr",
        "--ro-bind",
        "/bin",
        "/bin",
        "--ro-bind",
        "/lib",
        "/lib",
        "--ro-bind",
        "/lib64",
        "/lib64",
        "--ro-bind",
        "/etc",
        "/etc",
        "--tmpfs",
        "/tmp",
        "--proc",
        "/proc",
        "--dev",
        "/dev",
        "--new-session",
        "--setenv",
        "PATH",
        "/usr/local/bin:/usr/sbin:/usr/bin:/bin",
    };
    try std.testing.expectEqual(expected.len, bubblewrap.DEFAULT_WRAPPER_ARGS.len);
    for (expected, bubblewrap.DEFAULT_WRAPPER_ARGS) |e, g| {
        try std.testing.expectEqualStrings(e, g);
    }
}

test "Options defaults: cwd vacio, timeout 30, executable bwrap" {
    const o = bubblewrap.Options{};
    try std.testing.expectEqualStrings("", o.cwd);
    try std.testing.expectEqual(@as(u32, 30), o.timeout);
    try std.testing.expectEqualStrings("bwrap", o.executable);
}

test "buildCommand: [exe] ++ wrapper ++ bind/chdir cwd ++ setenvs ++ bash -c cmd" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const opts = bubblewrap.Options{
        .executable = "bwrap-bin",
        .wrapper_args = &.{ "--alpha", "--beta" },
        .env = try helpers.parseJson(a, "{\"K1\": \"V1\", \"K2\": \"V2\"}"),
    };
    const argv = try bubblewrap.buildCommand(a, opts, "/w", "echo hola");
    const expected = [_][]const u8{
        "bwrap-bin", "--alpha",   "--beta",
        "--bind",    "/w",        "/w",
        "--chdir",   "/w",        "--setenv",
        "K1",        "V1",        "--setenv",
        "K2",        "V2",        "bash",
        "-c",        "echo hola",
    };
    try std.testing.expectEqual(expected.len, argv.len);
    for (expected, argv) |e, g| try std.testing.expectEqualStrings(e, g);
}

test "execute con /bin/echo como ejecutable: argv completo llega al comando" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    const env = try bubblewrap.BubblewrapEnvironment.init(a, .{
        .executable = "/bin/echo",
        .cwd = rel,
        .env = try helpers.parseJson(a, "{\"MARCADOR\": \"xyz-789\"}"),
    });
    var ib = miniswe.exceptions.InterruptBuffer{};
    const out = try env.execute(a, try helpers.parseJson(a, "{\"command\":\"COMANDO-FINAL\"}"), "", null, &ib);
    try std.testing.expectEqual(@as(i64, 0), helpers.i64v(out.object.get("returncode").?));
    const output = helpers.str(out.object.get("output").?);
    // el wrapper completo se refleja en la salida de echo
    try std.testing.expect(std.mem.indexOf(u8, output, "--chdir") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "xyz-789") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "COMANDO-FINAL") != null);
}

test "execute: cwd por argumento pisa al del config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const otro = try std.fmt.allocPrint(a, "{s}/otro", .{rel});
    try helpers.makeDir(a, otro);

    const env = try bubblewrap.BubblewrapEnvironment.init(a, .{
        .executable = "/bin/echo",
        .cwd = rel,
    });
    var ib = miniswe.exceptions.InterruptBuffer{};
    const out = try env.execute(a, try helpers.parseJson(a, "{\"command\":\"x\"}"), otro, null, &ib);
    const output = helpers.str(out.object.get("output").?);
    // --chdir aparece DOS veces: bind par y chdir... el argumento manda
    try std.testing.expect(std.mem.indexOf(u8, output, "otro") != null);
}

test "serialize: environment_type completo estilo Python + config dump" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const env = try bubblewrap.BubblewrapEnvironment.init(a, .{ .executable = "bwrap-x" });
    const s = try env.serialize(a);
    const cfg = s.object.get("info").?.object.get("config").?;
    try std.testing.expectEqualStrings(
        "minisweagent.environments.extra.bubblewrap.BubblewrapEnvironment",
        helpers.str(cfg.object.get("environment_type").?),
    );
    const ec = cfg.object.get("environment").?;
    try std.testing.expectEqualStrings("bwrap-x", helpers.str(ec.object.get("executable").?));
    try std.testing.expectEqual(@as(i64, 30), helpers.i64v(ec.object.get("timeout").?));
    try std.testing.expect(ec.object.get("wrapper_args") != null);
    try std.testing.expect(ec.object.get("cwd") != null);
    try std.testing.expect(ec.object.get("env") != null);
}

test "getEnvironment('bubblewrap') construye el entorno real desde config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = try helpers.parseJson(a,
        \\{"environment_class": "bubblewrap", "executable": "/bin/echo"}
    );
    const e = try environments.getEnvironment(a, cfg, "local", null, null);
    const s = try e.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.environments.extra.bubblewrap.BubblewrapEnvironment",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("environment_type").?),
    );
}

test "swerex/contree: dependencia externa -> error.ExternalDependencyUnavailable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectError(
        error.ExternalDependencyUnavailable,
        environments.getEnvironment(a, try helpers.parseJson(a, "{\"environment_class\": \"swerex_docker\"}"), "local", null, null),
    );
    try std.testing.expectError(
        error.ExternalDependencyUnavailable,
        environments.getEnvironment(a, try helpers.parseJson(a, "{\"environment_class\": \"swerex_modal\"}"), "local", null, null),
    );
    try std.testing.expectError(
        error.ExternalDependencyUnavailable,
        environments.getEnvironment(a, try helpers.parseJson(a, "{\"environment_class\": \"contree\"}"), "local", null, null),
    );
}
