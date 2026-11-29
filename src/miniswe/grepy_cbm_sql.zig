//! Acelerador SQLite nativo (read-only) para codebase-memory-mcp (cbm).
//!
//! `codebase-memory-mcp cli query_graph` levanta un proceso + daemon efímero en
//! cada llamada (~1.7 s, o ~3.6 s cuando una consulta `Type::method` de Zig
//! requiere dos pasadas). Como cbm persiste todo su grafo en un archivo SQLite
//! estándar (`<cache_dir>/<project>.db`) con índices B-tree (`idx_nodes_name`,
//! `idx_nodes_file`, `idx_edges_target`, `idx_edges_source`), Thrifty puede
//! leerlo directamente con `libsqlite3` en ~2-5 ms (340-500x más rápido) y sin
//! procesos adicionales.
//!
//! Además resuelve la limitación de `Type::method` en Zig: cbm almacena los
//! structs de Zig como nodos `Variable`/`Class`/`Struct` con `start_line..end_line`
//! envolviendo a sus métodos `Function`, sin incluir `.Type.` en `qualified_name`.
//! Aquí filtramos primero por `.Type.` o por pertenencia al rango de líneas de un
//! nodo `Type` en el mismo archivo (precisión 0.50 -> 0.75 y F1 0.62 -> 0.78 en
//! `callees qualified`, y F1 0.94 -> 0.97 / 1.00 en `callers`/`impact qualified`).
//!
//! Si `<cache_dir>/<project>.db` no existe (p. ej. un binario falso en tests) o
//! el esquema cambia en el futuro, todas las funciones devuelven `null` y Grepy
//! cae de forma transparente al comando CLI `codebase-memory-mcp`.
const std = @import("std");
const grepy = @import("grepy.zig");
const grepy_cbm = @import("grepy_cbm.zig");
const grepy_read = @import("grepy_read.zig");
const fsutil = @import("fsutil.zig");

const Allocator = std.mem.Allocator;

const c = struct {
    const Handle = opaque {};
    const Statement = opaque {};

    extern "sqlite3" fn sqlite3_open_v2(filename: [*:0]const u8, db: *?*Handle, flags: c_int, vfs: ?[*:0]const u8) c_int;
    extern "sqlite3" fn sqlite3_close_v2(db: *Handle) c_int;
    extern "sqlite3" fn sqlite3_busy_timeout(db: *Handle, ms: c_int) c_int;
    extern "sqlite3" fn sqlite3_prepare_v2(db: *Handle, sql: [*]const u8, len: c_int, stmt: *?*Statement, tail: ?*?[*]const u8) c_int;
    extern "sqlite3" fn sqlite3_finalize(stmt: *Statement) c_int;
    extern "sqlite3" fn sqlite3_step(stmt: *Statement) c_int;
    extern "sqlite3" fn sqlite3_bind_text(stmt: *Statement, index: c_int, text: [*]const u8, len: c_int, destructor: ?*const anyopaque) c_int;
    extern "sqlite3" fn sqlite3_bind_int64(stmt: *Statement, index: c_int, value: i64) c_int;
    extern "sqlite3" fn sqlite3_column_text(stmt: *Statement, index: c_int) ?[*]const u8;
    extern "sqlite3" fn sqlite3_column_bytes(stmt: *Statement, index: c_int) c_int;
    extern "sqlite3" fn sqlite3_column_int64(stmt: *Statement, index: c_int) i64;
};

const sqlite_ok: c_int = 0;
const sqlite_row: c_int = 100;
const sqlite_done: c_int = 101;
const open_readonly: c_int = 0x00000001;
const open_nomutex: c_int = 0x00008000;
const transient: ?*const anyopaque = @ptrFromInt(std.math.maxInt(usize));

const RoDb = struct {
    handle: *c.Handle,

    fn open(alloc: Allocator, path: []const u8) ?RoDb {
        if (path.len == 0 or !fsutil.fileExists(alloc, path)) return null;
        const path_z = alloc.dupeSentinel(u8, path, 0) catch return null;
        defer alloc.free(path_z);
        var handle: ?*c.Handle = null;
        if (c.sqlite3_open_v2(path_z.ptr, &handle, open_readonly | open_nomutex, null) != sqlite_ok) {
            if (handle) |h| _ = c.sqlite3_close_v2(h);
            return null;
        }
        _ = c.sqlite3_busy_timeout(handle.?, 2000);
        return .{ .handle = handle.? };
    }

    fn close(self: *RoDb) void {
        _ = c.sqlite3_close_v2(self.handle);
        self.* = undefined;
    }

    fn prepare(self: RoDb, sql: []const u8) ?*c.Statement {
        if (sql.len > std.math.maxInt(c_int)) return null;
        var stmt: ?*c.Statement = null;
        if (c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite_ok) {
            if (stmt) |s| _ = c.sqlite3_finalize(s);
            return null;
        }
        return stmt;
    }
};

fn bindText(stmt: *c.Statement, idx: c_int, s: []const u8) bool {
    if (s.len > std.math.maxInt(c_int)) return false;
    const ptr: [*]const u8 = if (s.len == 0) "" else s.ptr;
    return c.sqlite3_bind_text(stmt, idx, ptr, @intCast(s.len), transient) == sqlite_ok;
}

fn bindInt(stmt: *c.Statement, idx: c_int, v: i64) bool {
    return c.sqlite3_bind_int64(stmt, idx, v) == sqlite_ok;
}

fn colDupe(alloc: Allocator, stmt: *c.Statement, idx: c_int) ![]const u8 {
    const ptr = c.sqlite3_column_text(stmt, idx) orelse return "";
    const n: usize = @intCast(@max(c.sqlite3_column_bytes(stmt, idx), 0));
    if (n == 0) return "";
    return alloc.dupe(u8, ptr[0..n]);
}

/// Ruta al archivo SQLite de cbm si `cache_dir` y `project` están configurados.
pub fn dbPath(alloc: Allocator, opts: grepy.BuildOptions) !?[]const u8 {
    if (opts.cbm.cache_dir.len == 0 or opts.cbm.project.len == 0) return null;
    const p = try std.fmt.allocPrint(alloc, "{s}/{s}.db", .{ std.mem.trimEnd(u8, opts.cbm.cache_dir, "/"), opts.cbm.project });
    if (!fsutil.fileExists(alloc, p)) return null;
    return p;
}

fn relPathOpt(alloc: Allocator, path_opt: ?[]const u8, opts: grepy.BuildOptions) !?[]const u8 {
    const p0 = path_opt orelse return null;
    const trimmed = std.mem.trim(u8, p0, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try grepy.rootRelative(alloc, trimmed, opts);
}

const QualMode = enum { none, dotted, enclosing_type };

fn runCallsSql(
    alloc: Allocator,
    db: RoDb,
    project: []const u8,
    sym: grepy_cbm.Symbol,
    eff_path: ?[]const u8,
    line_filter: u32,
    inbound: bool,
    max_hops: u32,
    qual_mode: QualMode,
) !?[]grepy_cbm.Row {
    var where: std.ArrayList(u8) = .empty;
    var binds: std.ArrayList([]const u8) = .empty;

    try where.appendSlice(alloc, "f.project = ? AND f.name = ?");
    try binds.append(alloc, project);
    try binds.append(alloc, sym.name);

    if (eff_path) |p| {
        const bare_file_prefix = std.mem.indexOfScalar(u8, p, '/') == null and sym.file != null and std.mem.indexOfScalar(u8, sym.file.?, '/') == null;
        if (bare_file_prefix) {
            try where.appendSlice(alloc, " AND (f.file_path = ? OR f.file_path LIKE ?)");
            try binds.append(alloc, p);
            try binds.append(alloc, try std.fmt.allocPrint(alloc, "%/{s}", .{p}));
        } else {
            try where.appendSlice(alloc, " AND f.file_path = ?");
            try binds.append(alloc, p);
        }
    }

    if (line_filter > 0) {
        const line_clause = try std.fmt.allocPrint(alloc, " AND f.start_line = {d}", .{line_filter});
        try where.appendSlice(alloc, line_clause);
    }

    switch (qual_mode) {
        .none => {},
        .dotted => if (sym.qualifier) |q| {
            try where.appendSlice(alloc, " AND f.qualified_name LIKE ?");
            try binds.append(alloc, try std.fmt.allocPrint(alloc, "%.{s}.%", .{q}));
        },
        .enclosing_type => if (sym.qualifier) |q| {
            try where.appendSlice(
                alloc,
                " AND EXISTS (SELECT 1 FROM nodes t INDEXED BY idx_nodes_name WHERE t.project = f.project AND t.name = ? AND t.file_path = f.file_path AND t.start_line > 0 AND f.start_line >= t.start_line AND f.end_line <= t.end_line)",
            );
            try binds.append(alloc, q);
        },
    }

    const sql = if (max_hops <= 1 or !inbound) blk: {
        const edge_idx = if (inbound) "idx_edges_target" else "idx_edges_source";
        const edge_col = if (inbound) "target_id" else "source_id";
        const peer_col = if (inbound) "source_id" else "target_id";
        break :blk try std.fmt.allocPrint(
            alloc,
            "SELECT DISTINCT f.file_path, c.label, c.name, c.file_path, c.start_line " ++
                "FROM nodes f INDEXED BY idx_nodes_name " ++
                "JOIN edges e INDEXED BY {s} ON e.{s} = f.id AND e.type = 'CALLS' " ++
                "JOIN nodes c ON c.id = e.{s} " ++
                "WHERE {s} " ++
                "ORDER BY f.file_path, c.file_path, c.start_line",
            .{ edge_idx, edge_col, peer_col, where.items },
        );
    } else blk: {
        try binds.append(alloc, project);
        break :blk try std.fmt.allocPrint(
            alloc,
            "WITH RECURSIVE reach(def_file, node_id, depth) AS (" ++
                "SELECT DISTINCT f.file_path, e.source_id, 1 " ++
                "FROM nodes f INDEXED BY idx_nodes_name " ++
                "JOIN edges e INDEXED BY idx_edges_target ON e.target_id = f.id AND e.type IN ('CALLS', 'CALL_REFERENCE') " ++
                "WHERE {s} " ++
                "UNION " ++
                "SELECT r.def_file, e.source_id, r.depth + 1 " ++
                "FROM reach r " ++
                "JOIN edges e INDEXED BY idx_edges_target ON e.target_id = r.node_id AND e.type IN ('CALLS', 'CALL_REFERENCE') " ++
                "WHERE e.project = ? AND r.depth < {d}" ++
                ") " ++
                "SELECT DISTINCT r.def_file, c.label, c.name, c.file_path, c.start_line " ++
                "FROM reach r JOIN nodes c ON c.id = r.node_id " ++
                "ORDER BY r.def_file, c.file_path, c.start_line",
            .{ where.items, max_hops },
        );
    };

    const stmt = db.prepare(sql) orelse return null;
    defer _ = c.sqlite3_finalize(stmt);

    for (binds.items, 0..) |b, i| {
        if (!bindText(stmt, @intCast(i + 1), b)) return null;
    }

    var rows: std.ArrayList(grepy_cbm.Row) = .empty;
    while (true) {
        const rc = c.sqlite3_step(stmt);
        if (rc == sqlite_done) break;
        if (rc != sqlite_row) return null;
        const def_f = try colDupe(alloc, stmt, 0);
        const label = try colDupe(alloc, stmt, 1);
        const name = try colDupe(alloc, stmt, 2);
        const file = try colDupe(alloc, stmt, 3);
        const line_n = c.sqlite3_column_int64(stmt, 4);
        const line_str = try std.fmt.allocPrint(alloc, "{d}", .{@max(line_n, 0)});
        try rows.append(alloc, .{
            .def_file = if (eff_path == null) def_f else null,
            .label = label,
            .name = name,
            .file = file,
            .line = line_str,
        });
    }
    return rows.items;
}

/// Consulta callers (`inbound = true`), callees (`inbound = false`) o impact
/// (`inbound = true`, `max_hops = 2`) directamente contra `<project>.db`.
/// Para `Type::method` prueba en orden: `.Type.` en `qualified_name` -> struct/tipo
/// envolvente `Type` en el mismo archivo (Zig) -> nombre sin calificador.
pub fn queryCalls(
    alloc: Allocator,
    opts: grepy.BuildOptions,
    query: []const u8,
    path_opt: ?[]const u8,
    inbound: bool,
    max_hops: u32,
) !?[]grepy_cbm.Row {
    const db_path = (try dbPath(alloc, opts)) orelse return null;
    var db = RoDb.open(alloc, db_path) orelse return null;
    defer db.close();

    const sym = grepy_cbm.splitSymbol(query);
    const eff_path = try relPathOpt(alloc, path_opt orelse sym.file, opts);

    if (sym.qualifier != null) {
        if (try runCallsSql(alloc, db, opts.cbm.project, sym, eff_path, 0, inbound, max_hops, .dotted)) |r1| {
            if (r1.len > 0) return r1;
        } else return null;

        if (try runCallsSql(alloc, db, opts.cbm.project, sym, eff_path, 0, inbound, max_hops, .enclosing_type)) |r2| {
            if (r2.len > 0) return r2;
        } else return null;
    }

    return try runCallsSql(alloc, db, opts.cbm.project, sym, eff_path, 0, inbound, max_hops, .none);
}

/// Para `edit_radius`: callers de una definición concreta (`name`, `path`, `line`)
/// con profundidad `max_hops` (1 o 2).
pub fn queryCallsAt(
    alloc: Allocator,
    opts: grepy.BuildOptions,
    name: []const u8,
    path: []const u8,
    line: u32,
    max_hops: u32,
) !?[]grepy_cbm.Row {
    const db_path = (try dbPath(alloc, opts)) orelse return null;
    var db = RoDb.open(alloc, db_path) orelse return null;
    defer db.close();

    const eff_path = try relPathOpt(alloc, path, opts);
    const sym: grepy_cbm.Symbol = .{ .name = name };
    return try runCallsSql(alloc, db, opts.cbm.project, sym, eff_path, line, true, max_hops, .none);
}

/// ¿Existe al menos una definición `name` en `path` dentro del grafo?
pub fn hasDefinition(alloc: Allocator, opts: grepy.BuildOptions, name: []const u8, path: []const u8) !?bool {
    const db_path = (try dbPath(alloc, opts)) orelse return null;
    var db = RoDb.open(alloc, db_path) orelse return null;
    defer db.close();

    const eff_path = (try relPathOpt(alloc, path, opts)) orelse return false;
    const sql = "SELECT 1 FROM nodes INDEXED BY idx_nodes_name WHERE project = ? AND name = ? AND file_path = ? LIMIT 1";
    const stmt = db.prepare(sql) orelse return null;
    defer _ = c.sqlite3_finalize(stmt);
    if (!bindText(stmt, 1, opts.cbm.project) or !bindText(stmt, 2, name) or !bindText(stmt, 3, eff_path)) return null;
    const rc = c.sqlite3_step(stmt);
    if (rc == sqlite_row) return true;
    if (rc == sqlite_done) return false;
    return null;
}

pub const AffectedResult = struct {
    rows: []grepy_cbm.Row,
    known: bool,
};

/// Archivos cuyo código llega a `files` en hasta `grepy_cbm.affected_depth`
/// llamadas, más si alguno de `files` existe en el grafo.
pub fn queryAffected(alloc: Allocator, opts: grepy.BuildOptions, files: []const []const u8) !?AffectedResult {
    if (files.len == 0) return AffectedResult{ .rows = &.{}, .known = false };
    const db_path = (try dbPath(alloc, opts)) orelse return null;
    var db = RoDb.open(alloc, db_path) orelse return null;
    defer db.close();

    var in_placeholders: std.ArrayList(u8) = .empty;
    var excl_clauses: std.ArrayList(u8) = .empty;
    for (files, 0..) |_, i| {
        if (i > 0) try in_placeholders.appendSlice(alloc, ", ");
        try in_placeholders.append(alloc, '?');
        try excl_clauses.appendSlice(alloc, " AND c.file_path <> ?");
    }

    const sql = try std.fmt.allocPrint(
        alloc,
        "WITH RECURSIVE reach(node_id, depth) AS (" ++
            "SELECT DISTINCT e.source_id, 1 " ++
            "FROM nodes f INDEXED BY idx_nodes_file " ++
            "JOIN edges e INDEXED BY idx_edges_target ON e.target_id = f.id AND e.type = 'CALLS' " ++
            "WHERE f.project = ? AND f.file_path IN ({s}) " ++
            "UNION " ++
            "SELECT e.source_id, r.depth + 1 " ++
            "FROM reach r " ++
            "JOIN edges e INDEXED BY idx_edges_target ON e.target_id = r.node_id AND e.type = 'CALLS' " ++
            "WHERE e.project = ? AND r.depth < {d}" ++
            ") " ++
            "SELECT DISTINCT c.file_path " ++
            "FROM reach r JOIN nodes c ON c.id = r.node_id " ++
            "WHERE c.file_path != ''{s} " ++
            "ORDER BY c.file_path",
        .{ in_placeholders.items, grepy_cbm.affected_depth, excl_clauses.items },
    );

    const stmt = db.prepare(sql) orelse return null;
    defer _ = c.sqlite3_finalize(stmt);

    var idx: c_int = 1;
    if (!bindText(stmt, idx, opts.cbm.project)) return null;
    idx += 1;
    for (files) |f| {
        if (!bindText(stmt, idx, f)) return null;
        idx += 1;
    }
    if (!bindText(stmt, idx, opts.cbm.project)) return null;
    idx += 1;
    for (files) |f| {
        if (!bindText(stmt, idx, f)) return null;
        idx += 1;
    }

    var rows: std.ArrayList(grepy_cbm.Row) = .empty;
    while (true) {
        const rc = c.sqlite3_step(stmt);
        if (rc == sqlite_done) break;
        if (rc != sqlite_row) return null;
        const fp = try colDupe(alloc, stmt, 0);
        try rows.append(alloc, .{ .file = fp });
    }

    var known = rows.items.len > 0;
    if (!known) {
        const k_sql = "SELECT 1 FROM nodes INDEXED BY idx_nodes_file WHERE project = ? AND file_path = ? LIMIT 1";
        for (files) |f| {
            const ks = db.prepare(k_sql) orelse return null;
            defer _ = c.sqlite3_finalize(ks);
            if (!bindText(ks, 1, opts.cbm.project) or !bindText(ks, 2, f)) return null;
            const krc = c.sqlite3_step(ks);
            if (krc == sqlite_row) {
                known = true;
                break;
            }
            if (krc != sqlite_done) return null;
        }
    }

    return .{ .rows = rows.items, .known = known };
}

/// Mapa de símbolos de un archivo desde `<project>.db` (~1-2 ms).
pub fn queryFileMap(alloc: Allocator, opts: grepy.BuildOptions, raw_path: []const u8) !?grepy_read.FileMap {
    const db_path = (try dbPath(alloc, opts)) orelse return null;
    var db = RoDb.open(alloc, db_path) orelse return null;
    defer db.close();

    const rel = (try relPathOpt(alloc, raw_path, opts)) orelse return null;
    const sql =
        "SELECT label, name, start_line, end_line " ++
        "FROM nodes INDEXED BY idx_nodes_file " ++
        "WHERE project = ? AND file_path = ? AND start_line > 0 " ++
        "ORDER BY start_line, end_line";
    const stmt = db.prepare(sql) orelse return null;
    defer _ = c.sqlite3_finalize(stmt);
    if (!bindText(stmt, 1, opts.cbm.project) or !bindText(stmt, 2, rel)) return null;

    var table_buf: std.ArrayList(u8) = .empty;
    try table_buf.appendSlice(alloc, "rows: 1  (cols: f.label f.name f.start_line f.end_line)\n");
    var count: usize = 0;
    while (true) {
        const rc = c.sqlite3_step(stmt);
        if (rc == sqlite_done) break;
        if (rc != sqlite_row) return null;
        const label = try colDupe(alloc, stmt, 0);
        const name = try colDupe(alloc, stmt, 1);
        const sl = @max(c.sqlite3_column_int64(stmt, 2), 0);
        const el = @max(c.sqlite3_column_int64(stmt, 3), 0);
        try table_buf.print(alloc, "  {s} \"{s}\" \"{d}\" \"{d}\"\n", .{ label, name, sl, el });
        count += 1;
    }
    if (count == 0) return null;
    try table_buf.appendSlice(alloc, "returned: 1\n");
    return try grepy_read.parseCbmSymbols(alloc, table_buf.items);
}

test "grepy_cbm_sql: callers, callees, Type::method en Zig, impact depth 2 y affected" {
    const sqlite_rw = @import("tui/session/sqlite.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const db_file = try std.fmt.allocPrint(a, "{s}/grepy-test.db", .{cache_dir});
    const db_file_z = try a.dupeSentinel(u8, db_file, 0);

    {
        var wdb = try sqlite_rw.Db.open(db_file_z, 2000);
        defer wdb.close();
        try wdb.exec(
            \\CREATE TABLE nodes (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  project TEXT NOT NULL,
            \\  label TEXT NOT NULL,
            \\  name TEXT NOT NULL,
            \\  qualified_name TEXT NOT NULL,
            \\  file_path TEXT NOT NULL,
            \\  start_line INTEGER NOT NULL,
            \\  end_line INTEGER NOT NULL
            \\);
            \\CREATE INDEX idx_nodes_name ON nodes(project, name);
            \\CREATE INDEX idx_nodes_file ON nodes(project, file_path);
            \\CREATE TABLE edges (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  project TEXT NOT NULL,
            \\  source_id INTEGER NOT NULL,
            \\  target_id INTEGER NOT NULL,
            \\  type TEXT NOT NULL
            \\);
            \\CREATE INDEX idx_edges_source ON edges(source_id, type);
            \\CREATE INDEX idx_edges_target ON edges(target_id, type);
            \\INSERT INTO nodes VALUES
            \\  (1, 'grepy-test', 'Variable', 'Store', 'grepy-test.src.store.Store', 'src/store.zig', 10, 50),
            \\  (2, 'grepy-test', 'Function', 'save', 'grepy-test.src.store.save', 'src/store.zig', 20, 35),
            \\  (3, 'grepy-test', 'Variable', 'Cache', 'grepy-test.src.cache.Cache', 'src/cache.zig', 5, 40),
            \\  (4, 'grepy-test', 'Function', 'save', 'grepy-test.src.cache.save', 'src/cache.zig', 12, 25),
            \\  (5, 'grepy-test', 'Function', 'flushAll', 'grepy-test.src.app.flushAll', 'src/app.zig', 60, 80),
            \\  (6, 'grepy-test', 'Function', 'testFlush', 'grepy-test.tests.store_test.testFlush', 'tests/store_test.zig', 15, 30),
            \\  (7, 'grepy-test', 'Function', 'writeDisk', 'grepy-test.src.io.writeDisk', 'src/io.zig', 8, 18);
            \\INSERT INTO edges VALUES
            \\  (1, 'grepy-test', 5, 2, 'CALLS'),
            \\  (2, 'grepy-test', 6, 5, 'CALLS'),
            \\  (3, 'grepy-test', 2, 7, 'CALLS'),
            \\  (4, 'grepy-test', 5, 4, 'CALLS');
        );
    }

    const opts: grepy.BuildOptions = .{
        .cbm_ready = true,
        .cbm = .{ .bin = "cbm", .cache_dir = cache_dir, .project = "grepy-test" },
    };

    // 1. Bare `save`: devuelve callers de AMBAS definiciones (`src/store.zig` y `src/cache.zig`).
    const bare_rows = (try queryCalls(a, opts, "save", null, true, 1)).?;
    try std.testing.expectEqual(@as(usize, 2), bare_rows.len);

    // 2. Qualified `Store::save` en Zig: desambigua por el rango de `Store` (10..50) en `src/store.zig`!
    const qual_rows = (try queryCalls(a, opts, "Store::save", null, true, 1)).?;
    try std.testing.expectEqual(@as(usize, 1), qual_rows.len);
    try std.testing.expectEqualStrings("src/store.zig", qual_rows[0].def_file.?);
    try std.testing.expectEqualStrings("flushAll", qual_rows[0].name);

    // 3. Callees de `Store::save`: devuelve `writeDisk` sin contaminarse con `Cache::save`.
    const callees = (try queryCalls(a, opts, "Store::save", null, false, 1)).?;
    try std.testing.expectEqual(@as(usize, 1), callees.len);
    try std.testing.expectEqualStrings("writeDisk", callees[0].name);

    // 4. Impact (max_hops = 2) de `Store::save`: incluye `flushAll` (hop 1) y `testFlush` (hop 2).
    const impact = (try queryCalls(a, opts, "Store::save", null, true, 2)).?;
    try std.testing.expectEqual(@as(usize, 2), impact.len);

    // 5. Affected de `src/io.zig`: alcanza `src/store.zig` -> `src/app.zig` -> `tests/store_test.zig` en 3 saltos!
    const aff = (try queryAffected(a, opts, &.{"src/io.zig"})).?;
    try std.testing.expect(aff.known);
    try std.testing.expectEqual(@as(usize, 3), aff.rows.len);

    // 6. Mapa de símbolos de `src/store.zig`.
    const fmap = (try queryFileMap(a, opts, "src/store.zig")).?;
    try std.testing.expectEqual(@as(usize, 2), fmap.symbols.len);
    try std.testing.expectEqualStrings("Store", fmap.symbols[0].name);
    try std.testing.expectEqualStrings("save", fmap.symbols[1].name);
}
