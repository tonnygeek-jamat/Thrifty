//! CONTRATO unit:env-registry — clon de minisweagent/environments/__init__.py:
//! mapeo de shortcuts a clases de entorno y get_environment con default_type.
const std = @import("std");
const helpers = @import("test_helpers");
const environments = miniswe.environments;
const miniswe = @import("miniswe");

test "los shortcuts de entorno son exactamente los de _ENVIRONMENT_MAPPING" {
    const expected = [_][]const u8{
        "docker",       "singularity", "local",   "swerex_docker",
        "swerex_modal", "bubblewrap",  "contree",
    };
    const got = environments.ENVIRONMENT_SHORTCUTS;
    try std.testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| try std.testing.expectEqualStrings(e, g);
}

test "resolveEnvironmentClass: todos los shortcuts resuelven" {
    try std.testing.expectEqual(environments.EnvironmentClassKind.local, try environments.resolveEnvironmentClass("local"));
    try std.testing.expectEqual(environments.EnvironmentClassKind.docker, try environments.resolveEnvironmentClass("docker"));
    try std.testing.expectEqual(environments.EnvironmentClassKind.singularity, try environments.resolveEnvironmentClass("singularity"));
    try std.testing.expectEqual(environments.EnvironmentClassKind.swerex_docker, try environments.resolveEnvironmentClass("swerex_docker"));
    try std.testing.expectEqual(environments.EnvironmentClassKind.swerex_modal, try environments.resolveEnvironmentClass("swerex_modal"));
    try std.testing.expectEqual(environments.EnvironmentClassKind.bubblewrap, try environments.resolveEnvironmentClass("bubblewrap"));
    try std.testing.expectEqual(environments.EnvironmentClassKind.contree, try environments.resolveEnvironmentClass("contree"));
}

test "resolveEnvironmentClass: desconocido lanza UnknownEnvironment" {
    try std.testing.expectError(error.UnknownEnvironment, environments.resolveEnvironmentClass("bogus"));
    try std.testing.expectError(error.UnknownEnvironment, environments.resolveEnvironmentClass(""));
}

test "getEnvironment: default_type local con config vacío" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try environments.getEnvironment(a, try helpers.parseJson(a, "{}"), "local", null, null);
    const s = try env.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.environments.local.LocalEnvironment",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("environment_type").?),
    );
}

test "getEnvironment: environment_class del config pisa al default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var calls: std.ArrayList([]const []const u8) = .empty;
    const Fake = struct {
        calls: *std.ArrayList([]const []const u8),
        fn call(ctx: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8, timeout_s: u32) anyerror!miniswe.environments.docker.RunResult {
            _ = timeout_s;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.calls.append(alloc, try alloc.dupe([]const u8, argv));
            return .{ .returncode = 0, .stdout = "cid\n" };
        }
    };
    var fr = Fake{ .calls = &calls };
    const runner = miniswe.environments.docker.CommandRunner{
        .ctx = &fr,
        .call = Fake.call,
    };
    const cfg = try helpers.parseJson(a,
        \\{"environment_class":"docker","image":"alpine","executable":"fakedocker"}
    );
    const env = try environments.getEnvironment(a, cfg, "local", null, runner);
    const s = try env.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.environments.docker.DockerEnvironment",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("environment_type").?),
    );
    try std.testing.expectEqualStrings("alpine", helpers.str(s.object.get("info").?.object.get("config").?.object.get("environment").?.object.get("image").?));
}

test "getEnvironment: el resto del config son kwargs del constructor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try helpers.parseJson(a, "{\"cwd\":\"/tmp\",\"timeout\":5}");
    const env = try environments.getEnvironment(a, cfg, "local", null, null);
    const s = try env.serialize(a);
    const ec = s.object.get("info").?.object.get("config").?.object.get("environment").?;
    try std.testing.expectEqualStrings("/tmp", helpers.str(ec.object.get("cwd").?));
    try std.testing.expectEqual(@as(i64, 5), helpers.i64v(ec.object.get("timeout").?));
}

test "singularity registrado con su nombre de clase exacto" {
    try std.testing.expectEqualStrings(
        "minisweagent.environments.singularity.SingularityEnvironment",
        environments.singularity.ENVIRONMENT_TYPE_NAME,
    );
}

test "re-exports de módulos concretos" {
    _ = environments.local;
    _ = environments.docker;
    _ = environments.singularity;
    _ = miniswe.Environment;
}
