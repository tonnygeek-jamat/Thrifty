//! Clon de run/benchmarks/utils/batch_progress.py.
const std = @import("std");
const Value = std.json.Value;
const fsutil = @import("../fsutil.zig");

pub fn shortenStr(alloc: std.mem.Allocator, s: []const u8, max_len: usize, left: bool) ![]const u8 {
    if (max_len == 0) return "";
    if (s.len > max_len) {
        if (max_len < 3) {
            if (left) {
                var start = s.len - max_len;
                while (start < s.len and (s[start] & 0xC0) == 0x80) : (start += 1) {}
                return alloc.dupe(u8, s[start..]);
            }
            var end = max_len;
            while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
            return alloc.dupe(u8, s[0..end]);
        }
        if (left) {
            var start = s.len - (max_len - 3);
            while (start < s.len and (s[start] & 0xC0) == 0x80) : (start += 1) {}
            return std.fmt.allocPrint(alloc, "...{s}", .{s[start..]});
        }
        var end = max_len - 3;
        while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
        return std.fmt.allocPrint(alloc, "{s}...", .{s[0..end]});
    }
    if (s.len == max_len) return s;
    const out = try alloc.alloc(u8, max_len);
    @memset(out, ' ');
    @memcpy(out[0..s.len], s);
    return out;
}

const InstanceState = struct {
    id: []const u8,
    status: []const u8 = "",
    status_owned: ?[]u8 = null,
    finished: bool = false,
};

pub const OverviewRow = struct {
    status: []const u8,
    count: i64,
    instances_text: []const u8,
};

const ManagerState = struct {
    alloc: std.mem.Allocator,
    total: usize,
    report_path: ?[]const u8,
    instances: std.ArrayList(InstanceState) = .empty,
    finished_count: usize = 0,
    start: f64,
};

pub const RunBatchProgressManager = struct {
    state: *ManagerState,

    pub fn init(alloc: std.mem.Allocator, total: usize, report_path: ?[]const u8) !RunBatchProgressManager {
        const duped_report = if (report_path) |p| try alloc.dupe(u8, p) else null;
        errdefer if (duped_report) |p| alloc.free(p);
        const st = try alloc.create(ManagerState);
        errdefer alloc.destroy(st);
        st.* = .{
            .alloc = alloc,
            .total = total,
            .report_path = duped_report,
            .start = fsutil.nowF64(),
        };
        if (report_path) |p| {
            // crea el archivo de reporte vacío
            fsutil.writeFile(alloc, p, "") catch {};
        }
        return .{ .state = st };
    }

    pub fn deinit(self: *RunBatchProgressManager) void {
        const a = self.state.alloc;
        for (self.state.instances.items) |st| {
            a.free(st.id);
            if (st.status_owned) |s| a.free(s);
        }
        self.state.instances.deinit(a);
        if (self.state.report_path) |p| a.free(p);
        a.destroy(self.state);
    }

    fn findInstance(self: *const RunBatchProgressManager, id: []const u8) ?*InstanceState {
        for (self.state.instances.items) |*st| {
            if (std.mem.eql(u8, st.id, id)) return st;
        }
        return null;
    }

    pub fn onInstanceStart(self: *const RunBatchProgressManager, alloc: std.mem.Allocator, id: []const u8) !void {
        _ = alloc;
        if (self.findInstance(id) != null) return;
        const owned_id = try self.state.alloc.dupe(u8, id);
        errdefer self.state.alloc.free(owned_id);
        try self.state.instances.append(self.state.alloc, .{ .id = owned_id });
    }

    fn setStatusOwned(state_alloc: std.mem.Allocator, st: *InstanceState, status: []const u8) !void {
        const duped = try state_alloc.dupe(u8, status);
        if (st.status_owned) |old| state_alloc.free(old);
        st.status_owned = duped;
        st.status = duped;
    }

    pub fn updateInstanceStatus(self: *const RunBatchProgressManager, alloc: std.mem.Allocator, id: []const u8, status: []const u8) !void {
        _ = alloc;
        const st = self.findInstance(id) orelse return error.UnknownInstance;
        try setStatusOwned(self.state.alloc, st, status);
    }

    pub fn instanceFinished(self: *const RunBatchProgressManager, alloc: std.mem.Allocator, id: []const u8, status: []const u8) !void {
        try self.onInstanceStart(self.state.alloc, id);
        const st = self.findInstance(id).?;
        try setStatusOwned(self.state.alloc, st, status);
        if (!st.finished) {
            st.finished = true;
            self.state.finished_count += 1;
        }
        try self.writeReport(alloc);
    }

    pub fn onUncaughtException(self: *const RunBatchProgressManager, alloc: std.mem.Allocator, id: []const u8, err: anyerror) !void {
        const bucket = try std.fmt.allocPrint(alloc, "Uncaught {s}", .{@errorName(err)});
        defer alloc.free(bucket);
        try self.instanceFinished(alloc, id, bucket);
    }

    pub fn exitStatusCounts(self: *const RunBatchProgressManager, alloc: std.mem.Allocator) !Value {
        var counts: std.json.ObjectMap = .empty;
        for (self.state.instances.items) |st| {
            if (!st.finished) continue;
            const cur = counts.get(st.status);
            const n: i64 = if (cur) |c| (if (c == .integer) c.integer else 0) else 0;
            try counts.put(alloc, st.status, .{ .integer = n + 1 });
        }
        return .{ .object = counts };
    }

    pub fn overviewRows(self: *const RunBatchProgressManager, alloc: std.mem.Allocator) ![]OverviewRow {
        const counts = try self.exitStatusCounts(alloc);
        var rows: std.ArrayList(OverviewRow) = .empty;
        var it = counts.object.iterator();
        while (it.next()) |e| {
            // instancias más recientes primero
            var ids: std.ArrayList([]const u8) = .empty;
            defer ids.deinit(alloc);
            var i = self.state.instances.items.len;
            while (i > 0) {
                i -= 1;
                const st = self.state.instances.items[i];
                if (st.finished and std.mem.eql(u8, st.status, e.key_ptr.*)) {
                    try ids.append(alloc, st.id);
                }
            }
            const joined = try std.mem.join(alloc, ", ", ids.items);
            const text = try shortenStr(alloc, joined, 55, false);
            try rows.append(alloc, .{
                .status = e.key_ptr.*,
                .count = e.value_ptr.*.integer,
                .instances_text = text,
            });
        }
        // ordenar por conteo descendente (estable)
        const items = rows.items;
        var a: usize = 1;
        while (a < items.len) : (a += 1) {
            var b = a;
            while (b > 0 and items[b - 1].count < items[b].count) : (b -= 1) {
                const tmp = items[b - 1];
                items[b - 1] = items[b];
                items[b] = tmp;
            }
        }
        return items;
    }

    pub fn render(self: *const RunBatchProgressManager, alloc: std.mem.Allocator) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        for (self.state.instances.items) |st| {
            try buf.appendSlice(alloc, st.id);
            try buf.appendSlice(alloc, ": ");
            try buf.appendSlice(alloc, st.status);
            try buf.append(alloc, '\n');
        }
        const progress = try std.fmt.allocPrint(alloc, "{d}/{d}\n", .{ self.state.finished_count, self.state.total });
        try buf.appendSlice(alloc, progress);
        if (self.state.finished_count > 0) {
            const elapsed = fsutil.nowF64() - self.state.start;
            const per = elapsed / @as(f64, @floatFromInt(self.state.finished_count));
            const remaining = @as(f64, @floatFromInt(self.state.total -| self.state.finished_count)) * per;
            const eta = try std.fmt.allocPrint(alloc, "eta: {d:.0}s\n", .{remaining});
            try buf.appendSlice(alloc, eta);
        }
        return buf.items;
    }

    pub fn reportText(self: *const RunBatchProgressManager, alloc: std.mem.Allocator) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        const rows = try self.overviewRows(alloc);
        for (rows) |row| {
            const line = try std.fmt.allocPrint(alloc, "{s}: {d}\n", .{ row.status, row.count });
            try buf.appendSlice(alloc, line);
            var i = self.state.instances.items.len;
            while (i > 0) {
                i -= 1;
                const st = self.state.instances.items[i];
                if (st.finished and std.mem.eql(u8, st.status, row.status)) {
                    const l2 = try std.fmt.allocPrint(alloc, "  {s}\n", .{st.id});
                    try buf.appendSlice(alloc, l2);
                }
            }
        }
        return buf.items;
    }

    fn writeReport(self: *const RunBatchProgressManager, alloc: std.mem.Allocator) !void {
        const path = self.state.report_path orelse return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try buf.appendSlice(alloc, "instances_by_exit_status:\n");
        const rows = try self.overviewRows(alloc);
        for (rows) |row| {
            const line = try std.fmt.allocPrint(alloc, "    {s}: {d}\n", .{ row.status, row.count });
            try buf.appendSlice(alloc, line);
            var i = self.state.instances.items.len;
            while (i > 0) {
                i -= 1;
                const st = self.state.instances.items[i];
                if (st.finished and std.mem.eql(u8, st.status, row.status)) {
                    const l2 = try std.fmt.allocPrint(alloc, "        - {s}\n", .{st.id});
                    try buf.appendSlice(alloc, l2);
                }
            }
        }
        try fsutil.writeFile(alloc, path, buf.items);
    }
};
