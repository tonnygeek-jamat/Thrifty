//! CONTRATO unit:grepy — construccion de comandos del buscador unificado.
//!
//! Modulo PURO: convierte los argumentos validados de Grepy en el comando
//! de shell que ejecuta el environment. Nada de interpolacion cruda: cada
//! valor del modelo se cita, asi que un query con comillas o con $(...) es
//! inerte (mismo espiritu que el `--` de DSH frente a patrones hostiles).
const std = @import("std");
const miniswe = @import("miniswe");
const grepy = miniswe.grepy;

fn cmd(alloc: std.mem.Allocator, a: grepy.Args) ![]const u8 {
    return grepy.buildCommand(alloc, a);
}

test "mode: exact, filename, concept, graph y auto" {
    try std.testing.expect(grepy.parseMode("exact") != null);
    try std.testing.expect(grepy.parseMode("filename") != null);
    try std.testing.expect(grepy.parseMode("concept") != null);
    try std.testing.expect(grepy.parseMode("graph") != null);
    try std.testing.expect(grepy.parseMode("auto") != null);
    try std.testing.expect(grepy.parseMode("gr") == null);
    try std.testing.expect(grepy.parseMode("rg") == null);
}

test "exact usa ripgrep con -n y el patron citado" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try cmd(a, .{ .query = "usageOf", .mode = .exact, .path = "src" });
    try std.testing.expect(std.mem.indexOf(u8, out, "rg -n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "'usageOf'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "'src'") != null);
}

test "exact incluye dotfiles, corta líneas minificadas y evita node_modules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const normal = try grepy.buildCommand(a, .{ .query = "x", .mode = .exact });
    try std.testing.expect(std.mem.indexOf(u8, normal, "--hidden") != null);
    try std.testing.expect(std.mem.indexOf(u8, normal, "--max-columns=4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, normal, "--glob='!node_modules/**'") != null);
    try std.testing.expect(std.mem.indexOf(u8, normal, "--glob='!.git/**'") != null);

    const explicit = try grepy.buildCommand(a, .{ .query = "x", .mode = .exact, .path = "node_modules/pkg" });
    try std.testing.expect(std.mem.indexOf(u8, explicit, "!node_modules/**") == null);
}

test "el limit de exact es global, no por archivo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const command = try grepy.buildCommand(a, .{ .query = "x", .mode = .exact, .limit = 7 });
    try std.testing.expect(std.mem.startsWith(u8, command, "set -o pipefail; rg "));
    try std.testing.expect(std.mem.indexOf(u8, command, "--max-count=") == null);
    try std.testing.expect(std.mem.endsWith(u8, command, " | head -n 7"));
}

test "filename con limit también conserva el exit de rg" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const command = try grepy.buildCommand(a, .{
        .query = "config",
        .mode = .filename,
        .limit = 3,
    });
    try std.testing.expect(std.mem.startsWith(u8, command, "set -o pipefail; rg --files"));
    try std.testing.expect(std.mem.endsWith(u8, command, " | head -n 3"));
}

test "exact: cada flag mapea a su bandera de rg" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try cmd(a, .{ .query = "x", .mode = .exact, .ignore_case = true, .word = true, .fixed = true, .context = 3, .file_type = "zig" });
    for ([_][]const u8{ "-i", "-w", "-F", "-C 3", "-t 'zig'" }) |flag| {
        try std.testing.expect(std.mem.indexOf(u8, c, flag) != null);
    }
}

test "exact: count, files y only_match son excluyentes con -n" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try cmd(a, .{ .query = "x", .mode = .exact, .count = true });
    try std.testing.expect(std.mem.indexOf(u8, c, "-c") != null);
    const f = try cmd(a, .{ .query = "x", .mode = .exact, .files = true });
    try std.testing.expect(std.mem.indexOf(u8, f, "-l") != null);
    const o = try cmd(a, .{ .query = "x", .mode = .exact, .only_match = true });
    try std.testing.expect(std.mem.indexOf(u8, o, "-o") != null);
}

test "un query hostil queda citado e inerte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try cmd(a, .{ .query = "'; rm -rf / #$(whoami)", .mode = .exact });
    try std.testing.expect(std.mem.indexOf(u8, c, "'\\''") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "$(whoami)") != null);
}

test "concept llama a zg y graph a codegraph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zg = try cmd(a, .{ .query = "where the cache split is computed", .mode = .concept });
    try std.testing.expect(std.mem.startsWith(u8, zg, "zg query "));
    const cg = try cmd(a, .{ .query = "summarizeWithModel", .mode = .graph, .graph_op = .impact });
    try std.testing.expect(std.mem.startsWith(u8, cg, "codegraph impact "));
}

test "query vacio y modo desconocido son errores de argumento" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidArgs, cmd(a, .{ .query = "", .mode = .exact }));
    try std.testing.expectError(error.InvalidMode, cmd(a, .{ .query = "x", .mode = .unknown }));
}

// ---------------------------------------------------------------------------
// Preflight: o funciona o no se arranca. Sin modo degradado.
// ---------------------------------------------------------------------------

test "codegraph: se reconoce inactivo, sin inicializar y listo" {
    try std.testing.expectEqual(grepy.CodegraphState.inactive, grepy.parseCodegraphStatus(
        "●  CodeGraph is inactive for this workspace — searches will return nothing. Use your own file tools here.",
    ));
    try std.testing.expectEqual(grepy.CodegraphState.not_initialized, grepy.parseCodegraphStatus(
        "ℹ Project: /tmp/x\n⚠ Not initialized\nℹ Run \"codegraph init\" to initialize",
    ));
    try std.testing.expectEqual(grepy.CodegraphState.ready, grepy.parseCodegraphStatus(
        "Index Statistics:\n  Files:     42\n  Nodes: 100\n  Edges: 87",
    ));
    // Sin ninguna marca reconocible no se asume nada: desconocido.
    try std.testing.expectEqual(grepy.CodegraphState.unknown, grepy.parseCodegraphStatus(""));
}

test "codegraph: el conteo de archivos decide si sirve" {
    try std.testing.expectEqual(@as(?u64, 0), grepy.parseFileCount("  Files:     0"));
    try std.testing.expectEqual(@as(?u64, 353), grepy.parseFileCount("Files: 353"));
    try std.testing.expectEqual(@as(?u64, null), grepy.parseFileCount("sin numeros"));
}

test "codegraph: los simbolos se cuentan, con separador de miles" {
    try std.testing.expectEqual(@as(?u64, 0), grepy.parseNodeCount("  Files:     8\n  Nodes:     0\n"));
    try std.testing.expectEqual(@as(?u64, 785), grepy.parseNodeCount("  Nodes:     785\n  Edges:     1,889"));
    try std.testing.expectEqual(@as(?u64, 12345), grepy.parseNodeCount("Nodes: 12,345"));
    try std.testing.expectEqual(@as(?u64, null), grepy.parseNodeCount("Files: 3"));
}

test "veredicto: archivos sin simbolos (solo YAML en un repo Zig) no pasa" {
    // Caso real: codegraph init en Thrifty indexa 8 .yaml y 0 nodos.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .ready, .files = 8, .nodes = 0, .zg_indexed = true, .rg_present = true, .zg_present = true, .codegraph_present = true }) == .codegraph_inactive);
}

test "veredicto: solo ready con archivos y zg indexado pasa" {
    try std.testing.expect(grepy.verdict(.{ .codegraph = .ready, .files = 353, .nodes = 100, .zg_indexed = true, .rg_present = true, .zg_present = true, .codegraph_present = true }) == .ok);
    // Inactivo: no pasa, aunque exista el binario.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .inactive, .files = 0, .nodes = 0, .zg_indexed = true, .rg_present = true, .zg_present = true, .codegraph_present = true }) == .codegraph_inactive);
    // Ready pero cero archivos: tampoco.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .ready, .files = 0, .nodes = 0, .zg_indexed = true, .rg_present = true, .zg_present = true, .codegraph_present = true }) == .codegraph_inactive);
    // Sin indice de zg: no pasa.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .ready, .files = 10, .nodes = 100, .zg_indexed = false, .rg_present = true, .zg_present = true, .codegraph_present = true }) == .zg_not_indexed);
    // Sin binario: no pasa.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .ready, .files = 10, .nodes = 100, .zg_indexed = true, .rg_present = true, .zg_present = false, .codegraph_present = true }) == .zg_missing);
}

test "veredicto: sin inicializar se construye, sin gramatica es definitivo" {
    // Repo nunca indexado (p. ej. Rust/TS recien clonado): codegraph dice
    // "Not initialized" y no hay linea Files. NO es lenguaje no soportado.
    const fresh: grepy.Facts = .{ .codegraph = .not_initialized, .files = 0, .nodes = 0, .zg_indexed = false, .rg_present = true, .zg_present = true, .codegraph_present = true };
    try std.testing.expect(grepy.verdict(fresh) == .codegraph_not_indexed);
    try std.testing.expect(grepy.needsBuild(grepy.verdict(fresh)));
    // El grafo ya existe pero falta zg: tambien se construye.
    try std.testing.expect(grepy.needsBuild(.zg_not_indexed));
    // Inactivo o cero archivos tras indexar: definitivo, no se reintenta.
    try std.testing.expect(!grepy.needsBuild(.codegraph_inactive));
    try std.testing.expect(!grepy.needsBuild(.codegraph_missing));
    try std.testing.expect(!grepy.needsBuild(.ok));
    // Sin binario manda sobre el estado: primero se instala.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .not_initialized, .files = 0, .nodes = 0, .zg_indexed = false, .rg_present = true, .zg_present = true, .codegraph_present = false }) == .codegraph_missing);
}

// ---------------------------------------------------------------------------
// Veto real: con Grepy activo, bash no busca en archivos.
// ---------------------------------------------------------------------------

test "veto bash: buscar en archivos se detecta, filtrar una salida no" {
    const v = grepy.bashSearchViolation;
    // Caso real (sesion de gcloud-tunnel-manager_app).
    try std.testing.expectEqualStrings("grep", v("grep -rn \"fade-in-up\" src/ --include=*.css | head -30; echo ---; cat -n src/index.css").?);
    try std.testing.expectEqualStrings("rg", v("cd src && rg foo").?);
    try std.testing.expectEqualStrings("rg", v("FOO=1 rg x").?);
    try std.testing.expectEqualStrings("grep", v("/usr/bin/grep x f").?);
    try std.testing.expectEqualStrings("grep", v("git grep foo").?);
    try std.testing.expectEqualStrings("grep", v("git ls-files | xargs grep -l foo").?);
    try std.testing.expectEqualStrings("grep", v("find . -name '*.ts' -exec grep -l x {} +").?);
    try std.testing.expectEqualStrings("grep", v("(grep x f)").?);
    try std.testing.expectEqualStrings("rg", v("echo $(rg -l x)").?);
    try std.testing.expectEqualStrings("zg", v("zg query 'x'").?);
    try std.testing.expectEqualStrings("codegraph", v("codegraph callers foo").?);
    try std.testing.expectEqualStrings("ag", v("ls; ag x").?);
    // Filtrar la salida de otro comando NO es buscar en el repo.
    try std.testing.expect(v("cat -n src/a.ts | grep -n token") == null);
    try std.testing.expect(v("ps aux | grep -v grep") == null);
    try std.testing.expect(v("git log --oneline | grep fix | head") == null);
    // Texto citado no es un comando.
    try std.testing.expect(v("echo 'grep x'") == null);
    try std.testing.expect(v("echo \"a; grep x\"") == null);
    // Lo normal de bash pasa.
    try std.testing.expect(v("cat -n src/App.tsx") == null);
    try std.testing.expect(v("sed -n '1,40p' src/Header.tsx") == null);
    try std.testing.expect(v("find src -name '*.tsx'") == null);
    try std.testing.expect(v("ls -la && npm test") == null);
    // Un heredoc es datos, no comandos (el modelo escribe archivos asi).
    try std.testing.expect(v("cat > a.sh <<'EOF'\ngrep -rn x src\nEOF\nchmod +x a.sh") == null);
    // ...pero lo que viene DESPUES del heredoc si se revisa.
    try std.testing.expectEqualStrings("rg", v("cat > a <<EOF\nhola\nEOF\nrg x").?);
    // Redirecciones y opciones de xargs con argumento.
    try std.testing.expectEqualStrings("grep", v("ls 2>/dev/null | xargs -I {} grep x {}").?);
    try std.testing.expectEqualStrings("grep", v("'grep' -rn x .").?);
    // Veto consistente: no bloquea sync ni index, detecta if y timeout, permite |&
    try std.testing.expect(v("codegraph sync -q") == null);
    try std.testing.expect(v("zg index") == null);
    try std.testing.expect(v("codegraph --version") == null);
    try std.testing.expect(v("cat -n src/a.ts |& grep -n token") == null);
    try std.testing.expectEqualStrings("grep", v("if grep -q pattern file; then echo ok; fi").?);
    try std.testing.expectEqualStrings("rg", v("timeout 10 rg pattern src").?);
}

test "concept y graph con filtros y query con guion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zg_filtered = try cmd(a, .{ .query = "-v flag parsing", .mode = .concept, .path = "src/tui", .file_type = "zig" });
    try std.testing.expect(std.mem.indexOf(u8, zg_filtered, "-t 'zig'") != null);
    try std.testing.expect(std.mem.indexOf(u8, zg_filtered, "-g 'src/tui/**'") != null);
    try std.testing.expect(std.mem.indexOf(u8, zg_filtered, "-- '-v flag parsing'") != null);

    const cg_filtered = try cmd(a, .{ .query = "-foo", .mode = .graph, .graph_op = .impact, .path = "src/main.zig", .limit = 10 });
    try std.testing.expect(std.mem.indexOf(u8, cg_filtered, "--file 'src/main.zig'") != null);
    // Contrato #43: codegraph 1.6.2 rechaza `impact --limit` con rc 1; el
    // límite solo viaja a callers/callees.
    try std.testing.expect(std.mem.indexOf(u8, cg_filtered, "--limit") == null);
    try std.testing.expect(std.mem.indexOf(u8, cg_filtered, "-- '-foo'") != null);
    const cg_callers = try cmd(a, .{ .query = "foo", .mode = .graph, .graph_op = .callers, .path = "src/main.zig", .limit = 10 });
    try std.testing.expect(std.mem.indexOf(u8, cg_callers, "--limit 10") != null);
}

test "filename busca por nombre de archivo sin find -name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const command = try grepy.buildCommand(a, .{
        .query = "audit; rm -rf /",
        .mode = .filename,
        .path = "src/tui",
        .file_type = "zig",
        .ignore_case = true,
        .limit = 10,
    });
    // Contrato #44: rg ignora `-t` junto a un glob de include y devolvía
    // archivos de cualquier tipo; con file_type se listan los del tipo y el
    // nombre se filtra aparte (el query sigue citado e inerte).
    try std.testing.expect(std.mem.startsWith(u8, command, "set -o pipefail; rg --files -t 'zig' 'src/tui' | rg -i -- "));
    try std.testing.expect(std.mem.indexOf(u8, command, "'audit; rm -rf /'") != null);
    try std.testing.expect(std.mem.endsWith(u8, command, " | head -n 10"));
    const label = try grepy.displayLabel(a, .{ .query = "audit", .mode = .filename });
    try std.testing.expectEqualStrings("filename 'audit'", label);
}

test "auto: frases de 3+ palabras resuelven a concept aunque tengan puntuacion" {
    try std.testing.expectEqual(grepy.Mode.concept, grepy.resolveMode(.{ .query = "how to configure config.yaml?" }));
    try std.testing.expectEqual(grepy.Mode.concept, grepy.resolveMode(.{ .query = "where is the cache (split)?" }));
    try std.testing.expectEqual(grepy.Mode.exact, grepy.resolveMode(.{ .query = "config.yaml" }));
}

test "display: la llamada se muestra como Grepy, con el modo resuelto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("concept 'toast notification popup'", try grepy.displayLabel(a, .{ .query = "toast notification popup", .mode = .concept }));
    try std.testing.expectEqualStrings("exact 'TAX_RATE'", try grepy.displayLabel(a, .{ .query = "TAX_RATE", .mode = .exact, .fixed = true }));
    // auto se muestra ya resuelto: el usuario ve lo que corrio.
    try std.testing.expectEqualStrings("exact 'usageOf'", try grepy.displayLabel(a, .{ .query = "usageOf" }));
    try std.testing.expectEqualStrings("graph callers 'parseMode'", try grepy.displayLabel(a, .{ .query = "parseMode", .mode = .graph, .graph_op = .callers }));
    try std.testing.expectEqualStrings("exact 'x' in src", try grepy.displayLabel(a, .{ .query = "x", .mode = .exact, .path = "src" }));
}

test "mini.yaml trae el bloque de Grepy, sin variables de plantilla" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try miniswe.config.getConfigFromSpec(a, "mini", null);
    const agent = try miniswe.agents.default.AgentConfig.fromValue(a, full.object.get("agent").?);
    const block = agent.search_template orelse return error.TestExpectedSearchTemplate;
    // El veto y los cuatro modos son el contrato visible del bloque.
    try std.testing.expect(std.mem.indexOf(u8, block, "ONLY way to search") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "forbidden in bash") != null);
    for ([_][]const u8{ "exact", "concept", "graph", "auto" }) |mode| {
        try std.testing.expect(std.mem.indexOf(u8, block, mode) != null);
    }
    // Sin variables: el prefijo del cache tiene que quedar estable.
    try std.testing.expect(std.mem.indexOf(u8, block, "{{") == null);
}
