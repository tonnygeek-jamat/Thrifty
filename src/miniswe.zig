//! Raíz del clon Zig de mini-swe-agent (equivalente a minisweagent/__init__.py).
const std = @import("std");
const builtin = @import("builtin");
pub const fsutil = @import("miniswe/fsutil.zig");
pub const httpclient = @import("miniswe/httpclient.zig");
pub const procrun = @import("miniswe/procrun.zig");
pub const utf8safe = @import("miniswe/utf8safe.zig");
pub const text_cap = @import("miniswe/text_cap.zig");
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
pub const edit_file = @import("miniswe/edit_file.zig");
pub const todo = @import("miniswe/todo.zig");
pub const grepy = @import("miniswe/grepy.zig");
pub const grepy_cbm = @import("miniswe/grepy_cbm.zig");
pub const grepy_cbm_sql = @import("miniswe/grepy_cbm_sql.zig");
pub const grepy_semble_daemon = @import("miniswe/grepy_semble_daemon.zig");
pub const grepy_runtime = @import("miniswe/grepy_runtime.zig");
pub const grepy_shape = @import("miniswe/grepy_shape.zig");
pub const grepy_read = @import("miniswe/grepy_read.zig");
pub const grepy_query = @import("miniswe/grepy_query.zig");
pub const aider = @import("miniswe/aider.zig");
pub const grepy_state = @import("miniswe/grepy_state.zig");
pub const grepy_indexer = @import("miniswe/grepy_indexer.zig");
pub const grepy_setup = @import("miniswe/grepy_setup.zig");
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
    if (builtin.os.tag != .macos and builtin.os.tag != .windows) {
        if (env.get("XDG_CONFIG_HOME")) |xdg| {
            if (xdg.len > 0) return try std.fmt.allocPrint(alloc, "{s}/mini-swe-agent", .{xdg});
        }
    }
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

/// load_dotenv del .env global (python-dotenv): KEY=VALUE, export, comillas, comentarios en línea.
pub fn loadGlobalDotenv(alloc: std.mem.Allocator, path: []const u8, env: *EnvMap, override: bool) !void {
    const src = fsutil.readFileAlloc(alloc, path) catch |err| switch (err) {
        error.FileNotFound => return putVertexDefaultCredentials(alloc, path, env),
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
        var owned_val: ?[]const u8 = null;
        defer if (owned_val) |ov| alloc.free(ov);

        if (val.len > 0 and val[0] == '"') {
            var end_quote: ?usize = null;
            var i: usize = 1;
            while (i < val.len) : (i += 1) {
                if (val[i] == '\\' and i + 1 < val.len) {
                    i += 1;
                } else if (val[i] == '"') {
                    end_quote = i;
                    break;
                }
            }
            if (end_quote) |eq_idx| {
                const inner = val[1..eq_idx];
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(alloc);
                var j: usize = 0;
                while (j < inner.len) : (j += 1) {
                    if (inner[j] == '\\' and j + 1 < inner.len) {
                        j += 1;
                        switch (inner[j]) {
                            'n' => try buf.append(alloc, '\n'),
                            'r' => try buf.append(alloc, '\r'),
                            't' => try buf.append(alloc, '\t'),
                            '\\' => try buf.append(alloc, '\\'),
                            '"' => try buf.append(alloc, '"'),
                            else => {
                                try buf.append(alloc, '\\');
                                try buf.append(alloc, inner[j]);
                            },
                        }
                    } else {
                        try buf.append(alloc, inner[j]);
                    }
                }
                owned_val = try alloc.dupe(u8, buf.items);
                val = owned_val.?;
            }
        } else if (val.len > 0 and val[0] == '\'') {
            const end_quote = std.mem.indexOfScalarPos(u8, val, 1, '\'') orelse val.len;
            val = val[1..end_quote];
        } else {
            var comment_pos: ?usize = null;
            for (val, 0..) |c, ci| {
                if (c == '#' and ci > 0 and (val[ci - 1] == ' ' or val[ci - 1] == '\t')) {
                    comment_pos = ci - 1;
                    break;
                }
            }
            if (comment_pos) |pos| {
                val = val[0..pos];
            }
            val = std.mem.trim(u8, val, " \t");
        }

        if (key.len == 0) continue;
        if (!override and env.get(key) != null) continue;
        try env.put(key, try alloc.dupe(u8, val));
    }
    try putVertexDefaultCredentials(alloc, path, env);
}

/// Credencial nativa de Vertex AI: si junto al `.env` global hay un
/// `vertex-service-account.json`, su ruta queda en
/// THRIFTY_VERTEX_DEFAULT_CREDENTIALS (la más baja en precedencia: la pisan
/// VERTEX_CREDENTIALS y GOOGLE_APPLICATION_CREDENTIALS). Una ruta relativa en
/// esas dos variables se resuelve contra el directorio de config global, que
/// es donde vive el `.env` que las define.
fn putVertexDefaultCredentials(alloc: std.mem.Allocator, env_path: []const u8, env: *EnvMap) !void {
    const dir = std.fs.path.dirname(env_path) orelse return;
    for ([_][]const u8{ "VERTEX_CREDENTIALS", "GOOGLE_APPLICATION_CREDENTIALS" }) |key| {
        const v = env.get(key) orelse continue;
        if (v.len == 0 or std.fs.path.isAbsolute(v)) continue;
        const in_dir = try std.fs.path.join(alloc, &.{ dir, v });
        if (fileExists(alloc, in_dir) and !fileExists(alloc, v)) try env.put(key, in_dir);
    }
    if (env.get("THRIFTY_VERTEX_DEFAULT_CREDENTIALS") != null) return;
    const default_path = try std.fs.path.join(alloc, &.{ dir, models.vertex_auth.default_credentials_file });
    if (fileExists(alloc, default_path)) try env.put("THRIFTY_VERTEX_DEFAULT_CREDENTIALS", default_path);
}

fn fileExists(alloc: std.mem.Allocator, path: []const u8) bool {
    const bytes = fsutil.readFileAlloc(alloc, path) catch return false;
    alloc.free(bytes);
    return true;
}

/// MSWEA_SILENT_STARTUP no vacío silencia el banner de arranque.
pub fn silentStartup(env: *EnvMap) bool {
    const v = env.get("MSWEA_SILENT_STARTUP") orelse return false;
    return v.len > 0;
}
