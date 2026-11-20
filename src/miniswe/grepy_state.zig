//! Estado REAL de los índices de Grepy (PLAN_GREPY_INDEXACION fase 6a).
//!
//! Antes bastaba con que `codegraph status` dijera "Files:" y hubiera nodos,
//! o con que existiera `.zvec-grep/index.zvec`: un build interrumpido se
//! aceptaba como listo y nunca se refrescaba nada. Aquí se lee lo que las
//! herramientas ya reportan (`codegraph status --json`: state, pendingRefs,
//! pendingChanges) y una huella git barata (HEAD + `git status`) decide si
//! un índice quedó viejo.
//!
//! Lo puro (parsers, clasificación, claves) va arriba; las corridas de git y
//! de archivos, abajo, separadas para poder probarlas.
const std = @import("std");
const grepy = @import("grepy.zig");

const Allocator = std.mem.Allocator;

pub const GraphStatus = struct {
    initialized: bool = false,
    files: u64 = 0,
    nodes: u64 = 0,
    project_path: []const u8 = "",
    /// "complete", "indexing"… ("" si la versión no lo reporta).
    state: []const u8 = "",
    pending_refs: u64 = 0,
    pending_added: u64 = 0,
    pending_modified: u64 = 0,
    pending_removed: u64 = 0,
    reindex_recommended: bool = false,

    pub fn pending(self: GraphStatus) u64 {
        return self.pending_added + self.pending_modified + self.pending_removed;
    }
};

fn uintField(o: std.json.ObjectMap, key: []const u8) u64 {
    const v = o.get(key) orelse return 0;
    return switch (v) {
        .integer => |n| if (n < 0) 0 else @intCast(n),
        .float => |f| if (f < 0) 0 else @intFromFloat(f),
        else => 0,
    };
}

/// `codegraph status --json`. null si la salida no es ese JSON (versión vieja
/// o un fake de test): entonces manda el parser de texto de siempre.
pub fn parseStatusJson(alloc: Allocator, text: []const u8) ?GraphStatus {
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, alloc, text[start..], .{}) catch return null;
    if (v != .object) return null;
    const o = v.object;
    const init_v = o.get("initialized") orelse return null;
    if (init_v != .bool) return null;
    var s: GraphStatus = .{ .initialized = init_v.bool };
    s.files = uintField(o, "fileCount");
    s.nodes = uintField(o, "nodeCount");
    if (o.get("projectPath")) |pp| if (pp == .string) {
        s.project_path = pp.string;
    };
    if (o.get("pendingChanges")) |pc| if (pc == .object) {
        s.pending_added = uintField(pc.object, "added");
        s.pending_modified = uintField(pc.object, "modified");
        s.pending_removed = uintField(pc.object, "removed");
    };
    if (o.get("index")) |ix| if (ix == .object) {
        if (ix.object.get("state")) |st| if (st == .string) {
            s.state = st.string;
        };
        s.pending_refs = uintField(ix.object, "pendingRefs");
        if (ix.object.get("reindexRecommended")) |r| if (r == .bool) {
            s.reindex_recommended = r.bool;
        };
    };
    return s;
}

pub const Health = enum {
    /// Al día.
    ready,
    /// Completo pero con cambios sin indexar.
    stale,
    /// Un build o sync interrumpido (state ≠ complete o referencias sin resolver).
    partial,
    /// Nunca indexado.
    missing,
    /// La base de datos no se puede leer.
    corrupt,
    /// Indexado y sin símbolos: el lenguaje no tiene gramática (Zig, YAML).
    no_symbols,
    /// El status no respondió (timeout, salida vacía).
    unreadable,
    /// Otro escritor (otra sesión, el daemon de codegraph) está sincronizando.
    busy,
};

pub fn corruptText(text: []const u8) bool {
    for ([_][]const u8{ "not a SQLite database", "file is not a database", "database disk image is malformed", "malformed" }) |n| {
        if (std.mem.indexOf(u8, text, n) != null) return true;
    }
    return false;
}

/// Salud del grafo de codegraph a partir de su status (JSON si lo hay, el
/// texto de siempre si no).
pub fn codegraphHealth(alloc: Allocator, text: []const u8, busy: bool) Health {
    if (busy) return .busy;
    // Con JSON válido manda el JSON: un "malformed" dentro de una ruta
    // (`projectPath`) no es una base corrupta.
    if (parseStatusJson(alloc, text)) |s| {
        if (!s.initialized) return .missing;
        const complete = s.state.len == 0 or std.mem.eql(u8, s.state, "complete");
        if (s.nodes == 0 and complete) return if (s.files > 0) .no_symbols else .missing;
        if (!complete or s.pending_refs > 0) return .partial;
        // `reindexRecommended` no se apaga con sync (es la versión de
        // extracción): no hace "viejo" un índice al día.
        if (s.pending() > 0) return .stale;
        return .ready;
    }
    if (corruptText(text)) return .corrupt;
    return switch (grepy.parseCodegraphStatus(text)) {
        .not_initialized => .missing,
        .inactive => .no_symbols,
        .ready => if ((grepy.parseNodeCount(text) orelse 0) == 0) .no_symbols else .ready,
        .unknown => if (std.mem.trim(u8, text, " \t\r\n").len == 0) .unreadable else .unreadable,
    };
}

/// Cambios pendientes que reporta codegraph (0 si no se sabe).
pub fn codegraphPending(alloc: Allocator, text: []const u8) u64 {
    const s = parseStatusJson(alloc, text) orelse return 0;
    return s.pending();
}

/// `codegraph status` sube por las carpetas padre buscando `.codegraph`: si el
/// `projectPath` del JSON no coincide con `root`, el índice pertenece a una
/// carpeta ancestra, no a este proyecto.
pub fn codegraphMatchesRoot(alloc: Allocator, text: []const u8, root: []const u8) bool {
    const s = parseStatusJson(alloc, text) orelse return true;
    if (s.project_path.len == 0 or root.len == 0) return true;
    const io = std.Io.Threaded.global_single_threaded.io();
    const real_pp = std.Io.Dir.cwd().realPathFileAlloc(io, s.project_path, alloc) catch std.mem.trimEnd(u8, s.project_path, "/");
    const real_root = std.Io.Dir.cwd().realPathFileAlloc(io, root, alloc) catch std.mem.trimEnd(u8, root, "/");
    return std.mem.eql(u8, std.mem.trimEnd(u8, real_pp, "/"), std.mem.trimEnd(u8, real_root, "/"));
}

// ---------------------------------------------------------------------------
// Claves y rutas.
// ---------------------------------------------------------------------------

fn hexLower(alloc: Allocator, bytes: []const u8) ![]const u8 {
    const out = try alloc.alloc(u8, bytes.len * 2);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0xf];
    }
    return out;
}

/// Carpeta del índice de semble para una raíz: sha256 de la ruta real (es
/// la clave que usa semble 0.7.1).
pub fn sembleIndexDir(alloc: Allocator, cache_dir: []const u8, real_root: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(real_root, &digest, .{});
    return std.fmt.allocPrint(alloc, "{s}/{s}/index", .{ cache_dir, try hexLower(alloc, &digest) });
}

/// Nombre corto y estable de una raíz para los archivos de Thrifty.
pub fn rootKey(alloc: Allocator, real_root: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(real_root, &digest, .{});
    return hexLower(alloc, digest[0..8]);
}

/// Huella de lo que hay en el working tree: HEAD + `git status
/// --porcelain -uall` + tamaño y mtime de cada archivo listado (un archivo
/// ya sucio que se vuelve a editar no cambia su línea de porcelain).
pub fn fingerprint(head: []const u8, porcelain: []const u8, stats: []const FileStat) u64 {
    var h = std.hash.Wyhash.init(0x6772_6570_79);
    h.update(head);
    h.update("\x00");
    h.update(porcelain);
    for (stats) |st| {
        h.update(std.mem.asBytes(&st.size));
        h.update(std.mem.asBytes(&st.mtime_ns));
    }
    return h.final();
}

pub const FileStat = struct { size: u64 = 0, mtime_ns: i128 = 0 };

/// Rutas de `git status --porcelain` (v1): `XY path` o `XY old -> new`.
/// Rutas de `git status --porcelain -z` (v1, separadas por NUL, sin comillas
/// ni escapes): `XY path\0` o, en renombres, `XY new\0old\0`.
pub fn porcelainPathsZ(alloc: Allocator, porcelain: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    var it = std.mem.splitScalar(u8, porcelain, 0);
    var skip_next = false;
    while (it.next()) |entry| {
        if (skip_next) {
            skip_next = false;
            continue;
        }
        if (entry.len < 4) continue;
        const xy = entry[0..2];
        try out.append(alloc, entry[3..]);
        if (xy[0] == 'R' or xy[0] == 'C') skip_next = true;
    }
    return out.toOwnedSlice(alloc);
}

pub fn porcelainPaths(alloc: Allocator, porcelain: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    var it = std.mem.splitScalar(u8, porcelain, '\n');
    while (it.next()) |l| {
        if (l.len < 4) continue;
        var p = std.mem.trim(u8, l[3..], " \r");
        if (std.mem.indexOf(u8, p, " -> ")) |arrow| p = p[arrow + 4 ..];
        if (p.len >= 2 and p[0] == '"' and p[p.len - 1] == '"') p = p[1 .. p.len - 1];
        if (p.len > 0) try out.append(alloc, p);
    }
    return out.toOwnedSlice(alloc);
}

pub const Stamp = struct {
    fp: u64 = 0,
    head: []const u8 = "",
    at: i64 = 0,
};

pub fn formatStamp(alloc: Allocator, s: Stamp) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{{\"fp\":\"{x}\",\"head\":\"{s}\",\"at\":{d}}}\n", .{ s.fp, s.head, s.at });
}

pub fn parseStamp(alloc: Allocator, text: []const u8) ?Stamp {
    const v = std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{}) catch return null;
    if (v != .object) return null;
    const fp_v = v.object.get("fp") orelse return null;
    if (fp_v != .string) return null;
    var s: Stamp = .{ .fp = std.fmt.parseInt(u64, fp_v.string, 16) catch return null };
    if (v.object.get("head")) |h| if (h == .string) {
        s.head = h.string;
    };
    if (v.object.get("at")) |at| if (at == .integer) {
        s.at = at.integer;
    };
    return s;
}

// ---------------------------------------------------------------------------
// Lenguajes del proyecto (qué motor de grafo hace falta).
// ---------------------------------------------------------------------------

pub const LangCounts = struct {
    /// .zig + .rs (cbm).
    cbm: u64 = 0,
    /// .ts/.tsx/.js/.jsx/.mjs/.cjs/.vue/.mts/.cts (codegraph primario).
    codegraph: u64 = 0,
    /// Todo el código que codegraph sabe leer (incluye Rust, Python, Go…).
    cg_code: u64 = 0,
    /// Todos los archivos versionados (para el aviso del primer build).
    total: u64 = 0,
    /// Extensión de código dominante ("" si ninguna pasa de 60 % de los
    /// archivos): concept pone sus archivos primero (PLAN_CONCEPT 1.4; en
    /// Thrifty 87 de 420 hits de semble eran `.py` de los evaluadores con
    /// todos los objetivos en `.zig`).
    dominant_ext: []const u8 = "",
};

/// Extensiones de código que concept sabe priorizar.
pub const code_exts = [_][]const u8{
    ".zig", ".rs",  ".ts",    ".tsx",  ".js",  ".jsx",    ".mjs", ".cjs",   ".vue", ".mts", ".cts",
    ".py",  ".go",  ".java",  ".kt",   ".cs",  ".php",    ".rb",  ".swift", ".c",   ".h",   ".cc",
    ".cpp", ".hpp", ".scala", ".dart", ".lua", ".svelte", ".ex",  ".exs",   ".clj", ".hs",  ".ml",
};

/// La extensión con ≥ 60 % de los archivos versionados, o "".
pub fn dominantExt(per_ext: []const u64, total: u64) []const u8 {
    if (total == 0) return "";
    var best: usize = 0;
    for (per_ext, 0..) |n, i| if (n > per_ext[best]) {
        best = i;
    };
    return if (per_ext[best] * 10 >= total * 6) code_exts[best] else "";
}

/// Cuenta por extensión una lista de rutas (`git ls-files` o `rg --files`).
pub fn countLangs(list: []const u8) LangCounts {
    var c: LangCounts = .{};
    var per_ext: [code_exts.len]u64 = @splat(0);
    var it = std.mem.splitScalar(u8, list, '\n');
    while (it.next()) |l0| {
        const l = std.mem.trimEnd(u8, l0, "\r");
        if (l.len == 0) continue;
        c.total += 1;
        for (code_exts, 0..) |e, i| {
            if (std.mem.endsWith(u8, l, e)) {
                per_ext[i] += 1;
                break;
            }
        }
        if (std.mem.endsWith(u8, l, ".zig") or std.mem.endsWith(u8, l, ".rs")) c.cbm += 1;
        for ([_][]const u8{ ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".vue", ".mts", ".cts" }) |e| {
            if (std.mem.endsWith(u8, l, e)) {
                c.codegraph += 1;
                break;
            }
        }
        for ([_][]const u8{ ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".vue", ".mts", ".cts", ".rs", ".py", ".go", ".java", ".kt", ".cs", ".php", ".rb", ".swift", ".c", ".h", ".cc", ".cpp", ".hpp", ".scala", ".dart", ".lua", ".svelte" }) |e| {
            if (std.mem.endsWith(u8, l, e)) {
                c.cg_code += 1;
                break;
            }
        }
    }
    c.dominant_ext = dominantExt(&per_ext, c.total);
    return c;
}

/// Motor primario del grafo según lo que hay en el proyecto.
pub fn primaryGraph(c: LangCounts, codegraph_has_symbols: bool, cbm_available: bool) grepy.GraphEngine {
    if (cbm_available and c.cbm > 0 and (c.cbm >= c.codegraph or !codegraph_has_symbols)) return .cbm;
    if (c.codegraph > 0 or codegraph_has_symbols) return .codegraph;
    if (cbm_available and c.cbm > 0) return .cbm;
    return .codegraph;
}

/// Aviso honesto del primer build: el tamaño importa (6 minutos en el
/// monorepo no son "a few seconds").
pub fn firstBuildNotice(alloc: Allocator, files: u64, concept_semble: bool, graph: grepy.GraphEngine) ![]const u8 {
    const concept_eta: []const u8 = if (!concept_semble) "" else if (files > 8000) "concept ~1 min" else "concept in seconds";
    const graph_eta: []const u8 = switch (graph) {
        .none => "",
        .cbm => if (files > 8000) "graph ~1 min" else "graph in seconds",
        .codegraph => if (files > 8000) "graph ~4-6 min" else if (files > 1500) "graph ~1 min" else "graph in seconds",
    };
    var parts: std.ArrayList(u8) = .empty;
    defer parts.deinit(alloc);
    if (concept_eta.len > 0) try parts.appendSlice(alloc, concept_eta);
    if (graph_eta.len > 0) {
        if (parts.items.len > 0) try parts.appendSlice(alloc, ", ");
        try parts.appendSlice(alloc, graph_eta);
    }
    return std.fmt.allocPrint(alloc, "Grepy: first run here ({d} files): building the indexes in the background ({s}). exact and filename work right away.", .{ files, if (parts.items.len > 0) parts.items else "a moment" });
}

// ---------------------------------------------------------------------------
// Rebuild en sombra de codegraph (pendiente #4 de Grepy.md). Medido en el
// monorepo (measure-refresh, 2026-10-31): tras un pull de 2 959 archivos,
// `codegraph sync` tardó 6.1 min (3.9 GB); un init desde cero, 3.7 min con
// un pico de 5.4 GB. Arriba de ~1 500 pendientes, init en
// `.codegraph-shadow` + rename gana, si hay memoria libre para el pico.
// ---------------------------------------------------------------------------

pub const shadow_rebuild_min_pending: u64 = 1500;
pub const shadow_rebuild_min_free: u64 = 6 * 1024 * 1024 * 1024;

/// Memoria disponible según `vm_stat` (macOS): páginas libres, inactivas,
/// especulativas y purgables por el tamaño de página del encabezado.
pub fn parseVmStatAvailable(text: []const u8) ?u64 {
    var page: u64 = 4096;
    if (std.mem.indexOf(u8, text, "page size of ")) |i| {
        const rest = text[i + "page size of ".len ..];
        const end = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
        page = std.fmt.parseInt(u64, rest[0..end], 10) catch return null;
    }
    var pages: u64 = 0;
    var found = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        for ([_][]const u8{ "Pages free:", "Pages inactive:", "Pages speculative:", "Pages purgeable:" }) |key| {
            if (std.mem.startsWith(u8, line, key)) {
                const v = std.mem.trim(u8, line[key.len..], " \t.\r");
                pages += std.fmt.parseInt(u64, v, 10) catch continue;
                found = true;
            }
        }
    }
    return if (found) pages * page else null;
}

/// `MemAvailable:` de /proc/meminfo (Linux), en bytes.
pub fn parseMemInfoAvailable(text: []const u8) ?u64 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "MemAvailable:")) continue;
        var t = std.mem.trim(u8, line["MemAvailable:".len..], " \t\r");
        if (std.mem.endsWith(u8, t, "kB")) t = std.mem.trimEnd(u8, t[0 .. t.len - 2], " ");
        const kb = std.fmt.parseInt(u64, t, 10) catch return null;
        return kb * 1024;
    }
    return null;
}

/// ¿Conviene el rebuild en sombra en vez del sync?
pub fn shadowRebuildWins(pending: u64, free_mem: ?u64, daemon_alive: bool) bool {
    if (daemon_alive) return false;
    const free = free_mem orelse return false;
    return pending >= shadow_rebuild_min_pending and free >= shadow_rebuild_min_free;
}
