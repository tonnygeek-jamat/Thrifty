//! Clon de minisweagent/run/utilities/config.py.
const std = @import("std");
const EnvMap = std.process.Environ.Map;
const fsutil = @import("../fsutil.zig");

pub const IO = struct {
    ctx: *anyopaque,
    readLine: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?[]const u8,
    write: *const fn (ctx: *anyopaque, bytes: []const u8) void,
};

pub fn setKey(alloc: std.mem.Allocator, path: []const u8, key: []const u8, value: []const u8) !void {
    const existing = fsutil.readFileAlloc(alloc, path) catch "";
    var out: std.ArrayList(u8) = .empty;
    var replaced = false;
    var it = std.mem.splitScalar(u8, existing, '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        if (std.mem.startsWith(u8, raw, key) and raw.len > key.len and raw[key.len] == '=') {
            if (!replaced) {
                try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s}='{s}'", .{ key, value }));
                try out.append(alloc, '\n');
                replaced = true;
            }
            continue;
        }
        try out.appendSlice(alloc, raw);
        try out.append(alloc, '\n');
    }
    if (!replaced) {
        try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s}='{s}'", .{ key, value }));
        try out.append(alloc, '\n');
    }
    try fsutil.writeFile(alloc, path, out.items);
}

pub fn unsetKey(alloc: std.mem.Allocator, path: []const u8, key: []const u8) !void {
    const existing = fsutil.readFileAlloc(alloc, path) catch return;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, existing, '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        if (std.mem.startsWith(u8, raw, key) and raw.len > key.len and raw[key.len] == '=') {
            continue;
        }
        try out.appendSlice(alloc, raw);
        try out.append(alloc, '\n');
    }
    try fsutil.writeFile(alloc, path, out.items);
}

const SETUP_HELP =
    \\Welcome to the mini-swe-agent configuration wizard!
    \\
    \\Some example models (see https://mini-swe-agent.com/latest/quickstart/ for more):
    \\- anthropic/claude-opus-4-6-20260205 (API key: ANTHROPIC_API_KEY)
    \\- openai/gpt-5.4 (API key: OPENAI_API_KEY)
    \\- gemini/gemini-3-pro-preview (API key: GEMINI_API_KEY)
    \\
    \\Note: Please always include the provider prefix (e.g., "anthropic/", "openai/", "gemini/").
    \\
    \\This will help you set up your default model and API keys.
    \\You can leave any setting blank to skip it.
    \\Configured values are stored in your global config directory.
    \\Docs: https://mini-swe-agent.com/latest/quickstart/
    \\SWE-bench: https://swebench.com/
    \\
;

pub fn setup(alloc: std.mem.Allocator, io: IO, env_path: []const u8, env: *EnvMap) !void {
    _ = env;
    io.write(io.ctx, SETUP_HELP);
    io.write(io.ctx, "Enter your default model (e.g., anthropic/claude-opus-4-6-20260205): ");
    const model = (try io.readLine(io.ctx, alloc)) orelse "";
    if (model.len > 0) {
        try setKey(alloc, env_path, "MSWEA_MODEL_NAME", model);
    } else {
        io.write(io.ctx, "Skipped setting the default model.\n");
    }
    io.write(io.ctx, "If you already have your API keys set as environment variables, you can ignore the next question.\n");
    io.write(io.ctx, "Enter your API key name (e.g., ANTHROPIC_API_KEY): ");
    const key_name = (try io.readLine(io.ctx, alloc)) orelse "";
    if (key_name.len > 0) {
        io.write(io.ctx, "Enter your API key value (e.g., sk-1234567890): ");
        const key_value = (try io.readLine(io.ctx, alloc)) orelse "";
        if (key_value.len > 0) {
            try setKey(alloc, env_path, key_name, key_value);
        } else {
            io.write(io.ctx, "API key setup not completed. Totally fine if you have your keys as environment variables.\n");
        }
    } else {
        io.write(io.ctx, "API key setup not completed. Totally fine if you have your keys as environment variables.\n");
    }
    try setKey(alloc, env_path, "MSWEA_CONFIGURED", "true");
    io.write(io.ctx, "Config finished. You can edit the config any time with \x60mini-extra config setup\x60 (or \x60mini-extra config edit\x60).\n");
}

pub fn configureIfFirstTime(alloc: std.mem.Allocator, io: IO, env: *EnvMap) !bool {
    if (env.get("MSWEA_CONFIGURED")) |v| {
        if (v.len > 0) return false;
    }
    const miniswe = @import("../../miniswe.zig");
    const env_path = try miniswe.globalConfigFile(alloc, env);
    try setup(alloc, io, env_path, env);
    try setKey(alloc, env_path, "MSWEA_CONFIGURED", "true");
    return true;
}

pub fn editCommand(alloc: std.mem.Allocator, env: *EnvMap, env_path: []const u8) ![]const []const u8 {
    const editor = env.get("EDITOR") orelse "nano";
    var argv = try alloc.alloc([]const u8, 2);
    argv[0] = try alloc.dupe(u8, editor);
    argv[1] = try alloc.dupe(u8, env_path);
    return argv;
}

pub fn setInteractive(alloc: std.mem.Allocator, io: IO, env_path: []const u8, key: ?[]const u8, value: ?[]const u8) !void {
    var k = key;
    if (k == null) {
        io.write(io.ctx, "Enter the key to set: ");
        k = try io.readLine(io.ctx, alloc);
    }
    if (k == null or k.?.len == 0) return;
    var v = value;
    if (v == null) {
        const prompt = try std.fmt.allocPrint(alloc, "Enter the value for {s}: ", .{k.?});
        io.write(io.ctx, prompt);
        v = try io.readLine(io.ctx, alloc);
    }
    if (v == null) return;
    try setKey(alloc, env_path, k.?, v.?);
}

pub fn unsetInteractive(alloc: std.mem.Allocator, io: IO, env_path: []const u8, key: ?[]const u8) !void {
    var k = key;
    if (k == null) {
        io.write(io.ctx, "Enter the key to unset: ");
        k = try io.readLine(io.ctx, alloc);
    }
    if (k == null or k.?.len == 0) return;
    try unsetKey(alloc, env_path, k.?);
}
