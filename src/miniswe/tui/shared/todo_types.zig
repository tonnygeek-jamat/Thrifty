//! Tipos puros del dominio de tareas (`todo_write`), compartidos entre el
//! arnés (`src/miniswe/todo.zig`) y los componentes visuales de `src/miniswe/tui/`
//! sin cruzar la frontera del sub-módulo `tui/harness_tests.zig`.
const std = @import("std");

pub const Status = enum {
    pending,
    in_progress,
    completed,

    pub fn parse(raw: []const u8) ?Status {
        if (std.mem.eql(u8, raw, "pending")) return .pending;
        if (std.mem.eql(u8, raw, "in_progress")) return .in_progress;
        if (std.mem.eql(u8, raw, "completed")) return .completed;
        return null;
    }

    pub fn asStr(self: Status) []const u8 {
        return switch (self) {
            .pending => "pending",
            .in_progress => "in_progress",
            .completed => "completed",
        };
    }

    pub fn glyph(self: Status) []const u8 {
        return switch (self) {
            .completed => "✓",
            .in_progress => "●",
            .pending => "○",
        };
    }
};

pub const Item = struct {
    content: []const u8,
    status: Status,
};

pub const Counts = struct {
    pending: usize = 0,
    in_progress: usize = 0,
    completed: usize = 0,

    pub fn total(self: Counts) usize {
        return self.pending + self.in_progress + self.completed;
    }

    pub fn allCompleted(self: Counts) bool {
        const t = self.total();
        return t > 0 and self.completed == t;
    }
};

pub const Summary = struct {
    done: usize = 0,
    in_progress: usize = 0,
    pending: usize = 0,
    total: usize = 0,
    active_content: ?[]const u8 = null,
    active_extra: usize = 0,
};

pub fn countItems(items: []const Item) Counts {
    var c: Counts = .{};
    for (items) |item| {
        switch (item.status) {
            .pending => c.pending += 1,
            .in_progress => c.in_progress += 1,
            .completed => c.completed += 1,
        }
    }
    return c;
}

pub fn summarize(items: []const Item) Summary {
    const counts = countItems(items);
    var first_active: ?[]const u8 = null;
    for (items) |item| {
        if (item.status == .in_progress and item.content.len > 0) {
            first_active = item.content;
            break;
        }
    }
    return .{
        .done = counts.completed,
        .in_progress = counts.in_progress,
        .pending = counts.pending,
        .total = counts.total(),
        .active_content = first_active,
        .active_extra = if (first_active != null and counts.in_progress > 1) counts.in_progress - 1 else 0,
    };
}
