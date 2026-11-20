//! Clon de minisweagent/run/utilities/inspector.py (partes puras).
const std = @import("std");
const content_string = @import("../models/content_string.zig");
const Value = std.json.Value;
const fsutil = @import("../fsutil.zig");

pub const Step = []const Value;

pub const LoadedTrajectory = struct {
    messages: []const Value,
    steps: []const Step,
};

pub fn messagesToSteps(alloc: std.mem.Allocator, messages: []const Value) ![]Step {
    var steps: std.ArrayList(std.ArrayList(Value)) = .empty;
    if (messages.len == 0) return &.{};
    try steps.append(alloc, .empty);
    for (messages) |m| {
        const role = if (m == .object) litellmStr(m.object.get("role")) else "";
        if (std.mem.eql(u8, role, "assistant")) {
            try steps.append(alloc, .empty);
        }
        try steps.items[steps.items.len - 1].append(alloc, m);
    }
    var out = try alloc.alloc(Step, steps.items.len);
    for (steps.items, 0..) |*s, i| out[i] = s.items;
    return out;
}

fn litellmStr(v: ?Value) []const u8 {
    if (v) |x| {
        if (x == .string) return x.string;
    }
    return "";
}

pub fn loadTrajectory(alloc: std.mem.Allocator, path: []const u8) !LoadedTrajectory {
    const raw = try fsutil.readFileAlloc(alloc, path);
    const data = std.json.parseFromSliceLeaky(Value, alloc, raw, .{}) catch return error.InvalidTrajectoryJson;
    var messages: []const Value = &.{};
    switch (data) {
        .array => |arr| messages = arr.items,
        .object => |obj| {
            if (obj.get("messages")) |m| {
                if (m == .array) {
                    messages = m.array.items;
                } else return error.UnrecognizedTrajectoryFormat;
            } else return error.UnrecognizedTrajectoryFormat;
        },
        else => return error.UnrecognizedTrajectoryFormat,
    }
    const steps = try messagesToSteps(alloc, messages);
    return .{ .messages = messages, .steps = steps };
}

pub fn noTrajectoryFilesText(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "No trajectory files found in '{s}'", .{path});
}

pub fn pathDoesNotExistText(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "Error: Path '{s}' does not exist", .{path});
}

fn collectTrajFiles(alloc: std.mem.Allocator, io: std.Io, dir_path: []const u8, out: *std.ArrayList([]const u8)) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, entry.name });
        switch (entry.kind) {
            .directory => try collectTrajFiles(alloc, io, full, out),
            .file => {
                if (std.mem.endsWith(u8, entry.name, ".traj.json")) {
                    try out.append(alloc, full);
                }
            },
            else => {},
        }
    }
}

fn pathLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn discoverTrajectoryFiles(alloc: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    if (!fsutil.fileExists(alloc, path)) {
        return error.PathDoesNotExist;
    }
    var out: std.ArrayList([]const u8) = .empty;
    if (std.mem.endsWith(u8, path, ".traj.json")) {
        try out.append(alloc, path);
        return out.items;
    }
    // directorio: recursivo con una única instancia Io.Threaded
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    try collectTrajFiles(alloc, threaded.io(), path, &out);
    if (out.items.len == 0) return error.NoTrajectoryFiles;
    std.mem.sort([]const u8, out.items, {}, pathLessThan);
    return out.items;
}

// ---------- sesion CLI (equivalente funcional del TUI textual) ----------

pub const IO = struct {
    ctx: *anyopaque,
    readLine: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?[]const u8,
    write: *const fn (ctx: *anyopaque, bytes: []const u8) void,
};

/// Sesion interactiva de inspeccion por comandos de linea:
/// n/p paso, 0/$ extremos, t/T trayectoria, r recarga, q sale.
pub const Session = struct {
    alloc: std.mem.Allocator,
    files: []const []const u8,
    io: IO,
    show_reasoning: bool,
    i_traj: usize = 0,
    i_step: usize = 0,
    messages: []const Value = &.{},
    steps: []const Step = &.{},

    pub fn init(alloc: std.mem.Allocator, files: []const []const u8, io: IO, show_reasoning: bool) !*Session {
        const self = try alloc.create(Session);
        self.* = .{ .alloc = alloc, .files = files, .io = io, .show_reasoning = show_reasoning };
        if (files.len > 0) self.loadCurrent() catch {};
        return self;
    }

    fn loadCurrent(self: *Session) !void {
        self.messages = &.{};
        self.steps = &.{};
        self.i_step = 0;
        if (self.files.len == 0) return;
        const loaded = try loadTrajectory(self.alloc, self.files[self.i_traj]);
        self.messages = loaded.messages;
        self.steps = loaded.steps;
    }

    fn trajName(self: *Session) []const u8 {
        if (self.files.len == 0) return "No trajectories";
        return std.fs.path.basename(self.files[self.i_traj]);
    }

    fn render(self: *Session) void {
        if (self.steps.len == 0) {
            self.io.write(self.io.ctx, "(sin pasos)\n");
            return;
        }
        const header = std.fmt.allocPrint(self.alloc, "=== {s} Step {d}/{d} ===\n", .{ self.trajName(), self.i_step + 1, self.steps.len }) catch return;
        defer self.alloc.free(header);
        self.io.write(self.io.ctx, header);
        for (self.steps[self.i_step]) |m| {
            if (m != .object) continue;
            const role = if (m.object.get("role")) |rv| (if (rv == .string) rv.string else "?") else "?";
            if (self.show_reasoning) {
                if (m.object.get("extra")) |ev| {
                    if (ev == .object) {
                        if (ev.object.get("reasoning")) |rv| {
                            if (rv == .string and rv.string.len > 0) {
                                if (std.fmt.allocPrint(self.alloc, "Reasoning: {s}\n", .{rv.string})) |rline| {
                                    defer self.alloc.free(rline);
                                    self.io.write(self.io.ctx, rline);
                                } else |_| {}
                            }
                        }
                    }
                }
            }
            const content = content_string.getContentString(self.alloc, m) catch "";
            if (std.fmt.allocPrint(self.alloc, "[{s}] {s}\n", .{ role, content })) |mline| {
                defer self.alloc.free(mline);
                self.io.write(self.io.ctx, mline);
            } else |_| {}
        }
    }

    pub fn run(self: *Session) !void {
        self.render();
        while (true) {
            const line = (self.io.readLine(self.io.ctx, self.alloc)) catch null;
            const cmd = line orelse return;
            const c = std.mem.trim(u8, cmd, " \t\r");
            if (c.len == 0) continue;
            if (std.mem.eql(u8, c, "q")) return;
            if (std.mem.eql(u8, c, "n")) {
                if (self.i_step + 1 < self.steps.len) self.i_step += 1;
            } else if (std.mem.eql(u8, c, "p")) {
                if (self.i_step > 0) self.i_step -= 1;
            } else if (std.mem.eql(u8, c, "0")) {
                self.i_step = 0;
            } else if (std.mem.eql(u8, c, "$")) {
                if (self.steps.len > 0) self.i_step = self.steps.len - 1;
            } else if (std.mem.eql(u8, c, "t")) {
                if (self.i_traj + 1 < self.files.len) {
                    self.i_traj += 1;
                    self.loadCurrent() catch {};
                }
            } else if (std.mem.eql(u8, c, "T")) {
                if (self.i_traj > 0) {
                    self.i_traj -= 1;
                    self.loadCurrent() catch {};
                }
            } else if (std.mem.eql(u8, c, "r")) {
                self.loadCurrent() catch {};
            }
            self.render();
        }
    }
};
