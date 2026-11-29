//! Binding mínimo de SQLite contra la libsqlite3 del sistema (macOS la trae
//! en el SDK y en el sistema; en Linux es el paquete libsqlite3-dev). Solo lo
//! que usa el historial de sesiones: abrir, ejecutar, preparar, bind/step/
//! column y transacciones. Los errores guardan el mensaje de SQLite.
const std = @import("std");

const c = struct {
    const Handle = opaque {};
    const Statement = opaque {};

    extern "sqlite3" fn sqlite3_open_v2(filename: [*:0]const u8, db: *?*Handle, flags: c_int, vfs: ?[*:0]const u8) c_int;
    extern "sqlite3" fn sqlite3_close_v2(db: *Handle) c_int;
    extern "sqlite3" fn sqlite3_exec(db: *Handle, sql: [*:0]const u8, callback: ?*const anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
    extern "sqlite3" fn sqlite3_errmsg(db: *Handle) [*:0]const u8;
    extern "sqlite3" fn sqlite3_busy_timeout(db: *Handle, ms: c_int) c_int;
    extern "sqlite3" fn sqlite3_get_autocommit(db: *Handle) c_int;
    extern "sqlite3" fn sqlite3_sleep(ms: c_int) c_int;
    extern "sqlite3" fn sqlite3_prepare_v2(db: *Handle, sql: [*]const u8, len: c_int, stmt: *?*Statement, tail: ?*?[*]const u8) c_int;
    extern "sqlite3" fn sqlite3_finalize(stmt: *Statement) c_int;
    extern "sqlite3" fn sqlite3_reset(stmt: *Statement) c_int;
    extern "sqlite3" fn sqlite3_clear_bindings(stmt: *Statement) c_int;
    extern "sqlite3" fn sqlite3_step(stmt: *Statement) c_int;
    extern "sqlite3" fn sqlite3_bind_text(stmt: *Statement, index: c_int, text: [*]const u8, len: c_int, destructor: ?*const anyopaque) c_int;
    extern "sqlite3" fn sqlite3_bind_int64(stmt: *Statement, index: c_int, value: i64) c_int;
    extern "sqlite3" fn sqlite3_bind_null(stmt: *Statement, index: c_int) c_int;
    extern "sqlite3" fn sqlite3_column_text(stmt: *Statement, index: c_int) ?[*]const u8;
    extern "sqlite3" fn sqlite3_column_bytes(stmt: *Statement, index: c_int) c_int;
    extern "sqlite3" fn sqlite3_column_int64(stmt: *Statement, index: c_int) i64;
    extern "sqlite3" fn sqlite3_column_type(stmt: *Statement, index: c_int) c_int;
};

const ok: c_int = 0;
const busy: c_int = 5;
const locked: c_int = 6;
const full: c_int = 13;
const row: c_int = 100;
const done: c_int = 101;
const open_readwrite: c_int = 0x00000002;
const open_create: c_int = 0x00000004;
const open_fullmutex: c_int = 0x00010000;
const column_null: c_int = 5;
/// SQLITE_TRANSIENT: SQLite copia el texto antes de volver del bind, así el
/// llamador puede soltar su buffer en cuanto quiera.
const transient: ?*const anyopaque = @ptrFromInt(std.math.maxInt(usize));

const lock_retry_delays_ms = [_]c_int{ 10, 25, 50, 100, 150, 200, 250, 300 };

fn isTransientLockRc(rc: c_int) bool {
    const base = rc & 0xff;
    return base == busy or base == locked;
}

fn isFullRc(rc: c_int) bool {
    return (rc & 0xff) == full;
}

pub const Error = error{ SqliteOpen, SqliteExec, SqlitePrepare, SqliteBind, SqliteStep, SqliteFull };

pub const Db = struct {
    handle: *c.Handle,

    /// Abre (o crea) la base en `path`. `busy_ms` es cuánto espera una
    /// escritura cuando otra terminal tiene el candado de la base.
    pub fn open(path: [:0]const u8, busy_ms: u31) Error!Db {
        var handle: ?*c.Handle = null;
        const rc = c.sqlite3_open_v2(path.ptr, &handle, open_readwrite | open_create | open_fullmutex, null);
        if (rc != ok) {
            if (handle) |h| _ = c.sqlite3_close_v2(h);
            return error.SqliteOpen;
        }
        _ = c.sqlite3_busy_timeout(handle.?, busy_ms);
        return .{ .handle = handle.? };
    }

    pub fn close(self: *Db) void {
        _ = c.sqlite3_close_v2(self.handle);
        self.* = undefined;
    }

    /// Último mensaje de error de SQLite (válido hasta la siguiente llamada).
    pub fn errorMessage(self: Db) []const u8 {
        return std.mem.span(c.sqlite3_errmsg(self.handle));
    }

    /// Ejecuta uno o varios statements sin resultados (DDL, pragmas, BEGIN).
    pub fn exec(self: Db, sql: [:0]const u8) Error!void {
        var attempt: usize = 0;
        while (true) {
            const rc = c.sqlite3_exec(self.handle, sql.ptr, null, null, null);
            if (rc == ok) return;
            if (isTransientLockRc(rc) and attempt < lock_retry_delays_ms.len) {
                _ = c.sqlite3_sleep(lock_retry_delays_ms[attempt]);
                attempt += 1;
                continue;
            }
            if (isFullRc(rc)) return error.SqliteFull;
            return error.SqliteExec;
        }
    }

    pub fn prepare(self: Db, sql: []const u8) Error!Stmt {
        if (sql.len > std.math.maxInt(c_int)) return error.SqlitePrepare;
        var attempt: usize = 0;
        while (true) {
            var stmt: ?*c.Statement = null;
            const rc = c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &stmt, null);
            if (rc == ok) return .{ .handle = stmt orelse return error.SqlitePrepare };
            if (stmt) |s| _ = c.sqlite3_finalize(s);
            if (isTransientLockRc(rc) and attempt < lock_retry_delays_ms.len) {
                _ = c.sqlite3_sleep(lock_retry_delays_ms[attempt]);
                attempt += 1;
                continue;
            }
            return error.SqlitePrepare;
        }
    }

    pub fn inTransaction(self: Db) bool {
        return c.sqlite3_get_autocommit(self.handle) == 0;
    }

    /// BEGIN IMMEDIATE: toma el candado de escritura al empezar, así dos
    /// terminales que guardan a la vez se turnan en vez de chocar a medias.
    /// Si una operación previa dejó una transacción abierta por un fallo de E/S
    /// o disco lleno, se revierte antes de abrir la nueva.
    pub fn begin(self: Db) Error!void {
        if (self.inTransaction()) self.rollback();
        try self.exec("BEGIN IMMEDIATE");
    }

    pub fn beginDeferred(self: Db) Error!void {
        if (self.inTransaction()) self.rollback();
        try self.exec("BEGIN DEFERRED");
    }

    pub fn commit(self: Db) Error!void {
        try self.exec("COMMIT");
    }

    pub fn rollback(self: Db) void {
        if (!self.inTransaction()) return;
        _ = c.sqlite3_exec(self.handle, "ROLLBACK", null, null, null);
    }

    /// Valor entero de un pragma o de una consulta de una sola celda.
    pub fn scalarInt(self: Db, sql: []const u8) Error!i64 {
        var stmt = try self.prepare(sql);
        defer stmt.deinit();
        if (!try stmt.step()) return 0;
        return stmt.columnInt(0);
    }
};

pub const Stmt = struct {
    handle: *c.Statement,

    pub fn deinit(self: *Stmt) void {
        _ = c.sqlite3_finalize(self.handle);
        self.* = undefined;
    }

    /// Deja el statement listo para otra ejecución con binds nuevos.
    pub fn reset(self: *Stmt) void {
        _ = c.sqlite3_reset(self.handle);
        _ = c.sqlite3_clear_bindings(self.handle);
    }

    /// Los índices de bind empiezan en 1, como en SQL (`?1`, `?2`...).
    pub fn bindText(self: *Stmt, index: u16, text: []const u8) Error!void {
        if (text.len > std.math.maxInt(c_int)) return error.SqliteBind;
        // Un slice vacío puede traer un puntero inválido: SQLite recibe uno
        // estable con largo 0 (texto vacío, no NULL).
        const ptr: [*]const u8 = if (text.len == 0) "" else text.ptr;
        if (c.sqlite3_bind_text(self.handle, index, ptr, @intCast(text.len), transient) != ok) return error.SqliteBind;
    }

    pub fn bindOptionalText(self: *Stmt, index: u16, text: ?[]const u8) Error!void {
        if (text) |t| return self.bindText(index, t);
        if (c.sqlite3_bind_null(self.handle, index) != ok) return error.SqliteBind;
    }

    pub fn bindInt(self: *Stmt, index: u16, value: i64) Error!void {
        if (c.sqlite3_bind_int64(self.handle, index, value) != ok) return error.SqliteBind;
    }

    /// true = hay una fila para leer; false = terminó.
    pub fn step(self: *Stmt) Error!bool {
        var attempt: usize = 0;
        while (true) {
            const rc = c.sqlite3_step(self.handle);
            switch (rc) {
                row => return true,
                done => return false,
                else => {
                    if (isTransientLockRc(rc) and attempt < lock_retry_delays_ms.len) {
                        _ = c.sqlite3_sleep(lock_retry_delays_ms[attempt]);
                        attempt += 1;
                        continue;
                    }
                    if (isFullRc(rc)) return error.SqliteFull;
                    return error.SqliteStep;
                },
            }
        }
    }

    /// Ejecuta un statement sin filas de resultado y lo deja listo para reusar.
    pub fn run(self: *Stmt) Error!void {
        defer self.reset();
        while (try self.step()) {}
    }

    pub fn columnIsNull(self: *Stmt, index: u16) bool {
        return c.sqlite3_column_type(self.handle, index) == column_null;
    }

    /// Texto prestado: vale hasta el siguiente step/reset/deinit.
    pub fn columnText(self: *Stmt, index: u16) []const u8 {
        const ptr = c.sqlite3_column_text(self.handle, index) orelse return "";
        const raw_len = c.sqlite3_column_bytes(self.handle, index);
        const len: usize = @intCast(@max(raw_len, 0));
        return ptr[0..len];
    }

    pub fn columnOptionalText(self: *Stmt, index: u16) ?[]const u8 {
        if (self.columnIsNull(index)) return null;
        return self.columnText(index);
    }

    pub fn columnInt(self: *Stmt, index: u16) i64 {
        return c.sqlite3_column_int64(self.handle, index);
    }
};
