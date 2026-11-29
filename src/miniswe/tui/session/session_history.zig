//! Historial de sesiones de Thrifty en SQLite (`<dir>/sessions.db`).
//!
//! Cada sesión tiene un id corto (8 caracteres base32, p. ej. `k3f9x2ma`) y
//! su conversación se guarda MENSAJE A MENSAJE: cada paso del agente agrega
//! sólo sus filas nuevas en una transacción, así un cierre de terminal, un
//! kill o un crash pierden como mucho el paso en curso. La base va en modo
//! WAL con `synchronous=NORMAL` (íntegra ante cierres abruptos sin bloquear
//! con `F_FULLFSYNC` cada paso entre terminales concurrentes) y varias
//! terminales pueden escribir a la vez: SQLite las turna.
//!
//! Los mensajes se guardan tal cual viajan al modelo (JSON por fila); la
//! transcripción visible se reconstruye de ellos al restaurar.
const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("sqlite.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

pub const db_file_name = "sessions.db";
pub const schema_version: i64 = 1;
pub const id_len = 8;

/// Base32 de Crockford en minúsculas (sin i, l, o, u): ids que se leen y se
/// teclean sin confundir caracteres.
const id_alphabet = "0123456789abcdefghjkmnpqrstvwxyz";
/// La primera letra nunca es un dígito: así `/resume 3` sigue siendo "la
/// tercera de la lista" y un id jamás se confunde con un número.
const id_first_alphabet = "abcdefghjkmnpqrstvwxyz";

/// Marca de la importación única de los JSON del formato anterior.
const legacy_import_key = "legacy_json_import";

const schema =
    \\PRAGMA foreign_keys=ON;
    \\CREATE TABLE IF NOT EXISTS meta(
    \\  key TEXT PRIMARY KEY,
    \\  value TEXT NOT NULL
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS sessions(
    \\  id TEXT PRIMARY KEY,
    \\  cwd TEXT NOT NULL DEFAULT '',
    \\  title TEXT,
    \\  model TEXT NOT NULL DEFAULT '',
    \\  effort TEXT NOT NULL DEFAULT '',
    \\  created_at_ms INTEGER NOT NULL,
    \\  updated_at_ms INTEGER NOT NULL,
    \\  message_count INTEGER NOT NULL DEFAULT 0,
    \\  user_turns INTEGER NOT NULL DEFAULT 0,
    \\  compaction TEXT
    \\) WITHOUT ROWID;
    \\CREATE INDEX IF NOT EXISTS sessions_by_update ON sessions(updated_at_ms DESC);
    \\CREATE INDEX IF NOT EXISTS sessions_by_cwd ON sessions(cwd, updated_at_ms DESC);
    \\CREATE TABLE IF NOT EXISTS messages(
    \\  session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    \\  seq INTEGER NOT NULL,
    \\  role TEXT NOT NULL,
    \\  body TEXT NOT NULL,
    \\  PRIMARY KEY(session_id, seq)
    \\) WITHOUT ROWID;
    \\PRAGMA user_version=1;
;

const meta_columns = "id, cwd, title, model, effort, created_at_ms, updated_at_ms, message_count, user_turns";

/// Metadatos de una sesión. Los que devuelve el Store son dueños de sus
/// strings (liberar con `deinit`).
pub const Meta = struct {
    id: []const u8,
    cwd: []const u8 = "",
    title: ?[]const u8 = null,
    model: []const u8 = "",
    effort: []const u8 = "",
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    message_count: usize = 0,
    user_turns: usize = 0,

    pub fn deinit(self: *Meta, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.cwd);
        if (self.title) |t| alloc.free(t);
        alloc.free(self.model);
        alloc.free(self.effort);
        self.* = undefined;
    }
};

pub fn freeMetas(alloc: Allocator, metas: []Meta) void {
    for (metas) |*m| m.deinit(alloc);
    alloc.free(metas);
}

/// Una sesión completa leída de la base.
pub const Loaded = struct {
    meta: Meta,
    /// Cada mensaje en JSON, en orden.
    bodies: [][]u8,
    /// Estado de compactación en JSON, o null si la sesión nunca compactó.
    compaction: ?[]u8,
    /// Uso de las llamadas auxiliares en JSON (`aux_usage`), o null.
    aux_usage: ?[]u8 = null,

    pub fn deinit(self: *Loaded, alloc: Allocator) void {
        self.meta.deinit(alloc);
        for (self.bodies) |b| alloc.free(b);
        alloc.free(self.bodies);
        if (self.compaction) |cj| alloc.free(cj);
        if (self.aux_usage) |aj| alloc.free(aj);
        self.* = undefined;
    }
};

/// Resultado de buscar una sesión por id o prefijo.
pub const Lookup = union(enum) {
    found: []u8,
    none,
    /// El prefijo coincide con varias sesiones: hay que teclear más.
    ambiguous: usize,
};

pub const ListOptions = struct {
    /// Solo las sesiones de este directorio; null = todas.
    cwd: ?[]const u8 = null,
    /// La sesión viva no se ofrece para restaurarse a sí misma.
    exclude_id: ?[]const u8 = null,
    limit: usize = 50,
};

/// Escritura incremental: los mensajes desde `from` reemplazan lo que la base
/// tenga de ahí en adelante (un /clear o un recorte también quedan bien).
pub const Write = struct {
    meta: Meta,
    /// true = la sesión es nueva y se crea en esta misma transacción.
    create: bool = false,
    from: usize,
    roles: []const []const u8,
    bodies: []const []const u8,
    /// Si no es null, reemplaza el mensaje `seq = 0` sin borrar `1..from`
    /// (útil al continuar una sesión donde el system prompt vigente se actualiza).
    head_role: ?[]const u8 = null,
    head_body: ?[]const u8 = null,
    compaction: ?[]const u8 = null,
    /// null = no tocar la columna (escritores que no la conocen).
    aux_usage: ?[]const u8 = null,
    /// Historial del composer a persistir en la misma transacción.
    prompt_history: ?[]const []const u8 = null,
};

pub const PruneOptions = struct {
    cwd: ?[]const u8 = null,
    older_than_days: ?u32 = null,
    keep: ?usize = null,
    dry_run: bool = false,
    now_ms: i64 = 0,
};

pub const PruneReport = struct {
    considered: usize = 0,
    removed: usize = 0,
    skipped_locked: usize = 0,
};

const PruneCandidate = struct { id: []u8, updated_at_ms: i64 };

/// Uso de las llamadas que no son mensajes (resúmenes de compactación,
/// llamadas abortadas): `sessions.aux_usage`, JSON. Columna agregada sin
/// subir `user_version`: los binarios anteriores no la nombran en sus
/// consultas, así que siguen abriendo la base y no la pisan.
fn ensureAuxUsageColumn(db: sqlite.Db) !void {
    const has = try db.scalarInt("SELECT COUNT(*) FROM pragma_table_info('sessions') WHERE name='aux_usage'");
    if (has > 0) return;
    db.exec("ALTER TABLE sessions ADD COLUMN aux_usage TEXT") catch |err| {
        // Otra terminal pudo agregarla entre la consulta y el ALTER.
        const again = try db.scalarInt("SELECT COUNT(*) FROM pragma_table_info('sessions') WHERE name='aux_usage'");
        if (again == 0) return err;
    };
}

pub const Store = struct {
    db: sqlite.Db,
    /// Directorio de la base (dueño), también hogar de los candados.
    dir: []u8,

    pub fn open(alloc: Allocator, dir: []const u8) !Store {
        const io = io_mod.getIo();
        // Las conversaciones son datos privados. El directorio se crea 0700
        // y se corrige también si ya existía con 0755; la base y los archivos
        // WAL/SHM que SQLite crea después se ajustan a 0600.
        const private_dir: std.Io.Dir.Permissions = if (builtin.os.tag == .windows)
            .default_dir
        else
            .fromMode(0o700);
        const private_file: std.Io.File.Permissions = if (builtin.os.tag == .windows)
            .default_file
        else
            .fromMode(0o600);
        _ = try std.Io.Dir.cwd().createDirPathStatus(io, dir, private_dir);
        std.Io.Dir.cwd().setFilePermissions(io, dir, private_dir, .{}) catch {};
        const path = try std.fs.path.joinZ(alloc, &.{ dir, db_file_name });
        defer alloc.free(path);
        // 15 s para tolerar múltiples terminales activas y checkpoints WAL grandes.
        var db = try sqlite.Db.open(path, 15_000);
        errdefer db.close();
        // WAL + NORMAL: lectores y escritores conviven con integridad completa
        // sin forzar F_FULLFSYNC en cada paso; temp_store en RAM evita fallar
        // cuando el disco temporal está lleno y journal_size_limit acota el WAL.
        try db.exec("PRAGMA journal_mode=WAL");
        try db.exec("PRAGMA synchronous=NORMAL");
        if (builtin.os.tag == .macos) {
            _ = db.exec("PRAGMA fullfsync=OFF") catch {};
        }
        _ = db.exec("PRAGMA temp_store=MEMORY") catch {};
        _ = db.exec("PRAGMA journal_size_limit=4194304") catch {};
        const version = try db.scalarInt("PRAGMA user_version");
        if (version > schema_version) return error.SessionDbTooNew;
        try db.exec("PRAGMA foreign_keys=ON");
        if (version < schema_version) try db.exec(schema);
        try ensureAuxUsageColumn(db);
        std.Io.Dir.cwd().setFilePermissions(io, path, private_file, .{}) catch {};
        const wal = try std.fs.path.joinZ(alloc, &.{ dir, "sessions.db-wal" });
        defer alloc.free(wal);
        std.Io.Dir.cwd().setFilePermissions(io, wal, private_file, .{}) catch {};
        const shm = try std.fs.path.joinZ(alloc, &.{ dir, "sessions.db-shm" });
        defer alloc.free(shm);
        std.Io.Dir.cwd().setFilePermissions(io, shm, private_file, .{}) catch {};
        return .{ .db = db, .dir = try alloc.dupe(u8, dir) };
    }

    pub fn lastErrorMessage(self: *const Store) []const u8 {
        return self.db.errorMessage();
    }

    pub fn close(self: *Store, alloc: Allocator) void {
        self.db.close();
        alloc.free(self.dir);
        self.* = undefined;
    }

    /// Escribe un paso de la sesión en una sola transacción.
    pub fn write(self: *Store, w: Write) !void {
        std.debug.assert(w.roles.len == w.bodies.len);
        if (!isValidId(w.meta.id)) return error.InvalidSessionId;
        try self.db.begin();
        errdefer self.db.rollback();
        if (w.create) {
            if (try self.exists(w.meta.id)) return error.SessionIdTaken;
            var insert = try self.db.prepare(
                "INSERT INTO sessions(" ++ meta_columns ++ ", compaction) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            );
            defer insert.deinit();
            try bindMeta(&insert, w.meta);
            try insert.bindOptionalText(10, w.compaction);
            try insert.run();
            if (w.aux_usage) |aux| try self.setAuxUsage(w.meta.id, aux);
        } else {
            var update = try self.db.prepare(
                "UPDATE sessions SET title=?2, model=?3, effort=?4, updated_at_ms=?5, message_count=?6, user_turns=?7, compaction=?8 WHERE id=?1",
            );
            defer update.deinit();
            try update.bindText(1, w.meta.id);
            try update.bindOptionalText(2, w.meta.title);
            try update.bindText(3, w.meta.model);
            try update.bindText(4, w.meta.effort);
            try update.bindInt(5, w.meta.updated_at_ms);
            try update.bindInt(6, @intCast(w.meta.message_count));
            try update.bindInt(7, @intCast(w.meta.user_turns));
            try update.bindOptionalText(8, w.compaction);
            try update.run();
            if (w.aux_usage) |aux| try self.setAuxUsage(w.meta.id, aux);
        }
        if (w.head_body) |hbody| {
            if (w.from > 0) {
                var head_stmt = try self.db.prepare("INSERT OR REPLACE INTO messages(session_id, seq, role, body) VALUES(?1, 0, ?2, ?3)");
                defer head_stmt.deinit();
                try head_stmt.bindText(1, w.meta.id);
                try head_stmt.bindText(2, w.head_role orelse "system");
                try head_stmt.bindText(3, hbody);
                try head_stmt.run();
            }
        }
        var trim = try self.db.prepare("DELETE FROM messages WHERE session_id=?1 AND seq>=?2");
        defer trim.deinit();
        try trim.bindText(1, w.meta.id);
        try trim.bindInt(2, @intCast(w.from));
        try trim.run();
        if (w.bodies.len > 0) {
            var insert = try self.db.prepare("INSERT INTO messages(session_id, seq, role, body) VALUES(?1, ?2, ?3, ?4)");
            defer insert.deinit();
            for (w.bodies, w.roles, 0..) |body, role, i| {
                try insert.bindText(1, w.meta.id);
                try insert.bindInt(2, @intCast(w.from + i));
                try insert.bindText(3, role);
                try insert.bindText(4, body);
                try insert.run();
            }
        }
        if (w.prompt_history) |entries| {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena_state.deinit();
            try self.setPromptHistory(arena_state.allocator(), w.meta.id, entries);
        }
        try self.db.commit();
    }

    fn setAuxUsage(self: *Store, id: []const u8, aux: []const u8) !void {
        var stmt = try self.db.prepare("UPDATE sessions SET aux_usage=?2 WHERE id=?1");
        defer stmt.deinit();
        try stmt.bindText(1, id);
        try stmt.bindText(2, aux);
        try stmt.run();
    }

    pub fn exists(self: *Store, id: []const u8) !bool {
        var stmt = try self.db.prepare("SELECT 1 FROM sessions WHERE id=?1");
        defer stmt.deinit();
        try stmt.bindText(1, id);
        return stmt.step();
    }

    /// Sesiones con al menos un turno del usuario, la más reciente primero.
    pub fn listRecent(self: *Store, alloc: Allocator, opts: ListOptions) ![]Meta {
        const base = "SELECT " ++ meta_columns ++ " FROM sessions WHERE user_turns > 0 AND id <> ?1";
        var stmt = if (opts.cwd != null)
            try self.db.prepare(base ++ " AND (cwd = ?3 OR (cwd >= ?4 AND cwd < ?5)) ORDER BY updated_at_ms DESC LIMIT ?2")
        else
            try self.db.prepare(base ++ " ORDER BY updated_at_ms DESC LIMIT ?2");
        defer stmt.deinit();
        try stmt.bindText(1, opts.exclude_id orelse "");
        try stmt.bindInt(2, @intCast(@min(opts.limit, std.math.maxInt(i32))));
        if (opts.cwd) |cwd| {
            var end = cwd.len;
            while (end > 0 and cwd[end - 1] == '/') end -= 1;
            const trimmed = cwd[0..end];
            // '/' + 1 == '0' en ASCII: [trimmed + "/", trimmed + "0") cubre exactamente "{trimmed}/..." usando el índice.
            const desc_start = try std.fmt.allocPrint(alloc, "{s}/", .{trimmed});
            defer alloc.free(desc_start);
            const desc_end = try std.fmt.allocPrint(alloc, "{s}0", .{trimmed});
            defer alloc.free(desc_end);
            try stmt.bindText(3, cwd);
            try stmt.bindText(4, desc_start);
            try stmt.bindText(5, desc_end);
        }
        var out: std.ArrayList(Meta) = .empty;
        errdefer {
            for (out.items) |*m| m.deinit(alloc);
            out.deinit(alloc);
        }
        while (try stmt.step()) try out.append(alloc, try readMeta(alloc, &stmt));
        return out.toOwnedSlice(alloc);
    }

    /// Cuántas sesiones con turnos hay (en `cwd`, o en total).
    pub fn count(self: *Store, cwd: ?[]const u8) !usize {
        var stmt = if (cwd != null)
            try self.db.prepare("SELECT count(*) FROM sessions WHERE user_turns > 0 AND (cwd = ?1 OR (cwd >= ?2 AND cwd < ?3))")
        else
            try self.db.prepare("SELECT count(*) FROM sessions WHERE user_turns > 0");
        defer stmt.deinit();
        if (cwd) |d| {
            // `count` no tiene allocator: el prefijo máximo es PATH_MAX, buffers
            // locales bastan y evitan cambiar la firma pública.
            var start_buf: [std.fs.max_path_bytes + 2]u8 = undefined;
            var end_buf: [std.fs.max_path_bytes + 2]u8 = undefined;
            var end = d.len;
            while (end > 0 and d[end - 1] == '/') end -= 1;
            const trimmed = d[0..end];
            const desc_start = std.fmt.bufPrint(&start_buf, "{s}/", .{trimmed}) catch return error.PathTooLong;
            const desc_end = std.fmt.bufPrint(&end_buf, "{s}0", .{trimmed}) catch return error.PathTooLong;
            try stmt.bindText(1, d);
            try stmt.bindText(2, desc_start);
            try stmt.bindText(3, desc_end);
        }
        if (!try stmt.step()) return 0;
        return @intCast(stmt.columnInt(0));
    }

    /// La sesión más reciente (de `cwd` si se da), para `thrifty -c`.
    pub fn latest(self: *Store, alloc: Allocator, cwd: ?[]const u8, exclude_id: ?[]const u8) !?[]u8 {
        const metas = try self.listRecent(alloc, .{ .cwd = cwd, .exclude_id = exclude_id, .limit = 1 });
        defer freeMetas(alloc, metas);
        if (metas.len == 0) return null;
        return try alloc.dupe(u8, metas[0].id);
    }

    /// Busca por id exacto o por prefijo único (sin distinguir mayúsculas),
    /// como los hashes cortos de git.
    pub fn resolve(self: *Store, alloc: Allocator, query: []const u8) !Lookup {
        const trimmed = std.mem.trim(u8, query, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > 64) return .none;
        const lower = try std.ascii.allocLowerString(alloc, trimmed);
        defer alloc.free(lower);
        if (try self.exists(lower)) return .{ .found = try alloc.dupe(u8, lower) };
        // Rango del índice de la PK: todo id que empieza con el prefijo cae
        // entre `p` y `p` + 0x7f (los ids son ASCII alfanumérico).
        const upper = try std.fmt.allocPrint(alloc, "{s}\x7f", .{lower});
        defer alloc.free(upper);
        var stmt = try self.db.prepare("SELECT id FROM sessions WHERE id >= ?1 AND id < ?2 ORDER BY id LIMIT 50");
        defer stmt.deinit();
        try stmt.bindText(1, lower);
        try stmt.bindText(2, upper);
        var matches: usize = 0;
        var first: ?[]u8 = null;
        errdefer if (first) |f| alloc.free(f);
        while (try stmt.step()) {
            if (matches == 0) first = try alloc.dupe(u8, stmt.columnText(0));
            matches += 1;
        }
        if (matches == 1) return .{ .found = first.? };
        if (first) |f| alloc.free(f);
        first = null;
        return if (matches == 0) .none else .{ .ambiguous = matches };
    }

    pub fn loadMeta(self: *Store, alloc: Allocator, id: []const u8) !?Meta {
        if (!isValidId(id)) return error.InvalidSessionId;
        var stmt = try self.db.prepare("SELECT " ++ meta_columns ++ " FROM sessions WHERE id=?1");
        defer stmt.deinit();
        try stmt.bindText(1, id);
        if (!try stmt.step()) return null;
        return try readMeta(alloc, &stmt);
    }

    /// Historial de prompts de la sesión (texto plano; incluye slash).
    /// Se guarda en `meta`, sin cambiar el esquema ni el contrato de mensajes.
    pub fn promptHistory(self: *Store, alloc: Allocator, id: []const u8) ![][]u8 {
        const key = try std.fmt.allocPrint(alloc, "prompt_history:{s}", .{id});
        defer alloc.free(key);
        const json_text = (try self.metaValue(alloc, key)) orelse return &.{};
        defer alloc.free(json_text);
        var parse_arena = std.heap.ArenaAllocator.init(alloc);
        defer parse_arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(
            std.json.Value,
            parse_arena.allocator(),
            json_text,
            .{},
        ) catch return &.{};
        if (parsed != .array) return &.{};
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |entry| alloc.free(entry);
            out.deinit(alloc);
        }
        for (parsed.array.items) |item| {
            if (item != .string or item.string.len == 0) continue;
            try out.append(alloc, try alloc.dupe(u8, item.string));
        }
        return out.toOwnedSlice(alloc);
    }

    pub fn setPromptHistory(self: *Store, alloc: Allocator, id: []const u8, entries: []const []const u8) !void {
        const key = try std.fmt.allocPrint(alloc, "prompt_history:{s}", .{id});
        defer alloc.free(key);
        const values = try alloc.alloc(std.json.Value, entries.len);
        defer alloc.free(values);
        for (entries, values) |entry, *value| value.* = .{ .string = entry };
        const json_text = try std.json.Stringify.valueAlloc(alloc, values, .{});
        defer alloc.free(json_text);
        var stmt = try self.db.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES(?1, ?2)");
        defer stmt.deinit();
        try stmt.bindText(1, key);
        try stmt.bindText(2, json_text);
        try stmt.run();
    }

    /// La sesión completa: metadatos, mensajes en orden y compactación.
    pub fn load(self: *Store, alloc: Allocator, id: []const u8) !?Loaded {
        try self.db.beginDeferred();
        errdefer self.db.rollback();
        var meta = (try self.loadMeta(alloc, id)) orelse {
            try self.db.commit();
            return null;
        };
        errdefer meta.deinit(alloc);
        var compaction: ?[]u8 = null;
        errdefer if (compaction) |cj| alloc.free(cj);
        var aux_usage: ?[]u8 = null;
        errdefer if (aux_usage) |aj| alloc.free(aj);
        {
            var stmt = try self.db.prepare("SELECT compaction, aux_usage FROM sessions WHERE id=?1");
            defer stmt.deinit();
            try stmt.bindText(1, id);
            if (try stmt.step()) {
                if (stmt.columnOptionalText(0)) |text| compaction = try alloc.dupe(u8, text);
                if (stmt.columnOptionalText(1)) |text| aux_usage = try alloc.dupe(u8, text);
            }
        }
        var bodies: std.ArrayList([]u8) = .empty;
        errdefer {
            for (bodies.items) |b| alloc.free(b);
            bodies.deinit(alloc);
        }
        var stmt = try self.db.prepare("SELECT body FROM messages WHERE session_id=?1 ORDER BY seq");
        defer stmt.deinit();
        try stmt.bindText(1, id);
        while (try stmt.step()) try bodies.append(alloc, try alloc.dupe(u8, stmt.columnText(0)));
        try self.db.commit();
        return .{ .meta = meta, .bodies = try bodies.toOwnedSlice(alloc), .compaction = compaction, .aux_usage = aux_usage };
    }

    /// Borra una sesión y sus mensajes. El candado se toma primero: una
    /// terminal con esa sesión abierta gana y el rm falla sin tocar la base.
    pub fn remove(self: *Store, alloc: Allocator, id: []const u8) !void {
        if (!isValidId(id)) return error.InvalidSessionId;
        var lock = (try tryLock(alloc, self.dir, id)) orelse return error.SessionLocked;
        defer lock.release();
        const history_key = try std.fmt.allocPrint(alloc, "prompt_history:{s}", .{id});
        defer alloc.free(history_key);
        try self.db.begin();
        errdefer self.db.rollback();
        {
            var stmt = try self.db.prepare("DELETE FROM sessions WHERE id=?1");
            defer stmt.deinit();
            try stmt.bindText(1, id);
            try stmt.run();
        }
        {
            var meta_stmt = try self.db.prepare("DELETE FROM meta WHERE key=?1");
            defer meta_stmt.deinit();
            try meta_stmt.bindText(1, history_key);
            try meta_stmt.run();
        }
        try self.db.commit();
        try self.deleteLockFile(alloc, id);
    }

    /// Poda sesiones por edad y/o conservando las más recientes. Solo mira el
    /// scope pedido (cwd actual con --all ausente), nunca una sesión candada y
    /// no toca la base en dry-run.
    pub fn prune(self: *Store, alloc: Allocator, opts: PruneOptions) !PruneReport {
        if (opts.older_than_days == null and opts.keep == null) return error.PruneCriteriaRequired;
        const now_ms = if (opts.now_ms == 0) io_mod.milliTimestamp() else opts.now_ms;
        const cutoff = if (opts.older_than_days) |days|
            now_ms -| @as(i64, days) * std.time.ms_per_day
        else
            std.math.maxInt(i64);

        const sql = "SELECT id, updated_at_ms FROM sessions";
        var stmt = if (opts.cwd != null)
            try self.db.prepare(sql ++ " WHERE cwd=?1 ORDER BY updated_at_ms DESC")
        else
            try self.db.prepare(sql ++ " ORDER BY updated_at_ms DESC");
        defer stmt.deinit();
        if (opts.cwd) |cwd| try stmt.bindText(1, cwd);

        var candidates: std.ArrayList(PruneCandidate) = .empty;
        defer {
            for (candidates.items) |candidate| alloc.free(candidate.id);
            candidates.deinit(alloc);
        }
        while (try stmt.step()) {
            try candidates.append(alloc, .{
                .id = try alloc.dupe(u8, stmt.columnText(0)),
                .updated_at_ms = stmt.columnInt(1),
            });
        }

        var report = PruneReport{ .considered = candidates.items.len };
        for (candidates.items, 0..) |candidate, index| {
            const keep_limit = opts.keep orelse 0;
            if (index < keep_limit) continue;
            if (candidate.updated_at_ms > cutoff) continue;
            if (opts.dry_run) {
                if (try isLockedWithoutCreate(alloc, self.dir, candidate.id)) {
                    report.skipped_locked += 1;
                    continue;
                }
                report.removed += 1;
                continue;
            }
            self.remove(alloc, candidate.id) catch |err| {
                if (err == error.SessionLocked) {
                    report.skipped_locked += 1;
                    continue;
                }
                return err;
            };
            report.removed += 1;
        }
        if (report.removed > 0 and !opts.dry_run) self.db.exec("VACUUM") catch {};
        return report;
    }

    fn deleteLockFile(self: *Store, alloc: Allocator, id: []const u8) !void {
        if (!isValidId(id)) return error.InvalidSessionId;
        const io = io_mod.getIo();
        const name = try std.fmt.allocPrint(alloc, "{s}/locks/{s}.lock", .{ self.dir, id });
        defer alloc.free(name);
        std.Io.Dir.cwd().deleteFile(io, name) catch {};
    }

    /// Un id nuevo que la base todavía no tiene.
    pub fn freshId(self: *Store, alloc: Allocator) ![]u8 {
        var attempts: usize = 0;
        while (attempts < 16) : (attempts += 1) {
            var buf: [id_len]u8 = undefined;
            newId(&buf);
            if (!try self.exists(&buf)) return alloc.dupe(u8, &buf);
        }
        return error.SessionIdTaken;
    }

    /// Importa UNA vez las sesiones del formato anterior (un JSON por sesión
    /// en el mismo directorio) para que `/resume` las siga ofreciendo. Solo
    /// entran las del binario real: con system prompt y un modelo de verdad
    /// (los contratos de la TUI dejaban miles con el modelo de prueba).
    /// Devuelve cuántas importó; los JSON originales no se tocan.
    pub fn importLegacyJson(self: *Store, alloc: Allocator) !usize {
        if (try self.metaValue(alloc, legacy_import_key)) |done_value| {
            alloc.free(done_value);
            return 0;
        }
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const io = io_mod.getIo();
        var pending: std.ArrayList(Legacy) = .empty;
        if (std.Io.Dir.cwd().openDir(io, self.dir, .{ .iterate = true })) |opened| {
            var dir = opened;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
                const bytes = dir.readFileAlloc(io, entry.name, arena, .limited(1 << 28)) catch continue;
                const legacy = parseLegacy(arena, entry.name, bytes) orelse continue;
                try pending.append(arena, legacy);
            }
        } else |_| {}
        var imported: usize = 0;
        try self.db.begin();
        errdefer self.db.rollback();
        for (pending.items) |legacy| {
            if (try self.importOne(arena, legacy)) imported += 1;
        }
        try self.setMetaValue(legacy_import_key, imported);
        try self.db.commit();
        return imported;
    }

    fn importOne(self: *Store, arena: Allocator, legacy: Legacy) !bool {
        const id = try self.freshId(arena);
        var bodies: std.ArrayList([]const u8) = .empty;
        var roles: std.ArrayList([]const u8) = .empty;
        var user_turns: usize = 0;
        for (legacy.messages) |message| {
            try bodies.append(arena, try std.json.Stringify.valueAlloc(arena, message, .{}));
            try roles.append(arena, roleOf(message));
            if (isUserTurn(message)) user_turns += 1;
        }
        if (user_turns == 0) return false;
        const meta: Meta = .{
            .id = id,
            .cwd = legacy.cwd,
            .title = legacy.title,
            .model = legacy.model,
            .effort = legacy.effort,
            .created_at_ms = legacy.created_at_ms,
            .updated_at_ms = legacy.updated_at_ms,
            .message_count = legacy.messages.len,
            .user_turns = user_turns,
        };
        var insert = try self.db.prepare(
            "INSERT INTO sessions(" ++ meta_columns ++ ") VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
        );
        defer insert.deinit();
        try bindMeta(&insert, meta);
        try insert.run();
        var add = try self.db.prepare("INSERT INTO messages(session_id, seq, role, body) VALUES(?1, ?2, ?3, ?4)");
        defer add.deinit();
        for (bodies.items, roles.items, 0..) |body, role, i| {
            try add.bindText(1, id);
            try add.bindInt(2, @intCast(i));
            try add.bindText(3, role);
            try add.bindText(4, body);
            try add.run();
        }
        return true;
    }

    fn metaValue(self: *Store, alloc: Allocator, key: []const u8) !?[]u8 {
        var stmt = try self.db.prepare("SELECT value FROM meta WHERE key=?1");
        defer stmt.deinit();
        try stmt.bindText(1, key);
        if (!try stmt.step()) return null;
        return try alloc.dupe(u8, stmt.columnText(0));
    }

    fn setMetaValue(self: *Store, key: []const u8, value: usize) !void {
        var stmt = try self.db.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES(?1, ?2)");
        defer stmt.deinit();
        var buf: [24]u8 = undefined;
        try stmt.bindText(1, key);
        try stmt.bindText(2, std.fmt.bufPrint(&buf, "{d}", .{value}) catch "0");
        try stmt.run();
    }

    /// Preferencias globales de la TUI (tema, verbose, tools) en `meta`.
    /// No pertenecen a una sesión, pero comparten su almacenamiento privado.
    pub fn getSetting(self: *Store, alloc: Allocator, key: []const u8) !?[]u8 {
        const prefixed = try std.fmt.allocPrint(alloc, "setting:{s}", .{key});
        defer alloc.free(prefixed);
        return self.metaValue(alloc, prefixed);
    }

    pub fn setSetting(self: *Store, key: []const u8, value: []const u8) !void {
        const alloc = std.heap.page_allocator;
        const prefixed = try std.fmt.allocPrint(alloc, "setting:{s}", .{key});
        defer alloc.free(prefixed);
        var stmt = try self.db.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES(?1, ?2)");
        defer stmt.deinit();
        try stmt.bindText(1, prefixed);
        try stmt.bindText(2, value);
        try stmt.run();
    }
};

fn bindMeta(stmt: *sqlite.Stmt, meta: Meta) !void {
    try stmt.bindText(1, meta.id);
    try stmt.bindText(2, meta.cwd);
    try stmt.bindOptionalText(3, meta.title);
    try stmt.bindText(4, meta.model);
    try stmt.bindText(5, meta.effort);
    try stmt.bindInt(6, meta.created_at_ms);
    try stmt.bindInt(7, meta.updated_at_ms);
    try stmt.bindInt(8, @intCast(meta.message_count));
    try stmt.bindInt(9, @intCast(meta.user_turns));
}

fn readMeta(alloc: Allocator, stmt: *sqlite.Stmt) !Meta {
    const id = try alloc.dupe(u8, stmt.columnText(0));
    errdefer alloc.free(id);
    const cwd = try alloc.dupe(u8, stmt.columnText(1));
    errdefer alloc.free(cwd);
    const title: ?[]const u8 = if (stmt.columnOptionalText(2)) |t| try alloc.dupe(u8, t) else null;
    errdefer if (title) |t| alloc.free(t);
    const model = try alloc.dupe(u8, stmt.columnText(3));
    errdefer alloc.free(model);
    const effort = try alloc.dupe(u8, stmt.columnText(4));
    return .{
        .id = id,
        .cwd = cwd,
        .title = title,
        .model = model,
        .effort = effort,
        .created_at_ms = stmt.columnInt(5),
        .updated_at_ms = stmt.columnInt(6),
        .message_count = @intCast(@max(stmt.columnInt(7), 0)),
        .user_turns = @intCast(@max(stmt.columnInt(8), 0)),
    };
}

/// Id aleatorio de `id_len` caracteres (primera letra nunca dígito).
pub fn newId(buf: *[id_len]u8) void {
    var raw: [id_len]u8 = undefined;
    io_mod.getIo().random(&raw);
    buf[0] = id_first_alphabet[raw[0] % id_first_alphabet.len];
    for (raw[1..], buf[1..]) |r, *out| out.* = id_alphabet[r % id_alphabet.len];
}

/// ¿Parece un id (o prefijo) de sesión? Letras/dígitos del alfabeto, sin
/// empezar por dígito.
pub fn looksLikeId(text: []const u8) bool {
    if (text.len == 0 or text.len > id_len) return false;
    for (text, 0..) |ch, i| {
        const lower = std.ascii.toLower(ch);
        const set = if (i == 0) id_first_alphabet else id_alphabet;
        if (std.mem.findScalar(u8, set, lower) == null) return false;
    }
    return true;
}

fn roleOf(message: std.json.Value) []const u8 {
    if (message != .object) return "";
    const role = message.object.get("role") orelse return "";
    return if (role == .string) role.string else "";
}

/// Un mensaje del usuario que cuenta como turno: ni observación de un
/// comando (traen `extra.raw_output`) ni realimentación de formato.
pub fn isUserTurn(message: std.json.Value) bool {
    if (!std.mem.eql(u8, roleOf(message), "user")) return false;
    if (message.object.get("extra")) |extra| {
        if (extra == .object) {
            if (extra.object.get("raw_output") != null) return false;
            if (extra.object.get("interrupt_type") != null) return false;
        }
    }
    return true;
}

const Legacy = struct {
    cwd: []const u8,
    title: ?[]const u8,
    model: []const u8,
    effort: []const u8,
    created_at_ms: i64,
    updated_at_ms: i64,
    messages: []const std.json.Value,
};

/// Un JSON del formato anterior, o null si no es una sesión del binario real.
fn parseLegacy(arena: Allocator, name: []const u8, bytes: []const u8) ?Legacy {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return null;
    if (value != .object) return null;
    const obj = value.object;
    const model = stringField(obj, "model") orelse return null;
    if (model.len == 0 or std.mem.eql(u8, model, "thrifty") or std.mem.find(u8, model, "fake") != null) return null;
    const messages_v = obj.get("messages") orelse return null;
    if (messages_v != .array or messages_v.array.items.len == 0) return null;
    const messages = messages_v.array.items;
    if (!std.mem.eql(u8, roleOf(messages[0]), "system")) return null;
    const updated: i64 = if (obj.get("updated_at_ms")) |v| (if (v == .integer) v.integer else 0) else 0;
    const stem = name[0 .. name.len - ".json".len];
    const created = std.fmt.parseInt(i64, stem, 10) catch updated;
    return .{
        .cwd = legacyCwd(messages[0]),
        .title = stringField(obj, "title"),
        .model = model,
        .effort = stringField(obj, "effort") orelse "",
        .created_at_ms = created,
        .updated_at_ms = if (updated > 0) updated else created,
        .messages = messages,
    };
}

/// El directorio de trabajo que nombra el system prompt de la TUI
/// ("working in <cwd> ("); los prompts viejos no lo traen.
fn legacyCwd(system: std.json.Value) []const u8 {
    const content = system.object.get("content") orelse return "";
    if (content != .string) return "";
    const marker = "working in ";
    const start = (std.mem.find(u8, content.string, marker) orelse return "") + marker.len;
    const end = std.mem.findPos(u8, content.string, start, " (") orelse return "";
    return content.string[start..end];
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// Candado de una sesión abierta: `flock` exclusivo sobre
/// `<dir>/locks/<id>.lock`. El sistema lo suelta solo si el proceso muere
/// (cierre de terminal, kill, apagón), así un candado nunca queda huérfano.
pub const Lock = struct {
    file: std.Io.File,

    pub fn release(self: *Lock) void {
        const io = io_mod.getIo();
        self.file.unlock(io);
        self.file.close(io);
        self.* = undefined;
    }
};

/// Valida que el id de sesión contenga únicamente ASCII seguro (`[A-Za-z0-9_-]`),
/// evitando traversal de rutas en archivos `.lock`.
pub fn isValidId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// null = otra terminal tiene la sesión abierta ahora mismo.
pub fn tryLock(alloc: Allocator, dir: []const u8, id: []const u8) !?Lock {
    if (!isValidId(id)) return error.InvalidSessionId;
    const io = io_mod.getIo();
    const locks_dir = try std.fs.path.join(alloc, &.{ dir, "locks" });
    defer alloc.free(locks_dir);
    try std.Io.Dir.cwd().createDirPath(io, locks_dir);
    const name = try std.fmt.allocPrint(alloc, "{s}/{s}.lock", .{ locks_dir, id });
    defer alloc.free(name);
    const file = try std.Io.Dir.cwd().createFile(io, name, .{ .truncate = false });
    errdefer file.close(io);
    if (!try file.tryLock(io, .exclusive)) {
        file.close(io);
        return null;
    }
    return .{ .file = file };
}

fn isLockedWithoutCreate(alloc: Allocator, dir: []const u8, id: []const u8) !bool {
    if (!isValidId(id)) return error.InvalidSessionId;
    const io = io_mod.getIo();
    const name = try std.fmt.allocPrint(alloc, "{s}/locks/{s}.lock", .{ dir, id });
    defer alloc.free(name);
    const file = std.Io.Dir.cwd().openFile(io, name, .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer file.close(io);
    if (!try file.tryLock(io, .exclusive)) return true;
    file.unlock(io);
    return false;
}
