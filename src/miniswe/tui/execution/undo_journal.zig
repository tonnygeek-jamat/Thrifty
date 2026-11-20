//! Diario de ediciones del último turno para `/revert`.
const std = @import("std");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

pub const max_turns = 10;
pub const max_journal_bytes = 8 * 1024 * 1024;

pub const Change = struct {
    path: []u8,
    before: ?[]u8,
    after: ?[]u8,

    fn deinit(self: Change, alloc: Allocator) void {
        alloc.free(self.path);
        if (self.before) |text| alloc.free(text);
        if (self.after) |text| alloc.free(text);
    }

    fn bytes(self: Change) usize {
        return self.path.len +
            (if (self.before) |text| text.len else 0) +
            (if (self.after) |text| text.len else 0);
    }
};

pub const Turn = struct {
    changes: []Change = &.{},

    pub fn deinit(self: *Turn, alloc: Allocator) void {
        for (self.changes) |change| change.deinit(alloc);
        alloc.free(self.changes);
        self.* = .{};
    }
};

pub const Action = enum { restored, deleted, recreated, skipped };

pub const Report = struct {
    action: Action,
    path: []u8,
    reason: []const u8 = "",

    pub fn deinit(self: Report, alloc: Allocator) void {
        alloc.free(self.path);
        if (self.reason.len > 0) alloc.free(self.reason);
    }
};

pub const Journal = struct {
    turns: std.ArrayList(Turn) = .empty,
    current: std.ArrayList(Change) = .empty,

    pub fn deinit(self: *Journal, alloc: Allocator) void {
        for (self.turns.items) |*turn| turn.deinit(alloc);
        self.turns.deinit(alloc);
        for (self.current.items) |change| change.deinit(alloc);
        self.current.deinit(alloc);
        self.* = .{};
    }

    pub fn beginTurn(self: *Journal) void {
        self.current.clearRetainingCapacity();
    }

    pub fn beginTurnWith(self: *Journal, alloc: Allocator) void {
        for (self.current.items) |change| change.deinit(alloc);
        self.current.clearRetainingCapacity();
    }

    /// Fusiona las ediciones de un comando. La primera foto `before` y la
    /// última foto `after` describen el efecto neto del turno.
    pub fn record(self: *Journal, alloc: Allocator, changes: []const @import("edit_watch.zig").Change) !void {
        for (changes) |change| {
            var existing: ?*Change = null;
            for (self.current.items) |*item| {
                if (std.mem.eql(u8, item.path, change.path)) {
                    existing = item;
                    break;
                }
            }
            if (existing) |item| {
                const new_after = if (change.after) |text| try alloc.dupe(u8, text) else null;
                if (item.after) |old| alloc.free(old);
                item.after = new_after;
            } else {
                const path = try alloc.dupe(u8, change.path);
                errdefer alloc.free(path);
                const before = if (change.before) |text| try alloc.dupe(u8, text) else null;
                errdefer if (before) |text| alloc.free(text);
                const after = if (change.after) |text| try alloc.dupe(u8, text) else null;
                errdefer if (after) |text| alloc.free(text);
                try self.current.append(alloc, .{
                    .path = path,
                    .before = before,
                    .after = after,
                });
            }
        }
    }

    pub fn endTurn(self: *Journal, alloc: Allocator) !void {
        if (self.current.items.len == 0) return;
        const changes = try self.current.toOwnedSlice(alloc);
        errdefer {
            for (changes) |*change| change.deinit(alloc);
            alloc.free(changes);
        }
        try self.turns.append(alloc, .{ .changes = changes });
        while (self.turns.items.len > max_turns or self.totalBytes() > max_journal_bytes) {
            var old = self.turns.orderedRemove(0);
            old.deinit(alloc);
            if (self.turns.items.len == 0) break;
        }
    }

    fn totalBytes(self: *const Journal) usize {
        var total: usize = 0;
        for (self.turns.items) |turn| {
            for (turn.changes) |change| total += change.bytes();
        }
        return total;
    }

    pub fn clear(self: *Journal, alloc: Allocator) void {
        for (self.turns.items) |*turn| turn.deinit(alloc);
        self.turns.clearRetainingCapacity();
        for (self.current.items) |change| change.deinit(alloc);
        self.current.clearRetainingCapacity();
    }

    pub const RevertResult = struct {
        reports: []Report,
        turn: Turn,
    };

    /// Restaura el último turno. Antes de tocar un archivo verifica que su
    /// contenido actual siga siendo el `after` que dejó el agente.
    pub fn revert(self: *Journal, alloc: Allocator, cwd: []const u8) !?RevertResult {
        if (self.turns.items.len == 0) return null;
        const turn = self.turns.items[self.turns.items.len - 1];
        self.turns.items.len -= 1;
        self.turns.shrinkRetainingCapacity(self.turns.items.len);

        var reports: std.ArrayList(Report) = .empty;
        errdefer {
            for (reports.items) |*report| report.deinit(alloc);
            reports.deinit(alloc);
        }
        for (turn.changes) |change| {
            const full = try fullPath(alloc, cwd, change.path);
            defer alloc.free(full);
            const current = readCurrent(alloc, full) catch {
                try reports.append(alloc, .{
                    .action = .skipped,
                    .path = try alloc.dupe(u8, change.path),
                    .reason = try alloc.dupe(u8, "could not read file"),
                });
                continue;
            };
            defer if (current) |text| alloc.free(text);
            const same = if (change.after) |expected|
                (if (current) |text| std.mem.eql(u8, text, expected) else false)
            else
                current == null;
            const action: Action = if (!same)
                .skipped
            else if (change.before != null and change.after != null)
                .restored
            else if (change.before == null and change.after != null)
                .deleted
            else
                .recreated;
            if (action != .skipped) apply(alloc, full, change.before) catch {
                try reports.append(alloc, .{
                    .action = .skipped,
                    .path = try alloc.dupe(u8, change.path),
                    .reason = try alloc.dupe(u8, "write failed"),
                });
                continue;
            };
            try reports.append(alloc, .{
                .action = action,
                .path = try alloc.dupe(u8, change.path),
                .reason = if (same) "" else try alloc.dupe(u8, "changed after the turn"),
            });
        }
        return .{
            .reports = try reports.toOwnedSlice(alloc),
            .turn = turn,
        };
    }
};

fn fullPath(alloc: Allocator, cwd: []const u8, path: []const u8) ![]u8 {
    if (path.len > 0 and path[0] == '/') return alloc.dupe(u8, path);
    if (cwd.len == 0) return alloc.dupe(u8, path);
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ cwd, path });
}

fn readCurrent(alloc: Allocator, path: []const u8) !?[]u8 {
    const io = io_mod.getIo();
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(@import("edit_watch.zig").max_file_bytes)) catch |err| {
        if (err == error.FileNotFound) return null;
        return err;
    };
}

fn apply(alloc: Allocator, path: []const u8, contents: ?[]const u8) !void {
    _ = alloc;
    const io = io_mod.getIo();
    if (contents) |text| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
    } else {
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| {
            if (err != error.FileNotFound) return err;
        };
    }
}

pub fn freeRevertResult(alloc: Allocator, result: *Journal.RevertResult) void {
    for (result.reports) |*report| report.deinit(alloc);
    alloc.free(result.reports);
    result.turn.deinit(alloc);
}
