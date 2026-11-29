//! CONTRATO unit:grepy-lifecycle — el estado real de los índices y qué se
//! construye o refresca (PLAN_GREPY_INDEXACION fase 6, preguntas 1 y 2).
//!
//! Casos REALES (2026-10-31, solo lectura):
//! - un clon del monorepo TS/Vue A, al día;
//! - un clon del monorepo TS/Vue B, con 4 384 archivos pendientes
//!   que Thrifty daba por "ok";
//! - un init del monorepo matado a los 30 s (205k nodos, 967k referencias
//!   sin resolver), que Thrifty aceptaba como listo.
const std = @import("std");
const miniswe = @import("miniswe");
const state = miniswe.grepy_state;
const indexer = miniswe.grepy_indexer;
const runtime = miniswe.grepy_runtime;
const grepy = miniswe.grepy;
const testing = std.testing;

const fresh_json =
    \\{"initialized":true,"fileCount":14786,"nodeCount":257617,"edgeCount":715289,"pendingChanges":{"added":0,"modified":0,"removed":0},"lastIndexed":"2026-10-30T05:22:52.100Z","index":{"builtWithVersion":"1.6.2","builtWithExtractionVersion":27,"currentExtractionVersion":27,"reindexRecommended":false,"state":"complete","pendingRefs":0}}
;
const stale_json =
    \\{"initialized":true,"fileCount":12612,"nodeCount":205290,"edgeCount":543050,"pendingChanges":{"added":2222,"modified":2124,"removed":38},"lastIndexed":"2026-10-16T20:31:47.903Z","index":{"builtWithVersion":"1.6.2","state":"complete","pendingRefs":0,"reindexRecommended":false}}
;
const killed_init_json =
    \\{"initialized":true,"fileCount":12606,"nodeCount":205227,"pendingChanges":{"added":0,"modified":0,"removed":0},"index":{"state":"indexing","pendingRefs":967186}}
;
const killed_sync_json =
    \\{"initialized":true,"fileCount":1500,"nodeCount":19000,"pendingChanges":{"added":0,"modified":0,"removed":0},"index":{"state":"complete","pendingRefs":4662}}
;

test "codegraph status --json: fresco, viejo, init matado y sync matado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(state.Health.ready, state.codegraphHealth(a, fresh_json, false));
    try testing.expectEqual(state.Health.stale, state.codegraphHealth(a, stale_json, false));
    try testing.expectEqual(@as(u64, 4384), state.codegraphPending(a, stale_json));
    // Antes los dos de abajo pasaban como listos.
    try testing.expectEqual(state.Health.partial, state.codegraphHealth(a, killed_init_json, false));
    try testing.expectEqual(state.Health.partial, state.codegraphHealth(a, killed_sync_json, false));
    try testing.expectEqual(state.Health.missing, state.codegraphHealth(a, "{\"initialized\":false}", false));
    // Indexado sin símbolos (Thrifty: 8 YAML, 0 nodos).
    try testing.expectEqual(state.Health.no_symbols, state.codegraphHealth(a, "{\"initialized\":true,\"fileCount\":8,\"nodeCount\":0,\"index\":{\"state\":\"complete\",\"pendingRefs\":0}}", false));
    // Otro escritor manda sobre todo.
    try testing.expectEqual(state.Health.busy, state.codegraphHealth(a, stale_json, true));
}

test "codegraph: sin JSON vale el texto de siempre; corrupto y vacío se distinguen" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(state.Health.ready, state.codegraphHealth(a, "Files: 3\nNodes: 7\n", false));
    try testing.expectEqual(state.Health.missing, state.codegraphHealth(a, "ℹ Project: /tmp/x\n⚠ Not initialized\n", false));
    try testing.expectEqual(state.Health.no_symbols, state.codegraphHealth(a, "Files: 8\nNodes: 0\n", false));
    // Base corrupta: ya no es "unsupported language" ni bloquea el arranque.
    try testing.expectEqual(state.Health.corrupt, state.codegraphHealth(a, "Error: file is not a database\nnot a SQLite database", false));
    try testing.expectEqual(state.Health.unreadable, state.codegraphHealth(a, "", false));
}

test "planificador: primera vez, viejo, parcial, corrupto, sin símbolos y al día" {
    const first = indexer.planSteps(.{ .semble = .missing, .cbm = .unused, .codegraph = .missing });
    try testing.expectEqualSlices(indexer.Step, &.{ .semble_build, .codegraph_init }, first.items());
    const stale = indexer.planSteps(.{ .semble = .ready, .codegraph = .stale });
    try testing.expectEqualSlices(indexer.Step, &.{.codegraph_sync}, stale.items());
    // Un índice parcial se repara con sync (init -y no hace nada sobre él).
    const partial = indexer.planSteps(.{ .codegraph = .partial });
    try testing.expectEqualSlices(indexer.Step, &.{.codegraph_sync}, partial.items());
    const corrupt = indexer.planSteps(.{ .codegraph = .corrupt });
    try testing.expectEqualSlices(indexer.Step, &.{.codegraph_rebuild}, corrupt.items());
    // Zig: cbm y nada de codegraph.
    const zig = indexer.planSteps(.{ .semble = .missing, .cbm = .missing, .codegraph = null });
    try testing.expectEqualSlices(indexer.Step, &.{ .semble_build, .cbm_index }, zig.items());
    // Al día, o con otro escritor: nada.
    try testing.expectEqual(@as(usize, 0), indexer.planSteps(.{ .semble = .ready, .cbm = .ready, .codegraph = .ready }).len);
    try testing.expectEqual(@as(usize, 0), indexer.planSteps(.{ .codegraph = .busy }).len);
    try testing.expectEqual(@as(usize, 0), indexer.planSteps(.{ .codegraph = .no_symbols }).len);
}

test "huella: cambia con HEAD, con porcelain y con el mtime de un archivo ya sucio" {
    const base = state.fingerprint("abc", " M src/a.ts\n", &.{.{ .size = 10, .mtime_ns = 1 }});
    try testing.expect(base != state.fingerprint("abd", " M src/a.ts\n", &.{.{ .size = 10, .mtime_ns = 1 }}));
    try testing.expect(base != state.fingerprint("abc", " M src/a.ts\n?? b.ts\n", &.{ .{ .size = 10, .mtime_ns = 1 }, .{} }));
    // El mismo archivo sucio editado otra vez: porcelain idéntico, mtime no.
    try testing.expect(base != state.fingerprint("abc", " M src/a.ts\n", &.{.{ .size = 10, .mtime_ns = 2 }}));
    try testing.expectEqual(base, state.fingerprint("abc", " M src/a.ts\n", &.{.{ .size = 10, .mtime_ns = 1 }}));
}

test "porcelain: rutas, renombres y comillas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths = try state.porcelainPaths(a, " M src/a.ts\nR  old.ts -> new.ts\n?? \"con espacio.ts\"\n");
    try testing.expectEqual(@as(usize, 3), paths.len);
    try testing.expectEqualStrings("src/a.ts", paths[0]);
    try testing.expectEqualStrings("new.ts", paths[1]);
    try testing.expectEqualStrings("con espacio.ts", paths[2]);
}

test "estampa: ida y vuelta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try state.formatStamp(a, .{ .fp = 0xdeadbeef, .head = "8ad3fe7", .at = 1761900000 });
    const back = state.parseStamp(a, text).?;
    try testing.expectEqual(@as(u64, 0xdeadbeef), back.fp);
    try testing.expectEqualStrings("8ad3fe7", back.head);
    try testing.expect(state.parseStamp(a, "basura") == null);
}

test "semble: la carpeta del índice es sha256 de la ruta real (la clave de semble 0.7.1)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // printf '%s' /repo | shasum -a 256
    const dir = try state.sembleIndexDir(a, "/c/semble", "/repo");
    try testing.expectEqualStrings("/c/semble/816fc349d3faebf805d1bed70fce7e14754cad5251c77dda31c414ee961a0bdd/index", dir);
}

test "lenguajes: qué motor de grafo hace falta" {
    const mono = state.countLangs("apps/a.ts\napps/b.vue\nREADME.md\nlib/c.js\n");
    try testing.expectEqual(@as(u64, 3), mono.codegraph);
    try testing.expectEqual(@as(u64, 0), mono.cbm);
    try testing.expectEqual(grepy.GraphEngine.codegraph, state.primaryGraph(mono, true, true));
    const zig = state.countLangs("src/a.zig\nsrc/b.zig\nbuild.zig\nmini.yaml\n");
    try testing.expectEqual(grepy.GraphEngine.cbm, state.primaryGraph(zig, false, true));
    // Sin cbm disponible, un repo Zig no tiene grafo: codegraph por omisión
    // (que dirá "no symbols").
    try testing.expectEqual(grepy.GraphEngine.codegraph, state.primaryGraph(zig, false, false));
    // Tauri: más TS que Rust → codegraph primario; las rutas .rs van a cbm.
    const tauri = state.countLangs("src/a.ts\nsrc/b.ts\nsrc/c.tsx\nsrc-tauri/src/main.rs\n");
    try testing.expectEqual(grepy.GraphEngine.codegraph, state.primaryGraph(tauri, true, true));
    // Extensión dominante (1.4): ≥ 60 % de los archivos; si no, "".
    try testing.expectEqualStrings(".zig", zig.dominant_ext);
    try testing.expectEqualStrings("", tauri.dominant_ext);
    try testing.expectEqualStrings("", mono.dominant_ext);
    try testing.expectEqualStrings("", state.countLangs("").dominant_ext);
}

test "aviso del primer build: dice el tamaño, no 'a few seconds'" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try state.firstBuildNotice(a, 16380, true, .codegraph);
    try testing.expect(std.mem.indexOf(u8, big, "16380 files") != null);
    try testing.expect(std.mem.indexOf(u8, big, "graph ~4-6 min") != null);
    try testing.expect(std.mem.indexOf(u8, big, "exact and filename work right away") != null);
    try testing.expect(std.mem.indexOf(u8, big, "a few seconds") == null);
}

test "runtime: buildOptions refleja lo listo AHORA y el respaldo de concept" {
    var rt = try runtime.Runtime.init(testing.allocator, "/repo", "apps/web");
    defer rt.deinit();
    rt.concept_semble = true;
    // semble aún construye y no hay zg: concept va al respaldo de texto.
    try testing.expect(rt.buildOptions().concept_unavailable);
    try testing.expectEqual(grepy.ConceptEngine.zg, rt.buildOptions().concept);
    rt.setReady(.semble, true);
    const o = rt.buildOptions();
    try testing.expectEqual(grepy.ConceptEngine.semble, o.concept);
    try testing.expect(!o.concept_unavailable);
    try testing.expect(o.shaped);
    try testing.expectEqualStrings("apps/web", o.cwd_rel);
    // El grafo construyéndose por primera vez se dice tal cual.
    rt.setRefreshing(.codegraph, true);
    try testing.expect(rt.buildOptions().graph_building);
    rt.setReady(.codegraph, true);
    try testing.expect(!rt.buildOptions().graph_building);
}

test "runtime: lo sucio se nombra, se cuenta y se limpia por generación" {
    var rt = try runtime.Runtime.init(testing.allocator, "/repo", "");
    defer rt.deinit();
    try testing.expect(!rt.isDirty());
    rt.markDirty(&.{ "src/a.ts", "src/b.ts", "src/a.ts" });
    const gen = rt.dirty_gen.load(.acquire);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const view = try rt.dirtySnapshot(arena.allocator(), 5);
    try testing.expectEqual(@as(usize, 2), view.named.len);
    // Una escritura nueva durante el refresco no se pierde.
    rt.markDirtyUnnamed(3);
    rt.clearDirtyUpTo(gen);
    try testing.expect(rt.isDirty());
    rt.clearDirtyUpTo(rt.dirty_gen.load(.acquire));
    try testing.expect(!rt.isDirty());
}

test "comandos del indexador: nice, sin red de más y rutas citadas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const setup: indexer.Setup = .{
        .root = "/repo dir",
        .semble = .{ .bin = "/t/bin/semble", .cache_dir = "/c/semble", .hf_home = "/c/hf" },
        .cbm = .{ .bin = "/t/cbm", .cache_dir = "/c/cbm", .project = "grepy-abc" },
    };
    const warm = try indexer.sembleWarmCommand(a, setup, false);
    try testing.expect(std.mem.indexOf(u8, try indexer.sembleWarmCommand(a, setup, true), "HF_HUB_OFFLINE=1") != null);
    try testing.expect(std.mem.startsWith(u8, warm, "nice -n 10 env SEMBLE_CACHE_LOCATION='/c/semble' HF_HOME='/c/hf' HF_HUB_DISABLE_TELEMETRY=1"));
    try testing.expect(std.mem.indexOf(u8, warm, "-- 'warm up' '/repo dir'") != null);
    const idx = try indexer.cbmIndexCommand(a, setup);
    try testing.expect(std.mem.indexOf(u8, idx, "index_repository --repo-path '/repo dir' --name 'grepy-abc'") != null);
    try testing.expect(std.mem.indexOf(u8, idx, "DO_NOT_TRACK=1") != null);
    const cfg = try indexer.cbmConfigCommand(a, setup);
    try testing.expect(std.mem.indexOf(u8, cfg, "config set ui_port 29751") != null);
    try testing.expect(std.mem.indexOf(u8, cfg, "config set watcher_enabled false") != null);
}

test "instaladores: semble en la carpeta de Thrifty; cbm del release fijado con sha256" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try miniswe.grepy_setup.Paths.init(a, "/home/u");
    try testing.expectEqualStrings("/home/u/.thrifty/tools/bin/semble", p.semble_bin);
    const si = try miniswe.grepy_setup.sembleInstallCommand(a, p);
    try testing.expect(std.mem.indexOf(u8, si, "UV_TOOL_DIR='/home/u/.thrifty/tools/uv' UV_TOOL_BIN_DIR='/home/u/.thrifty/tools/bin' uv tool install") != null);
    try testing.expect(std.mem.indexOf(u8, si, "'semble==0.7.3'") != null);
    try testing.expectEqualStrings("minishlab/blink-code-16M-int8", miniswe.grepy_setup.semble_default_model);
    if (try miniswe.grepy_setup.cbmInstallCommand(a, p)) |ci| {
        try testing.expect(std.mem.indexOf(u8, ci, "releases/download/v0.12.1/") != null);
        try testing.expect(std.mem.indexOf(u8, ci, "256") != null);
        try testing.expect(std.mem.indexOf(u8, ci, "set -e;") != null);
    }
}

test "git: las exclusiones locales se agregan una sola vez" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try miniswe.fsutil.makeDirPath(a, try std.fmt.allocPrint(a, "{s}/.git/info", .{root}));
    try miniswe.fsutil.writeFile(a, try std.fmt.allocPrint(a, "{s}/.git/info/exclude", .{root}), "# propio\n*.log\n");
    const path = try std.fmt.allocPrint(a, "{s}/.git/info/exclude", .{root});
    miniswe.grepy_setup.ensureExcludesAt(a, path);
    miniswe.grepy_setup.ensureExcludesAt(a, path);
    const text = try miniswe.fsutil.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/.git/info/exclude", .{root}));
    try testing.expect(std.mem.startsWith(u8, text, "# propio\n*.log\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, ".codegraph/\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, ".zvec-grep/\n"));
}

test "auditoría C: un 'malformed' en una ruta del JSON no es corrupción; reindexRecommended no es viejo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"initialized":true,"projectPath":"/home/u/src/malformed-json","fileCount":10,"nodeCount":40,"pendingChanges":{"added":0,"modified":0,"removed":0},"index":{"state":"complete","pendingRefs":0,"reindexRecommended":true}}
    ;
    try testing.expectEqual(state.Health.ready, state.codegraphHealth(a, json, false));
    try testing.expectEqual(state.Health.corrupt, state.codegraphHealth(a, "Error: database disk image is malformed", false));
}

test "auditoría C: porcelain -z (renombres y nombres no ASCII, sin comillas)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const z = " M sub/configuración.ts\x00R  nuevo.ts\x00viejo.ts\x00?? b.ts\x00";
    const paths = try state.porcelainPathsZ(a, z);
    try testing.expectEqual(@as(usize, 3), paths.len);
    try testing.expectEqualStrings("sub/configuración.ts", paths[0]);
    try testing.expectEqualStrings("nuevo.ts", paths[1]);
    try testing.expectEqualStrings("b.ts", paths[2]);
}

test "auditoría C: un codegraph.lock con pid muerto no es otro escritor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try miniswe.fsutil.makeDirPath(a, try std.fmt.allocPrint(a, "{s}/.codegraph", .{root}));
    const lock = try std.fmt.allocPrint(a, "{s}/.codegraph/codegraph.lock", .{root});
    try testing.expect(!indexer.codegraphLockAlive(a, root));
    try miniswe.fsutil.writeFile(a, lock, "999999\n");
    try testing.expect(!indexer.codegraphLockAlive(a, root));
    try miniswe.fsutil.writeFile(a, lock, try std.fmt.allocPrint(a, "{d}\n", .{std.c.getpid()}));
    try testing.expect(indexer.codegraphLockAlive(a, root));
}

test "auditoría C: marcar sucio sin nombres cuenta, y la generación protege lo nuevo" {
    var rt = try runtime.Runtime.init(testing.allocator, "/repo", "");
    defer rt.deinit();
    rt.markDirtyUnnamed(0);
    try testing.expect(rt.isDirty());
    rt.clearDirtyUpTo(rt.dirty_gen.load(.acquire));
    try testing.expect(!rt.isDirty());
    // Comando en curso: el indexador lo ve.
    rt.beginForeground();
    try testing.expect(rt.foregroundBusy());
    rt.endForeground();
    try testing.expect(!rt.foregroundBusy());
}

test "auditoría C: la instalación de cbm es atómica (carpeta temporal y rename)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try miniswe.grepy_setup.Paths.init(a, "/home/u");
    if (try miniswe.grepy_setup.cbmInstallCommand(a, p)) |ci| {
        try testing.expect(std.mem.indexOf(u8, ci, "mktemp -d") != null);
        try testing.expect(std.mem.indexOf(u8, ci, "mv \"$t\" '/home/u/.thrifty/tools/cbm-0.12.1'") != null);
        try testing.expect(std.mem.indexOf(u8, ci, "trap") != null);
    }
}

test "auditoría C: exclusiones en un repo git real (también worktree)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/repo", .{tmp.sub_path[0..]});
    try miniswe.fsutil.makeDirPath(a, root);
    const host_path = if (std.c.getenv("PATH")) |pp| std.mem.span(pp) else return error.SkipZigTest;
    var env = try @import("test_helpers").makeEnv(a, &.{ .{ "PATH", host_path }, .{ "HOME", "/tmp" } });
    defer env.deinit();
    const init = try @import("test_helpers").runChild(a, &.{ "git", "init", "-q", root }, &env);
    if (init.code != 0) return error.SkipZigTest;
    const abs_root = try std.fs.path.resolve(a, &.{ try std.process.currentPathAlloc(std.Io.Threaded.global_single_threaded.io(), a), root });
    miniswe.grepy_setup.ensureGitExcludes(a, abs_root);
    const text = try miniswe.fsutil.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/.git/info/exclude", .{abs_root}));
    try testing.expect(std.mem.indexOf(u8, text, ".codegraph/\n") != null);
}

test "corrida en vivo final: el conteo de archivos viejos al arrancar no suma el +1 de cbm encima del de codegraph" {
    const setup = miniswe.grepy_setup;
    // oxi tras un pull de 30 commits: codegraph 207 pendientes y cbm viejo.
    // El aviso de arranque decía 207 y la nota al modelo 208.
    try testing.expectEqual(@as(usize, 207), setup.startupStaleCount(.stale, 207, .stale, .unused));
    try testing.expectEqual(@as(usize, 207), setup.startupStaleCount(.stale, 207, .stale, .stale));
    // Solo cbm o zg viejos: un pendiente sin nombre (antes también).
    try testing.expectEqual(@as(usize, 1), setup.startupStaleCount(null, 0, .stale, .unused));
    try testing.expectEqual(@as(usize, 1), setup.startupStaleCount(.ready, 0, .ready, .stale));
    // Parcial cuenta 1; nada viejo, 0.
    try testing.expectEqual(@as(usize, 1), setup.startupStaleCount(.partial, 0, .ready, .ready));
    try testing.expectEqual(@as(usize, 0), setup.startupStaleCount(.ready, 0, .ready, .ready));
    try testing.expectEqual(@as(usize, 0), setup.startupStaleCount(null, 0, .unused, .missing));
}

// ---------------------------------------------------------------------------
// Pendiente de la auditoría C (2026-11-01): la tabla de limpieza de procrun
// tenía 16 lugares. Un grupo paralelo de 8, el indexador, el primer build y
// un segundo grupo dejaban comandos sin limpieza ante una señal.
// ---------------------------------------------------------------------------

const procrun = miniswe.procrun;
const parallel_execution = miniswe.tui.parallel_execution;

fn sleeperSession() void {
    const envp = [_]?[*:0]const u8{ "PATH=/usr/bin:/bin", null };
    _ = procrun.runSession(std.heap.c_allocator, &.{ "/bin/sh", "-c", "sleep 0.8" }, "", &envp, 30, true) catch {};
}

test "pendientes 2026-11-01: dos grupos llenos más el indexador siguen anotados para la limpieza" {
    const n = parallel_execution.max_in_flight * 2 + 4;
    try testing.expect(n > 16);
    const before = procrun.unregisteredSessionCount();
    var threads: [n]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, sleeperSession, .{});
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(400), .awake) catch {};
    const live = procrun.liveGroupCount();
    for (threads) |th| th.join();
    try testing.expectEqual(@as(usize, n), live);
    try testing.expectEqual(before, procrun.unregisteredSessionCount());
}

// ---------------------------------------------------------------------------
// e2e con cbm real (2026-11-01): un repo Zig chico con índice de zg y sin
// cbm (el caso de actualizar Thrifty) construía cbm en segundo plano y sin
// aviso, y la primera pregunta de graph recibía "still being built".
// ---------------------------------------------------------------------------

const setup_mod = miniswe.grepy_setup;

test "e2e con cbm real: lo que falta se construye antes de abrir; lo viejo, en segundo plano" {
    // zg de una versión anterior (sin estampa: viejo) y cbm nuevo.
    const upgrade = indexer.splitPlan(.{ .zg = .stale, .cbm = .missing });
    try testing.expectEqualSlices(indexer.Step, &.{.cbm_index}, upgrade.missing.items());
    try testing.expectEqualSlices(indexer.Step, &.{.zg_index}, upgrade.rest.items());
    // Primera vez: todo falta, como el build bloqueante de siempre.
    const first = indexer.splitPlan(.{ .semble = .missing, .codegraph = .missing });
    try testing.expectEqual(@as(usize, 2), first.missing.len);
    try testing.expectEqual(@as(usize, 0), first.rest.len);
    // codegraph viejo, parcial o corrupto: nunca bloquea.
    for ([_]miniswe.grepy_state.Health{ .stale, .partial, .corrupt }) |h| {
        const sp = indexer.splitPlan(.{ .semble = .ready, .codegraph = h });
        try testing.expectEqual(@as(usize, 0), sp.missing.len);
        try testing.expectEqual(@as(usize, 1), sp.rest.len);
    }
    // semble nuevo sobre un codegraph viejo: semble ahora, el sync después.
    const mixed = indexer.splitPlan(.{ .semble = .missing, .codegraph = .stale });
    try testing.expectEqualSlices(indexer.Step, &.{.semble_build}, mixed.missing.items());
    try testing.expectEqualSlices(indexer.Step, &.{.codegraph_sync}, mixed.rest.items());
    // El aviso de un repo grande nombra el índice nuevo.
    try testing.expectEqualStrings("code graph for Zig/Rust", setup_mod.newEngineNotice(upgrade.missing).?);
    try testing.expectEqualStrings("concept index", setup_mod.newEngineNotice(mixed.missing).?);
    try testing.expect(setup_mod.newEngineNotice(indexer.splitPlan(.{ .codegraph = .missing }).missing) == null);
}

// ---------------------------------------------------------------------------
// Huella por turno (pendiente de §9.6): un cambio de fuera de la sesión se
// ve al empezar el turno, no a los 30 s del poll.
// ---------------------------------------------------------------------------

test "huella por turno: un archivo nuevo de otra terminal marca sucio al empezar el turno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const helpers = @import("test_helpers");
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/a.ts", .{root}), "export const x = 1;\n");
    const init_res = try helpers.runChild(a, &.{ "git", "init", "-q", root }, null);
    try testing.expectEqual(@as(u8, 0), init_res.code);
    const envp = try indexer.childEnv(a);
    const fp0 = try indexer.workingTreeFingerprint(a, root, envp);
    var rt = try runtime.Runtime.init(testing.allocator, root, "");
    defer rt.deinit();
    const ix = try indexer.Indexer.init(a, &rt, .{ .root = root }, .{}, fp0);
    // Nada cambió: no se marca nada.
    try testing.expect(!ix.checkTurnFingerprint());
    try testing.expect(!rt.isDirty());
    // Otra terminal crea un archivo.
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/b.ts", .{root}), "export const y = 2;\n");
    try testing.expect(ix.checkTurnFingerprint());
    try testing.expect(rt.isDirty());

    // Y el hilo lo hace solo al recibir el turno (sin el poll de 30 s).
    var rt2 = try runtime.Runtime.init(testing.allocator, root, "");
    defer rt2.deinit();
    const ix2 = try indexer.Indexer.init(a, &rt2, .{ .root = root }, .{}, fp0);
    try ix2.start();
    defer ix2.stop();
    const gen0 = rt2.dirty_gen.load(.acquire);
    ix2.turn();
    var waited: usize = 0;
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    while (rt2.dirty_gen.load(.acquire) == gen0 and waited < 5000) : (waited += 50) {
        std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    try testing.expect(rt2.dirty_gen.load(.acquire) != gen0);
    try testing.expect(waited < 5000);
}

// ---------------------------------------------------------------------------
// Pendiente #4: rebuild en sombra de codegraph.
// ---------------------------------------------------------------------------

test "rebuild en sombra: muchos pendientes y memoria de sobra; si no, el sync de siempre" {
    const gb: u64 = 1024 * 1024 * 1024;
    try testing.expectEqualSlices(indexer.Step, &.{.codegraph_shadow}, indexer.planSteps(.{ .codegraph = .stale, .codegraph_pending = 4384, .free_mem = 8 * gb }).items());
    // Pocos pendientes, poca memoria, memoria desconocida o un daemon vivo: sync.
    for ([_]indexer.PlanInput{
        .{ .codegraph = .stale, .codegraph_pending = 207, .free_mem = 8 * gb },
        .{ .codegraph = .stale, .codegraph_pending = 4384, .free_mem = 4 * gb },
        .{ .codegraph = .stale, .codegraph_pending = 4384, .free_mem = null },
        .{ .codegraph = .stale, .codegraph_pending = 4384, .free_mem = 8 * gb, .codegraph_daemon = true },
        .{ .codegraph = .partial, .codegraph_pending = 4384, .free_mem = 8 * gb },
    }) |in| try testing.expectEqualSlices(indexer.Step, &.{.codegraph_sync}, indexer.planSteps(in).items());
    // La sombra nunca bloquea la TUI.
    const sp = indexer.splitPlan(.{ .codegraph = .stale, .codegraph_pending = 4384, .free_mem = 8 * gb });
    try testing.expectEqual(@as(usize, 0), sp.missing.len);
    try testing.expectEqual(@as(usize, 1), sp.rest.len);
}

test "rebuild en sombra: memoria libre de vm_stat (macOS) y de /proc/meminfo (Linux)" {
    const vm =
        \\Mach Virtual Memory Statistics: (page size of 16384 bytes)
        \\Pages free:                               19715.
        \\Pages active:                            293271.
        \\Pages inactive:                          290047.
        \\Pages speculative:                         3175.
        \\Pages throttled:                              0.
        \\Pages wired down:                        182674.
        \\Pages purgeable:                           6363.
    ;
    try testing.expectEqual(@as(u64, (19715 + 290047 + 3175 + 6363) * 16384), state.parseVmStatAvailable(vm).?);
    try testing.expectEqual(@as(u64, 12345678 * 1024), state.parseMemInfoAvailable("MemTotal:       32000000 kB\nMemFree:  100 kB\nMemAvailable:   12345678 kB\n").?);
    try testing.expect(state.parseVmStatAvailable("nada") == null);
    try testing.expect(state.parseMemInfoAvailable("MemTotal: 1 kB\n") == null);
    try testing.expectEqual(setup_mod.ShadowPolicy.off, setup_mod.shadowPolicy("0"));
    try testing.expectEqual(setup_mod.ShadowPolicy.on, setup_mod.shadowPolicy("on"));
    try testing.expectEqual(setup_mod.ShadowPolicy.auto, setup_mod.shadowPolicy(null));
    try testing.expectEqual(setup_mod.ShadowPolicy.auto, setup_mod.shadowPolicy("maybe"));
}

// ---------------------------------------------------------------------------
// PLAN_CONCEPT_SEMBLE (2026-11-06): 1.1 `.sembleignore`, 1.4 #19 y #44.
// ---------------------------------------------------------------------------

test "PLAN_CONCEPT 1.1: el .sembleignore lleva los worktrees, los índices y lo que git excluye localmente; uno del usuario no se pisa" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try setup_mod.sembleIgnoreContent(a, "# propio\n*.log\n.claude/worktrees/\n\n", "~/.DS_Store\n.idea/\n");
    try testing.expect(std.mem.startsWith(u8, text, setup_mod.semble_ignore_header));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, ".claude/worktrees/\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, ".codegraph/\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, ".zvec-grep/\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "*.log\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, ".idea/\n"));
    try testing.expect(std.mem.indexOf(u8, text, "# propio") == null);
    // El propio .sembleignore no se indexa y no sale en git status.
    try testing.expect(std.mem.indexOf(u8, text, "\n.sembleignore\n") != null);
    try testing.expect(setup_mod.sembleIgnoreOurs(null));
    try testing.expect(setup_mod.sembleIgnoreOurs(text));
    try testing.expect(!setup_mod.sembleIgnoreOurs("docs/\n"));
    // Y en las exclusiones locales de git.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const ex = try std.fmt.allocPrint(a, "{s}/.git/info/exclude", .{root});
    try miniswe.fsutil.makeDirPath(a, try std.fmt.allocPrint(a, "{s}/.git/info", .{root}));
    setup_mod.ensureExcludesAt(a, ex);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try miniswe.fsutil.readFileAlloc(a, ex), ".sembleignore\n"));
    // Los mismos patrones fijos que grepy_shape descarta de los resultados.
    for (miniswe.grepy_shape.noise_dirs) |d| {
        if (std.mem.eql(u8, d, "node_modules/") or std.mem.eql(u8, d, ".git/")) continue; // semble ya los salta
        const covered = for (setup_mod.semble_ignore_fixed) |p| {
            if (std.mem.startsWith(u8, p, d) or std.mem.startsWith(u8, d, std.mem.trimEnd(u8, p, "*/"))) break true;
        } else false;
        if (!covered) {
            std.debug.print("\n--- noise dir sin patrón en .sembleignore: {s}\n", .{d});
            return error.TestExpectedCovered;
        }
    }
}

test "PLAN_CONCEPT 1.1: en un repo git real el .sembleignore se escribe una vez y solo si cambia" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const helpers = @import("test_helpers");
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/repo", .{tmp.sub_path[0..]});
    try miniswe.fsutil.makeDirPath(a, root);
    const host_path = if (std.c.getenv("PATH")) |pp| std.mem.span(pp) else return error.SkipZigTest;
    var env = try helpers.makeEnv(a, &.{ .{ "PATH", host_path }, .{ "HOME", "/tmp" } });
    defer env.deinit();
    const init = try helpers.runChild(a, &.{ "git", "init", "-q", root }, &env);
    if (init.code != 0) return error.SkipZigTest;
    const abs_root = try std.fs.path.resolve(a, &.{ try std.process.currentPathAlloc(std.Io.Threaded.global_single_threaded.io(), a), root });
    try miniswe.fsutil.writeFile(a, try std.fmt.allocPrint(a, "{s}/.git/info/exclude", .{abs_root}), "/.claude/worktrees/\n*.tmp\n");
    setup_mod.ensureGitExcludes(a, abs_root);
    setup_mod.ensureSembleIgnore(a, abs_root);
    const path = try std.fmt.allocPrint(a, "{s}/.sembleignore", .{abs_root});
    const first = try miniswe.fsutil.readFileAlloc(a, path);
    try testing.expect(std.mem.indexOf(u8, first, "/.claude/worktrees/\n") != null);
    try testing.expect(std.mem.indexOf(u8, first, "*.tmp\n") != null);
    // Sin cambios no se reescribe (mismo inode y misma mtime en ns).
    const stat_cmd: []const []const u8 = if (@import("builtin").os.tag == .macos) &.{ "stat", "-f", "%i %Fm", path } else &.{ "stat", "-c", "%i %.9Y", path };
    const st1 = try helpers.runChild(a, stat_cmd, &env);
    setup_mod.ensureSembleIgnore(a, abs_root);
    const st2 = try helpers.runChild(a, stat_cmd, &env);
    try testing.expectEqualStrings(st1.stdout, st2.stdout);
    // Y git no lo ve como archivo nuevo.
    const status = try helpers.runChild(a, &.{ "git", "-C", abs_root, "status", "--porcelain" }, &env);
    try testing.expect(std.mem.indexOf(u8, status.stdout, ".sembleignore") == null);
    // Uno del usuario se respeta.
    try miniswe.fsutil.writeFile(a, path, "docs/\n");
    setup_mod.ensureSembleIgnore(a, abs_root);
    try testing.expectEqualStrings("docs/\n", try miniswe.fsutil.readFileAlloc(a, path));
}

test "PLAN_CONCEPT 1.4 (#44): sin red solo con el marcador de un warm completo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/c/hf/.thrifty-model-ok", try setup_mod.sembleModelOkPath(a, "/c/hf"));
}

test "PLAN_CONCEPT 1.4 (#19): con la huella igual y todos los motores listos no hay nada que refrescar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rt = try runtime.Runtime.init(testing.allocator, "/repo", "");
    defer rt.deinit();
    const ix = try indexer.Indexer.init(a, &rt, .{ .root = "/repo", .use_semble = true, .use_cbm = true, .use_codegraph = true }, .{}, 7);
    try testing.expect(!ix.allEnginesReady());
    rt.setReady(.semble, true);
    rt.setReady(.cbm, true);
    try testing.expect(!ix.allEnginesReady());
    rt.setReady(.codegraph, true);
    try testing.expect(ix.allEnginesReady());
    // Un motor que no se usa no cuenta.
    const ix2 = try indexer.Indexer.init(a, &rt, .{ .root = "/repo", .use_semble = true }, .{}, 7);
    try testing.expect(ix2.allEnginesReady());
}

test "reparaciones Grepy lifecycle: codegraph no_symbols apaga use_codegraph para no ciclar init/uninit" {
    if (@import("builtin").os.tag != .macos and @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const helpers = @import("test_helpers");
    const cwd_abs = try std.process.currentPathAlloc(std.Io.Threaded.global_single_threaded.io(), a);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}/proj", .{ cwd_abs, tmp.sub_path[0..] });
    const bin_dir = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}/bin", .{ cwd_abs, tmp.sub_path[0..] });
    try miniswe.fsutil.makeDirPath(a, root);
    try miniswe.fsutil.makeDirPath(a, bin_dir);
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/a.yaml", .{root}), "k: v\n");
    const cg_bin = try std.fmt.allocPrint(a, "{s}/codegraph", .{bin_dir});
    try helpers.writeFile(a, cg_bin,
        \\#!/bin/sh
        \\echo "cg $*" >> "$CG_TRACE"
        \\case "$1" in
        \\  init) mkdir -p .codegraph ;;
        \\  uninit) rm -rf .codegraph ;;
        \\  status) printf '%s\n' '{"initialized":true,"fileCount":1,"nodeCount":0,"pendingChanges":{"added":0,"modified":0,"removed":0},"index":{"state":"complete","pendingRefs":0}}' ;;
        \\esac
        \\exit 0
    );
    _ = try helpers.runChild(a, &.{ "chmod", "+x", cg_bin }, null);
    const trace = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}/cg.log", .{ cwd_abs, tmp.sub_path[0..] });
    const host_path = if (std.c.getenv("PATH")) |pp| std.mem.span(pp) else return error.SkipZigTest;
    var env = try helpers.makeEnv(a, &.{
        .{ "PATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ bin_dir, host_path }) },
        .{ "CG_TRACE", trace },
    });
    defer env.deinit();
    var envp: std.ArrayList(?[*:0]const u8) = .empty;
    var it = env.iterator();
    while (it.next()) |e| {
        const kv = try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.* }, 0);
        try envp.append(a, kv.ptr);
    }
    try envp.append(a, null);

    var rt = try runtime.Runtime.init(testing.allocator, root, "");
    defer rt.deinit();
    var plan: indexer.Plan = .{};
    plan.add(.codegraph_init);
    var ix = try indexer.Indexer.init(a, &rt, .{
        .root = root,
        .use_codegraph = true,
        .lock_path = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}/grepy.lock", .{ cwd_abs, tmp.sub_path[0..] }),
    }, plan, 1);
    ix.envp = envp.items;
    try ix.start();
    defer ix.stop();
    var timer = std.Io.Threaded.init(std.heap.page_allocator, .{});
    var waited: usize = 0;
    while (ix.setup.use_codegraph and waited < 5000) : (waited += 50) {
        std.Io.sleep(timer.io(), std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    try testing.expect(!ix.setup.use_codegraph);
    try testing.expect(!rt.isReady(.codegraph));
    try testing.expect(ix.allEnginesReady());
    // Un kick posterior ya no vuelve a ejecutar `codegraph init`.
    ix.kick();
    std.Io.sleep(timer.io(), std.Io.Duration.fromMilliseconds(300), .awake) catch {};
    const calls = try miniswe.fsutil.readFileAlloc(a, trace);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, calls, "init -y"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, calls, "uninit -f"));
}

test "reparaciones Grepy state: codegraphMatchesRoot detecta índice de carpeta ancestra" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const status_parent = "{\"initialized\":true,\"projectPath\":\"/repo/parent\",\"fileCount\":33,\"nodeCount\":677}";
    try testing.expect(state.codegraphMatchesRoot(a, status_parent, "/repo/parent"));
    try testing.expect(state.codegraphMatchesRoot(a, status_parent, "/repo/parent/"));
    try testing.expect(!state.codegraphMatchesRoot(a, status_parent, "/repo/parent/nested_proj"));
    try testing.expect(state.codegraphMatchesRoot(a, "{\"initialized\":true,\"fileCount\":9}", "/repo/parent/nested_proj"));
}
