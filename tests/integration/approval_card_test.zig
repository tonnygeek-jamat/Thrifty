//! CONTRATO integration:approval-card — la tarjeta de aprobación dentro de
//! `ThriftyApp`: cuándo se escribe, a qué ancho y qué queda debajo cuando el
//! usuario contesta. Quien contesta aquí es el hook de confirmación (el mismo
//! punto por el que pasa el teclado en el binario).
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const card = tui.approval_card;
const display_width = tui.display_width;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const Answer = struct {
    approve: bool,
    calls: usize = 0,

    fn hook(ctx: *anyopaque, _: []const u8) bool {
        const self: *Answer = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return self.approve;
    }
};

fn neverCancel(_: *anyopaque) bool {
    return false;
}

fn newApp(alloc: std.mem.Allocator, dir: []const u8, cols: u16, answer: *Answer) !*tui.app.ThriftyApp {
    return tui.app.ThriftyApp.init(alloc, .{
        .reply_values = &.{},
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir }) },
        .cwd = dir,
        .rows = 30,
        .cols = cols,
        .confirm_mode = true,
        .confirm_hook = Answer.hook,
        .confirm_ctx = answer,
        .cancel_hook = neverCancel,
    });
}

fn workDir(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    const repo = try std.process.currentPathAlloc(testing.io, alloc);
    return std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
}

fn plain(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = @max(display_width.ansiSequenceEnd(text, i), i + 1);
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.items;
}

test "aprobación: la tarjeta entra al transcript al ancho de la terminal y el rechazo va debajo" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(alloc, &tmp);
    try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/victima", .{dir}));

    var answer = Answer{ .approve = false };
    const cols: u16 = 72;
    const app = try newApp(alloc, dir, cols, &answer);
    defer app.deinit();

    // Una línea que no cabe en 72 columnas y un heredoc debajo.
    const command =
        "rm -rf victima && (curl -sS -m 20 -L -A 'Mozilla/5.0' 'https://example.com/una/ruta/bastante/larga?con=parametros' -o salida.html) && python3 - <<'EOF'\n" ++
        "import re\n" ++
        "print('no debe correr')\n" ++
        "EOF";
    const outcome = try app.executeCommandLiveForTesting(command);
    try testing.expectEqual(@as(usize, 1), answer.calls);
    try testing.expectEqual(@as(i64, 130), outcome.out.?.object.get("returncode").?.integer);
    // El resultado del rechazo tiene la forma de un resultado real: la
    // plantilla de observación (que lee `exception_info`) no se rompe.
    const exception_info = outcome.out.?.object.get("exception_info") orelse return error.RejectedResultWithoutExceptionInfo;
    try testing.expectEqualStrings("", exception_info.string);
    // Rechazado: nada corrió.
    try testing.expect(helpers.fileExists(alloc, try std.fmt.allocPrint(alloc, "{s}/victima", .{dir})));

    const transcript = try app.transcriptTextForTesting(alloc);
    const title_at = std.mem.indexOf(u8, transcript, card.title) orelse return error.MissingTitle;
    const hint_at = std.mem.indexOf(u8, transcript, card.approve_hint) orelse return error.MissingHint;
    const rejected_at = std.mem.indexOf(u8, transcript, card.rejected_text) orelse return error.MissingOutcome;
    try testing.expect(title_at < hint_at and hint_at < rejected_at);
    // El rechazo va con su color, justo debajo de las opciones.
    try testing.expect(std.mem.endsWith(u8, transcript[0..rejected_at], card.dark.reject));

    // De la tarjeta al resultado, ninguna fila pasa del ancho de la terminal.
    const card_start = std.mem.lastIndexOfScalar(u8, transcript[0..title_at], '\n').? + 1;
    const card_end = std.mem.indexOfScalarPos(u8, transcript, rejected_at, '\n').?;
    var rows = std.mem.splitScalar(u8, transcript[card_start..card_end], '\n');
    var rail_rows: usize = 0;
    while (rows.next()) |row| {
        try testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= cols);
        if (std.mem.startsWith(u8, try plain(alloc, row), "│")) rail_rows += 1;
    }
    // La línea larga se partió (2 filas o más) y el heredoc trae las suyas.
    try testing.expect(rail_rows >= 5);
    const shown = try plain(alloc, transcript[card_start..card_end]);
    try testing.expect(std.mem.indexOf(u8, shown, "│ " ++ card.continuation_mark) != null);
    try testing.expect(std.mem.indexOf(u8, shown, "│ print('no debe correr')") != null);
    // La tarjeta queda separada de lo anterior por una línea en blanco.
    try testing.expect(card_start >= 2 and transcript[card_start - 1] == '\n' and transcript[card_start - 2] == '\n');
}

test "aprobación: aprobar corre el comando y lo dice debajo de la tarjeta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(alloc, &tmp);
    const victim = try std.fmt.allocPrint(alloc, "{s}/victima", .{dir});
    try helpers.makeDir(alloc, victim);

    var answer = Answer{ .approve = true };
    const app = try newApp(alloc, dir, 100, &answer);
    defer app.deinit();

    const outcome = try app.executeCommandLiveForTesting("rm -rf victima && echo corrio-aprobado");
    try testing.expectEqual(@as(usize, 1), answer.calls);
    try testing.expect(std.mem.indexOf(u8, outcome.out.?.object.get("output").?.string, "corrio-aprobado") != null);
    try testing.expect(!helpers.fileExists(alloc, victim));

    const transcript = try app.transcriptTextForTesting(alloc);
    const approved_at = std.mem.indexOf(u8, transcript, card.approved_text) orelse return error.MissingOutcome;
    try testing.expect(std.mem.endsWith(u8, transcript[0..approved_at], card.dark.approve));
    try testing.expect(std.mem.indexOf(u8, transcript, card.rejected_text) == null);
    try testing.expect(std.mem.indexOf(u8, try plain(alloc, transcript), "│ rm -rf victima && echo corrio-aprobado") != null);
}

test "aprobación: un comando que no la pide no muestra tarjeta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(alloc, &tmp);

    var answer = Answer{ .approve = false };
    const app = try newApp(alloc, dir, 100, &answer);
    defer app.deinit();

    const outcome = try app.executeCommandLiveForTesting("echo sin-tarjeta");
    try testing.expectEqual(@as(usize, 0), answer.calls);
    try testing.expect(std.mem.indexOf(u8, outcome.out.?.object.get("output").?.string, "sin-tarjeta") != null);
    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, card.title) == null);
    try testing.expect(std.mem.indexOf(u8, transcript, "╭─") == null);
}
