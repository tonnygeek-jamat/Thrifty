//! CONTRATO unit:docker-env — clon exacto de minisweagent/environments/docker.py:
//! defaults de DockerEnvironmentConfig, comando `docker run` de arranque, comando
//! `docker exec` con forward_env/env (env gana, va después), timeout, marcador de
//! finalización y cleanup. Se usa un CommandRunner falso (no requiere docker).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;
const docker = miniswe.environments.docker;

/// Runner falso: registra los argv y devuelve salida prefijada.
const FakeRunner = struct {
    calls: std.ArrayList([]const []const u8),
    timeouts: std.ArrayList(u32) = .empty,
    next_stdout: []const u8 = "fakeid123\n",
    next_rc: i32 = 0,
    fail_with_timeout: bool = false,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8, timeout_s: u32) anyerror!docker.RunResult {
        const self: *FakeRunner = @ptrCast(@alignCast(ctx));
        const dup = try alloc.dupe([]const u8, argv);
        try self.calls.append(alloc, dup);
        try self.timeouts.append(alloc, timeout_s);
        if (self.fail_with_timeout) return error.CommandTimeout;
        return .{ .returncode = self.next_rc, .stdout = self.next_stdout };
    }

    fn runner(self: *FakeRunner) docker.CommandRunner {
        return .{ .ctx = self, .call = call };
    }
};

fn cmd(alloc: std.mem.Allocator, command: []const u8) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", std.json.Value{ .string = command });
    return .{ .object = o };
}

fn expectArgv(argv: []const []const u8, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, argv.len);
    for (expected, argv) |e, g| {
        try std.testing.expectEqualStrings(e, g);
    }
}

test "defaults de DockerEnvironmentConfig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls };
    _ = &calls;
    const env = try docker.DockerEnvironment.init(a, .{ .image = "python:3.11" }, null, fr.runner());
    const s = try env.serialize(a);
    const ec = s.object.get("info").?.object.get("config").?.object.get("environment").?;
    try std.testing.expectEqualStrings("python:3.11", helpers.str(ec.object.get("image").?));
    try std.testing.expectEqualStrings("/", helpers.str(ec.object.get("cwd").?));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{}"), ec.object.get("env").?);
    try helpers.expectJsonEq(try helpers.parseJson(a, "[]"), ec.object.get("forward_env").?);
    try std.testing.expectEqual(@as(i64, 30), helpers.i64v(ec.object.get("timeout").?));
    try std.testing.expectEqualStrings("docker", helpers.str(ec.object.get("executable").?));
    try helpers.expectJsonEq(try helpers.parseJson(a, "[\"--rm\"]"), ec.object.get("run_args").?);
    try std.testing.expectEqualStrings("2h", helpers.str(ec.object.get("container_timeout").?));
    try std.testing.expectEqual(@as(i64, 120), helpers.i64v(ec.object.get("pull_timeout").?));
    try helpers.expectJsonEq(try helpers.parseJson(a, "[\"bash\",\"-lc\"]"), ec.object.get("interpreter").?);
}

test "MSWEA_DOCKER_EXECUTABLE cambia el ejecutable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env_map = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_DOCKER_EXECUTABLE", "podman" }});
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls };
    const env = try docker.DockerEnvironment.init(a, .{ .image = "img" }, &env_map, fr.runner());
    const s = try env.serialize(a);
    try std.testing.expectEqualStrings(
        "podman",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("environment").?.object.get("executable").?),
    );
}

test "buildStartCommand: argv exacto de `docker run` con defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try docker.buildStartCommand(a, .{ .image = "swe.img" }, "docker", "minisweagent-abcd1234");
    try expectArgv(argv, &.{
        "docker",     "run",     "-d",       "--name", "minisweagent-abcd1234",
        "-w",         "/",       "--rm",     "swe.img",
        "sleep",      "2h",
    });
}

test "buildStartCommand con run_args e imagen custom (argv real)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try docker.buildStartCommand(a, .{
        .image = "swe.img",
        .cwd = "/testbed",
        .run_args = &.{ "--rm", "--memory", "4g" },
        .container_timeout = "1h",
    }, "docker", "minisweagent-00000000");
    try expectArgv(argv, &.{
        "docker", "run",     "-d",         "--name", "minisweagent-00000000",
        "-w",     "/testbed", "--rm",      "--memory", "4g",
        "swe.img", "sleep",   "1h",
    });
}

test "generateContainerName: prefijo minisweagent- + 8 hex" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = try docker.generateContainerName(a);
    try std.testing.expect(std.mem.startsWith(u8, name, "minisweagent-"));
    const hex = name["minisweagent-".len..];
    try std.testing.expectEqual(@as(usize, 8), hex.len);
    for (hex) |c| {
        try std.testing.expect(std.ascii.isHex(c));
    }
}

test "init arranca el contenedor y guarda el id (stdout sin whitespace)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls, .next_stdout = "abc123def\n" };
    const env = try docker.DockerEnvironment.init(a, .{ .image = "img" }, null, fr.runner());
    try std.testing.expectEqualStrings("abc123def", env.containerId().?);
    try std.testing.expectEqual(@as(usize, 1), fr.calls.items.len);
    try std.testing.expectEqualStrings("run", fr.calls.items[0][1]);
}

test "buildExecCommand: forward_env solo si está en el host; config env va después" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "HOST_VAR", "host_value" },
        .{ "CONFLICT_VAR", "from_host" },
    });
    const argv = try docker.buildExecCommand(a, .{
        .image = "img",
        .env = try helpers.parseJson(a, "{\"SET_VAR\":\"from_config\",\"CONFLICT_VAR\":\"from_config\"}"),
        .forward_env = &.{ "HOST_VAR", "NONEXISTENT_VAR", "CONFLICT_VAR" },
    }, "docker", "cid9", "echo hi", "/", host);
    try expectArgv(argv, &.{
        "docker", "exec", "-w", "/",
        "-e",     "HOST_VAR=host_value",
        "-e",     "CONFLICT_VAR=from_host",
        "-e",     "SET_VAR=from_config",
        "-e",     "CONFLICT_VAR=from_config",
        "cid9",   "bash", "-lc", "echo hi",
    });
}

test "execute: salida del runner como output + marcador -> Submitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls, .next_stdout = "COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\nresultado final\n" };
    const env = try docker.DockerEnvironment.init(a, .{ .image = "img" }, null, fr.runner());
    var ib = exceptions.InterruptBuffer{};
    const out = try env.execute(a, try cmd(a, "echo ok"), "", null, &ib);
    _ = out;
    const interrupt = ib.take().?;
    try std.testing.expect(interrupt.err == error.Submitted);
    try std.testing.expectEqualStrings("resultado final\n", helpers.str(interrupt.messages[0].object.get("extra").?.object.get("submission").?));
}

test "execute: salida normal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls, .next_stdout = "hello world\n", .next_rc = 0 };
    const env = try docker.DockerEnvironment.init(a, .{ .image = "img" }, null, fr.runner());
    const out = try env.execute(a, try cmd(a, "echo 'hello world'"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expectEqualStrings("hello world\n", helpers.str(out.object.get("output").?));
    try std.testing.expectEqual(@as(i64, 0), helpers.i64v(out.object.get("returncode").?));
    try std.testing.expectEqualStrings("", helpers.str(out.object.get("exception_info").?));
    // la llamada registrada es un docker exec
    try std.testing.expectEqualStrings("exec", fr.calls.items[1][1]);
}

test "execute: timeout del runner mapea a returncode -1 + TimeoutExpired" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls, .fail_with_timeout = true };
    const env = try docker.DockerEnvironment.init(a, .{ .image = "img" }, null, fr.runner());
    const out = try env.execute(a, try cmd(a, "sleep 10"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expectEqual(@as(i64, -1), helpers.i64v(out.object.get("returncode").?));
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(out.object.get("exception_info").?), "An error occurred while executing the command:") != null);
    try std.testing.expectEqualStrings(
        "TimeoutExpired",
        helpers.str(out.object.get("extra").?.object.get("exception_type").?),
    );
}

test "cleanupCommand: comando shell exacto (async)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try docker.cleanupCommand(a, "docker", "abc123");
    try std.testing.expectEqualStrings("(timeout 60 docker stop abc123 || docker rm -f abc123) >/dev/null 2>&1 &", c);
}

test "arranque usa pull_timeout y exec usa timeout (docker.py:95 vs :119)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls };
    _ = &calls;
    const env = try docker.DockerEnvironment.init(a, .{ .image = "img", .pull_timeout = 120, .timeout = 30 }, null, fr.runner());
    _ = try env.execute(a, try cmd(a, "echo hi"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expectEqual(@as(usize, 2), fr.calls.items.len);
    try std.testing.expectEqual(@as(u32, 120), fr.timeouts.items[0]); // docker run: pull_timeout
    try std.testing.expectEqual(@as(u32, 30), fr.timeouts.items[1]); // docker exec: timeout
}

test "init: fallo del docker run (check=True) se propaga" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls, .next_rc = 1 };
    _ = &calls;
    const r = docker.DockerEnvironment.init(a, .{ .image = "img" }, null, fr.runner());
    try std.testing.expectError(error.ContainerStartFailed, r);
}

test "getTemplateVars: config + uname, SIN el entorno del host" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls };
    const env = try docker.DockerEnvironment.init(a, .{ .image = "img" }, null, fr.runner());
    const vars = try env.getTemplateVars(a);
    try std.testing.expect(vars.object.get("image") != null);
    for ([_][]const u8{ "system", "node", "release", "version", "machine" }) |k| {
        try std.testing.expect(vars.object.get(k) != null);
    }
    // a diferencia de LocalEnvironment, docker NO fusiona os.environ
    try std.testing.expect(vars.object.get("HOME") == null);
}

test "serialize: environment_type de docker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls };
    const env = try docker.DockerEnvironment.init(a, .{ .image = "img" }, null, fr.runner());
    const s = try env.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.environments.docker.DockerEnvironment",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("environment_type").?),
    );
}
