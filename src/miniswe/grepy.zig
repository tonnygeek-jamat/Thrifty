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
const cbm_query = @import("grepy_cbm.zig");
const grepy_read = @import("grepy_read.zig");
const grepy_query = @import("grepy_query.zig");
const shell_lex = @import("tui/execution/shell_lex.zig");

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
    /// exact: el regex puede cruzar líneas (`rg -U`). Los formatters parten
    /// firmas y llamadas; rg de una línea pierde 38-61 % en Rust/Zig.
    multiline: bool = false,
};

/// Motor de concept. `zg` es el histórico (y el respaldo sin `uv`); semble
/// ganó el versus del 2026-10-31 (PLAN_GREPY_INDEXACION §3.1).
pub const ConceptEngine = enum { zg, semble };
/// Motor de graph de una llamada. `none`: no hay grafo para este proyecto.
pub const GraphEngine = enum(u8) { codegraph, cbm, none };

/// Dónde vive semble (instalación propia de Thrifty) y su cache.
pub const SembleSetup = struct {
    bin: []const u8 = "semble",
    /// SEMBLE_CACHE_LOCATION ("" = el default de semble).
    cache_dir: []const u8 = "",
    /// HF_HOME del modelo ("" = el default).
    hf_home: []const u8 = "",
    /// SEMBLE_MODEL_NAME ("" = el default de semble; en sesión real usa blink-code-16M-int8).
    model: []const u8 = "",
    /// Socket Unix del daemon caliente de semble ("" = desactivado / CLI directo).
    sock_path: []const u8 = "",
    /// Intérprete Python del entorno uv de semble ("" = desconocido).
    python_bin: []const u8 = "",
    /// El modelo ya está en cache: sin red (HF_HUB_OFFLINE=1).
    offline: bool = false,
};

/// codebase-memory-mcp (motor de graph para Zig y Rust).
pub const CbmSetup = struct {
    bin: []const u8 = "codebase-memory-mcp",
    /// CBM_CACHE_DIR propio de Thrifty ("" = el default).
    cache_dir: []const u8 = "",
    /// Nombre fijo del proyecto en cbm (grepy-<sha1(raiz)[:12]>).
    project: []const u8 = "",
};

/// Opciones del arnés para construir el comando. `buildCommand` (sin
/// opciones) produce exactamente los comandos históricos: los contratos que
/// fijan esas cadenas siguen valiendo; la TUI pasa lo que sabe del proyecto.
pub const BuildOptions = struct {
    /// Raíz absoluta de los índices ("" = desconocida).
    root: []const u8 = "",
    /// cwd relativo a la raíz ("" = la sesión corre en la raíz).
    cwd_rel: []const u8 = "",
    /// El arnés da forma a la salida (grepy_shape): `--sort=path` y
    /// `rg --json` en multiline.
    shaped: bool = false,
    concept: ConceptEngine = .zg,
    semble: SembleSetup = .{},
    /// Motor primario del grafo para este proyecto y qué motores están listos.
    graph_primary: GraphEngine = .codegraph,
    codegraph_ready: bool = true,
    cbm_ready: bool = false,
    cbm: CbmSetup = .{},
    /// concept no tiene motor listo (semble construye su primer índice y no
    /// hay zg): la llamada busca las palabras del query con rg y lo dice.
    concept_unavailable: bool = false,
    /// El grafo de este proyecto se está construyendo (primer arranque).
    graph_building: bool = false,
};

/// Entorno que hereda toda la sesión con Grepy activo (el `environment.env`
/// del usuario manda). codegraph honra DO_NOT_TRACK (telemetría y su
/// update-check); cualquier otra herramienta que siga la convención, también.
pub const session_env_defaults = [_][2][]const u8{.{ "DO_NOT_TRACK", "1" }};

pub fn sessionEnvDefaults() []const [2][]const u8 {
    return &session_env_defaults;
}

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

const regex_meta = "\\^$.*+?()[]{}|";

fn hasRegexMeta(q: []const u8) bool {
    for (q) |ch| {
        if (std.mem.indexOfScalar(u8, regex_meta, ch) != null) return true;
    }
    return false;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

fn isIdentStartChar(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isIdentifier(w: []const u8) bool {
    if (w.len == 0 or !isIdentStartChar(w[0])) return false;
    for (w) |c| if (!isIdentChar(c)) return false;
    return true;
}

/// camelCase, PascalCase compuesto (FooBar) o con `_`/`$`: forma de código.
/// "Foo" o "PDF" sueltas son palabras de una frase.
fn codeLikeIdent(w: []const u8) bool {
    if (!isIdentifier(w)) return false;
    if (std.mem.indexOfAny(u8, w, "_$") != null) return true;
    var uppers: usize = 0;
    var lowers: usize = 0;
    for (w) |c| {
        if (std.ascii.isUpper(c)) uppers += 1;
        if (std.ascii.isLower(c)) lowers += 1;
    }
    if (lowers == 0) return false;
    if (std.ascii.isLower(w[0])) return uppers > 0;
    return uppers >= 2;
}

const kw_ident_led = [_][]const u8{ "fn", "func", "def", "impl", "struct", "enum", "trait", "pub", "const", "let", "var", "async", "mod", "use", "#define", "#include" };
const kw_code_led = [_][]const u8{ "function", "class", "interface", "type", "new", "export", "import", "static", "public", "private", "protected", "return", "extends", "implements", "await", "module" };

fn inWordList(list: []const []const u8, w: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

fn isKeyword(w: []const u8) bool {
    return inWordList(&kw_ident_led, w) or inWordList(&kw_code_led, w);
}

/// Señales que solo tiene el código o un regex: deciden exact antes de
/// contar palabras (una frase con `|` o `fn foo` no es una idea en prosa).
/// `[...]` con forma de clase de caracteres de regex: rangos (`a-z`),
/// escapes o negación. `[WIP]` o `[x]` en una frase no cuentan.
fn regexClass(inner: []const u8) bool {
    if (inner.len == 0 or std.mem.indexOfScalar(u8, inner, ' ') != null) return false;
    if (inner[0] == '^' or std.mem.indexOfScalar(u8, inner, '\\') != null) return true;
    var k: usize = 1;
    while (k + 1 < inner.len) : (k += 1) {
        if (inner[k] == '-' and std.ascii.isAlphanumeric(inner[k - 1]) and std.ascii.isAlphanumeric(inner[k + 1])) return true;
    }
    return false;
}

/// Palabra con forma de tipo: PascalCase con minúsculas (`Foo`, `React`).
fn pascalWord(w: []const u8) bool {
    if (w.len < 2 or !std.ascii.isUpper(w[0]) or !isIdentifier(w)) return false;
    for (w[1..]) |c| if (std.ascii.isLower(c)) return true;
    return false;
}

/// Señales que solo tiene el código o un regex: deciden exact antes de
/// contar palabras (una frase con `|` o `fn foo` no es una idea en prosa).
fn strongExactSignal(q: []const u8) bool {
    const t = std.mem.trim(u8, q, " \t\r\n");
    if (t.len == 0) return false;
    // Escapes, alternancias y cuantificadores de regex.
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        const c = t[i];
        if (c == '\\' and i + 1 < t.len) return true;
        if (c == '|') return true;
        // `.*` `.+` `.?` entre algo y algo (`rate.?limit`), no el `etc.?`
        // de una pregunta.
        if (c == '.' and i > 0 and i + 2 < t.len and (t[i + 1] == '*' or t[i + 1] == '+' or t[i + 1] == '?') and
            isIdentChar(t[i - 1]) and t[i + 2] != ' ') return true;
        if (c == '[') {
            const close = std.mem.indexOfScalarPos(u8, t, i + 1, ']') orelse continue;
            if (regexClass(t[i + 1 .. close])) return true;
        }
        if (c == '{') {
            var j = i + 1;
            var digits: usize = 0;
            while (j < t.len and std.ascii.isDigit(t[j])) : (j += 1) digits += 1;
            if (digits > 0 and j < t.len and t[j] == ',') {
                j += 1;
                while (j < t.len and std.ascii.isDigit(t[j])) : (j += 1) {}
            }
            if (digits > 0 and j < t.len and t[j] == '}') return true;
        }
        // identificador pegado a `(`: una llamada o una firma.
        if (c == '(' and i > 0 and isIdentChar(t[i - 1])) return true;
        // Genérico X<Y o etiqueta <Tag.
        if (c == '<' and i + 1 < t.len and std.ascii.isAlphabetic(t[i + 1]) and (i == 0 or isIdentChar(t[i - 1]))) return true;
        // Decorador `@Injectable` (no `@deprecated` en una frase).
        if (c == '@' and i + 1 < t.len and std.ascii.isUpper(t[i + 1]) and (i == 0 or t[i - 1] == ' ')) return true;
    }
    if (t[0] == '^' or t[t.len - 1] == '$') return true;
    for ([_][]const u8{ "::", "->", "=>", "==", "!=", "&&" }) |op| {
        if (std.mem.indexOf(u8, t, op) != null) return true;
    }
    // Palabras.
    var words: [8][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, t, " \t\r\n");
    while (it.next()) |w| {
        if (n == words.len) break;
        words[n] = w;
        n += 1;
    }
    if (n >= 2 and n <= 6) {
        const first = words[0];
        const second = std.mem.trimEnd(u8, words[1], "({<:=;,");
        // Puntuación de código pegada (`class Foo{`, `new Bar(`), no comas.
        const code_punct = words[1].len > second.len and std.mem.indexOfAny(u8, words[1][second.len..], "({<:=;") != null;
        if (inWordList(&kw_ident_led, first) and isIdentifier(second)) {
            // `fn main`, `struct Foo`: sí. `use of unsafe blocks`, `let users
            // reset password`: una frase que empieza con una palabra clave.
            if (n == 2 or codeLikeIdent(second) or isKeyword(second) or code_punct) return true;
        }
        if (inWordList(&kw_code_led, first)) {
            if (isKeyword(second) or std.mem.eql(u8, second, "default") or codeLikeIdent(second) or pascalWord(second) or code_punct) return true;
        }
    }
    // `clave: valor` / `clave = valor` corto: la clave con forma de código, o
    // un valor de una sola pieza (`timeout: 30`). `Note: retry logic` no.
    if (n <= 4) {
        const colon = std.mem.indexOfAny(u8, t, ":=") orelse return false;
        const key = std.mem.trimEnd(u8, t[0..colon], " \t");
        const rest = std.mem.trimStart(u8, t[colon + 1 ..], " \t");
        const dotted = blk: {
            var parts = std.mem.splitScalar(u8, key, '.');
            var count: usize = 0;
            while (parts.next()) |part| {
                if (!isIdentifier(part)) break :blk false;
                count += 1;
            }
            break :blk count >= 2;
        };
        const single_value = rest.len > 0 and std.mem.indexOfAny(u8, rest, " \t") == null;
        if ((isIdentifier(key) or dotted) and rest.len > 0 and (codeLikeIdent(key) or dotted or single_value)) return true;
    }
    return false;
}

fn looksLikeExact(q: []const u8) bool {
    if (strongExactSignal(q)) return true;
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
    if (hasRegexMeta(q)) return true;
    // Una sola palabra sin espacios es casi siempre un identificador.
    return std.mem.indexOfScalar(u8, q, ' ') == null;
}

/// Flags que solo existen en exact: quien los manda trae texto, no una idea.
fn hasExactOnlyFlag(args: Args) bool {
    // `context: 0` es el default que algunos modelos repiten: no dice nada.
    const context = if (args.context) |n| n > 0 else false;
    return args.fixed or args.word or args.multiline or context or
        args.count or args.files or args.only_match;
}

pub fn resolveMode(args: Args) Mode {
    return switch (args.mode) {
        .auto => if (args.graph_op != null)
            .graph
        else if (hasExactOnlyFlag(args) or looksLikeExact(args.query))
            .exact
        else
            .concept,
        else => args.mode,
    };
}

fn graphOpOf(args: Args) GraphOp {
    return args.graph_op orelse default_graph_op;
}

/// `file_type` tal como llega: un tipo de rg (`zig`, `rust`) o un glob.
pub const FileType = union(enum) { type_name: []const u8, glob: []const u8 };

/// Extensiones que el modelo manda como tipo y que rg no conoce con ese
/// nombre (`rs` es `rust` para rg): se tratan como `*.ext`.
const ext_not_rg_type = [_][]const u8{ "rs", "yml", "tsx", "jsx", "mjs", "cjs", "mts", "cts", "kt", "rb", "hpp", "cc" };

/// Tipos de rg 15 que el modelo usa (rg rechaza con rc 2 un tipo que no
/// conoce: un nombre fuera de esta lista se busca como `*.ext`).
const rg_known_types = [_][]const u8{
    "zig",     "rust",   "ts",       "js",      "py",       "go",     "java", "c",     "cpp",       "cs",
    "ruby",    "php",    "swift",    "kotlin",  "scala",    "vue",    "html", "css",   "json",      "yaml",
    "toml",    "md",     "markdown", "sh",      "sql",      "xml",    "lua",  "dart",  "elixir",    "erlang",
    "haskell", "ocaml",  "r",        "perl",    "protobuf", "docker", "make", "cmake", "sass",      "less",
    "svelte",  "txt",    "lock",     "csv",     "graphql",  "jsonl",  "nix",  "tf",    "terraform", "julia",
    "objc",    "matlab", "groovy",   "clojure", "elm",      "fsharp", "vim",  "zsh",   "fish",      "ps",
    "h",       "hs",     "rb",       "py",      "ml",       "ex",
};
const type_aliases = [_]struct { from: []const u8, to: []const u8 }{
    .{ .from = "javascript", .to = "js" },  .{ .from = "typescript", .to = "ts" },
    .{ .from = "golang", .to = "go" },      .{ .from = "python", .to = "py" },
    .{ .from = "proto", .to = "protobuf" }, .{ .from = "dockerfile", .to = "docker" },
    .{ .from = "shell", .to = "sh" },       .{ .from = "bash", .to = "sh" },
    .{ .from = "c++", .to = "cpp" },        .{ .from = "csharp", .to = "cs" },
};

pub fn normalizeFileType(alloc: std.mem.Allocator, v: []const u8) !FileType {
    const s = if (v.len > 1 and v[0] == '.') v[1..] else v;
    if (std.mem.indexOfAny(u8, s, "*?[{/") != null) return .{ .glob = s };
    if (s.len != v.len) return .{ .glob = try std.fmt.allocPrint(alloc, "*.{s}", .{s}) };
    if (inWordList(&ext_not_rg_type, s)) return .{ .glob = try std.fmt.allocPrint(alloc, "*.{s}", .{s}) };
    for (type_aliases) |al| if (std.mem.eql(u8, al.from, s)) return .{ .type_name = al.to };
    if (inWordList(&rg_known_types, s)) return .{ .type_name = s };
    return .{ .glob = try std.fmt.allocPrint(alloc, "*.{s}", .{s}) };
}

/// `\n` escrito en el regex: sin -U rg lo rechaza.
fn hasNewlineEscape(q: []const u8) bool {
    if (std.mem.indexOfScalar(u8, q, '\n') != null) return true;
    var i: usize = 0;
    while (i + 1 < q.len) : (i += 1) {
        if (q[i] == '\\') {
            if (q[i + 1] == 'n') return true;
            i += 1;
        }
    }
    return false;
}

fn limitOf(args: Args) ?u32 {
    const n = args.limit orelse return null;
    return if (n == 0) null else n;
}

/// Normaliza segmentos `.` y `..` léxicamente sin tocar el sistema de archivos.
pub fn normalizeLexicalAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0) return alloc.dupe(u8, ".");
    const is_abs = path[0] == '/';
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(alloc);
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
            } else if (!is_abs) {
                try parts.append(alloc, "..");
            }
        } else {
            try parts.append(alloc, seg);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (is_abs) try out.append(alloc, '/');
    for (parts.items, 0..) |seg, i| {
        if (i > 0) try out.append(alloc, '/');
        try out.appendSlice(alloc, seg);
    }
    if (out.items.len == 0) try out.append(alloc, '.');
    return out.toOwnedSlice(alloc);
}

/// La ruta tal como la ve el motor con índice: relativa a la raíz. Una ruta
/// absoluta bajo la raíz se recorta; una relativa se prefija con el cwd
/// relativo cuando la sesión corre en una subcarpeta.
pub fn rootRelative(alloc: std.mem.Allocator, p0: []const u8, opts: BuildOptions) ![]const u8 {
    // `./src` y `src/` son `src` para los índices (un glob `./src/**` no
    // encuentra nada).
    const norm = try normalizeLexicalAlloc(alloc, p0);
    errdefer alloc.free(norm);
    if (opts.root.len > 0 and norm[0] == '/') {
        const root_norm = try normalizeLexicalAlloc(alloc, opts.root);
        defer alloc.free(root_norm);
        if (std.mem.eql(u8, norm, root_norm)) {
            alloc.free(norm);
            return alloc.dupe(u8, ".");
        }
        if (std.mem.eql(u8, root_norm, "/")) {
            const sub = try alloc.dupe(u8, norm[1..]);
            alloc.free(norm);
            return sub;
        }
        if (std.mem.startsWith(u8, norm, root_norm) and norm.len > root_norm.len and norm[root_norm.len] == '/') {
            const sub = try alloc.dupe(u8, norm[root_norm.len + 1 ..]);
            alloc.free(norm);
            return sub;
        }
    }
    if (norm[0] == '/') return norm;
    if (opts.cwd_rel.len > 0) {
        if (std.mem.eql(u8, norm, ".")) {
            alloc.free(norm);
            return normalizeLexicalAlloc(alloc, opts.cwd_rel);
        }
        const joined = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ opts.cwd_rel, norm });
        defer alloc.free(joined);
        alloc.free(norm);
        return normalizeLexicalAlloc(alloc, joined);
    }
    return norm;
}

fn exactCore(alloc: std.mem.Allocator, args: Args, opts: BuildOptions, fixed: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "rg");
    const listing = args.count or args.files;
    // Un salto de línea en el query (crudo, o `\n` en un regex) solo
    // busca con -U; sin él rg falla aun con -F.
    const multiline = args.multiline or std.mem.indexOfScalar(u8, args.query, '\n') != null or
        (!fixed and hasNewlineEscape(args.query));
    const json = opts.shaped and multiline and !listing and !args.only_match;
    if (json) {
        try out.appendSlice(alloc, " --json");
    } else if (!listing) {
        // only_match también lleva número de línea: sin él la coincidencia
        // no se puede ubicar.
        try out.appendSlice(alloc, " -n");
    }
    // Dotfiles útiles (.github, .zed) cuentan; los vendor y las líneas
    // minificadas infinitas no. Si el usuario pidió explícitamente
    // node_modules como ruta, se respeta.
    try out.appendSlice(alloc, " --hidden --max-columns=4096");
    // Orden estable: con el arnés recortando la salida, los mismos matches
    // sobreviven en cada corrida (sin costo de pared medido en el monorepo).
    // `-H --null`: la ruta siempre presente y separada por NUL, para que el
    // arnés la parta sin ambigüedad (el NUL vuelve a `:` antes del modelo).
    if (opts.shaped) try out.appendSlice(alloc, " --sort=path");
    // Con `files: true` (`rg -l`), `--null` suprime los `\n`, rompiendo
    // `| head -n {limit}` y ya no hay columnas que desambiguar.
    if (opts.shaped and !json and !args.files) try out.appendSlice(alloc, " -H --null");
    try appendVendorExcludes(alloc, &out, args.path, opts.shaped);
    if (args.count) try out.appendSlice(alloc, " -c");
    if (args.files) try out.appendSlice(alloc, " -l");
    if (args.only_match) try out.appendSlice(alloc, " -o");
    if (args.ignore_case) try out.appendSlice(alloc, " -i");
    if (args.word) try out.appendSlice(alloc, " -w");
    if (fixed) try out.appendSlice(alloc, " -F");
    if (multiline) try out.appendSlice(alloc, " -U");
    if (args.context) |n| {
        // Con multiline el contexto empuja el match fuera del corte: nunca -C.
        if (!multiline) {
            const b = try std.fmt.allocPrint(alloc, " -C {d}", .{n});
            try out.appendSlice(alloc, b);
        }
    }
    // Un glob de include manda sobre -t en rg: con include, file_type sobra.
    if (args.file_type) |t| if (args.include == null) switch (try normalizeFileType(alloc, t)) {
        .type_name => |name| {
            try out.appendSlice(alloc, " -t ");
            try out.appendSlice(alloc, try quoted(alloc, name));
        },
        .glob => |g| {
            try out.appendSlice(alloc, " --glob=");
            try out.appendSlice(alloc, try quoted(alloc, g));
        },
    };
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
    return out.items;
}

fn buildExact(alloc: std.mem.Allocator, out: *std.ArrayList(u8), args: Args, opts: BuildOptions) !void {
    const core = try exactCore(alloc, args, opts, args.fixed);
    // `--max-count` de rg es POR ARCHIVO; el contrato del tool es un
    // tope global. `head` corta la corrida completa y pipefail
    // conserva el exit 1 de "sin coincidencias". Con --json el tope lo
    // aplica el arnés (cuenta matches, no líneas de JSON).
    const json_out = std.mem.startsWith(u8, core, "rg --json");
    const head: []const u8 = if (limitOf(args)) |n| (if (json_out) "" else try std.fmt.allocPrint(alloc, " | head -n {d}", .{n})) else "";
    if (head.len > 0) try out.appendSlice(alloc, "set -o pipefail; ");
    if (args.fixed or !hasRegexMeta(args.query)) {
        try out.appendSlice(alloc, core);
        try out.appendSlice(alloc, head);
        return;
    }
    // Un regex roto (`isEnabled(`) se valida antes contra /dev/null: si rg
    // dice "regex parse error" se busca como texto literal, avisando. Un
    // error de ruta (también rc 2) no dispara el reintento.
    const literal = try exactCore(alloc, args, opts, true);
    const multiline = args.multiline or hasNewlineEscape(args.query);
    try out.appendSlice(alloc, "e=$(rg -q");
    if (multiline) try out.appendSlice(alloc, " -U");
    try out.appendSlice(alloc, " -e ");
    try out.appendSlice(alloc, try quoted(alloc, args.query));
    // Look-around y backreferences no son errores: rg los busca con PCRE2.
    try out.appendSlice(alloc, " -- /dev/null 2>&1); rc=$?; if [ $rc -eq 2 ] && printf '%s' \"$e\" | grep -q 'look-around\\|backreferences'; then ");
    try out.appendSlice(alloc, try pcreVariant(alloc, core));
    try out.appendSlice(alloc, head);
    try out.appendSlice(alloc, "; elif [ $rc -eq 2 ] && printf '%s' \"$e\" | grep -q 'regex parse error'; then printf '%s\\n' \"[Grepy: the query is not a valid regex ($(printf '%s' \"$e\" | grep '^error:' | head -n 1)); searched it as literal text (fixed: true).]\"; ");
    try out.appendSlice(alloc, literal);
    try out.appendSlice(alloc, head);
    try out.appendSlice(alloc, "; else ");
    try out.appendSlice(alloc, core);
    try out.appendSlice(alloc, head);
    try out.appendSlice(alloc, "; fi");
}

/// El mismo comando de rg con el motor PCRE2 (`-P`).
fn pcreVariant(alloc: std.mem.Allocator, core: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, core, "rg ")) return std.fmt.allocPrint(alloc, "rg -P {s}", .{core[3..]});
    return core;
}

/// Regex de rg que reconoce `q` como parte del NOMBRE del archivo (sin
/// cruzar `/`), o de la ruta si `q` trae `/`.
fn nameFilterRegex(alloc: std.mem.Allocator, q: []const u8) ![]const u8 {
    var esc: std.ArrayList(u8) = .empty;
    for (q) |ch| {
        if (std.mem.indexOfScalar(u8, regex_meta, ch) != null) try esc.append(alloc, '\\');
        try esc.append(alloc, ch);
    }
    if (std.mem.indexOfScalar(u8, q, '/') != null) return esc.items;
    return std.fmt.allocPrint(alloc, "[^/]*{s}[^/]*$", .{esc.items});
}

/// ` 'path'`, o ` -- '-path'` si empieza con `-`: rg lo leería como flag
/// (auditoría A, 2026-11-01).
fn appendPathOperand(alloc: std.mem.Allocator, out: *std.ArrayList(u8), p: []const u8) !void {
    if (std.mem.startsWith(u8, p, "-")) try out.appendSlice(alloc, " --");
    try out.append(alloc, ' ');
    try out.appendSlice(alloc, try quoted(alloc, p));
}

const shaped_noise_dirs = [_][]const u8{
    "node_modules",
    ".venv",
    "venv",
    ".zig-cache",
    "zig-cache",
    "zig-out",
    ".codegraph",
    ".codegraph-shadow",
    ".pytest_cache",
    ".mypy_cache",
    ".ruff_cache",
    ".next",
    ".nuxt",
    ".turbo",
    ".dsh-tmp",
    ".worktrees",
    ".claude/worktrees",
};

fn pathTargetsDir(path_opt: ?[]const u8, dir: []const u8) bool {
    const p0 = path_opt orelse return false;
    var p = p0;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (std.mem.eql(u8, p, dir)) return true;
    if (std.mem.startsWith(u8, p, dir) and p.len > dir.len and p[dir.len] == '/') return true;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, p, from, dir)) |at| : (from = at + 1) {
        if (at == 0 or p[at - 1] != '/') continue;
        const after = at + dir.len;
        if (after == p.len or p[after] == '/') return true;
    }
    return false;
}

fn appendVendorExcludes(alloc: std.mem.Allocator, out: *std.ArrayList(u8), path_opt: ?[]const u8, shaped: bool) !void {
    if (!shaped) {
        if (!pathTargetsDir(path_opt, "node_modules")) try out.appendSlice(alloc, " --glob='!node_modules/**'");
        try out.appendSlice(alloc, " --glob='!.git/**'");
        return;
    }
    for (shaped_noise_dirs) |dir| {
        if (pathTargetsDir(path_opt, dir)) continue;
        const g = try std.fmt.allocPrint(alloc, " --glob='!{s}/**'", .{dir});
        try out.appendSlice(alloc, g);
    }
    try out.appendSlice(alloc, " --glob='!.git/**'");
}

fn buildFilename(alloc: std.mem.Allocator, out: *std.ArrayList(u8), args: Args, opts: BuildOptions) !void {
    // En sesiones con shaping activo (`opts.shaped`), nunca se usa `-g '*q*'`
    // directo sobre `rg --files`: en ripgrep un `-g` positivo usa Override y,
    // cuando coincide con un directorio (`.venv`, `.codegraph`), ignora el
    // `.gitignore`; además, sin `--hidden` nunca entraba en `.github/`.
    // Listar primero con `--hidden --sort=path` respeta `.gitignore`, incluye
    // dotfiles legítimos y ordena determinísticamente antes de filtrar con rg.
    const glob_unsafe = std.mem.indexOfAny(u8, args.query, "[]{}*?!/\\") != null;
    const has_type_or_inc = args.file_type != null or args.include != null;
    const typed = opts.shaped or has_type_or_inc or glob_unsafe;
    if (!typed) {
        try out.appendSlice(alloc, "rg --files");
        const glob = try std.fmt.allocPrint(alloc, "*{s}*", .{args.query});
        try out.appendSlice(alloc, if (args.ignore_case) " --iglob=" else " -g ");
        try out.appendSlice(alloc, try quoted(alloc, glob));
        if (args.path) |p| try appendPathOperand(alloc, out, p);
        if (limitOf(args)) |n| {
            try out.insertSlice(alloc, 0, "set -o pipefail; ");
            const head = try std.fmt.allocPrint(alloc, " | head -n {d}", .{n});
            try out.appendSlice(alloc, head);
        }
        return;
    }
    // rg ignora -t junto a un glob de include (y devolvía archivos de
    // cualquier tipo): se listan los del tipo y se filtra el nombre aparte.
    try out.appendSlice(alloc, "set -o pipefail; rg --files");
    if (opts.shaped) {
        try out.appendSlice(alloc, " --hidden --sort=path");
        try appendVendorExcludes(alloc, out, args.path, true);
    }
    if (args.include) |g| {
        try out.appendSlice(alloc, " --glob=");
        try out.appendSlice(alloc, try quoted(alloc, g));
    } else if (args.file_type) |t| switch (try normalizeFileType(alloc, t)) {
        .type_name => |name| {
            try out.appendSlice(alloc, " -t ");
            try out.appendSlice(alloc, try quoted(alloc, name));
        },
        .glob => |g| {
            try out.appendSlice(alloc, " --glob=");
            try out.appendSlice(alloc, try quoted(alloc, g));
        },
    };
    if (args.path) |p| try appendPathOperand(alloc, out, p);
    try out.appendSlice(alloc, " | rg");
    if (args.ignore_case) try out.appendSlice(alloc, " -i");
    try out.appendSlice(alloc, " -- ");
    const filter_re = if (opts.shaped and !has_type_or_inc and !glob_unsafe)
        try regexEscape(alloc, args.query)
    else
        try nameFilterRegex(alloc, args.query);
    try out.appendSlice(alloc, try quoted(alloc, filter_re));
    if (limitOf(args)) |n| {
        const head = try std.fmt.allocPrint(alloc, " | head -n {d}", .{n});
        try out.appendSlice(alloc, head);
    }
}

/// Tope de hits de zg con `limit` (solo se midió hasta 10; ~145 B por hit).
pub const concept_limit_max: u32 = 30;

fn buildConceptZg(alloc: std.mem.Allocator, out: *std.ArrayList(u8), args: Args, opts: BuildOptions) !void {
    try out.appendSlice(alloc, "zg query");
    const ft: ?FileType = if (args.file_type) |t| try normalizeFileType(alloc, t) else null;
    if (ft) |f| switch (f) {
        .type_name => |name| {
            try out.appendSlice(alloc, " -t ");
            try out.appendSlice(alloc, try quoted(alloc, name));
        },
        .glob => {},
    };
    const path: ?[]const u8 = if (args.path) |p| try rootRelative(alloc, p, opts) else null;
    const ft_glob: ?[]const u8 = if (ft) |f| switch (f) {
        .glob => |g| g,
        .type_name => null,
    } else null;
    // zg intersecta -t con -g pero UNE varios -g: ruta, glob de tipo e
    // include van en un solo glob (si no, el filtro se ensancha).
    const name_glob: ?[]const u8 = args.include orelse ft_glob;
    if (path) |p| {
        const base = std.mem.trimEnd(u8, p, "/");
        const glob = if (name_glob) |g|
            try std.fmt.allocPrint(alloc, "{s}/**/{s}", .{ base, g })
        else
            try std.fmt.allocPrint(alloc, "{s}/**", .{base});
        try out.appendSlice(alloc, " -g ");
        try out.appendSlice(alloc, try quoted(alloc, glob));
    } else if (name_glob) |g| {
        try out.appendSlice(alloc, " -g ");
        try out.appendSlice(alloc, try quoted(alloc, g));
    }
    if (limitOf(args)) |n| {
        const b = try std.fmt.allocPrint(alloc, " --limit {d}", .{@min(n, concept_limit_max)});
        try out.appendSlice(alloc, b);
    }
    if (std.mem.startsWith(u8, args.query, "-")) {
        try out.appendSlice(alloc, " --");
    }
    try out.append(alloc, ' ');
    try out.appendSlice(alloc, try quoted(alloc, args.query));
}

const stop_words = [_][]const u8{
    "the",  "and",   "for",      "with",   "that",  "this",   "from",  "into",    "when",    "where",
    "what", "which", "while",    "does",   "doing", "done",   "are",   "was",     "were",    "been",
    "have", "has",   "had",      "will",   "would", "should", "could", "can",     "not",     "but",
    "all",  "any",   "each",     "its",    "their", "there",  "then",  "than",    "them",    "they",
    "your", "you",   "our",      "about",  "after", "before", "over",  "under",   "between", "code",
    "file", "files", "function", "method", "find",  "show",   "used",  "uses",    "using",   "make",
    "made", "gets",  "sets",     "how",    "who",   "why",    "logic", "handled", "handles", "handle",
};

/// Raíces de las palabras del query (4+ letras, sin palabras vacías, sin
/// sufijos comunes): lo que buscan el respaldo de concept y la ventana brg.
pub fn queryStems(alloc: std.mem.Allocator, q: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, q, " \t\r\n,.;:!?()[]{}\"'`/\\|<>=+*&^%$#@~");
    while (it.next()) |w0| {
        if (w0.len < 4) continue;
        const w = try std.ascii.allocLowerString(alloc, w0);
        if (inWordList(&stop_words, w)) continue;
        var stem: []const u8 = w;
        for ([_][]const u8{ "ing", "ed", "es", "s" }) |suf| {
            if (stem.len > suf.len + 3 and std.mem.endsWith(u8, stem, suf) and !std.mem.endsWith(u8, stem, "ss")) {
                stem = stem[0 .. stem.len - suf.len];
                break;
            }
        }
        const seen = for (out.items) |x| {
            if (std.mem.eql(u8, x, stem)) break true;
        } else false;
        if (!seen) try out.append(alloc, stem);
        if (out.items.len >= 8) break;
    }
    return out.items;
}

fn regexEscape(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var esc: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        if (std.mem.indexOfScalar(u8, regex_meta, ch) != null) try esc.append(alloc, '\\');
        try esc.append(alloc, ch);
    }
    return esc.items;
}

/// concept sin motor listo: los archivos que más mencionan las palabras del
/// query, con un aviso para que el modelo sepa qué recibió.
fn buildConceptFallback(alloc: std.mem.Allocator, out: *std.ArrayList(u8), args: Args) !void {
    try out.appendSlice(alloc, "printf '%s\\n' '[Grepy: the semantic index for concept is still being built in the background; these are the files that mention the words of your query most. Retry concept in a minute, or use exact.]'; ");
    const stems = try queryStems(alloc, try grepy_query.conceptEngineQuery(alloc, args.query));
    if (stems.len == 0) {
        try out.appendSlice(alloc, "true");
        return;
    }
    try out.appendSlice(alloc, "rg -i -c --hidden");
    try appendVendorExcludes(alloc, out, args.path, true);
    for (stems) |st| {
        try out.appendSlice(alloc, " -e ");
        try out.appendSlice(alloc, try quoted(alloc, try regexEscape(alloc, st)));
    }
    if (args.path) |p| {
        try out.appendSlice(alloc, " -- ");
        try out.appendSlice(alloc, try quoted(alloc, p));
    }
    try out.appendSlice(alloc, " | sort -t: -k2,2nr | head -n 10");
}

/// Líneas de snippet que se le piden a semble por hit (para el re-rank
/// léxico; el modelo no las ve).
pub const semble_snippet_lines: u32 = 10;

/// Resultados que se le piden a semble: 30 sin filtros; con `path` o
/// `file_type` se post-filtra el índice de la raíz (una sub-ruta crearía un
/// segundo índice), así que se piden más.
pub fn sembleTopK(args: Args) u32 {
    return if (args.path != null or args.file_type != null or args.include != null) 100 else 30;
}

fn appendEnvAssign(alloc: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    try out.appendSlice(alloc, key);
    try out.append(alloc, '=');
    try out.appendSlice(alloc, try quoted(alloc, value));
    try out.append(alloc, ' ');
}

/// `file_type` de documentación: semble indexa código por defecto
/// (`--content code`, la razón de que no devuelva el ruido `.md`/`.html` de
/// la era zg); quien pide `md` a propósito busca docs (PLAN_CONCEPT 3.4).
pub fn sembleContentDocs(args: Args) bool {
    const t0 = args.file_type orelse return false;
    const t = std.mem.trim(u8, if (t0.len > 1 and t0[0] == '.') t0[1..] else t0, " ");
    for ([_][]const u8{ "md", "markdown", "*.md", "rst", "txt", "mdx", "*.mdx" }) |d| if (std.mem.eql(u8, t, d)) return true;
    return false;
}

fn buildConceptSemble(alloc: std.mem.Allocator, out: *std.ArrayList(u8), args: Args, opts: BuildOptions) !void {
    const s = opts.semble;
    if (s.cache_dir.len > 0) try appendEnvAssign(alloc, out, "SEMBLE_CACHE_LOCATION", s.cache_dir);
    if (s.hf_home.len > 0) try appendEnvAssign(alloc, out, "HF_HOME", s.hf_home);
    if (s.model.len > 0) try appendEnvAssign(alloc, out, "SEMBLE_MODEL_NAME", s.model);
    if (s.offline) try out.appendSlice(alloc, "HF_HUB_OFFLINE=1 ");
    try out.appendSlice(alloc, "HF_HUB_DISABLE_TELEMETRY=1 TOKENIZERS_PARALLELISM=false ");
    try out.appendSlice(alloc, try quoted(alloc, s.bin));
    // 10 líneas de snippet por hit: no llegan al modelo (brg muestra su
    // propia línea de evidencia); alimentan el re-rank léxico de
    // `grepy_shape.parseSemble` (PLAN_CONCEPT 1.4).
    const k = try std.fmt.allocPrint(alloc, " search -k {d} --format json --max-snippet-lines {d}", .{ sembleTopK(args), semble_snippet_lines });
    try out.appendSlice(alloc, k);
    if (sembleContentDocs(args)) try out.appendSlice(alloc, " --content docs");
    try out.appendSlice(alloc, " -- ");
    // Higiene del query (PLAN_CONCEPT 1.3) + traducción léxica ES->EN si viene en español.
    try out.appendSlice(alloc, try quoted(alloc, try grepy_query.conceptEngineQuery(alloc, args.query)));
    try out.append(alloc, ' ');
    try out.appendSlice(alloc, try quoted(alloc, if (opts.root.len > 0) opts.root else "."));
}

/// El mismo comando de semble con otro `-k` (el reintento cuando los
/// duplicados se comieron más de un tercio de la lista; PLAN_CONCEPT 1.1).
pub fn withSembleK(alloc: std.mem.Allocator, cmd: []const u8, k: u32) ![]const u8 {
    const marker = " search -k ";
    const at = std.mem.indexOf(u8, cmd, marker) orelse return cmd;
    var end = at + marker.len;
    while (end < cmd.len and std.ascii.isDigit(cmd[end])) end += 1;
    return std.fmt.allocPrint(alloc, "{s}{d}{s}", .{ cmd[0 .. at + marker.len], k, cmd[end..] });
}

/// Lenguajes soportados por codebase-memory-mcp (además de Zig y Rust, cubre
/// lenguajes que codegraph no parsea como Kotlin, Swift, Lua, Elixir, Scala, Dart).
pub const cbm_exts = [_][]const u8{ ".zig", ".rs", ".kt", ".kts", ".swift", ".lua", ".ex", ".exs", ".scala", ".dart", ".gleam", ".nim" };
const codegraph_exts = [_][]const u8{ ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".vue", ".mts", ".cts" };

fn hasExt(p: []const u8, exts: []const []const u8) bool {
    for (exts) |e| if (std.mem.endsWith(u8, p, e)) return true;
    return false;
}

/// Motor de grafo de esta llamada: la extensión de la ruta (o del query en
/// `affected`) manda; si no, el primario del proyecto. Un motor que no está
/// listo nunca se elige.
pub fn graphEngineFor(args: Args, opts: BuildOptions) GraphEngine {
    const hint: ?[]const u8 = if (args.path) |p| p else if (graphOpOf(args) == .affected) args.query else null;
    if (hint) |p| {
        if (hasExt(p, &cbm_exts) and opts.cbm_ready) return .cbm;
        if (hasExt(p, &codegraph_exts) and opts.codegraph_ready) return .codegraph;
    }
    if (opts.graph_primary == .cbm and opts.cbm_ready) return .cbm;
    if (opts.codegraph_ready) return .codegraph;
    if (opts.cbm_ready) return .cbm;
    return .none;
}

/// Motor del mapa de un archivo (`graph node` con una ruta, Grepy en la
/// lectura): codegraph trae firmas, cbm inicio y fin (Zig), el nativo sale
/// del contenido actual cuando no hay índice para ese archivo.
pub const FileMapEngine = enum { codegraph, cbm, native };

/// Lo que codegraph 1.6.x indexa realmente (TS/JS/Vue, Python, Go, Rust, Java,
/// C/C++/C#, PHP, Ruby). Lenguajes como Zig, Kotlin, Swift, Lua, Elixir, Scala
/// y Dart pasan a `cbm_exts`.
const codegraph_map_exts = [_][]const u8{
    ".ts", ".tsx", ".js",   ".jsx", ".mjs", ".cjs", ".mts", ".cts", ".vue", ".py",
    ".go", ".rs",  ".java", ".c",   ".h",   ".cc",  ".cpp", ".hpp", ".cs",  ".php",
    ".rb",
};

/// `graph node` (u op omitida) con la ruta de un archivo como query: el
/// mapa de ese archivo en vez del de un símbolo.
pub fn isFileMap(args: Args) bool {
    if (resolveMode(args) != .graph) return false;
    if (args.graph_op) |op| if (op != .node) return false;
    return grepy_read.looksLikeFilePath(args.query);
}

pub fn fileMapEngineFor(args: Args, opts: BuildOptions) FileMapEngine {
    const q = std.mem.trim(u8, args.query, " ");
    if (opts.codegraph_ready and hasExt(q, &codegraph_map_exts)) return .codegraph;
    if (opts.cbm_ready and hasExt(q, &cbm_exts)) return .cbm;
    return .native;
}

fn buildFileMap(alloc: std.mem.Allocator, out: *std.ArrayList(u8), args: Args, opts: BuildOptions) !void {
    const q = std.mem.trim(u8, args.query, " ");
    switch (fileMapEngineFor(args, opts)) {
        .codegraph => {
            try out.appendSlice(alloc, "codegraph node --file ");
            try out.appendSlice(alloc, try quoted(alloc, try rootRelative(alloc, q, opts)));
            try out.appendSlice(alloc, " --symbols-only");
        },
        .cbm => try cbm_query.buildFileSymbols(alloc, out, q, opts),
        // Sin índice: el arnés arma el mapa del contenido (grepy_read).
        .native => {
            try out.appendSlice(alloc, "cat -- ");
            try out.appendSlice(alloc, try quoted(alloc, q));
        },
    }
}

fn buildGraphCodegraph(alloc: std.mem.Allocator, out: *std.ArrayList(u8), args: Args, opts: BuildOptions) !void {
    const op = graphOpOf(args);
    try out.appendSlice(alloc, "codegraph ");
    try out.appendSlice(alloc, opName(op));
    // codegraph 1.6.2 rechaza con rc 1 los flags que una op no conoce:
    // --file solo en node/callers/callees/impact; --limit solo en
    // callers/callees. `affected` recibe las rutas como posicionales.
    const takes_file = switch (op) {
        .node, .callers, .callees, .impact => true,
        .affected, .explore => false,
    };
    const takes_limit = switch (op) {
        .callers, .callees => true,
        else => false,
    };
    if (takes_file) if (args.path) |p| {
        try out.appendSlice(alloc, " --file ");
        try out.appendSlice(alloc, try quoted(alloc, try rootRelative(alloc, p, opts)));
    };
    if (takes_limit) if (limitOf(args)) |n| {
        const b = try std.fmt.allocPrint(alloc, " --limit {d}", .{n});
        try out.appendSlice(alloc, b);
    };
    const first = if (op == .affected) try rootRelative(alloc, args.query, opts) else args.query;
    // `affected` lleva 1 o 2 rutas posicionales: el `--` va antes de las dos
    // si cualquiera empieza con `-` (antes solo se miraba el query).
    const second: ?[]const u8 = if (op == .affected) if (args.path) |p| blk: {
        const rel = try rootRelative(alloc, p, opts);
        break :blk if (std.mem.eql(u8, rel, first)) null else rel;
    } else null else null;
    if (std.mem.startsWith(u8, args.query, "-") or std.mem.startsWith(u8, first, "-") or
        (if (second) |x| std.mem.startsWith(u8, x, "-") else false))
    {
        try out.appendSlice(alloc, " --");
    }
    try out.append(alloc, ' ');
    try out.appendSlice(alloc, try quoted(alloc, first));
    if (second) |x| {
        try out.append(alloc, ' ');
        try out.appendSlice(alloc, try quoted(alloc, x));
    }
}

pub fn buildCommand(alloc: std.mem.Allocator, args: Args) ![]const u8 {
    return buildCommandWith(alloc, args, .{});
}

pub fn buildCommandWith(alloc: std.mem.Allocator, args: Args, opts: BuildOptions) ![]const u8 {
    if (args.query.len == 0) return error.InvalidArgs;
    if (args.mode == .unknown) return error.InvalidMode;
    var out: std.ArrayList(u8) = .empty;
    switch (resolveMode(args)) {
        .exact => try buildExact(alloc, &out, args, opts),
        .filename => try buildFilename(alloc, &out, args, opts),
        .concept => if (opts.concept_unavailable)
            try buildConceptFallback(alloc, &out, args)
        else switch (opts.concept) {
            .zg => try buildConceptZg(alloc, &out, args, opts),
            .semble => try buildConceptSemble(alloc, &out, args, opts),
        },
        .graph => if (isFileMap(args)) try buildFileMap(alloc, &out, args, opts) else switch (graphEngineFor(args, opts)) {
            .codegraph => try buildGraphCodegraph(alloc, &out, args, opts),
            .cbm => try cbm_query.build(alloc, &out, args, opts),
            .none => try out.appendSlice(alloc, if (opts.graph_building)
                "printf '%s\\n' 'Grepy: the code graph for this project is still being built in the background (first run here, or by another Thrifty session). Use exact for callers and definitions meanwhile; graph works when it finishes.'"
            else
                "printf '%s\\n' 'Grepy: there is no code graph for this project (no supported language indexed). Use exact for callers and definitions.'"),
        },
        .auto, .unknown => return error.InvalidMode,
    }
    return out.items;
}

/// ¿`path` cae fuera de la raíz indexada? Absoluta y no bajo la raíz, o
/// relativa que sube más allá de ella (`../otro-repo`).
pub fn pathOutsideRoot(path: []const u8, root: []const u8, cwd_rel: []const u8) bool {
    if (root.len == 0) return false;
    if (path.len > 0 and path[0] == '/') {
        var stack_buf: [4096]u8 = undefined;
        var fb = std.heap.BufferFirstAllocator.init(&stack_buf, std.heap.smp_allocator);
        var arena = std.heap.ArenaAllocator.init(fb.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        const norm = normalizeLexicalAlloc(a, path) catch return true;
        const root_norm = normalizeLexicalAlloc(a, root) catch return true;
        if (std.mem.eql(u8, root_norm, "/")) return false;
        if (std.mem.eql(u8, norm, root_norm)) return false;
        return !(std.mem.startsWith(u8, norm, root_norm) and norm.len > root_norm.len and norm[root_norm.len] == '/');
    }
    if (path.len > 0 and path[0] == '~') return true;
    // Profundidad del cwd bajo la raíz contra los `..` del path.
    var depth: isize = 0;
    if (cwd_rel.len > 0) {
        var it_c = std.mem.tokenizeScalar(u8, cwd_rel, '/');
        while (it_c.next()) |_| depth += 1;
    }
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) {
            depth -= 1;
            if (depth < 0) return true;
        } else if (!std.mem.eql(u8, seg, ".")) depth += 1;
    }
    return false;
}

/// Decodifica las entidades HTML que algunos modelos (GLM) meten en el
/// query (`&lt;Toaster`). Solo si hay alguna y no hay `<`, `>` ni `"`
/// crudos (entonces el texto es literal de verdad). null = sin cambios.
pub fn decodeEntities(alloc: std.mem.Allocator, q: []const u8) !?[]const u8 {
    if (std.mem.indexOfScalar(u8, q, '&') == null) return null;
    if (std.mem.indexOfAny(u8, q, "<>\"") != null) return null;
    var out: std.ArrayList(u8) = .empty;
    var changed = false;
    var i: usize = 0;
    while (i < q.len) {
        if (q[i] == '&') {
            const semi = std.mem.indexOfScalarPos(u8, q, i + 1, ';');
            if (semi) |s| if (s - i <= 10) {
                const name = q[i + 1 .. s];
                const named = [_]struct { n: []const u8, v: []const u8 }{
                    .{ .n = "lt", .v = "<" },   .{ .n = "gt", .v = ">" },
                    .{ .n = "amp", .v = "&" },  .{ .n = "quot", .v = "\"" },
                    .{ .n = "apos", .v = "'" },
                };
                var hit: ?[]const u8 = null;
                for (named) |e| {
                    if (std.mem.eql(u8, e.n, name)) hit = e.v;
                }
                if (hit) |v| {
                    try out.appendSlice(alloc, v);
                    changed = true;
                    i = s + 1;
                    continue;
                }
                if (name.len >= 2 and name[0] == '#') {
                    const hex = name[1] == 'x' or name[1] == 'X';
                    const digits = if (hex) name[2..] else name[1..];
                    if (std.fmt.parseInt(u21, digits, if (hex) 16 else 10)) |cp| {
                        var buf: [4]u8 = undefined;
                        if (std.unicode.utf8Encode(cp, &buf)) |len| {
                            try out.appendSlice(alloc, buf[0..len]);
                            changed = true;
                            i = s + 1;
                            continue;
                        } else |_| {}
                    } else |_| {}
                }
            };
        }
        try out.append(alloc, q[i]);
        i += 1;
    }
    return if (changed) out.items else null;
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

/// Quién aprueba instalar lo que falte: el usuario ([Y/n]) o, con
/// `thrifty --yolo` (full access), nadie.
pub const InstallPolicy = enum { ask, assume_yes };

/// La respuesta ya decidida por la política, o null si hay que preguntar.
pub fn preapprovedInstall(policy: InstallPolicy) ?bool {
    return switch (policy) {
        .ask => null,
        .assume_yes => true,
    };
}

fn confirmInstall(pm: []const u8, pkg: []const u8, policy: InstallPolicy) bool {
    if (preapprovedInstall(policy)) |approved| {
        std.debug.print("Full access: installing a Grepy dependency without asking:\n  {s} install -g {s}\n", .{ pm, pkg });
        return approved;
    }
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
    return ensureBinariesWith(alloc, .ask);
}

/// Como ensureBinaries; con `.assume_yes` (full access) instala sin el
/// prompt [Y/n] y sin leer stdin.
pub fn ensureBinariesWith(alloc: std.mem.Allocator, policy: InstallPolicy) !BinaryOutcome {
    return ensureBinariesFor(alloc, policy, true);
}

/// Como ensureBinariesWith; sin `need_zg` (semble hace concept) zg no se
/// instala.
pub fn ensureBinariesFor(alloc: std.mem.Allocator, policy: InstallPolicy, need_zg: bool) !BinaryOutcome {
    const envp = try shellEnv(alloc);
    var ok = true;
    const need = [_]struct { bin: []const u8, pkg: []const u8, label: []const u8 }{
        .{ .bin = "zg", .pkg = engine_package, .label = "search engine" },
        .{ .bin = "codegraph", .pkg = graph_package, .label = "code graph" },
    };
    for (need) |item| {
        if (!need_zg and std.mem.eql(u8, item.bin, "zg")) continue;
        if (try whichShell(alloc, envp, item.bin)) continue;
        std.debug.print("Grepy is not installed \u{2014} it needs the {s} ({s}).\n", .{ item.label, item.pkg });
        const pm = packageManager(alloc, envp) catch {
            std.debug.print("Grepy install failed \u{2014} no npm, pnpm or bun on PATH.\n", .{});
            return .failed;
        };
        if (!confirmInstall(pm, item.pkg, policy)) {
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
        if (!fsutil.dirWritable(root)) return .{ .outcome = .unsupported, .files = 0 };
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
        .graph => if (isFileMap(args))
            try std.fmt.allocPrint(alloc, "graph map {s}", .{q})
        else
            try std.fmt.allocPrint(alloc, "graph {s} {s}", .{ opName(graphOpOf(args)), q }),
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

/// Comandos que buscan con un binario de búsqueda (o `git grep`) y sus
/// palabras ya sin comillas. `xargs grep`, `find -exec grep` o una
/// sustitución nunca se eximen: sus rutas no se ven en el comando.
fn isSearchSimple(words: []const shell_lex.Word) ?usize {
    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        const w = words[i].text;
        if (isAssignment(w) or inList(&cmd_prefixes, w)) continue;
        if (std.mem.eql(u8, w, "timeout")) {
            i += 1;
            while (i < words.len and words[i].text.len > 0 and (words[i].text[0] == '-' or std.ascii.isDigit(words[i].text[0]))) : (i += 1) {}
            if (i >= words.len) return null;
            i -= 1;
            continue;
        }
        break;
    }
    if (i >= words.len) return null;
    return i;
}

/// Índice de la palabra de comando: tras asignaciones, prefijos (`sudo`,
/// `nice`, `env`, `timeout`…) y las opciones de esos prefijos.
fn commandWordIndex(words: []const shell_lex.Word) ?usize {
    var i: usize = 0;
    var after_prefix = false;
    while (i < words.len) : (i += 1) {
        const w = words[i].text;
        if (isAssignment(w)) continue;
        if (inList(&cmd_prefixes, w) or std.mem.eql(u8, w, "timeout")) {
            after_prefix = true;
            continue;
        }
        if (after_prefix and w.len > 0 and (w[0] == '-' or std.ascii.isDigit(w[0]))) continue;
        break;
    }
    if (i >= words.len) return null;
    return i;
}

/// `git grep … <rev>`: busca en otra revisión, algo que Grepy no puede.
fn looksLikeRevision(w: []const u8) bool {
    if (w.len == 0 or w[0] == '-') return false;
    if (std.mem.indexOf(u8, w, "..") != null) return true;
    if (std.mem.indexOfAny(u8, w, "~^") != null) return true;
    for ([_][]const u8{ "HEAD", "FETCH_HEAD", "ORIG_HEAD", "MERGE_HEAD" }) |h| {
        if (std.mem.eql(u8, w, h)) return true;
    }
    if (std.mem.startsWith(u8, w, "origin/") or std.mem.startsWith(u8, w, "refs/") or std.mem.startsWith(u8, w, "upstream/")) return true;
    if (w.len >= 7 and w.len <= 40) {
        for (w) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
    return false;
}

fn resolveHome(alloc: std.mem.Allocator, p: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, p, "~/") or std.mem.eql(u8, p, "~")) {
        const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return p;
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ home, p[1..] });
    }
    if (std.mem.startsWith(u8, p, "$HOME/")) {
        const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return p;
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ home, p["$HOME".len..] });
    }
    return p;
}

/// Opciones que consumen el argumento siguiente, por herramienta (`-r` y
/// `-E` no llevan argumento en grep; en rg `-r` sí).
const grep_opts_with_arg = [_][]const u8{ "-e", "-f", "-m", "-A", "-B", "-C", "-d", "-D", "--regexp", "--file", "--max-count", "--after-context", "--before-context", "--context", "--include", "--exclude", "--exclude-dir", "--label", "--binary-files", "--devices", "--directories", "--color", "--colour" };
const rg_opts_with_arg = [_][]const u8{ "-e", "-f", "-m", "-A", "-B", "-C", "-g", "-t", "-T", "-r", "-M", "-E", "-j", "--regexp", "--file", "--max-count", "--after-context", "--before-context", "--context", "--glob", "--iglob", "--type", "--type-not", "--replace", "--max-columns", "--encoding", "--threads", "--max-depth", "--max-filesize", "--pre", "--pre-glob", "--sort", "--sortr", "--color", "--colors", "--engine", "--type-add", "--ignore-file", "--path-separator", "--context-separator", "--field-match-separator" };
const ag_opts_with_arg = [_][]const u8{ "-A", "-B", "-C", "-G", "-g", "-m", "--file-search-regex", "--ignore", "--ignore-dir", "--max-count", "--depth", "--pager" };

fn optsWithArg(tool: []const u8) []const []const u8 {
    if (std.mem.eql(u8, tool, "rg")) return &rg_opts_with_arg;
    if (std.mem.eql(u8, tool, "ag") or std.mem.eql(u8, tool, "ack")) return &ag_opts_with_arg;
    return &grep_opts_with_arg;
}

/// Opciones de patrón: con ellas el primer operando ya no es el patrón.
fn isPatternOpt(opt: []const u8) bool {
    return std.mem.eql(u8, opt, "-e") or std.mem.eql(u8, opt, "-f") or std.mem.eql(u8, opt, "--regexp") or std.mem.eql(u8, opt, "--file");
}

pub const Operands = struct { pattern_seen: bool, paths: []const []const u8, unsure: bool };

/// Operandos de ruta de un grep/rg/ag: salta opciones (con sus argumentos,
/// pegados `-eX` o con `=`) y el patrón. `unsure` = no se pudo clasificar
/// (una opción con argumento opcional), y entonces no se exime nada.
pub fn searchOperands(alloc: std.mem.Allocator, tool: []const u8, words: []const []const u8) !Operands {
    const with_arg = optsWithArg(tool);
    var paths: std.ArrayList([]const u8) = .empty;
    var pattern_seen = false;
    var unsure = false;
    var j: usize = 0;
    var after_dashdash = false;
    while (j < words.len) : (j += 1) {
        const w = words[j];
        if (!after_dashdash and std.mem.eql(u8, w, "--")) {
            after_dashdash = true;
            continue;
        }
        if (!after_dashdash and w.len > 1 and w[0] == '-') {
            if (std.mem.startsWith(u8, w, "--")) {
                const eq = std.mem.indexOfScalar(u8, w, '=');
                const name = if (eq) |e| w[0..e] else w;
                if (isPatternOpt(name)) pattern_seen = true;
                if (eq == null and inList(with_arg, name)) j += 1;
                // `--color` sin `=` toma un argumento opcional: ambiguo.
                if (eq == null and (std.mem.eql(u8, name, "--color") or std.mem.eql(u8, name, "--colour")) and std.mem.eql(u8, tool, "grep")) unsure = true;
                continue;
            }
            // Cortas agrupadas: `-rn`, `-eTODO`, `-A3`.
            var k: usize = 1;
            while (k < w.len) : (k += 1) {
                const opt = [_]u8{ '-', w[k] };
                if (inList(with_arg, &opt)) {
                    if (isPatternOpt(&opt)) pattern_seen = true;
                    if (k + 1 == w.len) j += 1; // el argumento es la palabra siguiente
                    break; // si no, el resto de la palabra es el argumento
                }
            }
            continue;
        }
        if (!pattern_seen) {
            pattern_seen = true;
            continue;
        }
        try paths.append(alloc, w);
    }
    return .{ .pattern_seen = pattern_seen, .paths = paths.items, .unsure = unsure };
}

fn lowerAlloc(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    return std.ascii.allocLowerString(alloc, s);
}

/// ¿`p` cae fuera de `root`? Un ancestro de la raíz (`/Users/x`, `~`, `/`)
/// la contiene: NO está fuera. En macOS el disco no distingue mayúsculas.
fn outsideRoot(alloc: std.mem.Allocator, p: []const u8, root: []const u8) !bool {
    var abs = try resolveHome(alloc, p);
    if (abs.len == 0 or abs[0] != '/') return false;
    if (root.len == 0) return false;
    abs = try normalizeLexicalAlloc(alloc, abs);
    var r: []const u8 = try normalizeLexicalAlloc(alloc, root);
    if (@import("builtin").os.tag == .macos) {
        abs = try lowerAlloc(alloc, abs);
        r = try lowerAlloc(alloc, r);
    }
    abs = std.mem.trimEnd(u8, abs, "/");
    if (abs.len == 0) return false; // "/" contiene todo
    if (std.mem.eql(u8, abs, r)) return false;
    if (std.mem.startsWith(u8, abs, r) and abs.len > r.len and abs[r.len] == '/') return false;
    if (std.mem.startsWith(u8, r, abs) and r.len > abs.len and r[abs.len] == '/') return false;
    return true;
}

/// ¿Esta búsqueda queda fuera de lo que Grepy puede atender? `git grep` con
/// una revisión, o un grep cuyos operandos de ruta caen todos fuera del
/// proyecto (logs en /tmp, ~/.config…).
fn exemptSearch(alloc: std.mem.Allocator, words: []const shell_lex.Word, start: usize, root: []const u8) !bool {
    const tool = searchBin(words[start].text) orelse blk: {
        if (std.mem.eql(u8, words[start].text, "git")) break :blk "git";
        return false;
    };
    if (std.mem.eql(u8, tool, "zg") or std.mem.eql(u8, tool, "codegraph")) return false;
    var texts: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, tool, "git")) {
        var j = start + 1;
        while (j < words.len and words[j].text.len > 0 and words[j].text[0] == '-') : (j += 1) {}
        if (j >= words.len or !std.mem.eql(u8, words[j].text, "grep")) return false;
        for (words[j + 1 ..]) |w| try texts.append(alloc, w.text);
        // El patrón (primer operando o el de -e) nunca cuenta como revisión:
        // `git grep '^import'` busca en el working tree.
        var revs: std.ArrayList([]const u8) = .empty;
        var k: usize = 0;
        var pattern_seen = false;
        while (k < texts.items.len) : (k += 1) {
            const w = texts.items[k];
            if (std.mem.eql(u8, w, "--")) break;
            if (w.len > 1 and w[0] == '-') {
                const opt = if (std.mem.indexOfScalar(u8, w, '=')) |e| w[0..e] else w;
                if (isPatternOpt(opt)) {
                    pattern_seen = true;
                    if (std.mem.indexOfScalar(u8, w, '=') == null and w.len == 2) k += 1;
                } else if (std.mem.indexOfScalar(u8, w, '=') == null and inList(&grep_opts_with_arg, opt)) k += 1;
                continue;
            }
            if (!pattern_seen) {
                pattern_seen = true;
                continue;
            }
            try revs.append(alloc, w);
        }
        for (revs.items) |r| if (looksLikeRevision(r)) return true;
        return false;
    }
    for (words[start + 1 ..]) |w| try texts.append(alloc, w.text);
    const ops = try searchOperands(alloc, tool, texts.items);
    if (ops.unsure or ops.paths.len == 0) return false;
    for (ops.paths) |p| {
        if (!try outsideRoot(alloc, p, root)) return false;
    }
    return true;
}

const scan_bins = [_][]const u8{ "sed", "gsed", "awk", "gawk", "mawk", "nawk", "perl" };

fn isGlobWord(w: shell_lex.Word) bool {
    return !w.quoted and std.mem.indexOfAny(u8, w.text, "*?[") != null;
}

/// El script de sed/awk/perl filtra por un patrón (`/re/p`, `/a/,/b/p`,
/// `$0 ~ /re/`, `print if /re/`), no por números de línea (`1,40p`) ni
/// sustituye (`s/a/b/`).
fn scriptHasPattern(tool: []const u8, script: []const u8) bool {
    const t = std.mem.trim(u8, script, " \t");
    if (t.len == 0) return false;
    if (std.mem.eql(u8, tool, "perl")) return std.mem.indexOf(u8, t, "=~") != null or std.mem.indexOfScalar(u8, t, '/') != null;
    if (std.mem.startsWith(u8, tool, "sed") or std.mem.eql(u8, tool, "gsed")) {
        if (t[0] == 's' or t[0] == 'y') return false;
        return std.mem.indexOfScalar(u8, t, '/') != null or std.mem.indexOf(u8, t, "\\|") != null;
    }
    return std.mem.indexOfScalar(u8, t, '/') != null or std.mem.indexOfScalar(u8, t, '~') != null;
}

/// `sed -n '/x/p' *.yml`, `awk '/re/' a.rs b.rs`, `perl -ne 'print if /x/' src/*`:
/// un patrón sobre VARIOS archivos (o un glob) es buscar en el repo. Sobre un
/// solo archivo es una lectura estructural y pasa; filtrar la salida de
/// otro comando (`a | sed -n '/x/p'`) también, y si todos los archivos caen
/// fuera de la raíz (logs en /tmp), Grepy no los cubre.
fn patternScanViolation(alloc: std.mem.Allocator, parsed: shell_lex.Command, root: []const u8) !?[]const u8 {
    for (parsed.simples, 0..) |simple, k| {
        const after_pipe = k > 0 and (parsed.ops[k - 1] == .pipe or parsed.ops[k - 1] == .pipe_all);
        if (after_pipe) continue;
        const ci = commandWordIndex(simple.words) orelse continue;
        const ws = simple.words;
        const w0 = ws[ci].text;
        const base = if (std.mem.lastIndexOfScalar(u8, w0, '/')) |s| w0[s + 1 ..] else w0;
        const tool = for (scan_bins) |b| {
            if (std.mem.eql(u8, base, b)) break b;
        } else continue;
        var script: ?[]const u8 = null;
        var operands: std.ArrayList(shell_lex.Word) = .empty;
        var i = ci + 1;
        var script_file = false;
        // sed y perl solo buscan con `-n` (imprimir lo que coincide); `-i`
        // y `-p` editan o transforman, no buscan.
        var flag_n = false;
        var edits = false;
        while (i < ws.len) : (i += 1) {
            const t = ws[i].text;
            if (script == null and !ws[i].quoted and t.len > 1 and t[0] == '-') {
                if (std.mem.startsWith(u8, t, "--in-place") or std.mem.startsWith(u8, t, "-i")) edits = true;
                if (t[1] != '-') {
                    for (t[1..]) |c| {
                        if (c == 'n') flag_n = true;
                        if (std.mem.eql(u8, tool, "perl") and (c == 'i' or c == 'p')) edits = true;
                    }
                }
                // Opciones que llevan valor: el script en `-e`, separador, var.
                if (std.mem.eql(u8, t, "-e") or (std.mem.eql(u8, tool, "perl") and t[t.len - 1] == 'e')) {
                    if (i + 1 < ws.len) script = ws[i + 1].text;
                    i += 1;
                } else if (std.mem.eql(u8, t, "-F") or std.mem.eql(u8, t, "-v")) {
                    i += 1;
                } else if (std.mem.eql(u8, t, "-f")) {
                    script_file = true;
                    i += 1;
                }
                continue;
            }
            if (script == null and !script_file) {
                script = t;
                continue;
            }
            try operands.append(alloc, ws[i]);
        }
        const s = script orelse continue;
        if (edits) continue;
        const needs_n = !std.mem.endsWith(u8, tool, "awk");
        if (needs_n and !flag_n) continue;
        if (!scriptHasPattern(tool, s)) continue;
        var many = operands.items.len >= 2;
        for (operands.items) |o| {
            if (isGlobWord(o)) many = true;
        }
        if (!many) continue;
        var all_outside = root.len > 0;
        for (operands.items) |o| {
            if (!try outsideRoot(alloc, o.text, root)) all_outside = false;
        }
        if (all_outside) continue;
        return tool;
    }
    return null;
}

fn shellJoin(alloc: std.mem.Allocator, words: []const shell_lex.Word) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (words, 0..) |w, k| {
        if (k > 0) try out.append(alloc, ' ');
        try out.appendSlice(alloc, try quoted(alloc, w.text));
    }
    return out.items;
}

/// Como `bashSearchViolation`, pero deja pasar lo que Grepy no puede
/// buscar: `git grep <rev>` y greps cuyas rutas caen todas fuera de `root`.
/// Lo que el lexer no analiza con seguridad (sustituciones, heredocs) sigue
/// el veredicto de siempre.
pub fn bashSearchViolationIn(alloc: std.mem.Allocator, cmd: []const u8, root: []const u8) !?[]const u8 {
    const bin = bashSearchViolation(cmd) orelse {
        // Hallazgo 4 (Grepy en la lectura): `sed`/`awk`/`perl` con un patrón
        // sobre varios archivos o un glob son un grep que no pasaba por Grepy.
        const parsed = (try shell_lex.parse(alloc, cmd)) orelse return null;
        return try patternScanViolation(alloc, parsed, root);
    };
    const parsed = (try shell_lex.parse(alloc, cmd)) orelse return bin;
    var exempt_any = false;
    for (parsed.simples, 0..) |simple, k| {
        const after_pipe = k > 0 and (parsed.ops[k - 1] == .pipe or parsed.ops[k - 1] == .pipe_all);
        // Cada comando simple pasa por el escáner de siempre (con su
        // contexto de pipe): lo que ese escáner veta y aquí no se puede
        // eximir con certeza, queda vetado.
        const one = try std.fmt.allocPrint(alloc, "{s}{s}", .{ if (after_pipe) "true | " else "", try shellJoin(alloc, simple.words) });
        // El escáner viejo no ve `sudo -E grep` ni `nice -n 5 grep` (toma la
        // opción por el comando): la palabra de comando tras los prefijos y
        // sus opciones también se clasifica.
        const flagged = bashSearchViolation(one) orelse blk: {
            if (after_pipe) continue;
            const ci = commandWordIndex(simple.words) orelse continue;
            const cw = simple.words[ci].text;
            if (searchBin(cw)) |b| {
                if (std.mem.eql(u8, b, "zg") or std.mem.eql(u8, b, "codegraph")) {
                    if (ci + 1 < simple.words.len and isNonSearchSubcmd(b, simple.words[ci + 1].text)) continue;
                }
                break :blk b;
            }
            continue;
        };
        const start = commandWordIndex(simple.words) orelse return flagged;
        const w0 = simple.words[start].text;
        const is_git_grep = std.mem.eql(u8, w0, "git");
        if (searchBin(w0) == null and !is_git_grep) return flagged; // xargs, find -exec, sudo -E…
        if (try exemptSearch(alloc, simple.words, start, root)) {
            exempt_any = true;
            continue;
        }
        return flagged;
    }
    return if (exempt_any) null else bin;
}

test "grepy shaped filename: respeta .gitignore (.venv) e incluye .github con orden estable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const shaped_cmd = try buildCommandWith(a, .{ .query = ".", .mode = .filename }, .{ .shaped = true });
    try std.testing.expect(std.mem.indexOf(u8, shaped_cmd, "--hidden --sort=path") != null);
    try std.testing.expect(std.mem.indexOf(u8, shaped_cmd, "!.venv/**") != null);
    try std.testing.expect(std.mem.indexOf(u8, shaped_cmd, "-g '*.*'") == null);

    // Si path apunta explícitamente dentro de .zig-cache, no se auto-excluye.
    const cache_scoped = try buildCommandWith(a, .{ .query = "foo", .mode = .exact, .path = ".zig-cache/tmp/abc" }, .{ .shaped = true });
    try std.testing.expect(std.mem.indexOf(u8, cache_scoped, "!.zig-cache/**") == null);
    try std.testing.expect(std.mem.indexOf(u8, cache_scoped, "!.venv/**") != null);

    // Verificación real con rg y git: .venv en .gitignore NO entra, .github/workflows/ci.yml SÍ.
    const envp = try shellEnv(a);
    const has_rg = procrun.runSession(a, &.{ "/bin/sh", "-c", "command -v rg && command -v git" }, "", envp, 5, true) catch return;
    if (has_rg.returncode != 0) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    _ = try procrun.runSession(a, &.{ "/bin/sh", "-c", "git init -q && mkdir -p .venv .github/workflows src && printf '.venv/\n' > .gitignore && printf 'x' > .venv/leak.py && printf 'name: ci\n' > .github/workflows/ci.yml && printf 'fn f() {}\n' > src/main.zig" }, root, envp, 10, true);

    const dot_cmd = try buildCommandWith(a, .{ .query = ".", .mode = .filename }, .{ .shaped = true });
    const dot_res = try procrun.runSession(a, &.{ "/bin/sh", "-c", dot_cmd }, root, envp, 10, true);
    try std.testing.expectEqual(@as(i32, 0), dot_res.returncode);
    try std.testing.expect(std.mem.indexOf(u8, dot_res.output, ".venv") == null);
    try std.testing.expect(std.mem.indexOf(u8, dot_res.output, ".github/workflows/ci.yml") != null);

    const ci_cmd = try buildCommandWith(a, .{ .query = "ci.yml", .mode = .filename }, .{ .shaped = true });
    const ci_res = try procrun.runSession(a, &.{ "/bin/sh", "-c", ci_cmd }, root, envp, 10, true);
    try std.testing.expectEqual(@as(i32, 0), ci_res.returncode);
    try std.testing.expect(std.mem.indexOf(u8, ci_res.output, ".github/workflows/ci.yml") != null);
}
