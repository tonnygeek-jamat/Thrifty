//! CONTRATO unit:tui-doc-cap — el documento inline sobrevive al tope de
//! bytes del transcript.
//!
//! `shell.transcript` es un caché con tope (`max_transcript_bytes`, 256 KiB)
//! que el shell recorta POR DELANTE, y `inline_doc_emitted` es un offset
//! absoluto en ese buffer. Una sesión larga pasaba el tope y el offset
//! quedaba más allá del final: el wire se saltaba bytes (escapes ANSI
//! partidos en pantalla) y luego `doc[emitted..release]` reventaba con
//! "start index N is larger than end index M".
//!
//! - Muchas escrituras con frame entre ellas: cada línea llega al wire UNA
//!   vez, en orden, y nada revienta.
//! - Una escritura gigante (más grande que el tope) entre dos frames: sin
//!   panic, el wire retoma en un borde de línea y lo siguiente sale una vez.
const std = @import("std");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
const testing = std.testing;

fn commitOnce(app: *app_mod.ThriftyApp) !void {
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
}

fn writeDoc(app: *app_mod.ThriftyApp, alloc: std.mem.Allocator, text: []const u8) !void {
    try app.shell.writeTranscriptClassified(alloc, &app.metrics, text, true, .unknown_raw);
}

fn count(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

const WireSink = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(ctx: *anyopaque, chunk: []const u8) void {
        const self: *WireSink = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(testing.allocator, chunk) catch {};
    }
};

/// Los números de "doc-NNNNN " en el orden en que aparecen en el wire (una
/// sola pasada: el wire pesa megas y el test corre en Debug).
fn docMarkers(alloc: std.mem.Allocator, wire: []const u8) ![]const usize {
    var out: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, wire, i, "doc-")) |at| {
        i = at + 4;
        if (at + 10 > wire.len or wire[at + 9] != ' ') continue;
        const n = std.fmt.parseInt(usize, wire[at + 4 .. at + 9], 10) catch continue;
        try out.append(alloc, n);
    }
    return out.items;
}

test "pasar el tope del documento no salta ni repite líneas en el wire" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire_sink = WireSink{};
    defer wire_sink.bytes.deinit(testing.allocator);
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 12,
        .cols = 100,
        .frame_sink = .{ .ctx = &wire_sink, .write = WireSink.write },
    });
    defer app.deinit();
    try commitOnce(app);

    const cap = app.shell.max_transcript_bytes;
    const pad = try alloc.alloc(u8, 1000);
    @memset(pad, 'x');
    const total: usize = 400; // ~400 KiB: una vez y media el tope.
    var i: usize = 0;
    var batch: usize = 1;
    while (i < total) {
        // Tandas de 1 a 40 líneas entre frame y frame (hasta ~40 KiB).
        const end = @min(total, i + batch);
        while (i < end) : (i += 1) {
            try writeDoc(app, alloc, try std.fmt.allocPrint(alloc, "doc-{d:0>5} {s}\n", .{ i, pad }));
        }
        batch = batch % 40 + 7;
        try commitOnce(app);
        try testing.expect(app.inlineDocEmittedForTesting() <= app.shell.transcript.items.len);
        try testing.expect(app.shell.transcript.items.len <= cap);
    }
    try testing.expectEqual(app.shell.transcript.items.len, app.inlineDocEmittedForTesting());

    // Cada línea salió exactamente una vez y en orden.
    const seen = try docMarkers(alloc, wire_sink.bytes.items);
    try testing.expectEqual(total, seen.len);
    for (seen, 0..) |n, want| try testing.expectEqual(want, n);
}

test "una escritura más grande que el tope entre dos frames no revienta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 12, .cols = 100 });
    defer app.deinit();
    try commitOnce(app);

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        try writeDoc(app, alloc, try std.fmt.allocPrint(alloc, "doc-{d:0>5} antes\n", .{i}));
        try commitOnce(app);
    }

    // Más grande que el tope: el shell tira todo lo previo y el principio
    // de esta misma escritura.
    const cap = app.shell.max_transcript_bytes;
    const tail = try alloc.alloc(u8, 50);
    @memset(tail, 'y');
    var big: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    while (big.items.len <= cap + 32 * 1024) : (n += 1) {
        try big.print(alloc, "big-{d:0>5} {s}\n", .{ n, tail });
    }
    try writeDoc(app, alloc, big.items);
    try commitOnce(app);
    try testing.expectEqual(app.shell.transcript.items.len, app.inlineDocEmittedForTesting());

    // El frame de después retoma en un borde de línea: lo primero que el
    // documento emite es el principio de una línea "big-", nunca un
    // pedazo de "yyy…" del medio.
    const delta = app.lastDeltaBytesForTesting();
    const body_at = std.mem.indexOf(u8, delta, "\x1b[?7h") orelse return error.NoDocumentEmitted;
    try testing.expect(std.mem.startsWith(u8, delta[body_at + "\x1b[?7h".len ..], "big-"));
    // Y muestra lo más nuevo.
    const last = try std.fmt.allocPrint(alloc, "big-{d:0>5} ", .{n - 1});
    try testing.expect(std.mem.indexOf(u8, delta, last) != null);

    try writeDoc(app, alloc, "final-marker\n");
    try commitOnce(app);
    try testing.expectEqual(@as(usize, 1), count(app.frameBytes(), "final-marker"));
    try testing.expectEqual(app.shell.transcript.items.len, app.inlineDocEmittedForTesting());
}
