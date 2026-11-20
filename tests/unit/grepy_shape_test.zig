//! CONTRATO unit:grepy-shape — lo que el modelo ve de cada búsqueda Grepy.
//!
//! PLAN_GREPY_INDEXACION fases 3, 5 y 8 (módulos puros grepy_shape y
//! grepy_cbm), con salidas REALES de rg 15, semble 0.7.1, codegraph 1.6.2
//! y codebase-memory-mcp 0.12.1 capturadas el 2026-10-31:
//! - exact bajo 9 500 code points, líneas enteras y un pie que dice qué
//!   quedó fuera (la plantilla cortaba a ciegas a los 10 000).
//! - multiline: una línea por match desde `rg --json`.
//! - concept/semble: brg (mejor chunk no-cabecera + ventana de raíces).
//! - graph: detectar "nada" para contrastar con exact; cbm con la forma de
//!   codegraph.
const std = @import("std");
const miniswe = @import("miniswe");
const shape = miniswe.grepy_shape;
const cbm = miniswe.grepy_cbm;
const grepy = miniswe.grepy;
const testing = std.testing;

fn has(h: []const u8, n: []const u8) bool {
    return std.mem.indexOf(u8, h, n) != null;
}

test "exact: bajo el presupuesto la salida de rg no se toca" {
    const small = "src/a.ts:12:const x = 1;\nsrc/b.ts:3:let y = 2;";
    try testing.expectEqualStrings(small, try shape.budgetLines(testing.allocator, small, shape.budget_cp));
}

test "exact: sobre el presupuesto, líneas enteras por archivo, sin contexto y con pie" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var big: std.ArrayList(u8) = .empty;
    var f: usize = 0;
    while (f < 40) : (f += 1) {
        var l: usize = 1;
        while (l <= 30) : (l += 1) {
            try big.print(a, "src/mod{d}/file.ts-{d}-   context line padding padding padding\n", .{ f, l * 2 });
            try big.print(a, "src/mod{d}/file.ts:{d}:   const value_{d} = compute(input_{d}, options);\n", .{ f, l * 2 + 1, l, l });
        }
        try big.appendSlice(a, "--\n");
    }
    const out = try shape.budgetLines(a, big.items, shape.budget_cp);
    try testing.expect(try std.unicode.utf8CountCodepoints(out) <= shape.budget_cp);
    // Agrupado: la ruta una vez, luego `N: texto`.
    try testing.expect(has(out, "src/mod0/file.ts\n3:    const value_1 = compute(input_1, options);"));
    // El contexto se descartó y ninguna línea quedó cortada a la mitad.
    try testing.expect(!has(out, "context line padding"));
    try testing.expect(has(out, "[Grepy: showing "));
    try testing.expect(has(out, " of 1200 matches. Not shown: "));
    try testing.expect(has(out, "count:true for per-file counts"));
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '[' or std.mem.startsWith(u8, line, "src/")) continue;
        try testing.expect(std.mem.endsWith(u8, line, "options);"));
    }
}

test "exact: una lista (-l) larga se corta en líneas enteras con conteo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var big: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 900) : (i += 1) try big.print(a, "packages/app-{d}/src/components/Widget.vue\n", .{i});
    const out = try shape.budgetLines(a, big.items, shape.budget_cp);
    try testing.expect(out.len <= shape.budget_cp);
    try testing.expect(has(out, " of 900 lines. Narrow with path/include.]"));
}

test "multiline: rg --json se proyecta a una línea por match con tope de matches" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"type":"begin","data":{"path":{"text":"src/a.rs"}}}
        \\{"type":"match","data":{"path":{"text":"src/a.rs"},"lines":{"text":"    let x = run(\n        a,\n        \"b\");\n"},"line_number":10,"absolute_offset":0,"submatches":[]}}
        \\{"type":"match","data":{"path":{"text":"src/b.rs"},"lines":{"text":"run(c, \"d\")\n"},"line_number":3,"absolute_offset":0,"submatches":[]}}
        \\{"type":"end","data":{"path":{"text":"src/a.rs"}}}
        \\{"type":"summary","data":{}}
    ;
    const out = try shape.shapeRgJson(a, json, null);
    try testing.expectEqualStrings("src/a.rs:10: let x = run( a, \"b\");\nsrc/b.rs:3: run(c, \"d\")", out);
    const lim = try shape.shapeRgJson(a, json, 1);
    try testing.expect(has(lim, "src/a.rs:10:"));
    try testing.expect(!has(lim, "src/b.rs:3:"));
    try testing.expect(has(lim, "showing 1 of 2 matches"));
}

const semble_real =
    \\{"query": "retry with exponential backoff", "results": [{"file_path": "src/net/retry.ts", "start_line": 1, "end_line": 12, "score": 0.03}, {"file_path": "src/net/retry.ts", "start_line": 40, "end_line": 61, "score": 0.02}, {"file_path": "src/math.ts", "start_line": 1, "end_line": 1, "score": 0.009}, {"file_path": "docs/notes.ts", "start_line": 5, "end_line": 9, "score": 0.008}]}
;

test "concept/semble: por archivo el mejor chunk no-cabecera, en orden de rank" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hits = (try shape.parseSemble(a, semble_real, .{})).?;
    try testing.expectEqual(@as(usize, 3), hits.files.len);
    try testing.expectEqualStrings("src/net/retry.ts", hits.files[0].file);
    try testing.expectEqual(@as(u32, 40), hits.files[0].start);
    // Un archivo sin otro chunk conserva su cabecera.
    try testing.expectEqual(@as(u32, 1), hits.files[1].start);
    // Filtro de ruta y de tipo sobre el índice de la raíz.
    const scoped = (try shape.parseSemble(a, semble_real, .{ .path = "src/net" })).?;
    try testing.expectEqual(@as(usize, 1), scoped.files.len);
    const typed = (try shape.parseSemble(a, semble_real, .{ .file_type = "*.ts", .path = "docs/" })).?;
    try testing.expectEqualStrings("docs/notes.ts", typed.files[0].file);
    try testing.expect((try shape.parseSemble(a, "Traceback: model missing", .{})) == null);
}

const semble_lex =
    \\{"query": "where is the retry delay computed", "results": [{"file_path": "tools/eval/run.py", "start_line": 10, "end_line": 20, "score": 0.03, "content": "def retry_delay(): pass"}, {"file_path": "src/net/pool.zig", "start_line": 5, "end_line": 15, "score": 0.02, "content": "pub fn poolSize() usize {}"}, {"file_path": "src/net/retry.zig", "start_line": 30, "end_line": 50, "score": 0.01, "content": "fn computeDelay(attempt: u32) u64 { // retry backoff"}, {"file_path": "src/net/retry.zig", "start_line": 1, "end_line": 4, "score": 0.009, "content": "const std = @import(\"std\");"}]}
;

test "concept/semble: re-rank léxico (RRF) y extensión dominante (PLAN_CONCEPT 1.4)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Sin raíces ni extensión: el orden de semble, intacto.
    const plain = (try shape.parseSemble(a, semble_lex, .{})).?;
    try testing.expectEqual(@as(usize, 3), plain.files.len);
    try testing.expectEqualStrings("tools/eval/run.py", plain.files[0].file);
    try testing.expectEqualStrings("src/net/retry.zig", plain.files[2].file);
    // Raíces "retry", "delay", "comput": retry.zig tiene las tres (ruta +
    // snippet), run.py dos, pool.zig ninguna → RRF sube retry.zig al frente.
    const stems = try grepy.queryStems(a, "where is the retry delay computed");
    const lex = (try shape.parseSemble(a, semble_lex, .{ .stems = stems })).?;
    try testing.expectEqualStrings("src/net/retry.zig", lex.files[0].file);
    try testing.expectEqualStrings("tools/eval/run.py", lex.files[1].file);
    try testing.expectEqualStrings("src/net/pool.zig", lex.files[2].file);
    // El mejor chunk sigue siendo el no-cabecera.
    try testing.expectEqual(@as(u32, 30), lex.files[0].start);
    // Extensión dominante sola: el .py de rank 1 paga ~20 puestos y los dos
    // .zig (ranks 2 y 3) le pasan delante; entre ellos, el orden de semble.
    const dom = (try shape.parseSemble(a, semble_lex, .{ .dominant_ext = ".zig" })).?;
    try testing.expectEqualStrings("src/net/pool.zig", dom.files[0].file);
    try testing.expectEqualStrings("src/net/retry.zig", dom.files[1].file);
    try testing.expectEqualStrings("tools/eval/run.py", dom.files[2].file);
    // Las dos cosas, y el límite se aplica DESPUÉS del re-rank.
    const both = (try shape.parseSemble(a, semble_lex, .{ .stems = stems, .dominant_ext = ".zig", .max_files = 1 })).?;
    try testing.expectEqual(@as(usize, 1), both.files.len);
    try testing.expectEqualStrings("src/net/retry.zig", both.files[0].file);
    // "" como extensión = sin penalización.
    const none = (try shape.parseSemble(a, semble_lex, .{ .dominant_ext = "" })).?;
    try testing.expectEqualStrings("tools/eval/run.py", none.files[0].file);
}

test "concept/semble: la extensión dominante es una penalización, no una partición (auditoría H1)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Un .py que semble puso primero y tiene las raíces ("eval", "score",
    // "recall") sigue primero aunque el repo sea Zig: con la partición
    // anterior caía detrás de todos los .zig.
    const json =
        \\{"query": "q", "results": [{"file_path": "tools/eval/score.py", "start_line": 10, "end_line": 20, "score": 0.03, "content": "def score_recall(rows): # eval"}, {"file_path": "src/a.zig", "start_line": 5, "end_line": 9, "score": 0.02, "content": "pub fn a() void {}"}, {"file_path": "src/b.zig", "start_line": 5, "end_line": 9, "score": 0.02, "content": "pub fn b() void {}"}, {"file_path": "src/c.zig", "start_line": 5, "end_line": 9, "score": 0.02, "content": "pub fn c() void {}"}, {"file_path": "src/d.zig", "start_line": 5, "end_line": 9, "score": 0.02, "content": "pub fn d() void {}"}, {"file_path": "src/e.zig", "start_line": 5, "end_line": 9, "score": 0.02, "content": "pub fn e() void {}"}]}
    ;
    // "eval"/"harness" nombran el lenguaje de los evaluadores: ahí no hay
    // penalización. Con raíces neutras sí, y el .py se queda igual primero.
    const stems = try grepy.queryStems(a, "where does the scorer compute recall rows");
    const hits = (try shape.parseSemble(a, json, .{ .stems = stems, .dominant_ext = ".zig", .max_files = 5 })).?;
    try testing.expectEqualStrings("tools/eval/score.py", hits.files[0].file);
    // Sin raíces a su favor, el .py de rank 1 baja ~20 puestos (detrás de
    // estos cinco .zig), pero sigue en la lista: no es una partición que lo
    // mande al final de 30.
    const plain = (try shape.parseSemble(a, json, .{ .dominant_ext = ".zig" })).?;
    try testing.expectEqualStrings("src/a.zig", plain.files[0].file);
    try testing.expectEqual(@as(usize, 6), plain.files.len);
    try testing.expectEqualStrings("tools/eval/score.py", plain.files[5].file);
    // La penalización equivale a ~20 puestos: con 25 .zig detrás, el .py
    // queda alrededor del 21, no el 26.
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "{\"query\": \"q\", \"results\": [{\"file_path\": \"tools/eval/score.py\", \"start_line\": 10, \"end_line\": 20, \"score\": 0.03}");
    for (0..25) |i| try many.print(a, ", {{\"file_path\": \"src/f{d}.zig\", \"start_line\": 5, \"end_line\": 9, \"score\": 0.02}}", .{i});
    try many.appendSlice(a, "]}");
    const spread = (try shape.parseSemble(a, many.items, .{ .dominant_ext = ".zig", .max_files = 30 })).?;
    const pos = for (spread.files, 0..) |c, i| {
        if (std.mem.eql(u8, c.file, "tools/eval/score.py")) break i;
    } else spread.files.len;
    try testing.expect(pos >= 15 and pos <= 22);
    // Cuando el modelo acotó por tipo o el query nombra el lenguaje, no se
    // penaliza.
    try testing.expect(!shape.extPenaltyApplies(.{ .dominant_ext = ".zig", .file_type = "py" }));
    try testing.expect(!shape.extPenaltyApplies(.{ .dominant_ext = ".zig", .include = "tools/**" }));
    try testing.expect(!shape.extPenaltyApplies(.{ .dominant_ext = ".zig", .stems = try grepy.queryStems(a, "the python script that scores") }));
    try testing.expect(!shape.extPenaltyApplies(.{ .dominant_ext = ".zig", .stems = try grepy.queryStems(a, "how does the eval harness score recall") }));
    try testing.expect(shape.extPenaltyApplies(.{ .dominant_ext = ".zig", .stems = stems }));
    try testing.expect(!shape.extPenaltyApplies(.{ .dominant_ext = "", .stems = stems }));
    try testing.expect(!shape.extPenaltyApplies(.{ .stems = stems }));
}

test "wasCut: el pie del recorte cuenta solo como última línea (auditoría M5)" {
    try testing.expect(shape.wasCut("a.zig:1:x\n[Grepy: showing 3 of 900 matches. Narrow with path/include, or count:true for per-file counts.]\n"));
    try testing.expect(shape.wasCut("[Grepy: showing 10 of 20 lines. Narrow with path/include.]"));
    // Una línea de código que cita el texto del pie no es un recorte.
    try testing.expect(!shape.wasCut("grepy_shape.zig:364:    try out.print(alloc, \"[Grepy: showing {d} of {d} matches\", .{ a, b });\ngrepy_shape.zig:412: more"));
    try testing.expect(!shape.wasCut(""));
}

test "noteKinds: el respaldo de concept se detecta al principio, no citado en una evidencia (auditoría)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hasKind = struct {
        fn f(kinds: []const []const u8, k: []const u8) bool {
            for (kinds) |x| if (std.mem.eql(u8, x, k)) return true;
            return false;
        }
    }.f;
    const real = try shape.noteKinds(a, "[Grepy: the semantic index for concept is still being built in the background; …]\nsrc/a.zig:3\n");
    try testing.expect(hasKind(real, "concept_fallback"));
    const quoted = try shape.noteKinds(a, "concept matches, best first:\ngrepy_shape.zig:33-47\n    33: pub const concept_fallback_marker = \"[Grepy: the semantic index for concept is still being built\";\n");
    try testing.expect(!hasKind(quoted, "concept_fallback"));
}

test "concept/semble: brg corre rg de las raíces en los 5 mejores y elige la ventana" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hits = (try shape.parseSemble(a, semble_real, .{})).?;
    const stems = try grepy.queryStems(a, "where does the client retry requests with exponential backoff?");
    try testing.expectEqualStrings("client", stems[0]);
    try testing.expectEqualStrings("retry", stems[1]);
    try testing.expectEqualStrings("request", stems[2]);
    const cmd = (try shape.brgCommand(a, hits, stems, "/repo")).?;
    try testing.expect(std.mem.startsWith(u8, cmd, "cd '/repo' && rg -n -i --no-heading --with-filename --max-columns=400 -e 'client'"));
    try testing.expect(has(cmd, " -- 'src/net/retry.ts' 'src/math.ts' 'docs/notes.ts'"));
    const rg_out =
        \\src/net/retry.ts:44:export async function retryRequest(client, req) {
        \\src/net/retry.ts:47:  const delay = exponential(backoff, attempt);
        \\src/net/retry.ts:90:  // retry later
    ;
    const out = try shape.formatBrg(a, hits, rg_out, stems, .{});
    try testing.expect(has(out, "src/net/retry.ts:44-58 (chunk 40-61)"));
    try testing.expect(has(out, "\nsrc/math.ts:1-1"));
    try testing.expect(out.len < 600);
}

test "concept/semble: la línea de evidencia bajo cada uno de los 5 mejores (PLAN_CONCEPT 1.2)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hits = (try shape.parseSemble(a, semble_real, .{})).?;
    const stems = try grepy.queryStems(a, "where does the client retry requests with exponential backoff?");
    const rg_out =
        \\src/net/retry.ts:44:export async function retryRequest(client, req) {
        \\src/net/retry.ts:47:  const delay = exponential(backoff, attempt);
        \\src/net/retry.ts:90:  // retry later
    ;
    const out = try shape.formatBrg(a, hits, rg_out, stems, .{});
    // La línea con más raíces distintas de la ventana (44: client, retry, request), sin sangría propia.
    try testing.expect(has(out, "src/net/retry.ts:44-58 (chunk 40-61)\n    44: export async function retryRequest(client, req) {\n"));
    // Un archivo sin ventana no lleva evidencia.
    try testing.expect(has(out, "\nsrc/math.ts:1-1\n"));
    try testing.expect(!has(out, "    1:"));
    // Una línea larga se recorta a 110 code points con …
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(a, "src/net/retry.ts:44:");
    var i: usize = 0;
    while (i < 200) : (i += 1) try long.appendSlice(a, "retry ");
    const cut = try shape.formatBrg(a, hits, long.items, stems, .{});
    var it = std.mem.splitScalar(u8, cut, '\n');
    while (it.next()) |l| {
        if (!std.mem.startsWith(u8, l, "    44: ")) continue;
        try testing.expect(try std.unicode.utf8CountCodepoints(l["    44: ".len..]) <= shape.evidence_max_cp);
        try testing.expect(std.mem.endsWith(u8, l, "\u{2026}"));
    }
    try testing.expectEqualStrings("retry with exponential backoff", try shape.evidenceText(a, "   retry with exponential backoff  "));
}

/// semble real en este checkout (2026-11-06): 15 de 30 hits eran gemelos
/// de `.claude/worktrees/` porque semble no lee `.git/info/exclude`.
const semble_twins =
    \\{"query": "retry", "results": [
    \\ {"file_path": ".claude/worktrees/x/src/net/retry.ts", "start_line": 40, "end_line": 61, "score": 0.03},
    \\ {"file_path": "src/net/retry.ts", "start_line": 40, "end_line": 61, "score": 0.03},
    \\ {"file_path": ".claude/worktrees/x/src/math.ts", "start_line": 1, "end_line": 9, "score": 0.02},
    \\ {"file_path": "src/math.ts", "start_line": 1, "end_line": 9, "score": 0.02},
    \\ {"file_path": "pkg/.worktrees/y/src/a.ts", "start_line": 3, "end_line": 9, "score": 0.01},
    \\ {"file_path": ".codegraph/x.ts", "start_line": 3, "end_line": 9, "score": 0.01},
    \\ {"file_path": "src/a.ts", "start_line": 3, "end_line": 9, "score": 0.01}]}
;

test "concept/semble: los gemelos de worktrees e índices no son respuestas; con más de un tercio de ruido se pide -k 60 (PLAN_CONCEPT 1.1)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hits = (try shape.parseSemble(a, semble_twins, .{})).?;
    try testing.expectEqual(@as(usize, 3), hits.files.len);
    try testing.expectEqualStrings("src/net/retry.ts", hits.files[0].file);
    try testing.expectEqualStrings("src/math.ts", hits.files[1].file);
    try testing.expectEqualStrings("src/a.ts", hits.files[2].file);
    try testing.expectEqual(@as(usize, 4), hits.dropped_noise);
    try testing.expectEqual(@as(usize, 7), hits.total_before_filter);
    try testing.expectEqual(@as(?u32, 60), shape.sembleRetryK(hits));
    const clean = (try shape.parseSemble(a, semble_real, .{})).?;
    try testing.expect(shape.sembleRetryK(clean) == null);
    try testing.expect(shape.inNoiseDir("./.claude/worktrees/x/a.ts", &shape.noise_dirs));
    try testing.expect(!shape.inNoiseDir("src/worktrees.ts", &shape.noise_dirs));
    // La red de seguridad: lo que git check-ignore imprime también sale.
    const cmd = (try shape.checkIgnoreCommand(a, hits, "/repo")).?;
    try testing.expect(std.mem.startsWith(u8, cmd, "cd '/repo' && if git check-ignore -q . 2>/dev/null; then exit 3; fi; printf '%s\\n' 'src/net/retry.ts' 'src/math.ts' 'src/a.ts' | git check-ignore --stdin"));
    const after = try shape.dropIgnored(a, hits, "src/math.ts\n");
    try testing.expectEqual(@as(usize, 2), after.files.len);
    try testing.expectEqualStrings("src/a.ts", after.files[1].file);
    try testing.expectEqual(@as(usize, 5), after.dropped_noise);
    try testing.expectEqual(@as(usize, 3), (try shape.dropIgnored(a, hits, "\n")).files.len);
    try testing.expectEqualStrings("semble search -k 60 --format json -- 'q' '/r'", try grepy.withSembleK(a, "semble search -k 30 --format json -- 'q' '/r'", 60));
}

test "concept tras un exact vacío (PLAN_CONCEPT 2.3): postPlan, el bloque y su tope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Solo exact, rc 1 (rg sin matches), concept listo y un query con idea o grafías.
    try testing.expect(shape.postPlan(.{ .mode = "exact", .engine = "rg", .rc = 1, .query = "retry backoff delay", .concept_ready = true }).concept_after_miss);
    try testing.expect(shape.postPlan(.{ .mode = "exact", .engine = "rg", .rc = 1, .query = "payTotalDebt|payDebtTotal", .concept_ready = true }).concept_after_miss);
    try testing.expect(shape.postPlan(.{ .mode = "exact", .engine = "rg", .rc = 1, .query = "dirty|unsaved|changed", .concept_ready = true }).concept_after_miss);
    try testing.expect(!shape.postPlan(.{ .mode = "exact", .engine = "rg", .rc = 1, .query = "linkPagoId", .concept_ready = true }).concept_after_miss);
    try testing.expect(!shape.postPlan(.{ .mode = "exact", .engine = "rg", .rc = 1, .query = "foo\\(\\s*bar", .concept_ready = true }).concept_after_miss);
    try testing.expect(!shape.postPlan(.{ .mode = "exact", .engine = "rg", .rc = 0, .query = "retry backoff delay", .concept_ready = true }).concept_after_miss);
    try testing.expect(!shape.postPlan(.{ .mode = "exact", .engine = "rg", .rc = 2, .query = "retry backoff delay", .concept_ready = true }).concept_after_miss);
    try testing.expect(!shape.postPlan(.{ .mode = "exact", .engine = "rg", .rc = 1, .query = "retry backoff delay", .concept_ready = false }).concept_after_miss);
    try testing.expect(!shape.postPlan(.{ .mode = "concept", .engine = "semble", .rc = 1, .query = "retry backoff delay", .concept_ready = true }).concept_after_miss);
    try testing.expect(!shape.postPlan(.{ .mode = "graph", .engine = "codegraph", .rc = 1, .query = "retry backoff", .concept_ready = true }).concept_after_miss);
    // El bloque: cabecera (con la nota del motor solo la primera vez) y el cuerpo de brg sin su cabecera.
    const brg = "concept matches, best first (line ranges; the first is where the query's words meet):\nsrc/net/retry.ts:44-58 (chunk 40-61)\n    44: export async function retryRequest(client, req) {\nsrc/math.ts:1-1";
    const first = (try shape.formatAfterMiss(a, brg, true)).?;
    try testing.expectEqualStrings("[Grepy: concept (by meaning) suggests, best first: (concept uses a semantic index of this project, refreshed on each call)]\nsrc/net/retry.ts:44-58 (chunk 40-61)\n    44: export async function retryRequest(client, req) {\nsrc/math.ts:1-1", first);
    const later = (try shape.formatAfterMiss(a, brg, false)).?;
    try testing.expect(std.mem.startsWith(u8, later, "[Grepy: concept (by meaning) suggests, best first:]\nsrc/net/retry.ts"));
    try testing.expect(!has(later, "semantic index"));
    try testing.expect((try shape.formatAfterMiss(a, "No concept matches. Rephrase in the code's words (in English), or use exact.", false)) == null);
    // Tope de 600 code points en líneas enteras.
    var big: std.ArrayList(u8) = .empty;
    try big.appendSlice(a, "concept matches, best first (line ranges; the first is where the query's words meet):\n");
    var k: usize = 0;
    while (k < 12) : (k += 1) try big.print(a, "src/dir{d}/file.ts:10-24 (chunk 1-30)\n    12: const value_{d} = compute(input, options, more, and_more, still_more);\n", .{ k, k });
    const capped = (try shape.formatAfterMiss(a, big.items, false)).?;
    try testing.expect(try std.unicode.utf8CountCodepoints(capped) <= shape.after_miss_budget_cp);
    try testing.expect(std.mem.endsWith(u8, capped, ");") or std.mem.endsWith(u8, capped, ")"));
}

test "#46: rutas de concept desde el cwd en una sesión en subcarpeta; path desde la raíz" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const brg = "concept matches, best first (line ranges; the first is where the query's words meet):\npkg/src/net/retry.ts:44-58 (chunk 40-61)\n    44: export async function retryRequest(client, req) {\nother/math.ts:1-1\n[Grepy: only 2 matches inside the filter.]";
    const rel = try shape.relativizeToCwd(a, brg, "pkg");
    try testing.expect(has(rel, "\nsrc/net/retry.ts:44-58 (chunk 40-61)\n    44: export async function retryRequest(client, req) {\n"));
    try testing.expect(has(rel, "\n../other/math.ts:1-1\n"));
    try testing.expect(has(rel, "[Grepy: only 2 matches inside the filter.]"));
    try testing.expectEqualStrings(brg, try shape.relativizeToCwd(a, brg, ""));
    const deep = try shape.relativizeToCwd(a, "a/b.ts:1-2", "pkg/web");
    try testing.expectEqualStrings("../../a/b.ts:1-2", deep);
    // rg con una ruta inexistente: rc 2 y su mensaje.
    try testing.expect(shape.rgPathMissing(2, "rg: pkg/src: No such file or directory (os error 2)\n"));
    try testing.expect(!shape.rgPathMissing(1, ""));
    try testing.expect(!shape.rgPathMissing(2, "regex parse error"));
    const note = try shape.pathFromRootNote(a, "pkg/src", "../pkg/src");
    try testing.expect(std.mem.startsWith(u8, note, "[Grepy: path resolved from the project root: 'pkg/src' does not exist in the current directory; searched '../pkg/src'."));
}

test "registro de uso (PLAN_CONCEPT 0.1/0.2): las pistas y los respaldos de concept tienen tipo; la fila lleva forma e idioma" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const final = "src/a.ts:1:x\n[Grepy: guessing names? concept 'pay total debt' finds it by meaning in one call; then graph node on what it returns.]\n[Grepy: guessing the code's words? concept finds code by meaning: describe the behaviour in English, in the code's terms.]\n[Grepy: to read a definition you know by name, graph node 'load' returns its code plus its callers and callees in one call.]";
    const kinds = try shape.noteKinds(a, final);
    try testing.expectEqual(@as(usize, 3), kinds.len);
    try testing.expectEqualStrings("hint_concept", kinds[0]);
    try testing.expectEqualStrings("hint_definition", kinds[1]);
    try testing.expectEqualStrings("hint_concept_names", kinds[2]);
    const miss = try shape.noteKinds(a, "No matches.\n[Grepy: concept (by meaning) suggests, best first: (concept uses a semantic index of this project, refreshed on each call)]\nsrc/a.ts:1-10\n[Grepy: concept works in English, in the code's words; results for a Spanish query are weak. Rephrase in English (the words the code would use) and retry.]");
    try testing.expectEqual(@as(usize, 2), miss.len);
    try testing.expectEqualStrings("concept_after_miss", miss[0]);
    try testing.expectEqualStrings("concept_spanish", miss[1]);
    try testing.expectEqualStrings("path_from_root", (try shape.noteKinds(a, "[Grepy: path resolved from the project root: 'x' does not exist…]"))[0]);
    // La nota de "fuera del proyecto" no se confunde con la de ruta desde la raíz.
    const outside = try shape.noteKinds(a, "[Grepy: path '/tmp/x' is outside the indexed project (/repo); concept and graph only cover that project. exact can search any folder.]");
    try testing.expectEqual(@as(usize, 1), outside.len);
    try testing.expectEqualStrings("outside", outside[0]);
    const line = try shape.usageLine(a, .{ .ts = 1.5, .session = "abcd1234", .mode = "exact", .engine = "rg", .shape = "ident_alternation", .lang = "?" });
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
    try testing.expectEqualStrings("ident_alternation", v.object.get("shape").?.string);
    try testing.expectEqualStrings("?", v.object.get("lang").?.string);
}

test "concept/semble: sin hits lo dice y sugiere inglés o exact" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty = (try shape.parseSemble(a, "{\"query\":\"x\",\"results\":[]}", .{})).?;
    try testing.expect(has(try shape.formatBrg(a, empty, "", &.{}, .{}), "in English"));
}

test "graph/codegraph: 'no encontró nada' con las salidas reales" {
    try testing.expect(shape.codegraphFoundNone("callers", "ℹ Symbol \"zzNoSuchSym\" not found"));
    try testing.expect(shape.codegraphFoundNone("impact", "ℹ Symbol \"zzNoSuchSym\" not found"));
    const zero_callers =
        \\
        \\Callers of "runtime" — 1 distinct definition (narrow with --file):
        \\
        \\import runtime (rust) — src/agent/mini/sol.rs:20 (0):
        \\  (no callers)
    ;
    try testing.expect(shape.codegraphFoundNone("callers", zero_callers));
    const some =
        \\Callers of "main" — 2 distinct definitions (narrow with --file):
        \\
        \\function main (python) — .github/scripts/release_changelog.py:313 (1):
        \\  .github/scripts/release_changelog.py:1
        \\function main (rust) — src/main.rs:10 (0):
        \\  (no callers)
    ;
    try testing.expect(!shape.codegraphFoundNone("callers", some));
    try testing.expect(!shape.codegraphFoundNone("impact", "Impact of changing \"load_unified\" — 14 affected symbols:\n"));
    try testing.expect(shape.codegraphFoundNone("impact", "Impact of changing \"orphan\" — 1 affected symbol:\n"));
}

test "graph: el contraste con exact cuenta y nombra los archivos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cmd = (try shape.crossCheckCommand(a, "Store::useCart")).?;
    try testing.expect(has(cmd, "rg -c -w -F"));
    try testing.expect(has(cmd, "-- 'useCart'"));
    const note = (try shape.crossCheckNote(a, "useCart", "pages/cart.vue:3\ncomponents/Mini.vue:1\n")).?;
    try testing.expect(has(note, "exact finds 'useCart' 4 times in 2 files: pages/cart.vue (3), components/Mini.vue (1)"));
    try testing.expect(has(note, "auto-imports"));
    try testing.expect(has((try shape.crossCheckNote(a, "useCart", "")).?, "no other text occurrence"));
}

test "graph: nota de frescura con los archivos sucios" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = (try shape.staleNote(a, &.{ "src/a.ts", "src/b.ts" }, 3, true)).?;
    try testing.expect(has(n, "refreshing"));
    try testing.expect(has(n, "(src/a.ts, src/b.ts, +3 more)"));
    try testing.expect((try shape.staleNote(a, &.{}, 0, false)) == null);
}

test "cbm: Type::method y Type.method se separan; los literales Cypher escapan" {
    const s1 = cbm.splitSymbol("Store::useCart");
    try testing.expectEqualStrings("useCart", s1.name);
    try testing.expectEqualStrings("Store", s1.qualifier.?);
    const s2 = cbm.splitSymbol("mod::Store.save");
    try testing.expectEqualStrings("save", s2.name);
    try testing.expectEqualStrings("Store", s2.qualifier.?);
    try testing.expect(cbm.splitSymbol("plain").qualifier == null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("'it\\'s a \\\\ test'", try cbm.cypherLiteral(arena.allocator(), "it's a \\ test"));
}

test "cbm: cada op arma su comando, escapado dos veces" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts: grepy.BuildOptions = .{ .root = "/repo", .cbm_ready = true, .graph_primary = .cbm, .codegraph_ready = false, .cbm = .{ .bin = "/t/cbm", .cache_dir = "/c/cbm", .project = "grepy-abc" } };
    const callers = try grepy.buildCommandWith(a, .{ .query = "Store::save", .mode = .graph, .graph_op = .callers, .path = "/repo/src/store.zig" }, opts);
    try testing.expectEqualStrings(
        "CBM_CACHE_DIR='/c/cbm' DO_NOT_TRACK=1 NO_COLOR=1 '/t/cbm' cli --quiet query_graph --project 'grepy-abc' --query 'MATCH (c)-[:CALLS]->(f) WHERE f.name = '\\''save'\\'' AND f.file_path = '\\''src/store.zig'\\'' AND f.qualified_name CONTAINS '\\''.Store.'\\'' RETURN DISTINCT c.label, c.name, c.file_path, c.start_line ORDER BY c.file_path, c.start_line'",
        callers,
    );
    const callees = try grepy.buildCommandWith(a, .{ .query = "run", .mode = .graph, .graph_op = .callees }, opts);
    try testing.expect(has(callees, "MATCH (f)-[:CALLS]->(c) WHERE f.name = '\\''run'\\'' RETURN DISTINCT f.file_path, "));
    const node = try grepy.buildCommandWith(a, .{ .query = "run", .mode = .graph, .graph_op = .node }, opts);
    try testing.expect(has(node, "get_code_snippet --project 'grepy-abc' --qualified-name 'run' --include-neighbors true"));
    const aff = try grepy.buildCommandWith(a, .{ .query = "src/a.zig", .mode = .graph, .graph_op = .affected }, opts);
    // affected: el archivo pedido (antes `detect_changes --since HEAD`, que lo
    // ignoraba; contrato #47).
    try testing.expect(has(aff, "query_graph --project 'grepy-abc' --query 'MATCH (c)-[:CALLS*1..3]->(f) WHERE f.file_path = '\\''src/a.zig'\\'' AND c.file_path <> '\\''src/a.zig'\\'' RETURN DISTINCT c.file_path ORDER BY c.file_path'"));
    try testing.expect(!has(aff, "detect_changes"));
    const name = try cbm.projectName(a, "/repo");
    try testing.expect(std.mem.startsWith(u8, name, "grepy-"));
    try testing.expectEqual(@as(usize, "grepy-".len + 12), name.len);
}

test "cbm: lee la tabla real de query_graph (con refs) y la formatea como codegraph" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const real =
        \\rows_refs: 4  (cols: id prefix)
        \\  0 src/miniswe/grepy.zig
        \\  1 src/miniswe/environments/bubblewrap.zig
        \\  2 tests/unit/grepy_test.zig
        \\  3 tests/unit/grepy_graph_test.zig
        \\rows_ref_rule: @N+suffix=prefix+suffix
        \\rows: 3  (cols: f.file_path c.label c.name c.file_path c.start_line)
        \\  @1+ Function execute @1+ "120"
        \\  @0+ Function "graph sin op corre el radio (impact), no explore" @3+ "38"
        \\  @0+ Function cmd @2+ "11"
        \\returned: 3
        \\total: 3
        \\has_more: false
    ;
    const rows = (try cbm.parseRows(a, real)).?;
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("src/miniswe/environments/bubblewrap.zig", rows[0].def_file.?);
    try testing.expectEqualStrings("execute", rows[0].name);
    try testing.expectEqualStrings("120", rows[0].line);
    try testing.expectEqualStrings("graph sin op corre el radio (impact), no explore", rows[1].name);
    try testing.expectEqualStrings("tests/unit/grepy_graph_test.zig", rows[1].file);
    const text = try cbm.formatCalls(a, rows, "buildCommand", true);
    try testing.expect(has(text, "3 callers of buildCommand (2 definitions share this name: "));
    try testing.expect(has(text, "pass path = the file that defines yours"));
    try testing.expect(has(text, "  tests/unit/grepy_test.zig:11  cmd (Function)"));
    // Sin filas: lo dice (y el arnés contrasta con exact).
    const empty =
        \\rows: 0  (cols: c.label c.name c.file_path c.start_line)
        \\returned: 0
    ;
    const none = (try cbm.parseRows(a, empty)).?;
    try testing.expectEqual(@as(usize, 0), none.len);
    try testing.expect(std.mem.startsWith(u8, try cbm.formatCalls(a, none, "zz", true), "No callers of zz"));
    // Algo que no es la tabla (error de cbm): null, se deja tal cual.
    try testing.expect((try cbm.parseRows(a, "error: project not found")) == null);
}

test "cbm: node deja las rutas relativas a la raíz" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try cbm.relativizePaths(a, "name: run\nfile_path: /repo/src/x.zig\nstart_line: 4", "/repo");
    try testing.expect(has(out, "file_path: src/x.zig"));
}

test "cbm: node ambiguo elige la definición del path o lista las candidatas (salida real)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const real =
        \\{"status":"ambiguous","message":"2 matches for \"parseMode\". Pick a qualified_name from suggestions below.","suggestions":[{"qualified_name":"grepy-3ebcd4ded003.src.miniswe.grepy.parseMode","name":"parseMode","label":"Function","file_path":"src/miniswe/grepy.zig"},{"qualified_name":"grepy-3ebcd4ded003.src.miniswe.models.cache_control.parseMode","name":"parseMode","label":"Function","file_path":"src/miniswe/models/cache_control.zig"}]}
    ;
    const amb = (try cbm.parseAmbiguity(a, real)).?;
    try testing.expectEqual(@as(usize, 2), amb.files.len);
    try testing.expectEqualStrings("grepy-3ebcd4ded003.src.miniswe.models.cache_control.parseMode", cbm.pickByPath(amb, "src/miniswe/models/cache_control.zig").?);
    try testing.expect(cbm.pickByPath(amb, "src/other.zig") == null);
    const text = try cbm.formatAmbiguity(a, amb, "parseMode");
    try testing.expect(has(text, "2 definitions are named parseMode: src/miniswe/grepy.zig, src/miniswe/models/cache_control.zig"));
    try testing.expect(has(text, "path = the file that defines yours"));
    try testing.expect(!has(text, "{\"status\""));
    try testing.expect((try cbm.parseAmbiguity(a, "name: run\nfile_path: x")) == null);
}

test "cbm: el radio de Zig/Rust reutiliza el resumen de edit_radius" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_]cbm.Row{
        .{ .label = "Function", .name = "runEditRadius", .file = "src/miniswe/tui/app.zig", .line = "3713" },
        .{ .label = "Function", .name = "summarize", .file = "src/miniswe/tui/execution/edit_radius.zig", .line = "203" },
    };
    const json = try cbm.rowsAsImpactJson(a, "summarizeWithChanges", "src/miniswe/tui/execution/edit_radius.zig", 0, &rows);
    const def: miniswe.tui.edit_radius.Definition = .{ .name = "summarizeWithChanges", .path = "src/miniswe/tui/execution/edit_radius.zig" };
    const text = (try miniswe.tui.edit_radius.summarizeWithChanges(a, def, json, &.{})).?;
    try testing.expect(has(text, "This edit changed the definition of summarizeWithChanges (src/miniswe/tui/execution/edit_radius.zig). 2 direct dependents in 2 files still use the old definition"));
    try testing.expect(has(text, "src/miniswe/tui/app.zig: runEditRadius:3713"));
}

test "auditoría B: rutas con fechas y líneas con n-1-i no rompen el parseo (rg --null)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var big: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 420) : (i += 1) {
        try big.print(a, "migrations/2023-01-15-123456_create_users/up.sql\x00{d}:  let j = n-1-i; -- column padding to make it longer {d}\n", .{ i + 1, i });
    }
    const out = try shape.budgetLines(a, big.items, shape.budget_cp);
    try testing.expect(has(out, "migrations/2023-01-15-123456_create_users/up.sql\n"));
    try testing.expect(has(out, " of 420 matches"));
    try testing.expect(std.mem.indexOfScalar(u8, out, 0) == null);
    // Bajo el presupuesto, el NUL vuelve a ser `:` y nada más cambia.
    const small = try shape.budgetLines(a, "src/a.ts\x0012:const x = 1;\nsrc/b.ts\x003:let y = 2;\n", shape.budget_cp);
    try testing.expectEqualStrings("src/a.ts:12:const x = 1;\nsrc/b.ts:3:let y = 2;\n", small);
}

test "auditoría B: listas -l, texto no ASCII y muchos archivos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `-l --null`: rutas terminadas en NUL.
    var list: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 431) : (i += 1) try list.print(a, "many/2024-01-10-dir{d}/component.vue\x00", .{i});
    const l = try shape.budgetPlain(a, list.items, shape.budget_cp);
    try testing.expect(has(l, "many/2024-01-10-dir0/component.vue\n"));
    try testing.expect(has(l, " of 431 lines"));
    // CJK: bajo los cortes también en bytes.
    var cjk: std.ArrayList(u8) = .empty;
    i = 0;
    while (i < 400) : (i += 1) try cjk.print(a, "src/i18n.ts\x00{d}:  label: '設定を保存しました設定を保存しました',\n", .{i + 1});
    const c = try shape.budgetLines(a, cjk.items, shape.budget_cp);
    try testing.expect(c.len <= shape.budget_bytes);
    // 15 000 archivos: lineal (antes cuadrático, 4.8 s en ReleaseSafe).
    var many: std.ArrayList(u8) = .empty;
    i = 0;
    while (i < 15_000) : (i += 1) try many.print(a, "pkg/f{d}.ts\x001:x\n", .{i});
    const t0 = std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake).nanoseconds;
    const m = try shape.budgetLines(a, many.items, shape.budget_cp);
    const ms = @divTrunc(std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake).nanoseconds - t0, std.time.ns_per_ms);
    try testing.expect(has(m, " of 15000 matches"));
    try testing.expect(ms < 2_000);
}

test "auditoría B: impact con varias definiciones, la definición no es un uso, 'not found' anclado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const multi = "Impact of changing \"dup\" — 2 distinct definitions:\n\nmain.ts:8 — 1 affected symbols:\n\nother.ts:1 — 2 affected symbols:\n";
    try testing.expect(!shape.codegraphFoundNone("impact", multi));
    // Un `node` cuyo código contiene el texto no es "no encontrado".
    try testing.expect(!shape.codegraphNotFound("function resolveSymbol (ts) — src/x.ts:3\n  throw new Error(`Symbol \"${name}\" not found`)\n"));
    try testing.expect(shape.codegraphNotFound("ℹ Symbol \"zz\" not found\n"));
    const callers = "Callers of \"lonely\" — 1 distinct definition:\n\nfunction lonely (typescript) — src/util/math.ts:1 (0):\n  (no callers)\n";
    const defs = try shape.codegraphDefinitionFiles(a, callers);
    try testing.expectEqual(@as(usize, 1), defs.len);
    try testing.expectEqualStrings("src/util/math.ts", defs[0]);
    // Solo la definición: nada que contrastar.
    try testing.expect(has((try shape.crossCheckNoteMinus(a, "lonely", "src/util/math.ts:1\n", defs)).?, "no other text occurrence"));
    // Más de 40 archivos: "40+".
    var many: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 41) : (i += 1) try many.print(a, "f{d}.ts:1\n", .{i});
    try testing.expect(has((try shape.crossCheckNoteMinus(a, "useCart", many.items, &.{})).?, "in 40+ files"));
    const cmd = (try shape.crossCheckCommandIn(a, "useCart", "/repo")).?;
    try testing.expect(std.mem.startsWith(u8, cmd, "cd '/repo' && rg -c -w -F"));
}

test "auditoría B: filtros de concept con llaves, clases y **/; tipos de rg" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"results": [{"file_path": "src/math.ts", "start_line": 3, "end_line": 9}, {"file_path": "src/app.tsx", "start_line": 3, "end_line": 9}, {"file_path": "docs/a.md", "start_line": 3, "end_line": 9}, {"file_path": "conf/x.yml", "start_line": 3, "end_line": 9}]}
    ;
    try testing.expectEqual(@as(usize, 2), (try shape.parseSemble(a, json, .{ .file_type = "*.{ts,tsx}" })).?.files.len);
    try testing.expectEqual(@as(usize, 1), (try shape.parseSemble(a, json, .{ .file_type = "*.[t]s" })).?.files.len);
    try testing.expectEqual(@as(usize, 1), (try shape.parseSemble(a, json, .{ .include = "src/**/*.ts" })).?.files.len);
    try testing.expectEqual(@as(usize, 1), (try shape.parseSemble(a, json, .{ .file_type = "markdown" })).?.files.len);
    try testing.expectEqual(@as(usize, 1), (try shape.parseSemble(a, json, .{ .file_type = "yaml" })).?.files.len);
    // Con un límite, el pie no culpa al filtro.
    const lim = (try shape.parseSemble(a, json, .{ .path = "src", .max_files = 2 })).?;
    try testing.expect(!has(try shape.formatBrg(a, lim, "", &.{}, .{ .path = "src", .max_files = 2 }), "only 2"));
}

test "auditoría B: pickByPath respeta el límite de carpeta; cbm dice cuántos hay de verdad" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const amb: cbm.Ambiguity = .{ .names = &.{ "p.data", "p.a" }, .files = &.{ "src/data.zig", "src/a.zig" } };
    try testing.expectEqualStrings("p.a", cbm.pickByPath(amb, "a.zig").?);
    try testing.expect(cbm.pickByPath(amb, "./") == null);
    const t = cbm.parseTotals("rows: 2  (cols: c.name)\n  a\n  b\nreturned: 2\ntotal: 3614\nhas_more: true\n");
    try testing.expectEqual(@as(u64, 3614), t.total.?);
    const rows = [_]cbm.Row{ .{ .name = "a", .file = "x.zig", .line = "1" }, .{ .name = "b", .file = "x.zig", .line = "2" } };
    try testing.expect(has(try cbm.formatCallsTotals(a, &rows, "deinit", true, t), "(showing 2 of 3614;"));
}

test "auditoría B: rg --json con rutas no UTF-8 y sin número de línea" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"type":"match","data":{"path":{"bytes":"c3JjL2HpLnJz"},"lines":{"text":"x\n"},"line_number":4}}
        \\{"type":"match","data":{"path":{"text":"src/b.rs"},"lines":{"text":"y\n"},"line_number":null}}
    ;
    const out = try shape.shapeRgJson(a, json, null);
    try testing.expect(has(out, "src/a?.rs:4: x"));
    try testing.expect(has(out, "src/b.rs: y"));
}

test "pendientes 2026-11-01: cbm affected usa el archivo pedido, separa los tests y avisa los propios" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts: grepy.BuildOptions = .{ .root = "/repo", .cbm_ready = true, .graph_primary = .cbm, .codegraph_ready = false, .cbm = .{ .bin = "/t/cbm", .cache_dir = "/c/cbm", .project = "grepy-abc" } };
    // Ruta absoluta bajo la raíz y una segunda ruta: las dos, relativas.
    const two = try grepy.buildCommandWith(a, .{ .query = "/repo/src/a.zig", .mode = .graph, .graph_op = .affected, .path = "./src/b.zig" }, opts);
    try testing.expect(has(two, "f.file_path IN ['\\''src/a.zig'\\'', '\\''src/b.zig'\\'']"));
    try testing.expect(has(two, "c.file_path <> '\\''src/a.zig'\\'' AND c.file_path <> '\\''src/b.zig'\\''"));
    // Comilla en la ruta: escapada para Cypher y para sh.
    const q = try cbm.affectedQuery(a, &.{"src/it's.rs"});
    try testing.expect(has(q, "f.file_path = 'src/it\\'s.rs'"));

    // Tabla real de query_graph de cbm 0.12.1 (refs incluidas).
    const real =
        \\rows_refs: 1  (cols: id prefix)
        \\  0 "tests/unit/"
        \\rows: 5  (cols: c.file_path)
        \\  src/bin/mini_tui.zig
        \\  src/miniswe/models/actions_toolcall.zig
        \\  @0+grepy_graph_test.zig
        \\  @0+grepy_test.zig
        \\  src/agent/mcp/tests.rs
        \\returned: 5
        \\total: 5
        \\has_more: false
    ;
    const rows = (try cbm.parseRows(a, real)).?;
    const text = try cbm.formatAffected(a, rows, .{ .files = &.{"src/miniswe/grepy.zig"}, .inline_tests = &.{"src/miniswe/grepy.zig"} });
    try testing.expectEqualStrings(
        \\Affected test files (3) — their code reaches src/miniswe/grepy.zig within 3 calls (codebase-memory-mcp):
        \\
        \\  tests/unit/grepy_graph_test.zig
        \\  tests/unit/grepy_test.zig
        \\  src/agent/mcp/tests.rs
        \\src/miniswe/grepy.zig also has its own tests inside the file.
        \\
        \\2 other files depend on it: src/bin/mini_tui.zig, src/miniswe/models/actions_toolcall.zig.
    , text);
    // Sin tests: lo dice, y nombra a los dependientes.
    const none_t = try cbm.formatAffected(a, rows[0..2], .{ .files = &.{"src/x.rs"} });
    try testing.expect(has(none_t, "No test file reaches src/x.rs within 3 calls"));
    try testing.expect(has(none_t, "2 other files depend on it"));
    // Nadie lo usa, y un archivo que cbm no conoce.
    try testing.expect(has(try cbm.formatAffected(a, &.{}, .{ .files = &.{"src/x.rs"} }), "Nothing else in the code graph calls into it."));
    try testing.expect(has(try cbm.formatAffected(a, &.{}, .{ .files = &.{"src/ghost.rs"}, .known = false }), "src/ghost.rs is not in the code graph"));
}

test "pendientes 2026-11-01: qué ruta es de tests y qué archivo trae tests adentro" {
    for ([_][]const u8{ "tests/unit/a.zig", "src/agent/mcp/tests.rs", "src/x_test.go", "pkg/foo_spec.rb", "web/a.test.ts", "web/a.spec.tsx", "test_cart.py", "src/__tests__/cart.ts", "crates/core/tests/it.rs" }) |p| {
        if (!cbm.isTestPath(p)) {
            std.debug.print("\n--- debió ser test: {s}\n", .{p});
            return error.TestExpectedTrue;
        }
    }
    for ([_][]const u8{ "src/latest.rs", "src/contest.zig", "src/attest_x.rs", "src/testing.zig", "src/miniswe/inline_tests_root.zig" }) |p| {
        if (cbm.isTestPath(p)) {
            std.debug.print("\n--- no es test: {s}\n", .{p});
            return error.TestExpectedFalse;
        }
    }
    try testing.expect(cbm.hasInlineTests("src/a.zig", "const x = 1;\ntest \"suma\" {\n}\n"));
    try testing.expect(cbm.hasInlineTests("src/a.rs", "fn f() {}\n#[cfg(test)]\nmod tests {}\n"));
    try testing.expect(cbm.hasInlineTests("src/a.rs", "    #[tokio::test]\n    async fn t() {}\n"));
    // Un `test` que no es un bloque, o la palabra en otro lenguaje.
    try testing.expect(!cbm.hasInlineTests("src/a.zig", "    const test = 1;\n// test \"x\" {\n"));
    try testing.expect(!cbm.hasInlineTests("src/a.ts", "test \"x\" {\n#[test]\n"));
}

test "en vivo 2026-11-01: cbm agota su recorrido (has_more con total = filas) y no se dice «83 of 83»" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Pie real de cbm 0.12.1 para `CALLS*1..3` sobre src/secrets.rs (oxi).
    const real = "rows: 2  (cols: c.file_path)\n  src/a.rs\n  src/git/tests.rs\nreturned: 2\ntotal: 2\ntotal_relation: gte\nhas_more: true\ntruncated: true\ntruncation_reason: engine_limit\nwarning: \"variable-length traversal budget was exhausted — results may be partial\"\n";
    const t = cbm.parseTotals(real);
    try testing.expect(t.has_more and t.at_least);
    const rows = (try cbm.parseRows(a, real)).?;
    const text = try cbm.formatAffected(a, rows, .{ .files = &.{"src/secrets.rs"}, .totals = t });
    try testing.expect(has(text, "stopped the 3-call walk early; there may be more files."));
    try testing.expect(!has(text, "2 of 2"));
    // callers: tampoco «showing 2 of 2»; con un total mayor, «at least».
    const crow = [_]cbm.Row{ .{ .name = "a", .file = "x.zig", .line = "1" }, .{ .name = "b", .file = "x.zig", .line = "2" } };
    const eq = try cbm.formatCallsTotals(a, &crow, "deinit", true, .{ .total = 2, .has_more = true, .at_least = true });
    try testing.expect(has(eq, "(showing 2; there may be more;"));
    try testing.expect(!has(eq, "2 of 2"));
    const gte = try cbm.formatCallsTotals(a, &crow, "deinit", true, .{ .total = 50, .has_more = true, .at_least = true });
    try testing.expect(has(gte, "(showing 2 of at least 50;"));
}

test "postPlan (pura): cada modo y motor con su forma, sus follow-ups y sus notas" {
    // exact: tres formas según el comando y count/files.
    try testing.expectEqual(shape.Shape.lines, shape.postPlan(.{ .mode = "exact", .engine = "rg", .cmd = "rg -n x" }).shape);
    try testing.expectEqual(shape.Shape.rg_json, shape.postPlan(.{ .mode = "exact", .engine = "rg", .cmd = "rg --json -U x" }).shape);
    try testing.expectEqual(shape.Shape.listing, shape.postPlan(.{ .mode = "exact", .engine = "rg", .listing = true }).shape);
    const ex = shape.postPlan(.{ .mode = "exact", .engine = "rg", .rc = 2, .text = "LOCK.BUSY" });
    // Un exact que busca "LOCK.BUSY" no es un lock; tampoco hay nota de frescura.
    try testing.expect(!ex.lock_retry and ex.freshness == .none and !ex.contrast and !ex.budget_graph);
    // concept: brg solo con semble y rc 0; el respaldo pide la espera.
    try testing.expectEqual(shape.Shape.semble_brg, shape.postPlan(.{ .mode = "concept", .engine = "semble", .text = "{\"results\":[]}" }).shape);
    try testing.expectEqual(shape.Shape.none, shape.postPlan(.{ .mode = "concept", .engine = "semble", .rc = 1 }).shape);
    const fb = shape.postPlan(.{ .mode = "concept", .engine = "semble", .text = "[Grepy: the semantic index for concept is still being built in the background; …]\nsrc/a.ts:3" });
    try testing.expect(fb.concept_wait and fb.shape == .none);
    try testing.expectEqual(shape.Freshness.zg, shape.postPlan(.{ .mode = "concept", .engine = "zg" }).freshness);
    try testing.expectEqual(shape.Freshness.none, shape.postPlan(.{ .mode = "concept", .engine = "semble" }).freshness);
    // graph cbm: la forma por op.
    try testing.expectEqual(shape.Shape.cbm_calls, shape.postPlan(.{ .mode = "graph", .engine = "cbm", .op = "impact" }).shape);
    try testing.expectEqual(shape.Shape.cbm_affected, shape.postPlan(.{ .mode = "graph", .engine = "cbm", .op = "affected" }).shape);
    try testing.expectEqual(shape.Shape.cbm_node, shape.postPlan(.{ .mode = "graph", .engine = "cbm", .op = "node" }).shape);
    // graph codegraph: respaldo a cbm solo si la PRIMERA línea dice "not found".
    const nf = shape.postPlan(.{ .mode = "graph", .engine = "codegraph", .op = "callers", .text = "\u{2139} Symbol \"zz\" not found\n" });
    try testing.expect(nf.cbm_fallback and nf.contrast and nf.budget_graph and nf.freshness == .graph);
    try testing.expect(!shape.postPlan(.{ .mode = "graph", .engine = "codegraph", .op = "node", .text = "Callers:\n  a — Symbol \"x\" not found\n" }).cbm_fallback);
    // contraste solo en callers/impact; ruta fuera del proyecto con path.
    try testing.expect(!shape.postPlan(.{ .mode = "graph", .engine = "codegraph", .op = "callees" }).contrast);
    try testing.expect(shape.postPlan(.{ .mode = "graph", .engine = "cbm", .op = "callers", .has_path = true }).outside_check);
    try testing.expect(!shape.postPlan(.{ .mode = "exact", .engine = "rg", .has_path = true }).outside_check);
    // Sin grafo: sin nota de frescura. Lock de verdad: reintento.
    try testing.expectEqual(shape.Freshness.none, shape.postPlan(.{ .mode = "graph", .engine = "none" }).freshness);
    try testing.expect(shape.postPlan(.{ .mode = "graph", .engine = "codegraph", .rc = 1, .text = "Error: database is locked by another process" }).lock_retry);
    try testing.expect(!shape.postPlan(.{ .mode = "graph", .engine = "codegraph", .rc = 0, .text = "Error: database is locked by another process" }).lock_retry);
    // Esperas del lock: ~20 s en total.
    var total: u32 = 0;
    for (shape.lock_retry_delays_s) |d| total += d;
    try testing.expectEqual(@as(u32, 20), total);
}

test "registro de uso: tipos de nota y la línea JSON" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const final = "src/a.ts:1:x\n[Grepy: showing 120 of 2000 matches in 40 files]\n[Grepy: the code graph has not indexed recent changes yet; results for them may be outdated (src/a.ts).]";
    const kinds = try shape.noteKinds(a, final);
    try testing.expectEqual(@as(usize, 2), kinds.len);
    try testing.expectEqualStrings("cut", kinds[0]);
    try testing.expectEqualStrings("stale", kinds[1]);
    try testing.expectEqual(@as(usize, 0), (try shape.noteKinds(a, "src/a.ts:1:x")).len);
    const line = try shape.usageLine(a, .{ .ts = 1.5, .session = "abcd1234", .mode = "exact", .engine = "rg", .chars_raw = 10, .chars_out = 12, .kinds = kinds });
    try testing.expect(std.mem.endsWith(u8, line, "}\n"));
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
    try testing.expectEqualStrings("exact", v.object.get("mode").?.string);
    try testing.expectEqual(@as(usize, 2), v.object.get("kinds").?.array.items.len);
}

test "registro de uso: appendFile agrega, crea la carpeta y rota al pasar el tope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/sub/usage.jsonl", .{tmp.sub_path[0..]});
    try miniswe.fsutil.appendFile(a, path, "uno\n", 10);
    try miniswe.fsutil.appendFile(a, path, "dos\n", 10);
    try testing.expectEqualStrings("uno\ndos\n", try miniswe.fsutil.readFileAlloc(a, path));
    // 8 bytes no pasan el tope de 10; con 12 sí: rota a .1.
    try miniswe.fsutil.appendFile(a, path, "tres\n", 10);
    try miniswe.fsutil.appendFile(a, path, "cuatro\n", 10);
    try testing.expectEqualStrings("cuatro\n", try miniswe.fsutil.readFileAlloc(a, path));
    try testing.expectEqualStrings("uno\ndos\ntres\n", try miniswe.fsutil.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}.1", .{path})));
}

test "versus Rust en un segundo repo: lo que codegraph contesta solo con Rust va a cbm" {
    const rust = "\nCallers of \"load\" \u{2014} 1 distinct definition:\n\nfunction load (rust) \u{2014} src/lib.rs:4 (2):\n  src/main.rs:9\n";
    const mixed = "\nCallers of \"load\" \u{2014} 2 distinct definitions (narrow with --file):\n\nfunction load (rust) \u{2014} src/lib.rs:4 (1):\n  src/main.rs:9\nfunction load (typescript) \u{2014} web/load.ts:1 (0):\n";
    const ts = "\nCallers of \"useCart\" \u{2014} 1 distinct definition:\n\nfunction useCart (typescript) \u{2014} composables/cart.ts:4 (0):\n  (no callers)\n";
    try testing.expect(shape.codegraphRustOnly(rust));
    try testing.expect(!shape.codegraphRustOnly(mixed));
    try testing.expect(!shape.codegraphRustOnly(ts));
    try testing.expect(!shape.codegraphRustOnly("Symbol \"x\" not found"));
    try testing.expect(shape.postPlan(.{ .mode = "graph", .engine = "codegraph", .op = "callers", .text = rust }).rust_via_cbm);
    try testing.expect(shape.postPlan(.{ .mode = "graph", .engine = "codegraph", .op = "impact", .text = rust }).rust_via_cbm);
    // node no (cbm devuelve su propio formato), ni lo mixto.
    try testing.expect(!shape.postPlan(.{ .mode = "graph", .engine = "codegraph", .op = "node", .text = rust }).rust_via_cbm);
    try testing.expect(!shape.postPlan(.{ .mode = "graph", .engine = "codegraph", .op = "callers", .text = mixed }).rust_via_cbm);
}

test "reparaciones Grepy: exact files+limit sin --null; cbm file::sym, impact 2 saltos, node ::→., pickByQualifier y numberSnippet" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1) exact con files=true + limit (con shaped=true) omite `--null` para que
    //    `| head -n` corte realmente, mientras `count=true` mantiene `-H --null`.
    const files_lim = try grepy.buildCommandWith(a, .{ .query = "grepy", .mode = .exact, .files = true, .limit = 2 }, .{ .shaped = true });
    try testing.expect(has(files_lim, " | head -n 2"));
    try testing.expect(has(files_lim, " -l"));
    try testing.expect(!has(files_lim, "--null"));
    const count_lim = try grepy.buildCommandWith(a, .{ .query = "grepy", .mode = .exact, .count = true, .limit = 2 }, .{ .shaped = true });
    try testing.expect(has(count_lim, "-H --null"));
    try testing.expect(has(count_lim, " | head -n 2"));

    // 2) cbm splitSymbol no confunde extensión `.rs` de `archivo.rs::sym` con qualifier.
    const f_sym = cbm.splitSymbol("src/api/handlers/comfyui.rs::new");
    try testing.expectEqualStrings("new", f_sym.name);
    try testing.expect(f_sym.qualifier == null);
    try testing.expectEqualStrings("src/api/handlers/comfyui.rs", f_sym.file.?);
    const bare_f_sym = cbm.splitSymbol("comfyui.rs::new");
    try testing.expectEqualStrings("new", bare_f_sym.name);
    try testing.expect(bare_f_sym.qualifier == null);
    try testing.expectEqualStrings("comfyui.rs", bare_f_sym.file.?);

    // 3) cbm impact usa CALLS|CALL_REFERENCE*1..2, node convierte Type::method → Type.method
    //    y archivo.rs::sym → sym, y buildFileSymbols filtra ruido con --max-rows 500.
    const opts: grepy.BuildOptions = .{ .root = "/repo", .cbm_ready = true, .graph_primary = .cbm, .codegraph_ready = false, .cbm = .{ .bin = "/t/cbm", .cache_dir = "/c/cbm", .project = "grepy-abc" } };
    const imp = try grepy.buildCommandWith(a, .{ .query = "src/api/handlers/comfyui.rs::new", .mode = .graph, .graph_op = .impact }, opts);
    try testing.expect(has(imp, "CALLS|CALL_REFERENCE*1..2"));
    try testing.expect(has(imp, "f.name = '\\''new'\\''"));
    try testing.expect(has(imp, "f.file_path = '\\''src/api/handlers/comfyui.rs'\\''"));
    try testing.expect(!has(imp, "CONTAINS '\\''.rs.'\\''"));

    const node_colon = try grepy.buildCommandWith(a, .{ .query = "ComfyUIBridge::new", .mode = .graph, .graph_op = .node }, opts);
    try testing.expect(has(node_colon, "--qualified-name 'ComfyUIBridge.new'"));
    const node_file = try grepy.buildCommandWith(a, .{ .query = "src/api/handlers/comfyui.rs::new", .mode = .graph, .graph_op = .node }, opts);
    try testing.expect(has(node_file, "--qualified-name 'new'"));

    var fmap_cmd: std.ArrayList(u8) = .empty;
    try cbm.buildFileSymbols(a, &fmap_cmd, "src/lib.rs", opts);
    try testing.expect(has(fmap_cmd.items, "NOT f.label IN ['\\''File'\\'',"));
    try testing.expect(has(fmap_cmd.items, "--max-rows 500"));

    // 4) numberSnippet numera `source: |` (y no toca `outline`); pickByQualifier desambigua.
    const raw_snip = "file_path: src/a.rs\nstart_line: 40\nsource_mode: full\nsource: |\n  fn a() {\n  \n  }\nmatch_method: suffix\n";
    const num_snip = try cbm.numberSnippet(a, raw_snip);
    try testing.expect(has(num_snip, "source: |\n  40\tfn a() {\n  41\t\n  42\t}\nmatch_method: suffix"));
    const out_snip = "file_path: src/a.rs\nstart_line: 1\nsource_mode: outline\nsource: |\n  fn a()\n";
    try testing.expectEqualStrings(out_snip, try cbm.numberSnippet(a, out_snip));

    const amb_q: cbm.Ambiguity = .{
        .names = &.{ "proj.src.a.ComfyUIBridge.new", "proj.src.b.Other.new" },
        .files = &.{ "src/a.rs", "src/b.rs" },
    };
    try testing.expectEqualStrings("proj.src.a.ComfyUIBridge.new", (try cbm.pickByQualifier(a, amb_q, "ComfyUIBridge")).?);
    const amb_dup: cbm.Ambiguity = .{
        .names = &.{ "proj.src.a.Bridge.new", "proj.src.b.Bridge.new" },
        .files = &.{ "src/a.rs", "src/b.rs" },
    };
    try testing.expect((try cbm.pickByQualifier(a, amb_dup, "Bridge")) == null);
}
