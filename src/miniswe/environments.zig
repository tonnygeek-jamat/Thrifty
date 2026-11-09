//! Clon de minisweagent/environments/__init__.py: registro y get_environment.
const std = @import("std");
const Value = std.json.Value;
pub const local = @import("environments/local.zig");
pub const docker = @import("environments/docker.zig");
pub const singularity = @import("environments/singularity.zig");
pub const bubblewrap = @import("environments/bubblewrap.zig");
const serialize = @import("serialize.zig");
const EnvMap = std.process.Environ.Map;

/// _ENVIRONMENT_MAPPING keys, en orden.
pub const ENVIRONMENT_SHORTCUTS = [_][]const u8{
    "docker",       "singularity", "local",   "swerex_docker",
    "swerex_modal", "bubblewrap",  "contree",
};

pub const EnvironmentClassKind = enum {
    docker,
    singularity,
    local,
    swerex_docker,
    swerex_modal,
    bubblewrap,
    contree,
};

pub fn resolveEnvironmentClass(name: []const u8) error{UnknownEnvironment}!EnvironmentClassKind {
    for (ENVIRONMENT_SHORTCUTS, 0..) |shortcut, i| {
        if (std.mem.eql(u8, shortcut, name)) {
            const kinds = [_]EnvironmentClassKind{ .docker, .singularity, .local, .swerex_docker, .swerex_modal, .bubblewrap, .contree };
            return kinds[i];
        }
    }
    return error.UnknownEnvironment;
}

pub const Environment = union(enum) {
    local: local.LocalEnvironment,
    docker: docker.DockerEnvironment,
    singularity: singularity.SingularityEnvironment,
    bubblewrap: *bubblewrap.BubblewrapEnvironment,

    pub fn execute(self: Environment, alloc: std.mem.Allocator, command: Value, cwd: []const u8, host_env: ?*EnvMap, ib: anytype) !Value {
        return switch (self) {
            .local => |e| e.execute(alloc, command, cwd, host_env, ib),
            .docker => |e| e.execute(alloc, command, cwd, host_env, ib),
            .singularity => |e| e.execute(alloc, command, cwd, host_env, ib),
            .bubblewrap => |e| e.execute(alloc, command, cwd, host_env, ib),
        };
    }

    pub fn getTemplateVars(self: Environment, alloc: std.mem.Allocator) !Value {
        return switch (self) {
            .local => |e| e.getTemplateVars(alloc),
            .docker => |e| e.getTemplateVars(alloc),
            .singularity => |e| e.getTemplateVars(alloc),
            .bubblewrap => |e| e.getTemplateVars(alloc),
        };
    }

    pub fn serialize(self: Environment, alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
        return switch (self) {
            .local => |e| e.serialize(alloc),
            .docker => |e| e.serialize(alloc),
            .singularity => |e| e.serialize(alloc),
            .bubblewrap => |e| e.serialize(alloc),
        };
    }

    pub fn interface(self: Environment) Environment {
        return self;
    }

    pub fn cleanup(self: Environment, alloc: std.mem.Allocator) !void {
        return switch (self) {
            .local => |e| e.cleanup(alloc),
            .docker => |e| e.cleanup(alloc),
            .singularity => |e| e.cleanup(alloc),
            .bubblewrap => |e| e.cleanup(alloc),
        };
    }
};

pub const GetEnvironmentError = error{ UnknownEnvironment, UnsupportedEnvironment } || std.mem.Allocator.Error || anyerror;

pub fn getEnvironment(
    alloc: std.mem.Allocator,
    config: Value,
    default_type: []const u8,
    env_map: ?*EnvMap,
    runner: ?docker.CommandRunner,
) GetEnvironmentError!Environment {
    var class_str = default_type;
    if (config == .object) {
        if (config.object.get("environment_class")) |c| {
            if (c == .string) class_str = c.string;
        }
    }
    const kind = try resolveEnvironmentClass(class_str);
    // kwargs = config sin environment_class
    var kwargs: std.json.ObjectMap = .empty;
    if (config == .object) {
        var it = config.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "environment_class")) continue;
            try kwargs.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
    }
    const kv = Value{ .object = kwargs };
    return switch (kind) {
        .local => .{ .local = try local.LocalEnvironment.init(alloc, try localOptsFromValue(alloc, kv)) },
        .docker => .{ .docker = try docker.DockerEnvironment.init(
            alloc,
            try dockerOptsFromValue(alloc, kv),
            env_map,
            runner orelse docker.realRunner(),
        ) },
        .singularity => .{ .singularity = try singularity.SingularityEnvironment.init(
            alloc,
            try singularityOptsFromValue(alloc, kv),
            env_map,
            runner orelse docker.realRunner(),
        ) },
        .bubblewrap => .{ .bubblewrap = try bubblewrap.BubblewrapEnvironment.init(
            alloc,
            try bubblewrapOptsFromValue(alloc, kv, env_map),
        ) },
        .swerex_docker, .swerex_modal, .contree => error.ExternalDependencyUnavailable,
    };
}

// ---------- kwargs Value -> Options ----------

fn strOf(v: ?Value) []const u8 {
    if (v) |x| {
        if (x == .string) return x.string;
    }
    return "";
}

fn strOpt(alloc: std.mem.Allocator, v: ?Value) std.mem.Allocator.Error!?[]const u8 {
    const s = strOf(v);
    if (s.len == 0) return null;
    return try alloc.dupe(u8, s);
}

fn intOf(v: ?Value, default: u32) u32 {
    if (v) |x| {
        if (x == .integer) {
            if (x.integer >= 0) return @intCast(x.integer);
        }
    }
    return default;
}

fn strSlice(alloc: std.mem.Allocator, v: ?Value, default: []const []const u8) std.mem.Allocator.Error![]const []const u8 {
    if (v) |x| {
        if (x == .array) {
            var out = try alloc.alloc([]const u8, x.array.items.len);
            for (x.array.items, 0..) |item, i| {
                out[i] = try alloc.dupe(u8, strOf(item));
            }
            return out;
        }
    }
    var out = try alloc.alloc([]const u8, default.len);
    for (default, 0..) |d, i| out[i] = try alloc.dupe(u8, d);
    return out;
}

fn envOf(v: ?Value) Value {
    if (v) |x| {
        if (x == .object) return x;
    }
    return .{ .object = std.json.ObjectMap.empty };
}

/// Tope de los comandos del modelo en la TUI: `environment.tui_timeout`
/// (segundos, entero >= 0; 0 = sin límite). Sin la clave, sin límite: el
/// `environment.timeout` de 30 s es del agente batch (paridad con
/// mini-swe-agent) y en la TUI mataba un `sleep` o un build largo.
pub fn tuiTimeoutFromValue(v: Value) u32 {
    if (v != .object) return 0;
    const t = v.object.get("tui_timeout") orelse return 0;
    return switch (t) {
        .integer => |i| if (i > 0) @intCast(@min(i, std.math.maxInt(u32))) else 0,
        .float => |x| if (x > 0) @intFromFloat(@min(@ceil(x), @as(f64, std.math.maxInt(u32)))) else 0,
        else => 0,
    };
}

pub fn localOptsFromValue(alloc: std.mem.Allocator, v: Value) std.mem.Allocator.Error!local.Options {
    if (v != .object) return .{};
    const o = v.object;
    return .{
        .cwd = try alloc.dupe(u8, strOf(o.get("cwd"))),
        .env = try serialize.deepCopy(alloc, envOf(o.get("env"))),
        .timeout = intOf(o.get("timeout"), 30),
    };
}

pub fn dockerOptsFromValue(alloc: std.mem.Allocator, v: Value) std.mem.Allocator.Error!docker.Options {
    if (v != .object) return .{};
    const o = v.object;
    return .{
        .image = try alloc.dupe(u8, strOf(o.get("image"))),
        .cwd = try alloc.dupe(u8, strOf(o.get("cwd"))),
        .env = try serialize.deepCopy(alloc, envOf(o.get("env"))),
        .forward_env = try strSlice(alloc, o.get("forward_env"), &.{}),
        .timeout = intOf(o.get("timeout"), 30),
        .executable = try strOpt(alloc, o.get("executable")),
        .run_args = try strSlice(alloc, o.get("run_args"), &.{"--rm"}),
        .container_timeout = try alloc.dupe(u8, blk: {
            const s = strOf(o.get("container_timeout"));
            if (s.len > 0) break :blk s;
            break :blk "2h";
        }),
        .pull_timeout = intOf(o.get("pull_timeout"), 120),
        .interpreter = try strSlice(alloc, o.get("interpreter"), &.{ "bash", "-lc" }),
    };
}

pub fn singularityOptsFromValue(alloc: std.mem.Allocator, v: Value) std.mem.Allocator.Error!singularity.Options {
    if (v != .object) return .{};
    const o = v.object;
    return .{
        .image = try alloc.dupe(u8, strOf(o.get("image"))),
        .cwd = try alloc.dupe(u8, strOf(o.get("cwd"))),
        .env = try serialize.deepCopy(alloc, envOf(o.get("env"))),
        .forward_env = try strSlice(alloc, o.get("forward_env"), &.{}),
        .timeout = intOf(o.get("timeout"), 30),
        .executable = try strOpt(alloc, o.get("executable")),
        .sandbox_build_retries = intOf(o.get("sandbox_build_retries"), 3),
        .global_args = try strSlice(alloc, o.get("global_args"), &.{"--quiet"}),
        .exec_args = try strSlice(alloc, o.get("exec_args"), &.{ "--contain", "--cleanenv", "--fakeroot" }),
    };
}

fn bubblewrapOptsFromValue(alloc: std.mem.Allocator, v: Value, env_map: ?*EnvMap) !bubblewrap.Options {
    return bubblewrap.optsFromValue(alloc, v, env_map);
}
