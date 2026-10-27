//! CONTRATO unit:batch-progress — clon exacto de
//! run/benchmarks/utils/batch_progress.py: _shorten_str (tabla pineada),
//! RunBatchProgressManager (estado por instancia, conteo por exit_status,
//! tabla overview ordenada por conteo descendente con instancias más
//! recientes primero, eta oculta hasta la primera finalización, reporte
//! yaml instances_by_exit_status, print_report).
//! Espejo de tests/run/test_batch_progress.py.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const batch_progress = miniswe.run.batch_progress;

// ---------- _shorten_str ----------

test "shortenStr: tabla exacta de _shorten_str (right y left, con padding)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // corto: se rellena con espacios hasta max_len
    try std.testing.expectEqualStrings("hello     ", try batch_progress.shortenStr(a, "hello", 10, false));
    try std.testing.expectEqualStrings("hi   ", try batch_progress.shortenStr(a, "hi", 5, false));
    // largo right: s[:max-3] + "..."
    try std.testing.expectEqualStrings("hello...", try batch_progress.shortenStr(a, "hello world", 8, false));
    // largo left: "..." + s[-max+3:]
    try std.testing.expectEqualStrings("...world", try batch_progress.shortenStr(a, "hello world", 8, true));
    // longitud exacta: sin cambios
    try std.testing.expectEqualStrings("exacto", try batch_progress.shortenStr(a, "exacto", 6, false));
}

// ---------- RunBatchProgressManager ----------

test "updateInstanceStatus y render: una línea por instancia con su estado" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mgr = try batch_progress.RunBatchProgressManager.init(a, 3, null);
    // como upstream (test_batch_progress.py:83-84): la instancia se registra
    // con on_instance_start ANTES de poder actualizar su estado
    try mgr.onInstanceStart(a, "inst-1");
    try mgr.onInstanceStart(a, "inst-2");
    try mgr.updateInstanceStatus(a, "inst-1", "Step   1 ($0.00)");
    try mgr.updateInstanceStatus(a, "inst-2", "Step   4 ($1.20)");
    // instancia NO registrada: KeyError de Python (batch_progress.py:129-131)
    try std.testing.expectError(error.UnknownInstance, mgr.updateInstanceStatus(a, "inst-x", "Step   1 ($0.00)"));
    const out = try mgr.render(a);
    try std.testing.expect(std.mem.indexOf(u8, out, "inst-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Step   1 ($0.00)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "inst-2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Step   4 ($1.20)") != null);
    // inst-3 no registrada no aparece con estado
    try std.testing.expect(std.mem.indexOf(u8, out, "inst-3: Step") == null);
}

test "instanceFinished acumula exit statuses; render muestra n/total" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mgr = try batch_progress.RunBatchProgressManager.init(a, 3, null);
    try mgr.instanceFinished(a, "i1", "Submitted");
    try mgr.instanceFinished(a, "i2", "LimitsExceeded");
    try mgr.instanceFinished(a, "i3", "Submitted");
    const counts = try mgr.exitStatusCounts(a);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"Submitted":2,"LimitsExceeded":1}
    ), counts);
    const out = try mgr.render(a);
    try std.testing.expect(std.mem.indexOf(u8, out, "3/3") != null);
}

test "overview: filas ordenadas por conteo DESC; instancias más recientes primero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mgr = try batch_progress.RunBatchProgressManager.init(a, 3, null);
    try mgr.instanceFinished(a, "i1", "Submitted");
    try mgr.instanceFinished(a, "i2", "LimitsExceeded");
    try mgr.instanceFinished(a, "i3", "Submitted"); // Submitted gana 2-1
    const rows = try mgr.overviewRows(a);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("Submitted", rows[0].status);
    try std.testing.expectEqual(@as(i64, 2), rows[0].count);
    // la lista de instancias va de la más reciente a la más antigua
    // (_shorten_str SIEMPRE rellena hasta max_len=55)
    try std.testing.expect(std.mem.startsWith(u8, rows[0].instances_text, "i3, i1"));
    try std.testing.expectEqual(@as(usize, 55), rows[0].instances_text.len);
    try std.testing.expectEqualStrings("LimitsExceeded", rows[1].status);
    try std.testing.expect(std.mem.startsWith(u8, rows[1].instances_text, "i2"));
    try std.testing.expectEqual(@as(usize, 55), rows[1].instances_text.len);
}

test "instances_text se trunca a 55 con ellipsis a la derecha (recientes visibles)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mgr = try batch_progress.RunBatchProgressManager.init(a, 3, null);
    try mgr.instanceFinished(a, "instancia-muy-larga-11111111", "Submitted");
    try mgr.instanceFinished(a, "instancia-muy-larga-22222222", "Submitted");
    const rows = try mgr.overviewRows(a);
    // modo right: s[:52] + "..." — la más reciente (primera) queda visible
    try std.testing.expect(std.mem.startsWith(u8, rows[0].instances_text, "instancia-muy-larga-22222222"));
    try std.testing.expect(std.mem.endsWith(u8, rows[0].instances_text, "..."));
    try std.testing.expectEqual(@as(usize, 55), rows[0].instances_text.len);
}

test "eta oculta hasta la primera finalización" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mgr = try batch_progress.RunBatchProgressManager.init(a, 2, null);
    const before = try mgr.render(a);
    try std.testing.expect(std.mem.indexOf(u8, before, "eta:") == null);
    try mgr.instanceFinished(a, "i1", "Submitted");
    const after = try mgr.render(a);
    try std.testing.expect(std.mem.indexOf(u8, after, "eta:") != null);
}

test "reporte yaml: instances_by_exit_status reescrito en cada fin de instancia" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const report = try std.fmt.allocPrint(a, "{s}/report.yaml", .{rel});
    const mgr = try batch_progress.RunBatchProgressManager.init(a, 2, report);
    try mgr.instanceFinished(a, "task_1", "success");
    try mgr.instanceFinished(a, "task_2", "failed");
    const content = try helpers.readFileAlloc(a, report);
    // yaml.dump({"instances_by_exit_status": {...}}, indent=4)
    try std.testing.expect(std.mem.indexOf(u8, content, "instances_by_exit_status:") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "task_1") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "success") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "failed") != null);
}

test "reportText: líneas '{status}: {count}' (print_report)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mgr = try batch_progress.RunBatchProgressManager.init(a, 3, null);
    try mgr.instanceFinished(a, "i1", "Submitted");
    try mgr.instanceFinished(a, "i2", "LimitsExceeded");
    try mgr.instanceFinished(a, "i3", "Submitted");
    const text = try mgr.reportText(a);
    try std.testing.expect(std.mem.indexOf(u8, text, "Submitted: 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "LimitsExceeded: 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  i1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  i2") != null);
}

test "onUncaughtException: bucket 'Uncaught {NombreError}'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mgr = try batch_progress.RunBatchProgressManager.init(a, 1, null);
    try mgr.onUncaughtException(a, "i1", error.ValueError);
    const counts = try mgr.exitStatusCounts(a);
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"Uncaught ValueError\":1}"),
        counts,
    );
}
