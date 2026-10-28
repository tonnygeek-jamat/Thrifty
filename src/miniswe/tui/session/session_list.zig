//! Listado de sesiones para la terminal (`thrifty sessions [--all]`) y las
//! edades en español que usan el listado y el aviso de restauración.
const std = @import("std");
const session_history = @import("session_history.zig");
const display_width = @import("../shared/display_width.zig");

const Allocator = std.mem.Allocator;

pub const max_title_width: usize = 60;
pub const max_dir_width: usize = 40;
pub const max_model_width: usize = 28;

pub const Options = struct {
    /// Directorio actual: título del listado y filtro cuando no es `--all`.
    cwd: []const u8,
    all: bool = false,
    /// Cuántas hay en total en el alcance (el listado puede ir recortado).
    total: usize,
    now_ms: i64,
    /// $HOME para abreviar rutas con `~`.
    home: ?[]const u8 = null,
};

/// "ahora", "3m", "2h", "5d": la columna HACE del listado.
pub fn ageCompact(buf: []u8, updated_at_ms: i64, now_ms: i64) []const u8 {
    const delta: i64 = @max(0, now_ms - updated_at_ms);
    if (delta < std.time.ms_per_min) return "ahora";
    if (delta < std.time.ms_per_hour) return std.fmt.bufPrint(buf, "{d}m", .{@divFloor(delta, std.time.ms_per_min)}) catch "";
    if (delta < std.time.ms_per_day) return std.fmt.bufPrint(buf, "{d}h", .{@divFloor(delta, std.time.ms_per_hour)}) catch "";
    return std.fmt.bufPrint(buf, "{d}d", .{@divFloor(delta, std.time.ms_per_day)}) catch "";
}

/// "hace un momento", "hace 3 min", "hace 2 h", "hace 5 días".
pub fn agePhrase(buf: []u8, updated_at_ms: i64, now_ms: i64) []const u8 {
    const delta: i64 = @max(0, now_ms - updated_at_ms);
    if (delta < std.time.ms_per_min) return "hace un momento";
    if (delta < std.time.ms_per_hour) return std.fmt.bufPrint(buf, "hace {d} min", .{@divFloor(delta, std.time.ms_per_min)}) catch "";
    if (delta < std.time.ms_per_day) return std.fmt.bufPrint(buf, "hace {d} h", .{@divFloor(delta, std.time.ms_per_hour)}) catch "";
    const days = @divFloor(delta, std.time.ms_per_day);
    return std.fmt.bufPrint(buf, "hace {d} {s}", .{ days, if (days == 1) "día" else "días" }) catch "";
}

/// Ruta con `~` en lugar del $HOME.
pub fn tildePath(alloc: Allocator, path: []const u8, home: ?[]const u8) ![]u8 {
    if (home) |h| {
        if (h.len > 1 and std.mem.startsWith(u8, path, h) and (path.len == h.len or path[h.len] == '/')) {
            return std.fmt.allocPrint(alloc, "~{s}", .{path[h.len..]});
        }
    }
    return alloc.dupe(u8, path);
}

/// Corta a `max` columnas visibles con "…" (por code point, sin partir
/// UTF-8). `keep_end` conserva el final (para rutas).
fn fit(alloc: Allocator, text: []const u8, max: usize, keep_end: bool) ![]u8 {
    const one_line = try alloc.dupe(u8, text);
    defer alloc.free(one_line);
    for (one_line) |*ch| {
        if (ch.* == '\n' or ch.* == '\r' or ch.* == '\t') ch.* = ' ';
    }
    if (display_width.visibleWidth(one_line) <= max) return alloc.dupe(u8, one_line);
    var points: std.ArrayList([]const u8) = .empty;
    defer points.deinit(alloc);
    var it = (std.unicode.Utf8View.init(one_line) catch return alloc.dupe(u8, one_line[0..@min(one_line.len, max)])).iterator();
    while (it.nextCodepointSlice()) |cp| try points.append(alloc, cp);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var used: usize = 0;
    const budget = max -| 1;
    if (keep_end) {
        var start = points.items.len;
        while (start > 0) {
            const w = display_width.visibleWidth(points.items[start - 1]);
            if (used + w > budget) break;
            used += w;
            start -= 1;
        }
        try out.appendSlice(alloc, "…");
        for (points.items[start..]) |cp| try out.appendSlice(alloc, cp);
    } else {
        for (points.items) |cp| {
            const w = display_width.visibleWidth(cp);
            if (used + w > budget) break;
            used += w;
            try out.appendSlice(alloc, cp);
        }
        try out.appendSlice(alloc, "…");
    }
    return out.toOwnedSlice(alloc);
}

fn pad(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    try out.appendSlice(alloc, text);
    try out.appendNTimes(alloc, ' ', width -| display_width.visibleWidth(text));
}

/// El listado completo, listo para imprimir.
pub fn render(alloc: Allocator, metas: []const session_history.Meta, opts: Options) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const here = try tildePath(arena, opts.cwd, opts.home);

    if (metas.len == 0) {
        if (opts.all) {
            try out.appendSlice(alloc, "No hay sesiones guardadas todavía.\n");
        } else {
            try out.print(alloc, "No hay sesiones guardadas en {s}.\n", .{here});
            try out.appendSlice(alloc, "(thrifty sessions --all lista las de todos los directorios)\n");
        }
        return out.toOwnedSlice(alloc);
    }

    if (opts.all) {
        try out.print(alloc, "Sesiones · {d} de {d}\n\n", .{ metas.len, opts.total });
    } else {
        try out.print(alloc, "Sesiones en {s} · {d} de {d}\n\n", .{ here, metas.len, opts.total });
    }

    const Row = struct { age: []const u8, turns: []const u8, model: []const u8, dir: []const u8, title: []const u8 };
    const rows = try arena.alloc(Row, metas.len);
    var w_age: usize = "HACE".len;
    var w_turns: usize = "TURNOS".len;
    var w_model: usize = "MODELO".len;
    var w_dir: usize = "DIRECTORIO".len;
    for (metas, rows) |meta, *row| {
        var age_buf: [16]u8 = undefined;
        row.age = try arena.dupe(u8, ageCompact(&age_buf, meta.updated_at_ms, opts.now_ms));
        row.turns = try std.fmt.allocPrint(arena, "{d}", .{meta.user_turns});
        row.model = try fit(arena, if (meta.model.len > 0) meta.model else "-", max_model_width, false);
        row.dir = if (meta.cwd.len > 0)
            try fit(arena, try tildePath(arena, meta.cwd, opts.home), max_dir_width, true)
        else
            "?";
        row.title = try fit(arena, meta.title orelse "(sin título)", max_title_width, false);
        w_age = @max(w_age, display_width.visibleWidth(row.age));
        w_turns = @max(w_turns, row.turns.len);
        w_model = @max(w_model, display_width.visibleWidth(row.model));
        w_dir = @max(w_dir, display_width.visibleWidth(row.dir));
    }

    const gap = "  ";
    try out.appendSlice(alloc, "  ");
    try pad(alloc, &out, "ID", session_history.id_len);
    try out.appendSlice(alloc, gap);
    try pad(alloc, &out, "HACE", w_age);
    try out.appendSlice(alloc, gap);
    try pad(alloc, &out, "TURNOS", w_turns);
    try out.appendSlice(alloc, gap);
    try pad(alloc, &out, "MODELO", w_model);
    try out.appendSlice(alloc, gap);
    if (opts.all) {
        try pad(alloc, &out, "DIRECTORIO", w_dir);
        try out.appendSlice(alloc, gap);
    }
    try out.appendSlice(alloc, "TÍTULO\n");
    for (metas, rows) |meta, row| {
        try out.appendSlice(alloc, "  ");
        try pad(alloc, &out, meta.id, session_history.id_len);
        try out.appendSlice(alloc, gap);
        try out.appendNTimes(alloc, ' ', w_age -| display_width.visibleWidth(row.age));
        try out.appendSlice(alloc, row.age);
        try out.appendSlice(alloc, gap);
        try out.appendNTimes(alloc, ' ', w_turns -| row.turns.len);
        try out.appendSlice(alloc, row.turns);
        try out.appendSlice(alloc, gap);
        try pad(alloc, &out, row.model, w_model);
        try out.appendSlice(alloc, gap);
        if (opts.all) {
            try pad(alloc, &out, row.dir, w_dir);
            try out.appendSlice(alloc, gap);
        }
        try out.appendSlice(alloc, row.title);
        try out.append(alloc, '\n');
    }
    try out.appendSlice(alloc, "\nRestaurar: thrifty -r <id>  ·  la última de aquí: thrifty -c  ·  elegir: thrifty -r");
    if (!opts.all) try out.appendSlice(alloc, "  ·  todos los directorios: thrifty sessions --all");
    try out.append(alloc, '\n');
    return out.toOwnedSlice(alloc);
}
