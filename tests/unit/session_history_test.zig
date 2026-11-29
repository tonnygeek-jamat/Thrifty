//! CONTRATO unit:session-history — el historial de sesiones en SQLite.
//!
//! Ida y vuelta de una sesión (metadatos y mensajes en orden), escritura
//! incremental (sólo las filas nuevas; un recorte reemplaza la cola), listado
//! por recencia y directorio, búsqueda por id o prefijo, ids legibles,
//! importación única del formato JSON anterior, candados entre terminales y
//! que lo confirmado sobreviva a cerrar y reabrir la base.
const std = @import("std");
const testing = std.testing;
const miniswe = @import("miniswe");
const history = miniswe.tui.session_history;

fn tmpDir(alloc: std.mem.Allocator, tag: []const u8) ![]u8 {
    var raw: [4]u8 = undefined;
    std.c.arc4random_buf(&raw, raw.len);
    return std.fmt.allocPrint(alloc, ".zig-cache/tmp/session-history-{s}-{x}", .{ tag, &raw });
}

fn meta(id: []const u8, cwd: []const u8, updated: i64, turns: usize, count: usize) history.Meta {
    return .{
        .id = id,
        .cwd = cwd,
        .title = "titulo",
        .model = "zai/glm-5.3-flash",
        .effort = "auto",
        .created_at_ms = updated - 10,
        .updated_at_ms = updated,
        .message_count = count,
        .user_turns = turns,
    };
}

test "ida y vuelta: metadatos, mensajes en orden y compactación" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "roundtrip");
    defer alloc.free(dir);
    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);

    const bodies = [_][]const u8{
        "{\"role\":\"system\",\"content\":\"s\"}",
        "{\"role\":\"user\",\"content\":\"hola\"}",
        "{\"role\":\"assistant\",\"content\":\"¡qué onda!\"}",
    };
    const roles = [_][]const u8{ "system", "user", "assistant" };
    try store.write(.{
        .meta = meta("abcd2345", "/w/alpha", 1000, 1, 3),
        .create = true,
        .from = 0,
        .roles = &roles,
        .bodies = &bodies,
        .compaction = "{\"summary\":\"x\"}",
    });

    var loaded = (try store.load(alloc, "abcd2345")).?;
    defer loaded.deinit(alloc);
    try testing.expectEqualStrings("/w/alpha", loaded.meta.cwd);
    try testing.expectEqualStrings("titulo", loaded.meta.title.?);
    try testing.expectEqualStrings("zai/glm-5.3-flash", loaded.meta.model);
    try testing.expectEqual(@as(usize, 1), loaded.meta.user_turns);
    try testing.expectEqual(@as(usize, 3), loaded.bodies.len);
    try testing.expectEqualStrings(bodies[2], loaded.bodies[2]);
    try testing.expectEqualStrings("{\"summary\":\"x\"}", loaded.compaction.?);
    try testing.expect((try store.load(alloc, "zzzz9999")) == null);
}

test "historial de prompts y preferencias globales sobreviven en meta" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "preferences");
    defer alloc.free(dir);
    {
        var store = try history.Store.open(alloc, dir);
        defer store.close(alloc);
        try store.write(.{
            .meta = meta("hist1234", "/w", 1, 1, 1),
            .create = true,
            .from = 0,
            .roles = &.{"user"},
            .bodies = &.{"\"hola\""},
        });
        try store.setPromptHistory(alloc, "hist1234", &.{ "hola", "/usage" });
        try store.setSetting("theme", "light");
        try store.setSetting("verbose", "on");
    }

    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);
    const prompts = try store.promptHistory(alloc, "hist1234");
    defer {
        for (prompts) |prompt| alloc.free(prompt);
        alloc.free(prompts);
    }
    try testing.expectEqual(@as(usize, 2), prompts.len);
    try testing.expectEqualStrings("hola", prompts[0]);
    try testing.expectEqualStrings("/usage", prompts[1]);

    const theme = (try store.getSetting(alloc, "theme")).?;
    defer alloc.free(theme);
    try testing.expectEqualStrings("light", theme);
    const verbose = (try store.getSetting(alloc, "verbose")).?;
    defer alloc.free(verbose);
    try testing.expectEqualStrings("on", verbose);
}

test "el directorio actual incluye sesiones de subdirectorios" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "descendants");
    defer alloc.free(dir);
    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);
    try store.write(.{ .meta = meta("root1234", "/repo", 3, 1, 1), .create = true, .from = 0, .roles = &.{"user"}, .bodies = &.{"\"r\""} });
    try store.write(.{ .meta = meta("child123", "/repo/packages/a", 2, 1, 1), .create = true, .from = 0, .roles = &.{"user"}, .bodies = &.{"\"c\""} });
    try store.write(.{ .meta = meta("other123", "/otro", 1, 1, 1), .create = true, .from = 0, .roles = &.{"user"}, .bodies = &.{"\"o\""} });

    const metas = try store.listRecent(alloc, .{ .cwd = "/repo", .limit = 10 });
    defer history.freeMetas(alloc, metas);
    try testing.expectEqual(@as(usize, 2), metas.len);
    try testing.expectEqualStrings("root1234", metas[0].id);
    try testing.expectEqual(@as(usize, 2), try store.count("/repo"));
}

test "la base y su directorio quedan privados (0600/0700)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "private");
    defer alloc.free(dir);
    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);

    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    const db_path = try std.fs.path.join(alloc, &.{ dir, history.db_file_name });
    defer alloc.free(db_path);
    const db_stat = try cwd.statFile(io, db_path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), db_stat.permissions.toMode() & 0o777);
    // El directorio también se corrige si venía de una creación anterior.
    var dir_obj = try cwd.openDir(io, dir, .{});
    defer dir_obj.close(io);
    const dir_stat = try dir_obj.stat(io);
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), dir_stat.permissions.toMode() & 0o777);
    // SQLite puede borrar WAL/SHM al cerrar; mientras existen deben ser
    // privados exactamente igual que la base.
    for ([_][]const u8{ "sessions.db-wal", "sessions.db-shm" }) |name| {
        const side_path = try std.fs.path.join(alloc, &.{ dir, name });
        defer alloc.free(side_path);
        const side_stat = cwd.statFile(io, side_path, .{}) catch continue;
        try testing.expectEqual(@as(std.posix.mode_t, 0o600), side_stat.permissions.toMode() & 0o777);
    }
}

test "escritura incremental: agrega sólo lo nuevo y un recorte reemplaza la cola" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "incremental");
    defer alloc.free(dir);
    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);

    try store.write(.{
        .meta = meta("inc23456", "/w", 1, 1, 2),
        .create = true,
        .from = 0,
        .roles = &.{ "user", "assistant" },
        .bodies = &.{ "\"u1\"", "\"a1\"" },
    });
    // Paso siguiente: sólo los mensajes 2 y 3.
    try store.write(.{
        .meta = meta("inc23456", "/w", 2, 2, 4),
        .from = 2,
        .roles = &.{ "user", "assistant" },
        .bodies = &.{ "\"u2\"", "\"a2\"" },
    });
    {
        var loaded = (try store.load(alloc, "inc23456")).?;
        defer loaded.deinit(alloc);
        try testing.expectEqual(@as(usize, 4), loaded.bodies.len);
        try testing.expectEqualStrings("\"u2\"", loaded.bodies[2]);
        try testing.expectEqual(@as(i64, 2), loaded.meta.updated_at_ms);
    }
    // Recorte: desde el 1 la cola es otra.
    try store.write(.{
        .meta = meta("inc23456", "/w", 3, 1, 2),
        .from = 1,
        .roles = &.{"assistant"},
        .bodies = &.{"\"otra\""},
    });
    var loaded = (try store.load(alloc, "inc23456")).?;
    defer loaded.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), loaded.bodies.len);
    try testing.expectEqualStrings("\"u1\"", loaded.bodies[0]);
    try testing.expectEqualStrings("\"otra\"", loaded.bodies[1]);
}

test "crear una sesión con un id que ya existe falla sin tocar la existente" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "taken");
    defer alloc.free(dir);
    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);
    try store.write(.{ .meta = meta("dup23456", "/w", 1, 1, 1), .create = true, .from = 0, .roles = &.{"user"}, .bodies = &.{"\"a\""} });
    try testing.expectError(error.SessionIdTaken, store.write(.{
        .meta = meta("dup23456", "/otro", 2, 1, 1),
        .create = true,
        .from = 0,
        .roles = &.{"user"},
        .bodies = &.{"\"b\""},
    }));
    var loaded = (try store.load(alloc, "dup23456")).?;
    defer loaded.deinit(alloc);
    try testing.expectEqualStrings("/w", loaded.meta.cwd);
    try testing.expectEqualStrings("\"a\"", loaded.bodies[0]);
}

test "listado: más reciente primero, filtro por directorio, excluye la viva y las vacías" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "list");
    defer alloc.free(dir);
    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);
    const rows = [_]struct { id: []const u8, cwd: []const u8, updated: i64, turns: usize }{
        .{ .id = "aaaa1111", .cwd = "/w/a", .updated = 100, .turns = 1 },
        .{ .id = "bbbb2222", .cwd = "/w/b", .updated = 300, .turns = 2 },
        .{ .id = "cccc3333", .cwd = "/w/a", .updated = 200, .turns = 1 },
        // Sin turnos del usuario: nunca se ofrece.
        .{ .id = "dddd4444", .cwd = "/w/a", .updated = 400, .turns = 0 },
    };
    for (rows) |r| try store.write(.{ .meta = meta(r.id, r.cwd, r.updated, r.turns, 1), .create = true, .from = 0, .roles = &.{"user"}, .bodies = &.{"\"x\""} });

    const all = try store.listRecent(alloc, .{});
    defer history.freeMetas(alloc, all);
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings("bbbb2222", all[0].id);
    try testing.expectEqualStrings("cccc3333", all[1].id);
    try testing.expectEqualStrings("aaaa1111", all[2].id);

    const here = try store.listRecent(alloc, .{ .cwd = "/w/a", .exclude_id = "cccc3333" });
    defer history.freeMetas(alloc, here);
    try testing.expectEqual(@as(usize, 1), here.len);
    try testing.expectEqualStrings("aaaa1111", here[0].id);

    const one = try store.listRecent(alloc, .{ .limit = 1 });
    defer history.freeMetas(alloc, one);
    try testing.expectEqual(@as(usize, 1), one.len);

    try testing.expectEqual(@as(usize, 2), try store.count("/w/a"));
    try testing.expectEqual(@as(usize, 3), try store.count(null));
    const last_a = (try store.latest(alloc, "/w/a", null)).?;
    defer alloc.free(last_a);
    try testing.expectEqualStrings("cccc3333", last_a);
    try testing.expect((try store.latest(alloc, "/w/nada", null)) == null);
}

test "búsqueda: id exacto, prefijo único sin mayúsculas, ambiguo y ninguno" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "resolve");
    defer alloc.free(dir);
    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);
    for ([_][]const u8{ "k3f9x2ma", "k3f8aaaa", "zz000000" }) |id| {
        try store.write(.{ .meta = meta(id, "/w", 1, 1, 1), .create = true, .from = 0, .roles = &.{"user"}, .bodies = &.{"\"x\""} });
    }
    switch (try store.resolve(alloc, "k3f9x2ma")) {
        .found => |id| {
            defer alloc.free(id);
            try testing.expectEqualStrings("k3f9x2ma", id);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try store.resolve(alloc, " K3F9 ")) {
        .found => |id| {
            defer alloc.free(id);
            try testing.expectEqualStrings("k3f9x2ma", id);
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(history.Lookup{ .ambiguous = 2 }, try store.resolve(alloc, "k3f"));
    try testing.expectEqual(history.Lookup.none, try store.resolve(alloc, "q"));
    try testing.expectEqual(history.Lookup.none, try store.resolve(alloc, ""));
}

test "ids: 8 caracteres legibles que nunca empiezan con dígito" {
    var seen = std.StringHashMap(void).init(testing.allocator);
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| testing.allocator.free(k.*);
        seen.deinit();
    }
    for (0..200) |_| {
        var buf: [history.id_len]u8 = undefined;
        history.newId(&buf);
        try testing.expect(std.ascii.isAlphabetic(buf[0]));
        try testing.expect(history.looksLikeId(&buf));
        for (buf) |ch| try testing.expect(std.mem.findScalar(u8, "ilou", ch) == null);
        const owned = try testing.allocator.dupe(u8, &buf);
        const gop = try seen.getOrPut(owned);
        if (gop.found_existing) testing.allocator.free(owned);
    }
    try testing.expect(seen.count() > 190);
    try testing.expect(!history.looksLikeId("3"));
    try testing.expect(!history.looksLikeId("hola mundo"));
    try testing.expect(history.looksLikeId("K3F9"));
}

test "importación única del formato JSON anterior: sólo las del binario real" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "legacy");
    defer alloc.free(dir);
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const real =
        \\{"id": "1793171221635", "model": "zai/glm-5.3-flash", "effort": "auto", "updated_at_ms": 1793171424789, "title": "Checa esto",
        \\ "messages": [{"role": "system", "content": "You are Thrifty, a coding agent in the user's terminal, working in /Users/x/proj (Darwin)."},
        \\  {"role": "user", "content": "Checa esto"}, {"role": "assistant", "content": "listo"}]}
    ;
    // Contratos de la TUI: modelo de prueba y sin system prompt.
    const junk_model =
        \\{"id": "1793171221636", "model": "thrifty", "updated_at_ms": 5, "messages": [{"role": "system", "content": "s"}, {"role": "user", "content": "hola"}]}
    ;
    const junk_no_system =
        \\{"id": "1793171221637", "model": "zai/glm-5.3-flash", "updated_at_ms": 5, "messages": [{"role": "user", "content": "tarea"}]}
    ;
    const files = [_][2][]const u8{
        .{ "1793171221635.json", real },
        .{ "1793171221636.json", junk_model },
        .{ "1793171221637.json", junk_no_system },
        .{ "roto.json", "{no es json" },
    };
    for (files) |f| {
        const path = try std.fs.path.join(alloc, &.{ dir, f[0] });
        defer alloc.free(path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = f[1] });
    }

    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);
    try testing.expectEqual(@as(usize, 1), try store.importLegacyJson(alloc));
    // Una sola vez: la segunda pasada no duplica.
    try testing.expectEqual(@as(usize, 0), try store.importLegacyJson(alloc));

    const metas = try store.listRecent(alloc, .{});
    defer history.freeMetas(alloc, metas);
    try testing.expectEqual(@as(usize, 1), metas.len);
    try testing.expectEqualStrings("/Users/x/proj", metas[0].cwd);
    try testing.expectEqualStrings("Checa esto", metas[0].title.?);
    try testing.expectEqual(@as(i64, 1793171424789), metas[0].updated_at_ms);
    try testing.expectEqual(@as(usize, 1), metas[0].user_turns);
    try testing.expect(history.looksLikeId(metas[0].id));
    var loaded = (try store.load(alloc, metas[0].id)).?;
    defer loaded.deinit(alloc);
    try testing.expectEqual(@as(usize, 3), loaded.bodies.len);
    try testing.expect(std.mem.find(u8, loaded.bodies[2], "listo") != null);

    // Los JSON originales siguen ahí.
    const kept = try std.fs.path.join(alloc, &.{ dir, "1793171221635.json" });
    defer alloc.free(kept);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, kept, alloc, .limited(1 << 20));
    alloc.free(bytes);
}

test "candado: una sesión abierta en otra terminal no se puede tomar" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "lock");
    defer alloc.free(dir);
    var first = (try history.tryLock(alloc, dir, "lock2345")).?;
    try testing.expect((try history.tryLock(alloc, dir, "lock2345")) == null);
    // Otra sesión no choca.
    var other = (try history.tryLock(alloc, dir, "otra2345")).?;
    other.release();
    first.release();
    var again = (try history.tryLock(alloc, dir, "lock2345")).?;
    again.release();
}

test "lo confirmado sobrevive a cerrar y reabrir la base" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "reopen");
    defer alloc.free(dir);
    {
        var store = try history.Store.open(alloc, dir);
        defer store.close(alloc);
        try store.write(.{ .meta = meta("keep2345", "/w", 7, 1, 1), .create = true, .from = 0, .roles = &.{"user"}, .bodies = &.{"\"persistente\""} });
    }
    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);
    var loaded = (try store.load(alloc, "keep2345")).?;
    defer loaded.deinit(alloc);
    try testing.expectEqualStrings("\"persistente\"", loaded.bodies[0]);
    try testing.expectEqual(@as(i64, 7), loaded.meta.updated_at_ms);
}

test "una base de una versión más nueva no se toca" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "toonew");
    defer alloc.free(dir);
    {
        var store = try history.Store.open(alloc, dir);
        defer store.close(alloc);
        try store.db.exec("PRAGMA user_version=99");
    }
    try testing.expectError(error.SessionDbTooNew, history.Store.open(alloc, dir));
}

test "begin limpia una transacción colgada y escrituras concurrentes entre conexiones no fallan con SqliteExec" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc, "concurrent");
    defer alloc.free(dir);

    {
        var store = try history.Store.open(alloc, dir);
        defer store.close(alloc);
        // Simula una transacción previa que quedó abierta tras un fallo parcial.
        try store.db.exec("BEGIN IMMEDIATE");
        try testing.expect(store.db.inTransaction());
        try store.write(.{
            .meta = meta("heal2345", "/w", 10, 1, 1),
            .create = true,
            .from = 0,
            .roles = &.{"user"},
            .bodies = &.{"\"recuperado\""},
        });
        try testing.expect(!store.db.inTransaction());
    }

    const Worker = struct {
        dir_path: []const u8,
        idx: usize,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            const c_alloc = std.heap.c_allocator;
            var store = history.Store.open(c_alloc, self.dir_path) catch |e| {
                self.err = e;
                return;
            };
            defer store.close(c_alloc);

            var id_buf: [8]u8 = undefined;
            _ = std.fmt.bufPrint(&id_buf, "wk{d:0>6}", .{self.idx}) catch unreachable;
            var step: usize = 0;
            while (step < 12) : (step += 1) {
                store.write(.{
                    .meta = meta(&id_buf, "/w", @intCast(100 + step), step + 1, 1),
                    .create = (step == 0),
                    .from = step,
                    .roles = &.{"user"},
                    .bodies = &.{"\"paso\""},
                }) catch |e| {
                    self.err = e;
                    return;
                };
            }
        }
    };

    var workers: [8]Worker = undefined;
    var threads: [8]std.Thread = undefined;
    for (&workers, 0..) |*w, i| {
        w.* = .{ .dir_path = dir, .idx = i };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (&threads) |t| t.join();
    for (workers) |w| {
        if (w.err) |e| return e;
    }

    var verify = try history.Store.open(alloc, dir);
    defer verify.close(alloc);
    for (0..workers.len) |i| {
        var id_buf: [8]u8 = undefined;
        _ = try std.fmt.bufPrint(&id_buf, "wk{d:0>6}", .{i});
        var loaded = (try verify.load(alloc, &id_buf)).?;
        defer loaded.deinit(alloc);
        try testing.expectEqual(@as(usize, 12), loaded.bodies.len);
    }
}

// ---------- listado para la terminal (thrifty sessions) ----------

const list = miniswe.tui.session_list;

test "listado de este directorio: columnas, edades, ids y cómo restaurar" {
    const alloc = testing.allocator;
    const now: i64 = 10 * std.time.ms_per_day;
    const metas = [_]history.Meta{
        .{ .id = "k3f9x2ma", .cwd = "/Users/t/proj", .title = "agrega un parámetro strict", .model = "zai/glm-5.3-flash", .updated_at_ms = now - 3 * std.time.ms_per_min, .user_turns = 4 },
        .{ .id = "b7aa0c1d", .cwd = "/Users/t/proj", .title = null, .model = "", .updated_at_ms = now - 2 * std.time.ms_per_day, .user_turns = 12 },
    };
    const text = try list.render(alloc, &metas, .{ .cwd = "/Users/t/proj", .total = 5, .now_ms = now, .home = "/Users/t" });
    defer alloc.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "Sesiones en ~/proj · 2 de 5\n\n"));
    try testing.expect(std.mem.find(u8, text, "  ID        HACE  TURNOS  MODELO             TÍTULO\n") != null);
    try testing.expect(std.mem.find(u8, text, "  k3f9x2ma    3m       4  zai/glm-5.3-flash  agrega un parámetro strict\n") != null);
    try testing.expect(std.mem.find(u8, text, "  b7aa0c1d    2d      12  -                  (sin título)\n") != null);
    try testing.expect(std.mem.find(u8, text, "DIRECTORIO") == null);
    try testing.expect(std.mem.find(u8, text, "Restaurar: thrifty -r <id>") != null);
    try testing.expect(std.mem.find(u8, text, "thrifty sessions --all") != null);
}

test "listado --all: directorio con ~ y recortado por el principio" {
    const alloc = testing.allocator;
    const metas = [_]history.Meta{
        .{ .id = "aaaa1111", .cwd = "/Users/t/proyectos/muy/profundo/en/el/arbol/de/carpetas/app", .title = "uno", .model = "m", .updated_at_ms = 0, .user_turns = 1 },
        .{ .id = "bbbb2222", .cwd = "", .title = "dos", .model = "m", .updated_at_ms = 0, .user_turns = 1 },
    };
    const text = try list.render(alloc, &metas, .{ .cwd = "/x", .all = true, .total = 2, .now_ms = 0, .home = "/Users/t" });
    defer alloc.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "Sesiones · 2 de 2\n\n"));
    try testing.expect(std.mem.find(u8, text, "DIRECTORIO") != null);
    try testing.expect(std.mem.find(u8, text, "  …uy/profundo/en/el/arbol/de/carpetas/app  uno\n") != null);
    try testing.expect(std.mem.find(u8, text, "~/proyectos") == null);
    try testing.expect(std.mem.find(u8, text, " ?  ") != null);
    try testing.expect(std.mem.find(u8, text, "ahora") != null);
}

test "listado: títulos largos o de varias líneas caben en una fila" {
    const alloc = testing.allocator;
    const long = "Checa esto con mucho detalle porque el handoff de pptx a video se rompe al exportar\ny más";
    const metas = [_]history.Meta{.{ .id = "cccc3333", .cwd = "/p", .title = long, .model = "m", .updated_at_ms = 0, .user_turns = 1 }};
    const text = try list.render(alloc, &metas, .{ .cwd = "/p", .total = 1, .now_ms = 0 });
    defer alloc.free(text);
    try testing.expect(std.mem.find(u8, text, "Checa esto con mucho detalle porque el handoff de pptx a vi…\n") != null);
    try testing.expect(std.mem.find(u8, text, "y más") == null);
}

test "listado vacío: lo dice y sugiere --all" {
    const alloc = testing.allocator;
    const here = try list.render(alloc, &.{}, .{ .cwd = "/Users/t/p", .total = 0, .now_ms = 0, .home = "/Users/t" });
    defer alloc.free(here);
    try testing.expectEqualStrings("No hay sesiones guardadas en ~/p.\n(thrifty sessions --all lista las de todos los directorios)\n", here);
    const all = try list.render(alloc, &.{}, .{ .cwd = "/p", .all = true, .total = 0, .now_ms = 0 });
    defer alloc.free(all);
    try testing.expectEqualStrings("No hay sesiones guardadas todavía.\n", all);
}

test "edades en español" {
    var buf: [32]u8 = undefined;
    const m = std.time.ms_per_min;
    try testing.expectEqualStrings("ahora", list.ageCompact(&buf, 0, 30_000));
    try testing.expectEqualStrings("5m", list.ageCompact(&buf, 0, 5 * m));
    try testing.expectEqualStrings("hace un momento", list.agePhrase(&buf, 0, 1));
    try testing.expectEqualStrings("hace 5 min", list.agePhrase(&buf, 0, 5 * m));
    try testing.expectEqualStrings("hace 2 h", list.agePhrase(&buf, 0, 2 * std.time.ms_per_hour));
    try testing.expectEqualStrings("hace 1 día", list.agePhrase(&buf, 0, std.time.ms_per_day));
    try testing.expectEqualStrings("hace 3 días", list.agePhrase(&buf, 0, 3 * std.time.ms_per_day));
}
