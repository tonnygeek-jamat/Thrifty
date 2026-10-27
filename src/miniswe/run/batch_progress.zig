//! Clon de run/benchmarks/utils/batch_progress.py.
const std = @import("std");
const Value = std.json.Value;
const fsutil = @import("../fsutil.zig");

pub fn shortenStr(alloc: std.mem.Allocator, s: []const u8, max_len: usize, left: bool) ![]const u8 {
    if (s.len > max_len) {
        if (left) {
            return std.fmt.allocPrint(alloc, "...{s}", .{s[s.len - max_len + 3 ..]});
        }
        return std.fmt.allocPrint(alloc, "{s}...", .{s[0 .. max_len - 3]});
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
    finished: bool = false,
};

pub const OverviewRow = struct {
    status: []const u8,
    count: i64,
    instances_text: []const u8,
};

pub const RunBatchProgressManager = struct {
    total: usize,
    report_path: ?[]const u8,
    instances: std.ArrayList(InstanceState) = .empty,
    finished_count: usize = 0,
    start: f64,

    pub fn init(alloc: std.mem.Allocator, total: usize, report_path: ?[]const u8) !RunBatchProgressManager {
        if (report_path) |p| {
            // crea el archivo de reporte vacío
            fsutil.writeFile(alloc, p, "") catch {};
        }
        return .{
            .total = total,
            .report_path = if (report_path) |p| try alloc.dupe(u8, p) else null,
            .start = fsutil.nowF64(),
        };
    }

    fn findInstance(self: *const RunBatchProgressManager, id: []const u8) ?*InstanceState {
        // el manager vive en memoria escribible (stack del test); los contratos lo declaran const
        const self_mut: *RunBatchProgressManager = @constCast(self);
        for (self_mut.instances.items) |*st| {
            if (std.mem.eql(u8, st.id, id)) return st;
        }
        return null;
    }

    pub fn onInstanceStart(self: *const RunBatchProgressManager, alloc: std.mem.Allocator, id: []const u8) !void {
        if (self.findInstance(id) != null) return;
        try @constCast(self).instances.append(alloc, .{ .id = try alloc.dupe(u8, id) });
    }

    pub fn updateInstanceStatus(self: *const RunBatchProgressManager, alloc: std.mem.Allocator, id: []const u8, status: []const u8) !void {
        _ = alloc;
        const st = self.findInstance(id) orelse return error.UnknownInstance;
        st.status = status;
    }

    pub fn instanceFinished(self: *const RunBatchProgressManager, alloc: std.mem.Allocator, id: []const u8, status: []const u8) !void {
        try self.onInstanceStart(alloc, id);
        const st = self.findInstance(id).?;
        st.status = status;
        st.finished = true;
        @constCast(self).finished_count += 1;
        try self.writeReport(alloc);
    }

    pub fn onUncaughtException(self: *const RunBatchProgressManager, alloc: std.mem.Allocator, id: []const u8, err: anyerror) !void {
        const bucket = try std.fmt.allocPrint(alloc, "Uncaught {s}", .{@errorName(err)});
        try self.instanceFinished(alloc, id, bucket);
    }

    pub fn exitStatusCounts(self: *const RunBatchProgressManager, alloc: std.mem.Allocator) !Value {
        var counts: std.json.ObjectMap = .empty;
        for (self.instances.items) |st| {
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
            var i = self.instances.items.len;
            while (i > 0) {
                i -= 1;
                const st = self.instances.items[i];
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
        for (self.instances.items) |st| {
            try buf.appendSlice(alloc, st.id);
            try buf.appendSlice(alloc, ": ");
            try buf.appendSlice(alloc, st.status);
            try buf.append(alloc, '\n');
        }
        const progress = try std.fmt.allocPrint(alloc, "{d}/{d}\n", .{ self.finished_count, self.total });
        try buf.appendSlice(alloc, progress);
        if (self.finished_count > 0) {
            const elapsed = fsutil.nowF64() - self.start;
            const per = elapsed / @as(f64, @floatFromInt(self.finished_count));
            const remaining = @as(f64, @floatFromInt(self.total - self.finished_count)) * per;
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
            var i = self.instances.items.len;
            while (i > 0) {
                i -= 1;
                const st = self.instances.items[i];
                if (st.finished and std.mem.eql(u8, st.status, row.status)) {
                    const l2 = try std.fmt.allocPrint(alloc, "  {s}\n", .{st.id});
                    try buf.appendSlice(alloc, l2);
                }
            }
        }
        return buf.items;
    }

    fn writeReport(self: *const RunBatchProgressManager, alloc: std.mem.Allocator) !void {
        const path = self.report_path orelse return;
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(alloc, "instances_by_exit_status:\n");
        const rows = try self.overviewRows(alloc);
        for (rows) |row| {
            const line = try std.fmt.allocPrint(alloc, "    {s}: {d}\n", .{ row.status, row.count });
            try buf.appendSlice(alloc, line);
            var i = self.instances.items.len;
            while (i > 0) {
                i -= 1;
                const st = self.instances.items[i];
                if (st.finished and std.mem.eql(u8, st.status, row.status)) {
                    const l2 = try std.fmt.allocPrint(alloc, "        - {s}\n", .{st.id});
                    try buf.appendSlice(alloc, l2);
                }
            }
        }
        try fsutil.writeFile(alloc, path, buf.items);
    }
};
