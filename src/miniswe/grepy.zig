//! Grepy: el buscador unificado del arnes.
//!
//! Modulo PURO: convierte los argumentos validados en el comando de shell que
//! ejecuta el environment. Cada valor del modelo se cita con comillas simples
//! (y las comillas internas se escapan), asi que un patron hostil queda
//! inerte: no hay interpolacion cruda en ningun camino.
//!
//! Rutas: exact -> ripgrep; concept -> zg; graph -> codegraph. `auto` decide
//! por la forma del query: con metacaracteres de regex o forma de identificador
//! gana exact; una frase en lenguaje natural va a concept. Un `graph_op` sin
//! modo es una pregunta de grafo: nadie pide "callers" de una búsqueda exacta.
const std = @import("std");

pub const Mode = enum { exact, filename, concept, graph, auto, unknown };
pub const GraphOp = enum { callers, callees, impact, explore, node, affected };

/// Op de grafo cuando el modelo no la nombra: el radio de impacto del
/// símbolo (~1 KB). `explore` vuelca código de todo lo que se le parece
/// (20 KB en un repo mediano) y solo corre si se pide.
pub const default_graph_op: GraphOp = .impact;

pub const Args = struct {
    query: []const u8,
    mode: Mode = .auto,
    /// null = el modelo no la pidió (con modo graph corre `default_graph_op`).
    graph_op: ?GraphOp = null,
    path: ?[]const u8 = null,
    include: ?[]const u8 = null,
    ignore_case: bool = false,
    word: bool = false,
    fixed: bool = false,
    context: ?u32 = null,
    file_type: ?[]const u8 = null,
    count: bool = false,
    files: bool = false,
    only_match: bool = false,
    limit: ?u32 = null,
};

pub fn parseMode(s: []const u8) ?Mode {
    if (std.mem.eql(u8, s, "exact")) return .exact;
    if (std.mem.eql(u8, s, "filename")) return .filename;
    if (std.mem.eql(u8, s, "concept")) return .concept;
    if (std.mem.eql(u8, s, "graph")) return .graph;
    if (std.mem.eql(u8, s, "auto")) return .auto;
    return null;
}

pub fn parseGraphOp(s: []const u8) ?GraphOp {
    if (std.mem.eql(u8, s, "callers")) return .callers;
    if (std.mem.eql(u8, s, "callees")) return .callees;
    if (std.mem.eql(u8, s, "impact")) return .impact;
    if (std.mem.eql(u8, s, "explore")) return .explore;
    if (std.mem.eql(u8, s, "node")) return .node;
    if (std.mem.eql(u8, s, "affected")) return .affected;
    return null;
}

fn opName(op: GraphOp) []const u8 {
    return switch (op) {
        .callers => "callers",
        .callees => "callees",
        .impact => "impact",
        .explore => "explore",
        .node => "node",
        .affected => "affected",
    };
}

/// Cita un valor para /bin/sh: comillas simples, y cada comilla interna se
/// cierra, se escapa y se reabre ('\\'').
fn quoted(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(alloc, '\'');
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice(alloc, "'\\''");
        } else {
            try out.append(alloc, ch);
        }
    }
    try out.append(alloc, '\'');
    return out.items;
}

fn looksLikeExact(q: []const u8) bool {
    // Si tiene 3 o más palabras, casi con seguridad es una frase en lenguaje natural.
    var words: usize = 0;
    var in_word = false;
    for (q) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\n') {
            in_word = false;
        } else if (!in_word) {
            in_word = true;
            words += 1;
        }
    }
    if (words >= 3) return false;

    const meta = "\\^$.*+?()[]{}|";
    for (q) |ch| {
        if (std.mem.indexOfScalar(u8, meta, ch) != null) return true;
    }
    // Una sola palabra sin espacios es casi siempre un identificador.
    return std.mem.indexOfScalar(u8, q, ' ') == null;
}

pub fn resolveMode(args: Args) Mode {
    return switch (args.mode) {
        .auto => if (args.graph_op != null) .graph else if (looksLikeExact(args.query)) .exact else .concept,
        else => args.mode,
    };
}

fn graphOpOf(args: Args) GraphOp {
    return args.graph_op orelse default_graph_op;
}

pub fn buildCommand(alloc: std.mem.Allocator, args: Args) ![]const u8 {
    if (args.query.len == 0) return error.InvalidArgs;
    if (args.mode == .unknown) return error.InvalidMode;
    var out: std.ArrayList(u8) = .empty;
    switch (resolveMode(args)) {
        .exact => {
            try out.appendSlice(alloc, "rg");
            const plain = !(args.count or args.files or args.only_match);
            if (plain) try out.appendSlice(alloc, " -n");
            // Dotfiles útiles (.github, .zed) cuentan; los vendor y las líneas
            // minificadas infinitas no. Si el usuario pidió explícitamente
            // node_modules como ruta, se respeta.
            try out.appendSlice(alloc, " --hidden --max-columns=4096");
            const explicit_vendor = if (args.path) |p| std.mem.startsWith(u8, p, "node_modules/") else false;
            if (!explicit_vendor) try out.appendSlice(alloc, " --glob='!node_modules/**'");
            try out.appendSlice(alloc, " --glob='!.git/**'");
            if (args.count) try out.appendSlice(alloc, " -c");
            if (args.files) try out.appendSlice(alloc, " -l");
            if (args.only_match) try out.appendSlice(alloc, " -o");
            if (args.ignore_case) try out.appendSlice(alloc, " -i");
            if (args.word) try out.appendSlice(alloc, " -w");
            if (args.fixed) try out.appendSlice(alloc, " -F");
            if (args.context) |n| {
                const b = try std.fmt.allocPrint(alloc, " -C {d}", .{n});
                try out.appendSlice(alloc, b);
            }
            if (args.file_type) |t| {
                try out.appendSlice(alloc, " -t ");
                try out.appendSlice(alloc, try quoted(alloc, t));
            }
            if (args.include) |g| {
                try out.appendSlice(alloc, " --glob=");
                try out.appendSlice(alloc, try quoted(alloc, g));
            }
            try out.appendSlice(alloc, " -- ");
            try out.appendSlice(alloc, try quoted(alloc, args.query));
            if (args.path) |p| {
                try out.append(alloc, ' ');
                try out.appendSlice(alloc, try quoted(alloc, p));
            }
            // `--max-count` de rg es POR ARCHIVO; el contrato del tool es un
            // tope global. `head` corta la corrida completa y pipefail
            // conserva el exit 1 de "sin coincidencias".
            if (args.limit) |n| {
                try out.insertSlice(alloc, 0, "set -o pipefail; ");
                const head = try std.fmt.allocPrint(alloc, " | head -n {d}", .{n});
                try out.appendSlice(alloc, head);
            }
        },
        .filename => {
            try out.appendSlice(alloc, "rg --files");
            if (args.file_type) |t| {
                try out.appendSlice(alloc, " -t ");
                try out.appendSlice(alloc, try quoted(alloc, t));
            }
            const glob = try std.fmt.allocPrint(alloc, "*{s}*", .{args.query});
            try out.appendSlice(alloc, if (args.ignore_case) " --iglob=" else " -g ");
            try out.appendSlice(alloc, try quoted(alloc, glob));
            if (args.include) |g| {
                try out.appendSlice(alloc, " -g ");
                try out.appendSlice(alloc, try quoted(alloc, g));
            }
            if (args.path) |p| {
                try out.append(alloc, ' ');
                try out.appendSlice(alloc, try quoted(alloc, p));
            }
            if (args.limit) |n| {
                try out.insertSlice(alloc, 0, "set -o pipefail; ");
                const head = try std.fmt.allocPrint(alloc, " | head -n {d}", .{n});
                try out.appendSlice(alloc, head);
            }
        },
        .concept => {
            try out.appendSlice(alloc, "zg query");
            if (args.file_type) |t| {
                try out.appendSlice(alloc, " -t ");
                try out.appendSlice(alloc, try quoted(alloc, t));
            }
            if (args.path) |p| {
                const glob = if (std.mem.endsWith(u8, p, "/"))
                    try std.fmt.allocPrint(alloc, "{s}**", .{p})
                else
                    try std.fmt.allocPrint(alloc, "{s}/**", .{p});
                try out.appendSlice(alloc, " -g ");
                try out.appendSlice(alloc, try quoted(alloc, glob));
            }
            if (args.include) |g| {
                try out.appendSlice(alloc, " -g ");
                try out.appendSlice(alloc, try quoted(alloc, g));
            }
            if (std.mem.startsWith(u8, args.query, "-")) {
                try out.appendSlice(alloc, " --");
            }
            try out.append(alloc, ' ');
            try out.appendSlice(alloc, try quoted(alloc, args.query));
        },
        .graph => {
            try out.appendSlice(alloc, "codegraph ");
            try out.appendSlice(alloc, opName(graphOpOf(args)));
            if (args.path) |p| {
                try out.appendSlice(alloc, " --file ");
                try out.appendSlice(alloc, try quoted(alloc, p));
            }
            if (args.limit) |n| {
                const b = try std.fmt.allocPrint(alloc, " --limit {d}", .{n});
                try out.appendSlice(alloc, b);
            }
            if (std.mem.startsWith(u8, args.query, "-")) {
                try out.appendSlice(alloc, " --");
            }
            try out.append(alloc, ' ');
            try out.appendSlice(alloc, try quoted(alloc, args.query));
        },
        .auto, .unknown => return error.InvalidMode,
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// Preflight: o funciona o no se arranca.
// ---------------------------------------------------------------------------

pub const CodegraphState = enum { ready, not_initialized, inactive, unknown };

/// Clasifica la salida de `codegraph status`. Solo `ready` puede pasar un
/// preflight; todo lo desconocido se trata como no usable.
pub fn parseCodegraphStatus(text: []const u8) CodegraphState {
    if (std.mem.indexOf(u8, text, "inactive for this workspace") != null) return .inactive;
    if (std.mem.indexOf(u8, text, "Not initialized") != null) return .not_initialized;
    if (std.mem.indexOf(u8, text, "Files:") != null) return .ready;
    return .unknown;
}

/// Numero tras `key` en `codegraph status` (admite "1,889"), o null.
fn parseStat(text: []const u8, key: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, text, key) orelse return null;
    var i = at + key.len;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    var n: u64 = 0;
    var digits: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c >= '0' and c <= '9') {
            n = n * 10 + (c - '0');
            digits += 1;
        } else if (c == ',' and digits > 0) {
            continue;
        } else break;
    }
    return if (digits == 0) null else n;
}

/// Cuenta de archivos indexados (linea `Files: N`), o null si no aparece.
pub fn parseFileCount(text: []const u8) ?u64 {
    return parseStat(text, "Files:");
}

/// Simbolos extraidos (linea `Nodes: N`). Archivos sin simbolos = sin gramatica.
pub fn parseNodeCount(text: []const u8) ?u64 {
    return parseStat(text, "Nodes:");
}

pub const Facts = struct {
    codegraph: CodegraphState,
    files: u64,
    nodes: u64,
    zg_indexed: bool,
    rg_present: bool,
    zg_present: bool,
    codegraph_present: bool,
};

/// Veredicto del preflight. `ok` es la unica respuesta que permite arrancar;
/// el resto para el proceso y dice por que.
pub const Verdict = enum { ok, codegraph_inactive, codegraph_missing, codegraph_not_indexed, zg_missing, zg_not_indexed, rg_missing };

pub fn verdict(f: Facts) Verdict {
    if (!f.codegraph_present) return .codegraph_missing;
    // Nunca indexado no es "lenguaje no soportado": se construye.
    if (f.codegraph == .not_initialized) return .codegraph_not_indexed;
    // Archivos sin simbolos (p. ej. solo YAML en un repo Zig): sin gramatica.
    if (f.codegraph != .ready or f.files == 0 or f.nodes == 0) return .codegraph_inactive;
    if (!f.zg_present) return .zg_missing;
    if (!f.zg_indexed) return .zg_not_indexed;
    if (!f.rg_present) return .rg_missing;
    return .ok;
}

/// Veredictos que se arreglan construyendo el indice. El resto es definitivo.
pub fn needsBuild(v: Verdict) bool {
    return v == .codegraph_not_indexed or v == .zg_not_indexed;
}

// ---------------------------------------------------------------------------
// Runner de arranque: comprueba el entorno real y para si no se puede.
// ---------------------------------------------------------------------------

const procrun = @import("procrun.zig");
const fsutil = @import("fsutil.zig");

fn shellEnv(alloc: std.mem.Allocator) ![]const ?[*:0]const u8 {
    // std.c.environ es un puntero terminado en nulo ([*:null]): se recorre
    // hasta el centinela, con indice acotado por el.
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    var i: usize = 0;
    while (std.c.environ[i]) |e| : (i += 1) {
        const entry = std.mem.span(e);
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse entry.len;
        // Reemplaza, no duplique: con dos DO_NOT_TRACK en environ la elección
        // depende del runtime hijo y no es contrato.
        if (std.mem.eql(u8, entry[0..eq], "DO_NOT_TRACK")) continue;
        try list.append(alloc, e);
    }
    // Codegraph honra DO_NOT_TRACK. Thrifty no reenvía telemetría por default;
    // si el usuario quiere telemetry, puede usar codegraph fuera de Thrifty.
    try list.append(alloc, "DO_NOT_TRACK=1");
    // procrun castea el slice a [*:null] para posix_spawn: sin el centinela
    // el kernel lee basura. LocalEnvironment tambien lo añade.
    try list.append(alloc, null);
    return list.items;
}

fn whichShell(alloc: std.mem.Allocator, envp: []const ?[*:0]const u8, name: []const u8) !bool {
    const cmd = try std.fmt.allocPrint(alloc, "command -v {s} >/dev/null 2>&1", .{name});
    const res = try procrun.runSession(alloc, &[_][]const u8{ "/bin/sh", "-c", cmd }, "", envp, 10, true);
    return res.returncode == 0;
}

fn codegraphStatusText(alloc: std.mem.Allocator, envp: []const ?[*:0]const u8, cwd: []const u8) ![]const u8 {
    const res = try procrun.runSession(alloc, &[_][]const u8{ "/bin/sh", "-c", "codegraph status" }, cwd, envp, 20, true);
    return res.output;
}

/// Hechos REALES del arranque. Sin binarios no se inventa nada.
pub fn collectFacts(alloc: std.mem.Allocator) !Facts {
    const envp = try shellEnv(alloc);
    const cwd = try fsutil.getCwd(alloc);
    const rg = try whichShell(alloc, envp, "rg");
    const zg = try whichShell(alloc, envp, "zg");
    const cg = try whichShell(alloc, envp, "codegraph");
    const root = try findGrepyRoot(alloc, cwd);
    var state: CodegraphState = .unknown;
    var files: u64 = 0;
    var nodes: u64 = 0;
    if (cg) {
        const text = codegraphStatusText(alloc, envp, root) catch "";
        state = parseCodegraphStatus(text);
        files = parseFileCount(text) orelse 0;
        nodes = parseNodeCount(text) orelse 0;
    }
    // El indice es un DIRECTORIO (.zvec-grep/index.zvec/), no un archivo.
    const index_path = try std.fmt.allocPrint(alloc, "{s}/.zvec-grep/index.zvec", .{root});
    const zg_indexed = fsutil.fileExists(alloc, index_path);
    return .{
        .codegraph = state,
        .files = files,
        .nodes = nodes,
        .zg_indexed = zg_indexed,
        .rg_present = rg,
        .zg_present = zg,
        .codegraph_present = cg,
    };
}

// ---------------------------------------------------------------------------
// Primer arranque: instalar el motor y construir el indice, avisando.
// ---------------------------------------------------------------------------

/// Version fijada del motor: instalar "latest" en cada arranque seria una
/// loteria. Se instala esta y se verifica despues.
pub const engine_package = "@zvec/zvec-grep@0.2.2";
pub const graph_package = "@colbymchenry/codegraph@1.6.2";

fn exec(alloc: std.mem.Allocator, envp: []const ?[*:0]const u8, cwd: []const u8, cmd: []const u8, timeout_s: u32) !procrun.SessionResult {
    return procrun.runSession(alloc, &[_][]const u8{ "/bin/sh", "-c", cmd }, cwd, envp, timeout_s, true);
}

fn packageManager(alloc: std.mem.Allocator, envp: []const ?[*:0]const u8) ![]const u8 {
    if (try whichShell(alloc, envp, "npm")) return "npm";
    if (try whichShell(alloc, envp, "pnpm")) return "pnpm";
    if (try whichShell(alloc, envp, "bun")) return "bun";
    return error.NoPackageManager;
}

pub const BinaryOutcome = enum { ready, declined, failed };

fn confirmInstall(pm: []const u8, pkg: []const u8) bool {
    std.debug.print("Thrifty wants to install a Grepy dependency:\n  {s} install -g {s}\nInstall now? [Y/n] ", .{ pm, pkg });
    var buf: [64]u8 = undefined;
    const got = std.posix.read(0, &buf) catch return false;
    if (got == 0) return false;
    const first = buf[0];
    return first == '\n' or first == '\r' or first == 'y' or first == 'Y';
}

/// Instala lo que falte, siempre con confirmación explícita. `declined`
/// deja al llamador continuar con el buscador bash; `failed` es un error real.
/// La salida va a stderr, que es la terminal del usuario.
pub fn ensureBinaries(alloc: std.mem.Allocator) !BinaryOutcome {
    const envp = try shellEnv(alloc);
    var ok = true;
    const need = [_]struct { bin: []const u8, pkg: []const u8, label: []const u8 }{
        .{ .bin = "zg", .pkg = engine_package, .label = "search engine" },
        .{ .bin = "codegraph", .pkg = graph_package, .label = "code graph" },
    };
    for (need) |item| {
        if (try whichShell(alloc, envp, item.bin)) continue;
        std.debug.print("Grepy is not installed \u{2014} it needs the {s} ({s}).\n", .{ item.label, item.pkg });
        const pm = packageManager(alloc, envp) catch {
            std.debug.print("Grepy install failed \u{2014} no npm, pnpm or bun on PATH.\n", .{});
            return .failed;
        };
        if (!confirmInstall(pm, item.pkg)) {
            std.debug.print("Skipped. Continuing with the bash search tool for this session.\n", .{});
            return .declined;
        }
        const cmd = try std.fmt.allocPrint(alloc, "{s} install -g {s}", .{ pm, item.pkg });
        const res = exec(alloc, envp, "", cmd, 600) catch {
            std.debug.print("Grepy install failed \u{2014} could not run {s}.\n", .{pm});
            return .failed;
        };
        if (res.returncode != 0) {
            std.debug.print("Grepy install failed \u{2014} {s} exited with {d}:\n{s}\n", .{ pm, res.returncode, res.output });
            if (std.mem.indexOf(u8, res.output, "EACCES") != null) {
                std.debug.print("Permission denied during npm global install. Try fixing npm permissions or run with MSWEA_SEARCH_TOOL=bash.\n", .{});
            }
            std.debug.print("Tip: Disable Grepy (MSWEA_SEARCH_TOOL=bash) to run without Grepy.\n", .{});
            return .failed;
        }
        std.debug.print("\u{2713} Grepy installed ({s}).\n", .{item.pkg});
        if (!try whichShell(alloc, envp, item.bin)) {
            std.debug.print("Grepy install failed \u{2014} {s} is still not on PATH.\n", .{item.bin});
            std.debug.print("Tip: Disable Grepy (MSWEA_SEARCH_TOOL=bash) to run without Grepy.\n", .{});
            ok = false;
        }
    }
    return if (ok) .ready else .failed;
}

/// Construye lo que falte del indice (grafo y/o motor) bajo un solo aviso.
/// `failed` y `unsupported` paran el proceso; el llamador dice el motivo.
pub const Built = struct {
    outcome: enum { ready, failed, unsupported },
    /// Archivos que vio codegraph cuando resulto no soportado.
    files: u64 = 0,
};

/// Raíz real de los índices: el workspace de zg (`manifest.json`) o el de
/// codegraph (`codegraph.db`). Sin ninguno, el propio cwd; un ancestro con
/// `.git` no basta para indexar todo el repositorio cuando el usuario abrió
/// un subproyecto.
pub fn findGrepyRoot(alloc: std.mem.Allocator, start_dir: []const u8) ![]const u8 {
    var cur = try alloc.dupe(u8, start_dir);
    while (true) {
        const test_path = try std.fmt.allocPrint(alloc, "{s}/.zvec-grep/manifest.json", .{cur});
        defer alloc.free(test_path);
        if (fsutil.fileExists(alloc, test_path)) return cur;
        const test_cg = try std.fmt.allocPrint(alloc, "{s}/.codegraph/codegraph.db", .{cur});
        defer alloc.free(test_cg);
        if (fsutil.fileExists(alloc, test_cg)) return cur;
        const parent = std.fs.path.dirname(cur) orelse break;
        if (parent.len == cur.len) break;
        const next = try alloc.dupe(u8, parent);
        alloc.free(cur);
        cur = next;
    }
    alloc.free(cur);
    return try alloc.dupe(u8, start_dir);
}

pub fn ensureIndex(alloc: std.mem.Allocator) !Built {
    const envp = try shellEnv(alloc);
    const cwd = try fsutil.getCwd(alloc);
    const root = try findGrepyRoot(alloc, cwd);
    defer alloc.free(root);
    const index_path = try std.fmt.allocPrint(alloc, "{s}/.zvec-grep/index.zvec", .{root});
    defer alloc.free(index_path);
    const status = codegraphStatusText(alloc, envp, root) catch "";
    const need_graph = parseCodegraphStatus(status) == .not_initialized;
    const need_engine = !fsutil.fileExists(alloc, index_path);
    if (need_graph or need_engine) {
        // Una carpeta de solo lectura no debe impedir arrancar: Grepy queda
        // para otra sesión y el turno usa bash. El caso sin código lo decide
        // codegraph tras inicializar (antes del estado inicial file count=0).
        const probe = try std.fmt.allocPrint(alloc, "{s}/.thrifty-grepy-write-test", .{root});
        defer alloc.free(probe);
        fsutil.writeFile(alloc, probe, "ok") catch return .{ .outcome = .unsupported, .files = 0 };
        fsutil.deleteFile(alloc, probe) catch {};
    }
    if (!need_graph and !need_engine) {
        // El índice ya existe: sync incremental rápido
        _ = exec(alloc, envp, root, "codegraph sync -q", 60) catch {};
        _ = exec(alloc, envp, root, "zg index", 60) catch {};
        return .{ .outcome = .ready };
    }
    std.debug.print("\u{23f3} Building the Grepy index \u{2014} first run here, this takes a few seconds...\n", .{});
    const started = fsutil.nowF64();
    if (need_graph) {
        // -y: sin prompts; sin TTY init se quedaria esperando.
        const g = exec(alloc, envp, root, "codegraph init -y", 900) catch {
            std.debug.print("\u{2717} Grepy index failed \u{2014} could not run the code graph.\n", .{});
            return .{ .outcome = .failed };
        };
        if (g.returncode != 0) {
            std.debug.print("\u{2717} Grepy index failed \u{2014} code graph exit {d}:\n{s}\n", .{ g.returncode, g.output });
            return .{ .outcome = .failed };
        }
        // Sin simbolos el proyecto no es soportado: se deshace lo creado
        // (el repo queda como estaba) y el veredicto rechaza con el motivo.
        const after = codegraphStatusText(alloc, envp, root) catch "";
        if ((parseNodeCount(after) orelse 0) == 0) {
            _ = exec(alloc, envp, root, "codegraph uninit -f", 60) catch {};
            return .{ .outcome = .unsupported, .files = parseFileCount(after) orelse 0 };
        }
    }
    if (!need_engine) {
        const secs0 = fsutil.nowF64() - started;
        std.debug.print("\u{2713} Grepy index ready \u{00b7} {d:.1}s\n", .{secs0});
        return .{ .outcome = .ready };
    }
    const res = exec(alloc, envp, root, "zg index", 900) catch {
        std.debug.print("\u{2717} Grepy index failed \u{2014} could not run the engine.\n", .{});
        return .{ .outcome = .failed };
    };
    if (res.returncode != 0) {
        std.debug.print("\u{2717} Grepy index failed \u{2014} exit {d}:\n{s}\n", .{ res.returncode, res.output });
        return .{ .outcome = .failed };
    }
    if (!fsutil.fileExists(alloc, index_path)) {
        std.debug.print("\u{2717} Grepy index failed \u{2014} the engine reported success but no index exists.\n", .{});
        return .{ .outcome = .failed };
    }
    const zg_ignore = try std.fmt.allocPrint(alloc, "{s}/.zvec-grep/.gitignore", .{root});
    defer alloc.free(zg_ignore);
    if (!fsutil.fileExists(alloc, zg_ignore)) {
        _ = exec(alloc, envp, root, "echo '*' > .zvec-grep/.gitignore", 10) catch {};
    }
    const secs = fsutil.nowF64() - started;
    std.debug.print("\u{2713} Grepy index ready \u{00b7} {d:.1}s\n", .{secs});
    return .{ .outcome = .ready };
}

// ---------------------------------------------------------------------------
// Display y veto en bash (solo con Grepy activo).
// ---------------------------------------------------------------------------

/// Etiqueta corta de una llamada Grepy para el transcript: el modo ya
/// resuelto (auto se muestra como lo que corrio) y el query citado.
pub fn displayLabel(alloc: std.mem.Allocator, args: Args) ![]const u8 {
    const mode = resolveMode(args);
    const q = try quoted(alloc, args.query);
    const base = switch (mode) {
        .graph => try std.fmt.allocPrint(alloc, "graph {s} {s}", .{ opName(graphOpOf(args)), q }),
        .exact => try std.fmt.allocPrint(alloc, "exact {s}", .{q}),
        .filename => try std.fmt.allocPrint(alloc, "filename {s}", .{q}),
        .concept => try std.fmt.allocPrint(alloc, "concept {s}", .{q}),
        .auto, .unknown => return error.InvalidMode,
    };
    if (mode != .graph) {
        if (args.path) |p| return std.fmt.allocPrint(alloc, "{s} in {s}", .{ base, p });
    }
    return base;
}

const search_bins = [_][]const u8{ "grep", "egrep", "fgrep", "rg", "ag", "ack", "zg", "codegraph" };
const cmd_prefixes = [_][]const u8{
    "sudo", "env",  "command", "builtin", "time", "nohup", "exec",  "nice", "{", "!",
    "if",   "then", "else",    "elif",    "do",   "while", "until",
};
const xargs_opts_with_arg = [_][]const u8{ "-I", "-n", "-P", "-L", "-s", "-E", "-d", "-a" };

fn isNonSearchSubcmd(tool: []const u8, sub: []const u8) bool {
    if (std.mem.eql(u8, tool, "codegraph")) {
        const allowed = [_][]const u8{ "sync", "index", "init", "uninit", "status", "--version", "-v", "--help", "-h" };
        return inList(&allowed, sub);
    }
    if (std.mem.eql(u8, tool, "zg")) {
        const allowed = [_][]const u8{ "index", "status", "--version", "-v", "--help", "-h" };
        return inList(&allowed, sub);
    }
    return false;
}

fn inList(list: []const []const u8, w: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

fn searchBin(word: []const u8) ?[]const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, word, '/')) |k| word[k + 1 ..] else word;
    for (search_bins) |b| if (std.mem.eql(u8, base, b)) return b;
    return null;
}

fn isAssignment(w: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, w, '=') orelse return false;
    if (eq == 0) return false;
    for (w[0..eq]) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    }
    return true;
}

/// Si el comando bash BUSCA en archivos con una herramienta de busqueda,
/// devuelve su nombre. Filtrar la salida de otro comando (`a | grep x`) no
/// cuenta: eso no es buscar en el repo. Texto citado y heredocs son datos.
pub fn bashSearchViolation(cmd: []const u8) ?[]const u8 {
    var i: usize = 0;
    var expect_cmd = true;
    var in_filter = false; // el comando actual va despues de un '|'
    var skip_next = false; // la proxima palabra es destino de redireccion
    var is_git = false; // no se guarda la palabra: buf se reutiliza
    var git_sub_seen = false;
    var xargs_pending = false;
    var xargs_skip = false;
    var prev_exec = false;
    var timeout_pending = false;
    var pending_grepy_bin: ?[]const u8 = null;
    var heredoc_delim_pending = false;
    var heredoc_delim: [128]u8 = undefined;
    var heredoc_len: usize = 0;
    var heredoc_active = false;
    var buf: [256]u8 = undefined;

    while (i < cmd.len) {
        const c = cmd[i];
        if (c == ' ' or c == '\t') {
            i += 1;
            continue;
        }
        const is_pipe_and = (c == '|' and i + 1 < cmd.len and cmd[i + 1] == '&');
        const boundary = c == '\n' or c == ';' or c == '(' or c == ')' or c == '`' or c == '&' or
            (c == '|' and i + 1 < cmd.len and cmd[i + 1] == '|') or
            (c == '$' and i + 1 < cmd.len and cmd[i + 1] == '(');
        if (boundary or c == '|' or is_pipe_and) {
            if (pending_grepy_bin) |b| return b;
            // Un heredoc empieza en la linea siguiente: se salta su cuerpo.
            if (c == '\n' and heredoc_active) {
                heredoc_active = false;
                const delim = heredoc_delim[0..heredoc_len];
                var line_start = i + 1;
                var found = false;
                while (line_start <= cmd.len) {
                    const nl = std.mem.indexOfScalarPos(u8, cmd, line_start, '\n') orelse cmd.len;
                    const line = std.mem.trim(u8, cmd[line_start..nl], " \t");
                    if (std.mem.eql(u8, line, delim)) {
                        i = nl;
                        found = true;
                        break;
                    }
                    if (nl >= cmd.len) break;
                    line_start = nl + 1;
                }
                if (!found) return null; // heredoc hasta el final: todo es datos
                continue;
            }
            const two = ((c == '|' or c == '&' or c == '$') and i + 1 < cmd.len and (cmd[i + 1] == c or cmd[i + 1] == '(')) or is_pipe_and;
            i += if (two) 2 else 1;
            expect_cmd = true;
            in_filter = ((c == '|' and !two) or is_pipe_and);
            skip_next = false;
            is_git = false;
            git_sub_seen = false;
            xargs_pending = false;
            xargs_skip = false;
            prev_exec = false;
            timeout_pending = false;
            pending_grepy_bin = null;
            continue;
        }
        if (c == '<' or c == '>') {
            var j = i;
            while (j < cmd.len and (cmd[j] == '<' or cmd[j] == '>' or cmd[j] == '&' or cmd[j] == '-')) : (j += 1) {}
            const op = cmd[i..j];
            if (std.mem.startsWith(u8, op, "<<") and !std.mem.startsWith(u8, op, "<<<")) {
                heredoc_delim_pending = true;
            } else {
                skip_next = true;
            }
            i = j;
            continue;
        }
        // Una palabra: comillas y escapes se consumen enteros; se guarda la
        // forma sin comillas para comparar nombres de comando.
        var n: usize = 0;
        var overflow = false;
        while (i < cmd.len) {
            const ch = cmd[i];
            if (ch == ' ' or ch == '\t' or ch == '\n' or ch == ';' or ch == '|' or ch == '&' or
                ch == '(' or ch == ')' or ch == '<' or ch == '>' or ch == '`') break;
            if (ch == '\'' or ch == '"') {
                const close = std.mem.indexOfScalarPos(u8, cmd, i + 1, ch) orelse cmd.len;
                for (cmd[i + 1 .. close]) |q| {
                    if (n < buf.len) {
                        buf[n] = q;
                        n += 1;
                    } else overflow = true;
                }
                i = @min(close + 1, cmd.len);
                continue;
            }
            if (ch == '\\' and i + 1 < cmd.len) i += 1;
            if (n < buf.len) {
                buf[n] = cmd[i];
                n += 1;
            } else overflow = true;
            i += 1;
        }
        const word = buf[0..n];
        if (heredoc_delim_pending) {
            heredoc_delim_pending = false;
            heredoc_len = @min(word.len, heredoc_delim.len);
            @memcpy(heredoc_delim[0..heredoc_len], word[0..heredoc_len]);
            heredoc_active = true;
            continue;
        }
        if (skip_next) {
            skip_next = false;
            continue;
        }
        if (overflow or word.len == 0) continue;
        if (pending_grepy_bin) |b| {
            if (isNonSearchSubcmd(b, word)) {
                pending_grepy_bin = null;
                continue;
            } else {
                return b;
            }
        }
        if (timeout_pending) {
            if (word.len > 0 and (word[0] == '-' or (word[0] >= '0' and word[0] <= '9'))) {
                continue;
            }
            timeout_pending = false;
        }
        if (expect_cmd) {
            if (std.mem.eql(u8, word, "timeout")) {
                timeout_pending = true;
                continue;
            }
            if (isAssignment(word) or inList(&cmd_prefixes, word)) continue;
            expect_cmd = false;
            is_git = std.mem.eql(u8, word, "git");
            if (!in_filter) {
                if (searchBin(word)) |b| {
                    if (std.mem.eql(u8, b, "codegraph") or std.mem.eql(u8, b, "zg")) {
                        pending_grepy_bin = b;
                        continue;
                    }
                    return b;
                }
            }
            if (std.mem.eql(u8, word, "xargs")) xargs_pending = true;
            continue;
        }
        if (prev_exec) {
            prev_exec = false;
            if (searchBin(word)) |b| return b;
        }
        if (std.mem.eql(u8, word, "-exec") or std.mem.eql(u8, word, "-execdir") or std.mem.eql(u8, word, "-ok")) {
            prev_exec = true;
            continue;
        }
        if (xargs_pending) {
            if (xargs_skip) {
                xargs_skip = false;
                continue;
            }
            if (inList(&xargs_opts_with_arg, word)) {
                xargs_skip = true;
                continue;
            }
            if (word[0] == '-') continue;
            xargs_pending = false;
            if (searchBin(word)) |b| return b;
            continue;
        }
        if (is_git and !git_sub_seen and word[0] != '-') {
            git_sub_seen = true;
            if (std.mem.eql(u8, word, "grep")) return "grep";
        }
    }
    if (pending_grepy_bin) |b| return b;
    return null;
}
