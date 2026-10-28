//! CONTRATO unit:singularity-env — clon exacto de
//! minisweagent/environments/singularity.py: sandbox con reintentos,
//! argv exacto de `singularity exec` (regla --pwd, --env forward+config,
//! --writable), timeout, marcador de finalización y cleanup (rmtree).
//! Runner de comandos inyectable (no requiere singularity real).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;
const singularity = miniswe.environments.singularity;

/// Runner falso: registra los argv; puede fallar N veces el build.
const FakeRunner = struct {
    calls: std.ArrayList([]const []const u8),
    next_stdout: []const u8 = "ok\n",
    next_rc: i32 = 0,
    fail_next_builds: usize = 0,
    builds_seen: usize = 0,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8, timeout_s: u32) anyerror!singularity.RunResult {
        _ = timeout_s;
        const self: *FakeRunner = @ptrCast(@alignCast(ctx));
        try self.calls.append(alloc, try alloc.dupe([]const u8, argv));
        // el build es el argv que contiene "build" como subcomando
        if (argv.len > 1 and std.mem.eql(u8, argv[1], "build")) {
            self.builds_seen += 1;
            if (self.builds_seen <= self.fail_next_builds) return error.CalledProcessError;
        }
        return .{ .returncode = self.next_rc, .stdout = self.next_stdout };
    }

    fn runner(self: *FakeRunner) singularity.CommandRunner {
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
    for (expected, argv) |e, g| try std.testing.expectEqualStrings(e, g);
}

// ---------- defaults ----------

test "defaults de SingularityConfig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls };
    const env = try singularity.SingularityEnvironment.init(a, .{ .image = "docker://alpine" }, null, fr.runner());
    const s = try env.serialize(a);
    const ec = s.object.get("info").?.object.get("config").?.object.get("environment").?;
    try std.testing.expectEqualStrings("docker://alpine", helpers.str(ec.object.get("image").?));
    try std.testing.expectEqualStrings("/", helpers.str(ec.object.get("cwd").?));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{}"), ec.object.get("env").?);
    try helpers.expectJsonEq(try helpers.parseJson(a, "[]"), ec.object.get("forward_env").?);
    try std.testing.expectEqual(@as(i64, 30), helpers.i64v(ec.object.get("timeout").?));
    try std.testing.expectEqualStrings("singularity", helpers.str(ec.object.get("executable").?));
    try std.testing.expectEqual(@as(i64, 3), helpers.i64v(ec.object.get("sandbox_build_retries").?));
    try helpers.expectJsonEq(try helpers.parseJson(a, "[\"--quiet\"]"), ec.object.get("global_args").?);
    try helpers.expectJsonEq(try helpers.parseJson(a, "[\"--contain\",\"--cleanenv\",\"--fakeroot\"]"), ec.object.get("exec_args").?);
}

test "MSWEA_SINGULARITY_EXECUTABLE cambia el ejecutable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env_map = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_SINGULARITY_EXECUTABLE", "apptainer" }});
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls };
    const env = try singularity.SingularityEnvironment.init(a, .{ .image = "img" }, &env_map, fr.runner());
    const s = try env.serialize(a);
    try std.testing.expectEqualStrings(
        "apptainer",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("environment").?.object.get("executable").?),
    );
}

// ---------- build del sandbox ----------

test "buildSandboxCommand: argv exacto SIN global_args" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try singularity.buildSandboxCommand(a, "singularity", "/tmp/minisweagent-abcd1234", "docker://alpine");
    // Python: [executable, "build", "--sandbox", sandbox_dir, image] — global_args NO van aquí
    try expectArgv(argv, &.{ "singularity", "build", "--sandbox", "/tmp/minisweagent-abcd1234", "docker://alpine" });
}

test "newSandboxDirname: prefijo minisweagent- + 8 hex, determinista por instancia de build" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = try singularity.newSandboxDirname(a);
    try std.testing.expect(std.mem.startsWith(u8, name, "minisweagent-"));
    const hex = name["minisweagent-".len..];
    try std.testing.expectEqual(@as(usize, 8), hex.len);
    for (hex) |c| try std.testing.expect(std.ascii.isHex(c));
}

test "init reintenta el build hasta sandbox_build_retries y revienta al agotarlos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // falla 2 veces y a la tercera funciona (retries=3): 3 calls de build
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls, .fail_next_builds = 2 };
    const env = try singularity.SingularityEnvironment.init(a, .{ .image = "img" }, null, fr.runner());
    _ = env;
    var builds: usize = 0;
    for (fr.calls.items) |argv| {
        if (argv.len > 1 and std.mem.eql(u8, argv[1], "build")) builds += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), builds);

    // falla SIEMPRE: error tras exactamente 3 intentos
    const calls2: std.ArrayList([]const []const u8) = .empty;
    var fr2 = FakeRunner{ .calls = calls2, .fail_next_builds = 99 };
    const r = singularity.SingularityEnvironment.init(a, .{ .image = "img" }, null, fr2.runner());
    try std.testing.expectError(error.CalledProcessError, r);
    try std.testing.expectEqual(@as(usize, 3), fr2.builds_seen);
}

// ---------- exec ----------

test "buildExecCommand con cwd default '/': SIN --pwd" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = try helpers.makeEnv(a, &[_][2][]const u8{});
    const argv = try singularity.buildExecCommand(
        a,
        .{ .image = "img" },
        "singularity",
        "/tmp/sb1",
        "echo hi",
        "",
        &host,
    );
    try expectArgv(argv, &.{
        "singularity", "--quiet",    "exec",
        "--contain",   "--cleanenv", "--fakeroot",
        "--writable",  "/tmp/sb1",   "bash",
        "-c",          "echo hi",
    });
}

test "buildExecCommand con cwd != '/': --pwd justo antes de los --env" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "HOST_VAR", "host_value" },
        .{ "CONFLICT_VAR", "from_host" },
    });
    const argv = try singularity.buildExecCommand(
        a,
        .{
            .image = "img",
            .cwd = "/testbed",
            .env = try helpers.parseJson(a, "{\"SET_VAR\":\"from_config\",\"CONFLICT_VAR\":\"from_config\"}"),
            .forward_env = &.{ "HOST_VAR", "NONEXISTENT_VAR", "CONFLICT_VAR" },
        },
        "singularity",
        "/tmp/sb2",
        "echo hi",
        "",
        &host,
    );
    try expectArgv(argv, &.{
        "singularity",              "--quiet",             "exec",
        "--contain",                "--cleanenv",          "--fakeroot",
        "--pwd",                    "/testbed",            "--env",
        "HOST_VAR=host_value",      "--env",               "CONFLICT_VAR=from_host",
        "--env",                    "SET_VAR=from_config", "--env",
        "CONFLICT_VAR=from_config", "--writable",          "/tmp/sb2",
        "bash",                     "-c",                  "echo hi",
    });
}

test "buildExecCommand: cwd por argumento manda sobre el del config (y '/' no agrega --pwd)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = try helpers.makeEnv(a, &[_][2][]const u8{});
    const argv = try singularity.buildExecCommand(
        a,
        .{ .image = "img", .cwd = "/config" },
        "singularity",
        "/tmp/sb3",
        "pwd",
        "/desde_arg",
        &host,
    );
    var found_pwd = false;
    for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--pwd")) {
            found_pwd = true;
            try std.testing.expectEqualStrings("/desde_arg", argv[i + 1]);
        }
    }
    try std.testing.expect(found_pwd);
}

// ---------- execute ----------

test "execute: salida normal y marcador -> Submitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls, .next_stdout = "hello world\n" };
    const env = try singularity.SingularityEnvironment.init(a, .{ .image = "img" }, null, fr.runner());
    const out = try env.execute(a, try cmd(a, "echo 'hello world'"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expectEqualStrings("hello world\n", helpers.str(out.object.get("output").?));
    try std.testing.expectEqual(@as(i64, 0), helpers.i64v(out.object.get("returncode").?));
    try std.testing.expectEqualStrings("", helpers.str(out.object.get("exception_info").?));

    var fr2 = FakeRunner{ .calls = calls, .next_stdout = "COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\nresultado\n" };
    const env2 = try singularity.SingularityEnvironment.init(a, .{ .image = "img" }, null, fr2.runner());
    var ib = exceptions.InterruptBuffer{};
    _ = try env2.execute(a, try cmd(a, "echo ok"), "", null, &ib);
    const interrupt = ib.take().?;
    try std.testing.expect(interrupt.err == error.Submitted);
    try std.testing.expectEqualStrings("resultado\n", helpers.str(interrupt.messages[0].object.get("extra").?.object.get("submission").?));
}

test "execute: timeout mapea a returncode -1 + TimeoutExpired" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Failing = struct {
        fn call(ctx: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8, timeout_s: u32) anyerror!singularity.RunResult {
            _ = ctx;
            _ = alloc;
            _ = argv;
            _ = timeout_s;
            return error.CommandTimeout;
        }
    };
    var ctx: u8 = 0;
    const runner = singularity.CommandRunner{ .ctx = &ctx, .call = Failing.call };
    const env = try singularity.SingularityEnvironment.init(a, .{ .image = "img" }, null, runner);
    const out = try env.execute(a, try cmd(a, "sleep 10"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expectEqual(@as(i64, -1), helpers.i64v(out.object.get("returncode").?));
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(out.object.get("exception_info").?), "An error occurred while executing the command:") != null);
    try std.testing.expectEqualStrings(
        "TimeoutExpired",
        helpers.str(out.object.get("extra").?.object.get("exception_type").?),
    );
}

// ---------- template vars / serialize / cleanup ----------

test "getTemplateVars: solo config + kwargs (SIN uname y SIN os.environ)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls };
    const env = try singularity.SingularityEnvironment.init(a, .{ .image = "img", .timeout = 7 }, null, fr.runner());
    const vars = try env.getTemplateVars(a);
    try std.testing.expectEqual(@as(i64, 7), helpers.i64v(vars.object.get("timeout").?));
    try std.testing.expect(vars.object.get("image") != null);
    try std.testing.expect(vars.object.get("system") == null);
    try std.testing.expect(vars.object.get("HOME") == null);
}

test "serialize: environment_type exacto; cleanup elimina el sandbox" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls: std.ArrayList([]const []const u8) = .empty;
    var fr = FakeRunner{ .calls = calls };
    const env = try singularity.SingularityEnvironment.init(a, .{ .image = "img" }, null, fr.runner());
    const s = try env.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.environments.singularity.SingularityEnvironment",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("environment_type").?),
    );
    // cleanup borra el directorio del sandbox (ignorable si ya no existe)
    try env.cleanup(a);
    try env.cleanup(a); // idempotente (ignore_errors)
}

test "ENVIRONMENT_TYPE_NAME constante" {
    try std.testing.expectEqualStrings(
        "minisweagent.environments.singularity.SingularityEnvironment",
        singularity.ENVIRONMENT_TYPE_NAME,
    );
}
