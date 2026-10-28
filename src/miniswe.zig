//! Raíz del clon Zig de mini-swe-agent (equivalente a minisweagent/__init__.py).
const std = @import("std");
const builtin = @import("builtin");
pub const fsutil = @import("miniswe/fsutil.zig");
pub const httpclient = @import("miniswe/httpclient.zig");
pub const procrun = @import("miniswe/procrun.zig");
pub const dataset = @import("miniswe/dataset.zig");

pub const version = "2.4.6";
pub const STARTUP_BANNER_PREFIX = "This is mini-swe-agent version ";
pub const MIGRATION_URL = "https://klieret.short.gy/mini-v2-migration";

// ---- módulos ----
pub const serialize = @import("miniswe/serialize.zig");
pub const yaml = @import("miniswe/yaml.zig");
pub const template = @import("miniswe/template.zig");
pub const exceptions = @import("miniswe/exceptions.zig");
pub const message = @import("miniswe/message.zig");
pub const grepy = @import("miniswe/grepy.zig");
pub const config = @import("miniswe/config.zig");
pub const log = @import("miniswe/utils/log.zig");
pub const models = @import("miniswe/models.zig");
pub const environments = @import("miniswe/environments.zig");
pub const agents = @import("miniswe/agents.zig");
pub const run = @import("miniswe/run.zig");
pub const tui = @import("miniswe/tui/mod.zig");

pub const Model = models.Model;
pub const Environment = environments.Environment;

// ---- config global + dotenv ----

pub const EnvMap = std.process.Environ.Map;

pub fn globalConfigDir(alloc: std.mem.Allocator, env: *EnvMap) ![]const u8 {
    if (env.get("MSWEA_GLOBAL_CONFIG_DIR")) |d| return try alloc.dupe(u8, d);
    const home: []const u8 = env.get("HOME") orelse homeFromLibc() orelse return error.NoHomeDirectory;
    return switch (builtin.os.tag) {
        .macos => try std.fmt.allocPrint(alloc, "{s}/Library/Application Support/mini-swe-agent", .{home}),
        .windows => try std.fmt.allocPrint(alloc, "{s}\\AppData\\Local\\mini-swe-agent", .{home}),
        else => try std.fmt.allocPrint(alloc, "{s}/.config/mini-swe-agent", .{home}),
    };
}

fn homeFromLibc() ?[]const u8 {
    const e = std.c.environ;
    var i: usize = 0;
    while (e[i]) |entry| : (i += 1) {
        const s = std.mem.span(entry);
        if (std.mem.startsWith(u8, s, "HOME=")) return s[5..];
    }
    return null;
}

pub fn globalConfigFile(alloc: std.mem.Allocator, env: *EnvMap) ![]const u8 {
    const dir = try globalConfigDir(alloc, env);
    return try std.fmt.allocPrint(alloc, "{s}/.env", .{dir});
}

/// load_dotenv del .env global (python-dotenv): KEY=VALUE, export, comillas.
pub fn loadGlobalDotenv(alloc: std.mem.Allocator, path: []const u8, env: *EnvMap, override: bool) !void {
    const src = fsutil.readFileAlloc(alloc, path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "export ")) {
            line = std.mem.trim(u8, line["export ".len..], " \t");
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        var val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (val.len >= 2 and ((val[0] == '"' and val[val.len - 1] == '"') or (val[0] == '\'' and val[val.len - 1] == '\''))) {
            val = val[1 .. val.len - 1];
        }
        if (key.len == 0) continue;
        if (!override and env.get(key) != null) continue;
        try env.put(key, try alloc.dupe(u8, val));
    }
}

/// MSWEA_SILENT_STARTUP no vacío silencia el banner de arranque.
pub fn silentStartup(env: *EnvMap) bool {
    const v = env.get("MSWEA_SILENT_STARTUP") orelse return false;
    return v.len > 0;
}
