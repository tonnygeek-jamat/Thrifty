//! AIDER F3: "solo análisis" — la parte pura (sin E/S ni estado).
//!
//! Cuando el mensaje del usuario pide solo análisis ("solo análisis", "no
//! modifiques nada", "analysis only", "don't change anything"…), ese turno
//! funciona en uno de dos modos (los elige el arnés con
//! `Options.aider_analysis_veto`):
//! - **Aviso (el default, decisión del usuario 2026-11-01):** la nota del
//!   turno lleva `advisory_note` y nada se veta: todo corre. El veto frenaba
//!   scripts de Python que solo inspeccionaban (`python3 -c`, `python3 -
//!   <<EOF`) y, en las pruebas en vivo, sin él ningún modelo escribió. El
//!   arnés registra cada escritura que ve en ese turno: las del proyecto
//!   como `analysis_only_write` y las de afuera (un script de prueba en
//!   /tmp) aparte, como `analysis_only_outside_write` (`insideProject`).
//! - **Veto (opcional, `MSWEA_AIDER_ANALYSIS_VETO=1` en el binario):** la
//!   nota lleva `turn_note` y los comandos que escriben no corren: su
//!   observación es `veto_output`.
//! El modo sigue al último mensaje del usuario: un steering a mitad del
//! turno se vuelve a pasar por `detect` ("ok, ahora arreglalo" lo saca,
//! "solo análisis" lo pone).
//!
//! Aquí vive:
//! - `detect(texto)`: ¿el mensaje lo pide? (los dos modos)
//! - `isAllowedCommand(cmd)`: ¿este comando puede correr en ese turno? (solo
//!   el veto)
//! - `insideProject(ruta)`: ¿la ruta de un cambio de edit_watch es del
//!   proyecto? (el registro del modo aviso)
//! - `advisory_note`: lo que lee el modelo en el modo aviso (en inglés).
//! - `turn_note` / `veto_output`: lo que lee el modelo con el veto (en
//!   inglés).
//!
//! ## Regla de `detect`
//! El texto se normaliza (minúsculas, á→a, ñ→n, ’→', `don't`→`dont`,
//! `read-only`→`read only`) y se parte en palabras y cláusulas (las cortan
//! `. , ; : ! ? ¿ ¡ ( )`, los saltos de línea y los guiones largos). Los
//! bloques de código (```…```), lo que va entre backticks, los
//! identificadores (`analysis_only`, `a.zig`, `src/x`) y las opciones
//! (`--analysis-only`) son opacos: no cuentan como palabras.
//!
//! Dispara (de lo más fuerte a lo más acotado):
//! 1. "solo/solamente/únicamente/just/only + (artículo) + verbo o sustantivo
//!    de análisis" ("solo análisis", "solo responde", "just answer", "solo
//!    el análisis"), SI el "solo" abre la cláusula o lo precede una palabra
//!    de pedido (y, pero, por favor, ahora, haz, quiero, please, and…).
//!    Tras "que" el verbo tiene que ser subjuntivo ("quiero que solo
//!    analices"): "el linter que solo analiza" describe, no pide. Así "el
//!    linter solo analiza…", "the parser should only analyze…", "no solo
//!    analices" y "don't just analyze" no disparan.
//! 2. "análisis/answer + only/solamente" al final de la cláusula
//!    ("Analysis only, please.").
//! 3. Solo lectura como modo de trabajo: "read-only analysis/review", "in
//!    read-only mode", "en (modo (de)) solo lectura", "análisis de solo
//!    lectura", o "solo lectura"/"read-only" solo en su cláusula. Como
//!    atributo no: "make the field read-only", "un campo de solo lectura",
//!    "agrega un modo solo lectura".
//! 4. Negaciones SIN alcance: "no/ni/sin/don't/do not/never/without +
//!    verbo de cambio" seguido de "nada"/"anything" (o de nada más que
//!    relleno: "todavía", "por favor", "yet", "until…"), o de un objeto
//!    general (el código, el repo, los archivos, any code, the codebase);
//!    "no hagas (ningún) cambio(s)", "nada de cambios", "make no changes",
//!    "no changes" al abrir la cláusula. Con alcance no disparan: "no
//!    modifiques los tests", "sin cambios en la API", "no changes to the
//!    API", ni con excepción: "nada más", "anything else", "excepto…",
//!    "but the tests" — salvo que la excepción sea analizar ("no hagas nada
//!    más que analizar", "don't do anything but analyze").
//! Un disparo afirmativo (1–3) se cancela si en la misma cláusula, o al
//! abrir la siguiente, viene "y/and/then/luego + verbo de edición" ("solo
//! analiza y corrige", "just review and fix").
//! Clíticos de objeto ("no lo cambies", "no la toques") y "it/them" ("don't
//! change it") no esconden la negación.
//!
//! Revisión 2026-11-01: el sesgo va a NO disparar (un falso positivo
//! bloquea el pedido del usuario; un falso negativo deja lo de siempre):
//! - Un pedido de edición en CUALQUIER parte del mensaje cancela el modo:
//!   imperativo de edición (con o sin clítico: "arréglala", "hazlo",
//!   "corrígelo") al abrir una cláusula (también tras una condicional: "si
//!   encuentras la causa, arréglala") o tras y/and/then/solo/just/por favor;
//!   "¿puedes arreglarlo?", "can you fix it", "I want you to fix",
//!   "make it pass", "do it", "set up", "haz commit". No cuentan los objetos
//!   que son la respuesta ("write a summary", "crea un plan").
//! - Tras una negación (regla 4), una cláusula que abre con "solo/only/
//!   just/excepto/except + (en, el, los, the…) + algo que no es análisis" la
//!   acota: "no toques el código, solo los tests".
//!
//! ## Regla de `isAllowedCommand`
//! Se analiza con el lexer de shell de multitask (`shell_lex`); lo que no
//! sabe analizar (`$(…)`, backticks, subshells…) no corre. Los heredocs se
//! quitan antes (su cuerpo es entrada; si el delimitador no lleva comillas y
//! el cuerpo trae `$(` o backticks, no corre). Corre si CADA tramo es:
//! - una lectura según `parallel_execution.isReadOnlyBashCommand`; o
//! - un corredor de build/test/check que solo deja artefactos (cargo
//!   check/test/build/clippy/bench/doc, `cargo fmt --check`, zig build
//!   [pasos] / zig test / zig ast-check / `zig fmt --check`, go
//!   test/vet/build, npm/pnpm/yarn/bun test o scripts test/lint/build/
//!   typecheck, `tsc --noEmit`, pytest, swift build/test, make test/check…)
//!   sin opciones que reescriban fuentes (`--fix`, `--write`, `-u`, `cargo
//!   fmt` sin `--check`, pasos `zig build run|fmt|install:*`, `-p/--prefix`);
//! - echo/printf (sin `-v`), true/false, `cd`, `[[ ]]`, sleep, `set -e…`, `for`,
//!   `if/then/do/done/fi` y envoltorios (nohup, time, timeout, env, nice,
//!   command, xargs) alrededor de algo permitido.
//! Y ningún tramo redirige a un archivo (`>`, `>>`, `&>`, `>|`, tee) salvo
//! /dev/null (y /dev/stdout|stderr) o una ruta bajo /tmp, /private/tmp,
//! $TMPDIR o /var/folders sin `..` ni `$` tras la raíz: un log en /tmp no
//! toca el proyecto y es parte normal de analizar (`cargo test > /tmp/log
//! 2>&1`). Límite conocido: si el proyecto mismo vive bajo /tmp, una
//! redirección ahí sí lo tocaría. `&` (segundo plano) se permite: no
//! escribe por sí solo y el comando de fondo pasa la misma revisión.
//! Variables de entorno en cabeza: cualquiera salvo las que cambian qué se
//! ejecuta (PATH, LD_*, DYLD_*, GIT_*, PAGER, EDITOR, HOME, BASH_ENV…).
//! Ante la duda, false.
//!
//! Revisión 2026-11-01:
//! - Expansiones: si el MISMO comando define una variable (asignación
//!   suelta, `export`, `for`, `read`) con un valor que empieza con '-', con
//!   espacios o desconocido, usarla (`find . $F`) no corre; `${X:-…}` y
//!   compañía nunca; `set -- …` (parámetros posicionales) tampoco. `echo`
//!   puede imprimir cualquier cosa.
//! - `xargs` agrega stdin como argumentos: solo corre lectores a los que
//!   ninguna opción vuelve escritores (wc, cat, head, tail, grep, ls…).
//! - Corredores: fuera las opciones que escriben, borran o corren algo donde
//!   se diga (pytest --basetemp/--junitxml/-o/-c, go -o/-c/-exec/-toolexec/
//!   perfiles, ruff -o, `bun build`, zig --test-cmd/--cache-dir, cargo
//!   --target-dir, tsc --incremental/--build, jest/vitest --outputFile, mypy
//!   --install-types, swift --scratch-path…) y las variables que hacen lo
//!   mismo (PYTEST_*, RUSTC_WRAPPER, RUSTFLAGS, NODE_OPTIONS, GH_PAGER,
//!   GOFLAGS, npm_config_*, ZIG_*, CARGO_*, TMPDIR, CC…). Límite conocido:
//!   `cargo check/test` sin `--locked` puede refrescar Cargo.lock
//!   (metadatos, como los artefactos de target/).
const std = @import("std");
const Allocator = std.mem.Allocator;
const shell_lex = @import("../tui/execution/shell_lex.zig");
const parallel_execution = @import("../tui/execution/parallel_execution.zig");
const command_guard = @import("../tui/execution/command_guard.zig");

/// Línea para la nota del arnés del turno en que se detectó la petición, en
/// el modo POR DEFECTO (aviso, sin veto): nada se veta, así que no anuncia
/// comandos 'Not run'; pide no cambiar archivos y describir el cambio.
pub const advisory_note = "The user asked for analysis only in this message, so do not change files this turn. Reading, searching, running scripts that only inspect, builds and tests are fine; describe any change in your answer instead of making it.";

/// Línea para la nota del arnés del turno en que se detectó la petición,
/// con el veto encendido (`Options.aider_analysis_veto`, opcional).
pub const turn_note = "The user asked for analysis only in this message: commands that change files won't run this turn (they come back as 'Not run'). Reading, searching, building and running tests is fine; describe any change in your answer instead of making it.";

/// Observación de un comando vetado en un turno de solo análisis.
pub const veto_output = "Not run: the user asked for analysis only in this turn, so commands that change files don't run. Use read-only commands (or builds/tests); describe the change in your answer instead.";

/// ¿La ruta de un cambio de edit_watch es del proyecto? edit_watch la da
/// relativa al cwd del proyecto si está dentro y absoluta si está afuera
/// (con un cwd relativo, la de afuera sube: `../x`). En el modo aviso, una
/// escritura afuera (un script de prueba en /tmp) se registra aparte: no
/// cambia el proyecto (revisión 2026-11-01, F3-W1). Límite: el mismo
/// directorio escrito con otra ruta (un enlace, /tmp vs /private/tmp en
/// macOS) cuenta como afuera.
pub fn insideProject(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
    var depth: isize = 0;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            depth -= 1;
            if (depth < 0) return false;
        } else {
            depth += 1;
        }
    }
    return true;
}

// =====================================================================
// detect
// =====================================================================

/// ¿El mensaje del usuario pide solo análisis / ningún cambio? Ver la regla
/// en la cabecera del módulo.
pub fn detect(text: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const toks = tokenize(arena.allocator(), text) catch return false;
    const m = Matcher{ .toks = toks };
    // Un pedido de edición en cualquier parte del mensaje gana: el usuario
    // sí quiere cambios (revisión 2026-11-01, F3-detect-false-positives).
    if (m.editRequested()) return false;
    for (0..toks.len) |i| {
        const kind = m.triggerAt(i) orelse continue;
        // "no toques el código, solo los tests": la negación tenía alcance.
        if (kind == .negation and m.exceptionAfter(toks[i].clause)) continue;
        return true;
    }
    return false;
}

const Trigger = enum { affirm, negation };

const Tok = struct {
    text: []const u8,
    clause: u32,
};

/// Palabra que no es palabra (código, identificador, ruta, opción): ocupa
/// su lugar pero no coincide con nada.
const opaque_word = "\x00";

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn tokenize(a: Allocator, text: []const u8) ![]Tok {
    var toks: std.ArrayList(Tok) = .empty;
    var clause: u32 = 0;
    var in_fence = false;
    var in_inline = false;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\n') {
            clause += 1;
            i += 1;
            continue;
        }
        if (isSpace(c)) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < text.len and !isSpace(text[i])) i += 1;
        const raw = text[start..i];
        // Bloques de código: lo de dentro no es el pedido del usuario.
        if (in_fence) {
            if (std.mem.find(u8, raw, "```") != null) {
                in_fence = false;
                clause += 1;
            }
            continue;
        }
        if (std.mem.startsWith(u8, raw, "```")) {
            if (std.mem.findPos(u8, raw, 3, "```") == null) in_fence = true;
            clause += 1;
            continue;
        }
        // Código en línea (`…`): opaco, aunque abarque varias palabras.
        const ticks = std.mem.count(u8, raw, "`");
        if (in_inline or ticks > 0) {
            try toks.append(a, .{ .text = opaque_word, .clause = clause });
            if (ticks % 2 == 1) in_inline = !in_inline;
            if (!in_inline and closesClause(try fold(a, raw))) clause += 1;
            continue;
        }
        try appendWord(a, &toks, raw, &clause);
    }
    return toks.items;
}

/// Minúsculas ASCII con las letras latinas plegadas (á→a, ñ→n, ü→u). Los
/// signos tipográficos pasan a su equivalente ASCII: ’‘→', “”«»→", ¿¡→(
/// (abren cláusula), —–…→. (la cierran). Cualquier otro carácter no ASCII
/// queda como '~' (vuelve opaca la palabra).
fn fold(a: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b < 0x80) {
            try out.append(a, std.ascii.toLower(b));
            i += 1;
            continue;
        }
        if (b == 0xC3 and i + 1 < raw.len) {
            try out.append(a, foldLatin1(raw[i + 1]));
            i += 2;
            continue;
        }
        if (b == 0xC2 and i + 1 < raw.len) {
            try out.append(a, switch (raw[i + 1]) {
                0xBF, 0xA1 => '(',
                0xAB, 0xBB => '"',
                else => '~',
            });
            i += 2;
            continue;
        }
        if (b == 0xE2 and i + 2 < raw.len and raw[i + 1] == 0x80) {
            try out.append(a, switch (raw[i + 2]) {
                0x98, 0x99 => '\'',
                0x9C, 0x9D => '"',
                0x93, 0x94, 0xA6 => '.',
                else => '~',
            });
            i += 3;
            continue;
        }
        try out.append(a, '~');
        i += 1;
        while (i < raw.len and (raw[i] & 0xC0) == 0x80) i += 1;
    }
    return out.items;
}

/// Segundo byte de una secuencia UTF-8 `C3 xx` (Latin-1 alto) → letra ASCII.
fn foldLatin1(n: u8) u8 {
    return switch (n) {
        0x80...0x85, 0xA0...0xA5 => 'a',
        0x87, 0xA7 => 'c',
        0x88...0x8B, 0xA8...0xAB => 'e',
        0x8C...0x8F, 0xAC...0xAF => 'i',
        0x91, 0xB1 => 'n',
        0x92...0x96, 0xB2...0xB6 => 'o',
        0x99...0x9C, 0xB9...0xBC => 'u',
        else => '~',
    };
}

const lead_strip = "([{\"'*_";
const trail_strip = ".,;:!?)]}\"'*_";
const trail_closes = ".,;:!?)]";

fn closesClause(f: []const u8) bool {
    var hi = f.len;
    while (hi > 0 and std.mem.findScalar(u8, trail_strip ++ "`", f[hi - 1]) != null) : (hi -= 1) {
        if (std.mem.findScalar(u8, trail_closes, f[hi - 1]) != null) return true;
    }
    return false;
}

fn appendWord(a: Allocator, toks: *std.ArrayList(Tok), raw: []const u8, clause: *u32) !void {
    const f = try fold(a, raw);
    var lo: usize = 0;
    var hi: usize = f.len;
    var opens = false;
    while (lo < hi and std.mem.findScalar(u8, lead_strip, f[lo]) != null) : (lo += 1) {
        if (f[lo] == '(' or f[lo] == '[') opens = true;
    }
    var closes = false;
    while (hi > lo and std.mem.findScalar(u8, trail_strip, f[hi - 1]) != null) : (hi -= 1) {
        if (std.mem.findScalar(u8, trail_closes, f[hi - 1]) != null) closes = true;
    }
    if (opens) clause.* += 1;
    const core = f[lo..hi];
    if (core.len > 0) try appendCore(a, toks, core, clause);
    if (closes) clause.* += 1;
}

/// Una palabra ya sin puntuación de borde. Solo letras, dígitos, apóstrofes,
/// guiones y puntuación de cláusula pegada ("nada,solo") la dejan como
/// palabra(s); cualquier otro carácter (/ . _ = ~ …) la vuelve opaca, igual
/// que empezar con '-' (una opción de CLI).
fn appendCore(a: Allocator, toks: *std.ArrayList(Tok), core: []const u8, clause: *u32) !void {
    if (core[0] == '-') return toks.append(a, .{ .text = opaque_word, .clause = clause.* });
    for (core) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or std.ascii.isDigit(ch) or
            std.mem.findScalar(u8, "'-,;!?:", ch) != null;
        if (!ok) return toks.append(a, .{ .text = opaque_word, .clause = clause.* });
    }
    var part_start: usize = 0;
    for (0..core.len + 1) |idx| {
        const boundary = idx == core.len or std.mem.findScalar(u8, ",;!?:", core[idx]) != null;
        if (!boundary) continue;
        try appendHyphenParts(a, toks, core[part_start..idx], clause.*);
        if (idx < core.len) clause.* += 1;
        part_start = idx + 1;
    }
}

fn appendHyphenParts(a: Allocator, toks: *std.ArrayList(Tok), part: []const u8, clause: u32) !void {
    var it = std.mem.splitScalar(u8, part, '-');
    while (it.next()) |piece| {
        var buf: std.ArrayList(u8) = .empty;
        for (piece) |ch| if (ch != '\'') try buf.append(a, ch);
        if (buf.items.len == 0) continue;
        if (std.mem.eql(u8, buf.items, "readonly")) {
            try toks.append(a, .{ .text = "read", .clause = clause });
            try toks.append(a, .{ .text = "only", .clause = clause });
            continue;
        }
        try toks.append(a, .{ .text = buf.items, .clause = clause });
    }
}

fn inList(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

// --- Vocabulario (ya normalizado: sin acentos, minúsculas, sin apóstrofes)

const only_words = [_][]const u8{ "solo", "solamente", "unicamente", "simplemente", "nomas", "just", "only", "simply", "merely" };

/// Palabras tras las que un "solo X" es un pedido y no una descripción.
const leads = [_][]const u8{
    "y",        "e",     "pero",     "entonces", "que",  "tu",    "usted", "ahora", "momento", "primero",
    "favor",    "porfa", "porfavor", "vez",      "hoy",  "mejor", "haz",   "hacer", "quiero",  "quisiera",
    "necesito", "pido",  "puedes",   "podrias",  "dame", "ok",    "vale",  "bueno", "oye",     "mira",
    "please",   "pls",   "plz",      "and",      "but",  "so",    "then",  "now",   "first",   "you",
    "want",     "need",  "okay",     "time",
};

const articles = [_][]const u8{ "un", "una", "el", "la", "lo", "an", "a", "the" };

/// Lo que se pide tras "solo": analizar, responder, explicar, revisar, leer.
const affirm_targets = [_][]const u8{
    "analisis",   "analiza",   "analizalo",   "analizala",   "analizalos", "analizalas",  "analizar",
    "analizarlo", "analizame", "responde",    "respondeme",  "responder",  "contesta",    "contestame",
    "contestar",  "explica",   "explicame",   "explicalo",   "explicar",   "explicacion", "revisa",
    "revisalo",   "revisala",  "revisar",     "revision",    "lee",        "leelo",       "leer",
    "dime",       "decirme",   "diagnostica", "diagnostico", "investiga",  "investigar",  "describe",
    "describeme", "describir", "evalua",      "evaluar",     "evaluacion", "opina",       "opinion",
    "comenta",    "comentame", "respuesta",   "analyze",     "analyse",    "analysis",    "analyzing",
    "analysing",  "answer",    "answering",   "explain",     "explaining", "explanation", "review",
    "reviewing",  "read",      "reading",     "look",        "looking",    "tell",        "investigate",
    "diagnose",   "diagnosis", "evaluate",    "assess",      "assessment", "report",      "inspect",
    "comment",    "respond",   "reply",
};

/// Subjuntivo ("quiero que solo analices"): tras "que", solo estos piden.
const subj_targets = [_][]const u8{
    "analices", "analicen", "analice", "respondas", "responda", "contestes", "conteste",    "expliques", "explique",
    "revises",  "revise",   "leas",    "lea",       "digas",    "diga",      "investigues", "describas", "evalues",
    "opines",   "comentes",
};

const want_verbs = [_][]const u8{ "quiero", "quisiera", "necesito", "want", "need" };
const want_fillers = [_][]const u8{ "que", "me", "lo", "la", "nos", "you", "to", "un", "una", "el", "an", "a", "the" };
const understand_words = [_][]const u8{ "entender", "saber", "comprender", "conocer", "aprender", "understand", "know", "learn" };

const post_targets = [_][]const u8{ "analysis", "analisis", "answer", "answers", "explanation", "explicacion", "review", "revision", "diagnostico", "diagnosis", "respuesta", "lectura" };
const post_only = [_][]const u8{ "only", "solamente", "unicamente", "solo" };
const ro_nouns = [_][]const u8{ "analysis", "review", "investigation", "exploration", "audit", "inspection", "pass", "session" };

const es_change_subj = [_][]const u8{
    "modifiques", "modifique",   "modifiquen", "cambies",     "cambie",       "cambien",     "toques",     "toque",
    "toquen",     "edites",      "edite",      "editen",      "escribas",     "escriba",     "escriban",   "alteres",
    "altere",     "implementes", "implemente", "implementen", "apliques",     "aplique",     "muevas",     "mueva",
    "borres",     "borre",       "elimines",   "elimine",     "agregues",     "agregue",     "anadas",     "anada",
    "arregles",   "arregle",     "corrijas",   "corrija",     "refactorices", "refactorice", "actualices", "actualice",
    "programes",
};
const es_do_subj = [_][]const u8{ "hagas", "haga", "hagan", "realices", "realice", "apliques", "aplique", "introduzcas", "introduzca" };
const es_change_inf = [_][]const u8{
    "modificar", "cambiar",  "tocar", "editar",  "escribir", "alterar",  "implementar", "aplicar",      "mover",
    "borrar",    "eliminar", "crear", "agregar", "anadir",   "arreglar", "corregir",    "refactorizar", "actualizar",
    "programar",
};
const es_do_inf = [_][]const u8{ "hacer", "realizar", "aplicar", "introducir" };

const en_change_base = [_][]const u8{ "change", "modify", "edit", "touch", "write", "alter", "implement", "fix", "update", "create", "delete", "remove", "refactor", "rewrite", "patch", "apply", "commit" };
const en_change_ger = [_][]const u8{ "changing", "modifying", "editing", "touching", "writing", "altering", "implementing", "fixing", "updating", "creating", "deleting", "removing", "refactoring", "rewriting", "patching", "applying", "committing" };
const en_do_base = [_][]const u8{ "make", "do", "apply", "want", "need", "introduce", "add" };
const en_do_ger = [_][]const u8{ "making", "doing", "applying", "introducing", "adding" };

const change_nouns = [_][]const u8{ "cambio", "cambios", "modificacion", "modificaciones", "edicion", "ediciones", "change", "changes", "edit", "edits", "modification", "modifications", "alteration", "alterations" };
const en_change_nouns = [_][]const u8{ "change", "changes", "edit", "edits", "modification", "modifications" };
const change_dets = [_][]const u8{ "ningun", "ninguna", "ningunos", "ningunas", "los", "las", "el", "la", "tus", "sus", "any", "the", "your" };

const nothing_words = [_][]const u8{ "nada", "anything" };
const exception_words = [_][]const u8{ "mas", "excepto", "salvo", "menos", "fuera", "aparte", "distinto", "diferente", "else", "except", "besides", "other", "outside", "apart", "beyond", "but" };
const analysis_verbs = [_][]const u8{
    "analizar",     "analiza",   "revisar",     "revisa",     "leer",       "lee",       "responder", "responde",
    "contestar",    "contesta",  "explicar",    "explica",    "investigar", "mirar",     "ver",       "buscar",
    "diagnosticar", "describir", "analyze",     "analyse",    "analyzing",  "analysing", "read",      "reading",
    "answer",       "answering", "explain",     "explaining", "review",     "reviewing", "look",      "looking",
    "search",       "searching", "investigate", "diagnose",   "report",     "describe",
};

const scope_preps = [_][]const u8{ "en", "a", "al", "del", "de", "sobre", "to", "in", "on", "of", "into", "within", "inside" };
const scope_dets = [_][]const u8{ "el", "la", "los", "las", "mi", "mis", "tu", "tus", "su", "sus", "este", "esta", "estos", "estas", "ningun", "ninguna", "nuestro", "cualquier", "the", "any", "my", "this", "these", "our", "your" };
const general_nouns = [_][]const u8{ "codigo", "repo", "repositorio", "proyecto", "archivos", "ficheros", "disco", "workspace", "arness", "harness", "fuentes", "codebase", "code", "repository", "project", "files", "disk", "sources", "source" };

/// Lo que puede seguir a un "no cambies nada" sin acotarlo: conjunciones,
/// "hasta…", "antes…".
const tail_links = [_][]const u8{ "y", "e", "pero", "sino", "solo", "solamente", "ni", "o", "and", "but", "just", "only", "so", "then", "nor", "or", "hasta", "until", "till", "antes", "before", "mientras", "while", "porque", "because" };

/// Relleno que no acota: "todavía", "por favor", "for now", "at all"…
const fillers = [_][]const []const u8{
    &.{"todavia"},                &.{"aun"},                   &.{"ahora"},                  &.{"porfa"},                 &.{"porfavor"},
    &.{"pls"},                    &.{"plz"},                   &.{"please"},                 &.{"yet"},                   &.{"now"},
    &.{"still"},                  &.{"whatsoever"},            &.{"hoy"},                    &.{"jamas"},                 &.{"nunca"},
    &.{"gracias"},                &.{"thanks"},                &.{ "por", "favor" },         &.{ "por", "ahora" },        &.{ "de", "momento" },
    &.{ "por", "el", "momento" }, &.{ "por", "lo", "pronto" }, &.{ "en", "absoluto" },       &.{ "at", "all" },           &.{ "for", "now" },
    &.{ "right", "now" },         &.{ "this", "time" },        &.{ "esta", "vez" },          &.{ "en", "este", "turno" }, &.{ "este", "turno" },
    &.{ "in", "this", "turn" },   &.{ "this", "turn" },        &.{ "for", "the", "moment" },
};

const edit_links = [_][]const u8{ "y", "e", "and", "then", "luego", "despues", "tambien", "also", "plus", "ademas", "pero", "but" };
const edit_imperatives = [_][]const u8{
    "corrige",     "corrigelo",     "corrigela",    "corrigelos", "arregla",  "arreglalo", "arreglala", "arreglalos",
    "implementa",  "implementalo",  "implementala", "cambia",     "cambialo", "cambiala",  "modifica",  "modificalo",
    "modificala",  "aplica",        "aplicalo",     "aplicala",   "edita",    "editalo",   "agrega",    "agregalo",
    "anade",       "anadelo",       "escribe",      "escribelo",  "crea",     "crealo",    "actualiza", "actualizalo",
    "refactoriza", "refactorizalo", "borra",        "borralo",    "elimina",  "eliminalo", "quita",     "quitalo",
    "mueve",       "renombra",      "integra",      "integralo",  "mejora",   "mejoralo",  "reemplaza", "sustituye",
    "ajusta",      "ajustalo",      "parchea",      "migra",      "instala",  "commitea",  "fix",       "implement",
    "change",      "modify",        "apply",        "edit",       "add",      "write",     "create",    "update",
    "refactor",    "delete",        "remove",       "rename",     "commit",   "patch",     "rewrite",   "replace",
    "adjust",      "integrate",     "improve",      "install",    "migrate",
};

/// Clíticos pegados a un imperativo o infinitivo ("arréglalo", "hazlo",
/// "corrígemelo", "arreglarlo").
const clitics = [_][]const u8{ "lo", "la", "los", "las", "le", "les", "me", "nos", "te", "melo", "mela", "melos", "melas", "selo", "sela", "selos", "selas", "telo", "tela", "noslo" };

/// Imperativos de edición (tú y usted). Con clítico también cuentan.
const es_edit_imperatives = [_][]const u8{
    "corrige", "arregla",   "implementa", "cambia",     "modifica",    "aplica",    "edita",   "agrega",
    "anade",   "escribe",   "crea",       "actualiza",  "refactoriza", "borra",     "elimina", "quita",
    "mueve",   "renombra",  "integra",    "mejora",     "reemplaza",   "sustituye", "ajusta",  "parchea",
    "migra",   "instala",   "commitea",   "resuelve",   "soluciona",   "configura", "limpia",  "convierte",
    "inserta", "genera",    "optimiza",   "simplifica", "revierte",    "restaura",  "repara",  "reescribe",
    "adapta",  "pon",       "deshaz",     "pushea",     "mergea",      "corrija",   "arregle", "implemente",
    "cambie",  "modifique", "agregue",    "cree",       "actualice",   "elimine",   "borre",   "escriba",
    "aplique", "resuelva",  "solucione",  "configure",
};

/// Infinitivos de edición tras "puedes/podrías": "¿puedes arreglarlo?".
const es_edit_inf = [_][]const u8{
    "modificar", "cambiar",    "editar",     "escribir", "implementar", "aplicar",   "mover",        "borrar",
    "eliminar",  "crear",      "agregar",    "anadir",   "arreglar",    "corregir",  "refactorizar", "actualizar",
    "resolver",  "solucionar", "configurar", "limpiar",  "reemplazar",  "renombrar", "migrar",       "instalar",
    "quitar",    "integrar",   "mejorar",    "reparar",  "reescribir",
};

const request_modals = [_][]const u8{ "puedes", "podrias", "puede", "podria", "pueden", "podrian" };

/// Verbos de edición en inglés (imperativo = forma base). `make`, `do`,
/// `set` y `move` tienen su propia regla.
const en_edit_verbs = [_][]const u8{
    "fix",     "implement", "change",   "modify",    "apply",   "edit",     "add",      "write",
    "create",  "update",    "refactor", "delete",    "remove",  "rename",   "commit",   "patch",
    "rewrite", "replace",   "adjust",   "integrate", "improve", "install",  "migrate",  "solve",
    "resolve", "clean",     "convert",  "configure", "insert",  "generate", "optimize", "simplify",
    "revert",  "undo",      "restore",  "push",      "merge",   "bump",     "upgrade",  "tweak",
    "repair",
};

/// Palabra previa con la que un verbo queda en posición de pedido.
const edit_positions = [_][]const u8{
    "y",      "e",        "and",  "then",    "luego",     "despues",    "tambien",     "also",  "plus",
    "ademas", "pero",     "but",  "solo",    "solamente", "unicamente", "simplemente", "just",  "only",
    "simply", "please",   "pls",  "plz",     "porfa",     "porfavor",   "favor",       "ahora", "now",
    "ya",     "entonces", "so",   "primero", "first",     "finalmente", "finally",     "tu",    "go",
    "ok",     "okay",     "vale", "bueno",
};

/// "haz commit", "haz los cambios".
const haz_objects = [_][]const u8{
    "commit",         "push",      "merge",           "rebase",     "refactor",     "deploy", "release", "fix",
    "cambio",         "cambios",   "refactorizacion", "correccion", "correcciones", "ajuste", "ajustes", "arreglo",
    "arreglos",       "migracion", "implementacion",  "change",     "changes",      "edit",   "edits",   "modificacion",
    "modificaciones",
};

/// Lo que se le pide a la RESPUESTA, no al proyecto ("write a summary",
/// "crea un plan", "make a list").
const answer_nouns = [_][]const u8{
    "summary",     "report",    "plan",           "explanation",     "list",          "overview",        "table",       "diagram",
    "analysis",    "review",    "breakdown",      "comparison",      "proposal",      "outline",         "answer",      "recap",
    "estimate",    "opinion",   "recommendation", "recommendations", "suggestions",   "resumen",         "reporte",     "informe",
    "explicacion", "lista",     "tabla",          "diagrama",        "analisis",      "revision",        "comparacion", "propuesta",
    "esquema",     "respuesta", "sumario",        "estimacion",      "recomendacion", "recomendaciones", "sugerencias",
};

/// `t` es `base` o `base` + clítico (de `list`).
fn stemWithClitic(t: []const u8, list: []const []const u8) bool {
    for (list) |base| {
        if (!std.mem.startsWith(u8, t, base)) continue;
        if (t.len == base.len or inList(t[base.len..], &clitics)) return true;
    }
    return false;
}

const Matcher = struct {
    toks: []const Tok,

    fn word(m: Matcher, i: usize, c: u32) ?[]const u8 {
        if (i >= m.toks.len or m.toks[i].clause != c) return null;
        return m.toks[i].text;
    }

    fn is(m: Matcher, i: usize, c: u32, w: []const u8) bool {
        const t = m.word(i, c) orelse return false;
        return std.mem.eql(u8, t, w);
    }

    fn isAny(m: Matcher, i: usize, c: u32, list: []const []const u8) bool {
        const t = m.word(i, c) orelse return false;
        return inList(t, list);
    }

    fn clauseStart(m: Matcher, i: usize) bool {
        return i == 0 or m.toks[i - 1].clause != m.toks[i].clause;
    }

    /// La palabra `n` lugares antes de `i`, si está en la misma cláusula.
    fn back(m: Matcher, i: usize, n: usize) ?[]const u8 {
        if (i < n or m.toks[i - n].clause != m.toks[i].clause) return null;
        return m.toks[i - n].text;
    }

    fn backIs(m: Matcher, i: usize, n: usize, w: []const u8) bool {
        const t = m.back(i, n) orelse return false;
        return std.mem.eql(u8, t, w);
    }

    fn backAny(m: Matcher, i: usize, n: usize, list: []const []const u8) bool {
        const t = m.back(i, n) orelse return false;
        return inList(t, list);
    }

    /// La palabra `i` abre un pedido: empieza la cláusula o la precede una
    /// palabra de pedido.
    fn lead(m: Matcher, i: usize) bool {
        return m.clauseStart(i) or m.backAny(i, 1, &leads);
    }

    fn triggerAt(m: Matcher, i: usize) ?Trigger {
        const c = m.toks[i].clause;
        if (m.onlyAsk(i, c) or m.onlyPost(i, c) or m.readOnly(i, c)) return .affirm;
        if (m.negatedEs(i, c) or m.negatedEn(i, c) or m.noChanges(i, c)) return .negation;
        return null;
    }

    // --- Pedidos de edición (cancelan el modo en todo el mensaje)

    /// ¿Hay en el mensaje un verbo de edición en posición de pedido?
    /// ("arréglala", "and fix it", "solo agrega tests", "Update the README",
    /// "¿puedes arreglarlo?", "can you fix it", "haz commit", "make it pass").
    fn editRequested(m: Matcher) bool {
        for (0..m.toks.len) |i| {
            if (m.editImperativeAt(i)) return true;
        }
        return false;
    }

    fn editImperativeAt(m: Matcher, i: usize) bool {
        const t = m.toks[i].text;
        const c = m.toks[i].clause;
        // Infinitivo tras "puedes/podrías…": "¿puedes arreglar el bug?".
        if (m.backAny(i, 1, &request_modals) and stemWithClitic(t, &es_edit_inf)) {
            return !m.answerObject(i + 1, c);
        }
        if (!m.editPosition(i)) return false;
        if (std.mem.eql(u8, t, "haz")) return m.hazEdits(i + 1, c);
        if (std.mem.startsWith(u8, t, "haz") and inList(t[3..], &clitics)) return true;
        if (stemWithClitic(t, &es_edit_imperatives)) return !m.answerObject(i + 1, c);
        if (std.mem.eql(u8, t, "make")) {
            if (m.isAny(i + 1, c, &.{ "no", "sure", "nothing" })) return false;
            return m.word(i + 1, c) != null and !m.answerObject(i + 1, c);
        }
        if (std.mem.eql(u8, t, "do")) return m.isAny(i + 1, c, &.{ "it", "them" });
        if (std.mem.eql(u8, t, "set")) return m.is(i + 1, c, "up");
        if (std.mem.eql(u8, t, "move")) return !m.is(i + 1, c, "on");
        if (inList(t, &en_edit_verbs)) return !m.answerObject(i + 1, c);
        return false;
    }

    /// Donde un verbo es un pedido: al abrir la cláusula o tras "y/and/then",
    /// "solo/just", "por favor", "ahora", "tú", "can/could you", "want you to".
    fn editPosition(m: Matcher, i: usize) bool {
        if (m.clauseStart(i)) return true;
        if (m.backAny(i, 1, &edit_positions)) return true;
        // "can you fix it", "could you update…" (no "would you": hipótesis).
        if (m.backIs(i, 1, "you") and m.backAny(i, 2, &.{ "can", "could" })) return true;
        // "I want you to fix…", pero no "I don't want you to change…".
        if (m.backIs(i, 1, "to") and m.backIs(i, 2, "you") and m.backAny(i, 3, &.{ "want", "need" })) {
            return !m.backAny(i, 4, &.{ "dont", "not", "never" });
        }
        return false;
    }

    /// "haz commit", "haz los cambios", "haz que pase", "haz pasar el test".
    fn hazEdits(m: Matcher, k: usize, c: u32) bool {
        var j = k;
        if (m.is(j, c, "que")) return true;
        if (m.isAny(j, c, &.{ "pasar", "funcionar", "compilar" })) return true;
        if (m.isAny(j, c, &change_dets) or m.isAny(j, c, &articles)) j += 1;
        return m.isAny(j, c, &haz_objects);
    }

    /// El objeto es la respuesta misma ("write a summary", "crea un plan",
    /// "make a list"): eso no es editar el proyecto.
    fn answerObject(m: Matcher, k: usize, c: u32) bool {
        var j = k;
        if (m.isAny(j, c, &.{ "me", "us", "nos" })) j += 1;
        if (m.isAny(j, c, &articles) or m.isAny(j, c, &.{ "unos", "unas", "some", "your", "tu", "short", "brief", "quick", "breve", "corto" })) j += 1;
        return m.isAny(j, c, &answer_nouns);
    }

    /// Tras una negación disparada en la cláusula `c`, una cláusula que abre
    /// con "solo/only/just/excepto/except + (en, el, los, the…) + algo que
    /// no es análisis" la acota: "no toques el código, solo los tests".
    fn exceptionAfter(m: Matcher, c: u32) bool {
        for (0..m.toks.len) |i| {
            if (m.toks[i].clause <= c or !m.clauseStart(i)) continue;
            const c2 = m.toks[i].clause;
            var j = i;
            while (m.isAny(j, c2, &.{ "y", "e", "pero", "and", "but" })) j += 1;
            if (m.isAny(j, c2, &.{ "excepto", "salvo", "except", "besides" })) return true;
            if (!m.isAny(j, c2, &only_words)) continue;
            j += 1;
            if (!(m.isAny(j, c2, &scope_preps) or m.isAny(j, c2, &scope_dets) or m.isAny(j, c2, &articles))) continue;
            j += 1;
            if (m.isAny(j, c2, &scope_dets) or m.isAny(j, c2, &articles)) j += 1;
            const n = m.word(j, c2) orelse continue;
            if (inList(n, &affirm_targets) or inList(n, &post_targets)) continue;
            return true;
        }
        return false;
    }

    /// 1. "solo análisis", "solo responde", "just answer", "solo quiero entender…".
    fn onlyAsk(m: Matcher, i: usize, c: u32) bool {
        const t = m.toks[i].text;
        var j: usize = undefined;
        if (inList(t, &only_words)) {
            j = i + 1;
        } else if (std.mem.eql(u8, t, "nada") and m.is(i + 1, c, "mas")) {
            j = i + 2;
        } else return false;
        if (m.isAny(j, c, &want_verbs)) {
            if (!(m.lead(i) or m.backAny(i, 1, &.{ "yo", "i" }))) return false;
            var k = j + 1;
            while (m.isAny(k, c, &want_fillers)) k += 1;
            const w = m.word(k, c) orelse return false;
            if (!(inList(w, &affirm_targets) or inList(w, &subj_targets) or inList(w, &understand_words))) return false;
            return !m.editFollows(k + 1, c);
        }
        if (!m.lead(i)) return false;
        var k = j;
        if (m.isAny(k, c, &articles)) k += 1;
        const w = m.word(k, c) orelse return false;
        if (m.backIs(i, 1, "que")) {
            if (!inList(w, &subj_targets)) return false;
        } else if (!(inList(w, &affirm_targets) or inList(w, &subj_targets))) return false;
        return !m.editFollows(k + 1, c);
    }

    /// 2. "Analysis only.", "análisis solamente".
    fn onlyPost(m: Matcher, i: usize, c: u32) bool {
        if (!m.isAny(i, c, &post_targets) or !m.isAny(i + 1, c, &post_only)) return false;
        return m.tailOk(i + 2, c) and !m.editFollows(i + 2, c);
    }

    /// 3. Solo lectura como modo de trabajo, no como atributo.
    fn readOnly(m: Matcher, i: usize, c: u32) bool {
        const t = m.toks[i].text;
        if (std.mem.eql(u8, t, "read") and m.is(i + 1, c, "only")) {
            const k = i + 2;
            if (m.isAny(k, c, &ro_nouns)) return !m.editFollows(k + 1, c);
            if (m.is(k, c, "mode") and m.backIs(i, 1, "in")) return !m.editFollows(k + 1, c);
            const steady = m.backAny(i, 1, &.{ "stay", "remain" }) or
                (m.backIs(i, 1, "it") and m.backAny(i, 2, &.{ "keep", "leave" }));
            if ((m.lead(i) or steady) and m.tailOk(k, c)) return !m.editFollows(k, c);
            return false;
        }
        if (inList(t, &.{ "solo", "solamente", "unicamente" }) and m.is(i + 1, c, "lectura")) {
            const k = i + 2;
            const framed = m.backIs(i, 1, "en") or
                (m.backIs(i, 1, "modo") and (m.backIs(i, 2, "en") or m.clauseStart(i - 1))) or
                (m.backIs(i, 1, "de") and m.backIs(i, 2, "modo") and (m.backIs(i, 3, "en") or m.clauseStart(i - 2))) or
                (m.backIs(i, 1, "de") and m.backAny(i, 2, &.{ "analisis", "revision", "auditoria" }));
            if (framed or (m.lead(i) and m.tailOk(k, c))) return !m.editFollows(k, c);
            return false;
        }
        if (std.mem.eql(u8, t, "modo") and m.backIs(i, 1, "en")) {
            var k = i + 1;
            if (m.is(k, c, "de")) k += 1;
            if (m.is(k, c, "lectura")) return !m.editFollows(k + 1, c);
        }
        return false;
    }

    /// 4 (español). "no modifiques nada", "sin cambiar nada", "no hagas
    /// ningún cambio", "nada de cambios", "no quiero cambios".
    fn negatedEs(m: Matcher, i: usize, c: u32) bool {
        const t = m.toks[i].text;
        if (std.mem.eql(u8, t, "no") or std.mem.eql(u8, t, "ni")) {
            var j = i + 1;
            if (m.isAny(j, c, &.{ "quiero", "quisiera", "necesito" }) and m.is(j + 1, c, "que")) j += 2;
            // Clíticos: de cortesía ("no me modifiques nada", "no le muevas
            // nada") y de objeto ("no lo cambies", "no se lo toques").
            var n_clitics: usize = 0;
            while (n_clitics < 2 and m.isAny(j, c, &.{ "me", "le", "les", "lo", "la", "los", "las", "nos", "te", "se" })) : (n_clitics += 1) j += 1;
            const v = m.word(j, c) orelse return false;
            if (inList(v, &es_change_subj) and m.objTail(j + 1, c)) return true;
            if (inList(v, &es_do_subj) and (m.changesTail(j + 1, c) or m.nothingTail(j + 1, c))) return true;
            if (inList(v, &.{ "quiero", "quisiera", "necesito" }) and m.changesTail(j + 1, c)) return true;
            return false;
        }
        if (std.mem.eql(u8, t, "sin")) {
            const v = m.word(i + 1, c) orelse return false;
            if (inList(v, &es_change_inf) and m.objTail(i + 2, c)) return true;
            if (inList(v, &es_do_inf) and (m.changesTail(i + 2, c) or m.nothingTail(i + 2, c))) return true;
            // "Sin cambios, por favor" sí; "quedó sin cambios" no (describe).
            return m.lead(i) and m.changesTail(i + 1, c);
        }
        if (std.mem.eql(u8, t, "nada") and m.is(i + 1, c, "de") and m.lead(i)) return m.changesTail(i + 2, c);
        return false;
    }

    /// 4 (inglés). "don't change anything", "do not make any changes",
    /// "without changing anything", "change nothing".
    fn negatedEn(m: Matcher, i: usize, c: u32) bool {
        const t = m.toks[i].text;
        var j: usize = undefined;
        var gerund = false;
        if (std.mem.eql(u8, t, "dont") or std.mem.eql(u8, t, "never")) {
            j = i + 1;
        } else if (std.mem.eql(u8, t, "do") and m.is(i + 1, c, "not")) {
            j = i + 2;
        } else if (std.mem.eql(u8, t, "without")) {
            j = i + 1;
            gerund = true;
        } else if (inList(t, &en_change_base) and m.is(i + 1, c, "nothing") and m.lead(i)) {
            return m.afterNothing(i + 2, c);
        } else return false;
        if (m.isAny(j, c, &.{ "want", "need" }) and m.is(j + 1, c, "you") and m.is(j + 2, c, "to")) j += 3;
        const v = m.word(j, c) orelse return false;
        const change: []const []const u8 = if (gerund) &en_change_ger else &en_change_base;
        const do_verbs: []const []const u8 = if (gerund) &en_do_ger else &en_do_base;
        if (inList(v, change) and m.objTail(j + 1, c)) return true;
        // "don't change it", "don't touch them": el pronombre no acota.
        if (inList(v, change) and m.isAny(j + 1, c, &.{ "it", "them" }) and m.tailOk(j + 2, c)) return true;
        if (inList(v, do_verbs) and (m.changesTail(j + 1, c) or m.nothingTail(j + 1, c))) return true;
        return false;
    }

    /// 4 (inglés). "No changes, just explain.", "make no changes".
    fn noChanges(m: Matcher, i: usize, c: u32) bool {
        const t = m.toks[i].text;
        if (std.mem.eql(u8, t, "make") and m.is(i + 1, c, "no")) return m.changesTail(i + 2, c);
        if (!std.mem.eql(u8, t, "no") or !m.lead(i)) return false;
        var k = i + 1;
        if (m.isAny(k, c, &.{ "code", "file" })) k += 1;
        if (!m.isAny(k, c, &en_change_nouns)) return false;
        return m.tailOk(k + 1, c) or m.generalScope(k + 1, c);
    }

    /// Lo que sigue a un verbo de cambio negado: "nada"/"anything", nada
    /// (fin de cláusula) o un objeto general.
    fn objTail(m: Matcher, k: usize, c: u32) bool {
        var j = k;
        while (m.isAny(j, c, &.{ "absolutamente", "realmente", "aun", "todavia" })) j += 1;
        if (m.isAny(j, c, &nothing_words)) return m.afterNothing(j + 1, c);
        if (m.is(j, c, "a") and m.is(j + 1, c, "thing")) return m.afterNothing(j + 2, c);
        if (m.tailOk(k, c)) return true;
        return m.generalScope(k, c);
    }

    fn nothingTail(m: Matcher, k: usize, c: u32) bool {
        if (!m.isAny(k, c, &nothing_words)) return false;
        return m.afterNothing(k + 1, c);
    }

    /// Tras "nada"/"anything": sin excepción ni alcance, o con un alcance
    /// general. "nada más que analizar" / "anything but analyze" sí.
    fn afterNothing(m: Matcher, k: usize, c: u32) bool {
        if (m.exceptionAt(k, c)) return m.analysisAfterException(k, c);
        return m.tailOk(k, c) or m.generalScope(k, c);
    }

    fn exceptionAt(m: Matcher, k: usize, c: u32) bool {
        const t = m.word(k, c) orelse return false;
        if (inList(t, &exception_words)) return true;
        // "sino que …" es una conjunción; "sino el README", una excepción.
        return std.mem.eql(u8, t, "sino") and !m.is(k + 1, c, "que");
    }

    fn analysisAfterException(m: Matcher, k: usize, c: u32) bool {
        var j = k + 1;
        if (m.isAny(j, c, &.{ "que", "than", "de", "for", "of" })) j += 1;
        if (m.is(j, c, "to")) j += 1;
        return m.isAny(j, c, &analysis_verbs);
    }

    /// "(ningún) cambio(s)" / "any changes" y luego nada que lo acote.
    fn changesTail(m: Matcher, k: usize, c: u32) bool {
        var j = k;
        if (m.isAny(j, c, &change_dets)) j += 1;
        if (m.is(j, c, "tipo") and m.is(j + 1, c, "de")) j += 2;
        if (m.isAny(j, c, &.{ "code", "file", "codigo" })) j += 1;
        if (!m.isAny(j, c, &change_nouns)) return false;
        return m.tailOk(j + 1, c) or m.generalScope(j + 1, c);
    }

    /// "(en) el código", "a los archivos", "the codebase", "any file":
    /// un objeto que abarca todo el proyecto, y luego fin de la cláusula.
    fn generalScope(m: Matcher, k: usize, c: u32) bool {
        var j = k;
        if (m.isAny(j, c, &scope_preps)) j += 1;
        var any_det = false;
        if (m.word(j, c)) |d| {
            if (inList(d, &scope_dets)) {
                any_det = inList(d, &.{ "ningun", "ninguna", "any", "cualquier" });
                j += 1;
            }
        }
        const n = m.word(j, c) orelse return false;
        const general = inList(n, &general_nouns) or
            (any_det and inList(n, &.{ "archivo", "fichero", "file", "linea", "line", "thing", "cosa" }));
        if (!general) return false;
        j += 1;
        if (m.isAny(j, c, &.{ "fuente", "base" })) j += 1;
        return m.tailOk(j, c);
    }

    /// Desde `k` solo queda relleno y luego el fin de la cláusula o una
    /// conjunción.
    fn tailOk(m: Matcher, k: usize, c: u32) bool {
        const j = m.skipFillers(k, c);
        const t = m.word(j, c) orelse return true;
        return inList(t, &tail_links);
    }

    fn skipFillers(m: Matcher, k: usize, c: u32) usize {
        var j = k;
        outer: while (true) {
            for (fillers) |seq| {
                if (m.seqAt(j, c, seq)) {
                    j += seq.len;
                    continue :outer;
                }
            }
            return j;
        }
    }

    fn seqAt(m: Matcher, j: usize, c: u32, seq: []const []const u8) bool {
        for (seq, 0..) |w, idx| {
            if (!m.is(j + idx, c, w)) return false;
        }
        return true;
    }

    /// Tras un pedido afirmativo, "y/and/then + verbo de edición" en la misma
    /// cláusula o al abrir la siguiente: el usuario sí quiere cambios.
    fn editFollows(m: Matcher, k: usize, c: u32) bool {
        var j = k;
        while (m.word(j, c)) |t| : (j += 1) {
            if (!inList(t, &edit_links)) continue;
            var n = j + 1;
            while (m.isAny(n, c, &edit_links)) n += 1;
            if (m.isAny(n, c, &edit_imperatives)) return true;
        }
        if (j < m.toks.len) {
            const c2 = m.toks[j].clause;
            var n = j;
            while (m.isAny(n, c2, &edit_links)) n += 1;
            if (m.isAny(n, c2, &edit_imperatives)) return true;
        }
        return false;
    }
};

// =====================================================================
// isAllowedCommand
// =====================================================================

/// ¿Puede correr este comando en un turno de solo análisis? Ver la regla en
/// la cabecera del módulo. Ante la duda, false.
pub fn isAllowedCommand(cmd: []const u8) bool {
    const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
    if (trimmed.len == 0) return false;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const flat = (stripHeredocs(a, trimmed) catch return false) orelse return false;
    const text = stripTrailingBackground(flat);
    if (text.len == 0) return false;
    if (command_guard.isDestructiveCommand(text)) return false;
    const parsed = (shell_lex.parse(a, text) catch return false) orelse return false;
    if (parsed.simples.len == 0) return false;
    if (!(expansionsSafe(a, parsed.simples) catch return false)) return false;
    for (parsed.simples) |simple| {
        if (!simpleAllowed(a, simple)) return false;
    }
    return true;
}

// --- Expansiones (revisión 2026-11-01, F3-shell-expansion-bypass)
//
// Los clasificadores leen `$F` como texto literal. Si el MISMO comando
// define F (asignación suelta, `export`, `for`, `read`) con un valor que
// empieza con '-', con espacios (se parte en palabras) o desconocido, `find
// . $F` puede ser `find . -delete`. Las del entorno del proceso no las
// controla el modelo: valen. `${X:-…}` y compañía (valores por defecto,
// recortes) nunca. `set` con parámetros posicionales lo rechaza `setAllowed`.

/// Valor que, expandido, sigue siendo un solo argumento que no es opción.
fn valueSafe(v: []const u8) bool {
    if (v.len > 0 and v[0] == '-') return false;
    return std.mem.findAny(u8, v, " \t\n$`") == null;
}

fn noteDef(a: Allocator, defs: *std.StringHashMapUnmanaged(bool), name: []const u8, safe: bool) !void {
    const gop = try defs.getOrPut(a, name);
    gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* and safe else safe;
}

fn collectDefs(a: Allocator, words_in: []const shell_lex.Word, defs: *std.StringHashMapUnmanaged(bool)) !void {
    var w = words_in;
    while (w.len > 0 and inList(w[0].text, &shell_keywords)) w = w[1..];
    if (w.len == 0) return;
    const first = w[0].text;
    // Asignaciones sueltas (sin comando): quedan para lo que sigue.
    var all_assign = true;
    for (w) |word| if (assignmentName(word.text) == null) {
        all_assign = false;
        break;
    };
    if (all_assign) {
        for (w) |word| {
            const name = assignmentName(word.text).?;
            try noteDef(a, defs, name, valueSafe(word.text[name.len + 1 ..]));
        }
        return;
    }
    const bin = commandName(first) orelse first;
    if (inList(bin, &.{ "export", "readonly", "declare", "typeset", "local" })) {
        for (w[1..]) |word| if (assignmentName(word.text)) |name| {
            try noteDef(a, defs, name, valueSafe(word.text[name.len + 1 ..]));
        };
        return;
    }
    if (std.mem.eql(u8, bin, "read")) {
        // Lo que lee viene de stdin: valor desconocido.
        for (w[1..]) |word| if (word.text.len > 0 and word.text[0] != '-') try noteDef(a, defs, word.text, false);
        return;
    }
    if (std.mem.eql(u8, first, "for") and w.len >= 2) {
        var safe = w.len >= 3 and std.mem.eql(u8, w[2].text, "in");
        if (safe) for (w[3..]) |word| {
            if (!valueSafe(word.text)) safe = false;
        };
        try noteDef(a, defs, w[1].text, safe);
    }
}

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Cada `$NOMBRE` / `${NOMBRE}` de `text` es del entorno o de una
/// definición segura; `${…}` con operadores, nunca.
fn refsSafe(text: []const u8, defs: *const std.StringHashMapUnmanaged(bool)) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '$' or i + 1 >= text.len) continue;
        const n = text[i + 1];
        if (n == '{') {
            const close = std.mem.findScalarPos(u8, text, i + 2, '}') orelse return false;
            const inner = text[i + 2 .. close];
            if (inner.len == 0) return false;
            if (allDigits(inner)) {
                i = close;
                continue;
            }
            if (!isNameStart(inner[0])) return false;
            for (inner) |ch| if (!isNameChar(ch)) return false;
            if (defs.get(inner)) |safe| if (!safe) return false;
            i = close;
            continue;
        }
        if (!isNameStart(n)) continue;
        var j = i + 1;
        while (j < text.len and isNameChar(text[j])) j += 1;
        if (defs.get(text[i + 1 .. j])) |safe| if (!safe) return false;
        i = j - 1;
    }
    return true;
}

fn expansionsSafe(a: Allocator, simples: []const shell_lex.Simple) !bool {
    var defs: std.StringHashMapUnmanaged(bool) = .empty;
    // Todas las definiciones primero: en un bucle, lo de después corre antes.
    for (simples) |s| try collectDefs(a, s.words, &defs);
    for (simples) |s| {
        for (s.redirects) |r| if (!refsSafe(r.target, &defs)) return false;
        // `echo` solo imprime, con cualquier argumento: `read x; echo $x`.
        if (echoOnly(s.words)) continue;
        for (s.words) |w| if (!refsSafe(w.text, &defs)) return false;
    }
    return true;
}

fn echoOnly(words_in: []const shell_lex.Word) bool {
    var w = words_in;
    while (w.len > 0 and inList(w[0].text, &shell_keywords)) w = w[1..];
    if (w.len == 0) return false;
    const bin = commandName(w[0].text) orelse return false;
    return std.mem.eql(u8, bin, "echo");
}

/// `set -e`, `set -euo pipefail`, `set +x`: sí. `set -- …` o palabras
/// sueltas fijan los parámetros posicionales ($1, $@): no.
fn setAllowed(args: []const shell_lex.Word) bool {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const t = args[i].text;
        if (t.len < 2 or (t[0] != '-' and t[0] != '+') or t[1] == '-') return false;
        for (t[1..]) |ch| if (!std.ascii.isAlphabetic(ch)) return false;
        // `-o nombre` (también al final de un grupo: `-euo pipefail`).
        if (t[t.len - 1] == 'o') i += 1;
    }
    return true;
}

const Heredoc = struct {
    delim: []const u8,
    strip_tabs: bool,
    /// Delimitador sin comillas: el cuerpo se expande (`$(…)` se ejecuta).
    expands: bool,
};

fn isShellMeta(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', ';', '|', '&', '<', '>', '(', ')' => true,
        else => false,
    };
}

/// Quita los cuerpos de los heredocs (`<<EOF … EOF`, `<<-'X' … X`) y deja en
/// su lugar una entrada inofensiva (`< /dev/null`): el cuerpo es solo la
/// entrada del comando, que se clasifica igual que sin él. null si un
/// heredoc no cierra, su delimitador es raro o su cuerpo (sin comillas en el
/// delimitador) trae `$(` o backticks.
fn stripHeredocs(a: Allocator, cmd: []const u8) !?[]const u8 {
    if (std.mem.find(u8, cmd, "<<") == null) return cmd;
    var out: std.ArrayList(u8) = .empty;
    var pending: std.ArrayList(Heredoc) = .empty;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < cmd.len) {
        const c = cmd[i];
        if (quote == '\'') {
            try out.append(a, c);
            if (c == '\'') quote = 0;
            i += 1;
            continue;
        }
        if (quote == '"') {
            try out.append(a, c);
            if (c == '\\' and i + 1 < cmd.len) {
                try out.append(a, cmd[i + 1]);
                i += 2;
                continue;
            }
            if (c == '"') quote = 0;
            i += 1;
            continue;
        }
        switch (c) {
            '\\' => {
                try out.append(a, c);
                if (i + 1 < cmd.len) try out.append(a, cmd[i + 1]);
                i += 2;
            },
            '\'', '"' => {
                quote = c;
                try out.append(a, c);
                i += 1;
            },
            '#' => {
                // Comentario (al inicio de una palabra): hasta el salto de línea.
                const word_start = i == 0 or std.mem.findScalar(u8, " \t\n;|&(", cmd[i - 1]) != null;
                if (word_start) {
                    while (i < cmd.len and cmd[i] != '\n') : (i += 1) try out.append(a, cmd[i]);
                } else {
                    try out.append(a, c);
                    i += 1;
                }
            },
            '<' => {
                if (i + 1 >= cmd.len or cmd[i + 1] != '<') {
                    try out.append(a, c);
                    i += 1;
                    continue;
                }
                if (i + 2 < cmd.len and cmd[i + 2] == '<') {
                    try out.appendSlice(a, "<<<");
                    i += 3;
                    continue;
                }
                i += 2;
                var strip_tabs = false;
                if (i < cmd.len and cmd[i] == '-') {
                    strip_tabs = true;
                    i += 1;
                }
                while (i < cmd.len and (cmd[i] == ' ' or cmd[i] == '\t')) i += 1;
                var delim: std.ArrayList(u8) = .empty;
                var expands = true;
                while (i < cmd.len) {
                    const d = cmd[i];
                    if (d == '\'' or d == '"') {
                        const close = std.mem.findScalarPos(u8, cmd, i + 1, d) orelse return null;
                        try delim.appendSlice(a, cmd[i + 1 .. close]);
                        expands = false;
                        i = close + 1;
                        continue;
                    }
                    if (d == '\\') {
                        expands = false;
                        if (i + 1 < cmd.len) try delim.append(a, cmd[i + 1]);
                        i += 2;
                        continue;
                    }
                    if (isShellMeta(d)) break;
                    try delim.append(a, d);
                    i += 1;
                }
                if (delim.items.len == 0 or std.mem.findScalar(u8, delim.items, '\n') != null) return null;
                try pending.append(a, .{ .delim = delim.items, .strip_tabs = strip_tabs, .expands = expands });
                try out.appendSlice(a, " < /dev/null ");
            },
            '\n' => {
                try out.append(a, '\n');
                i += 1;
                for (pending.items) |h| i = consumeBody(cmd, i, h) orelse return null;
                pending.clearRetainingCapacity();
            },
            else => {
                try out.append(a, c);
                i += 1;
            },
        }
    }
    if (pending.items.len > 0) return null;
    return out.items;
}

/// Salta el cuerpo de un heredoc que empieza en `start`: devuelve dónde
/// sigue el comando (tras la línea del delimitador) o null si no cierra.
fn consumeBody(cmd: []const u8, start: usize, h: Heredoc) ?usize {
    var i = start;
    while (i < cmd.len) {
        const end = std.mem.findScalarPos(u8, cmd, i, '\n') orelse cmd.len;
        var line = cmd[i..end];
        if (h.strip_tabs) line = std.mem.trimStart(u8, line, "\t");
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), h.delim)) return if (end < cmd.len) end + 1 else end;
        if (h.expands and (std.mem.find(u8, line, "$(") != null or std.mem.findScalar(u8, line, '`') != null)) return null;
        i = end + 1;
    }
    return null;
}

/// `cmd &` al final: el lexer no acepta un `&` final; se quita (el comando
/// de fondo se revisa igual que en primer plano).
fn stripTrailingBackground(text: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, text, " \t\r\n");
    if (t.len >= 2 and t[t.len - 1] == '&' and std.mem.findScalar(u8, "&>|", t[t.len - 2]) == null) {
        return std.mem.trimEnd(u8, t[0 .. t.len - 1], " \t");
    }
    return t;
}

fn simpleAllowed(a: Allocator, simple: shell_lex.Simple) bool {
    for (simple.redirects) |r| if (!redirectAllowed(r)) return false;
    return wordsAllowed(a, simple.words);
}

/// Redirecciones permitidas: entrada (`<`, `<<<`), duplicar descriptores
/// (`2>&1`) y escribir solo en /dev/null o en scratch (ver `scratchPath`).
fn redirectAllowed(r: shell_lex.Redirect) bool {
    const op = r.op;
    if (std.mem.eql(u8, op, "<") or std.mem.eql(u8, op, "<<<")) return true;
    if (std.mem.eql(u8, op, "<&")) return std.mem.eql(u8, r.target, "-") or allDigits(r.target);
    if (std.mem.eql(u8, op, ">&")) {
        if (std.mem.eql(u8, r.target, "-") or allDigits(r.target)) return true;
        return writableTarget(r.target);
    }
    const writes = [_][]const u8{ ">", ">>", ">|", "&>", "&>>" };
    if (inList(op, &writes)) return writableTarget(r.target);
    // `<>` abre para escribir.
    return false;
}

fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn writableTarget(path: []const u8) bool {
    const devices = [_][]const u8{ "/dev/null", "/dev/stdout", "/dev/stderr", "/dev/tty", "/dev/fd/1", "/dev/fd/2" };
    if (inList(path, &devices)) return true;
    return scratchPath(path);
}

/// Ruta de scratch: bajo /tmp, /private/tmp, $TMPDIR o /var/folders, sin
/// componentes `..` ni expansiones (`$X`, backticks) tras la raíz, que
/// podrían salir de ella.
fn scratchPath(path: []const u8) bool {
    const roots = [_][]const u8{ "/tmp/", "/private/tmp/", "$TMPDIR/", "${TMPDIR}/", "/var/folders/", "/private/var/folders/" };
    for (roots) |root| {
        if (!std.mem.startsWith(u8, path, root)) continue;
        const rest = path[root.len..];
        if (rest.len == 0) return false;
        if (std.mem.findAny(u8, rest, "$`") != null) return false;
        var it = std.mem.splitScalar(u8, rest, '/');
        while (it.next()) |comp| if (std.mem.eql(u8, comp, "..")) return false;
        return true;
    }
    return false;
}

/// `NOMBRE=valor` al inicio de un comando simple: el nombre, si lo es.
fn assignmentName(word: []const u8) ?[]const u8 {
    const eq = std.mem.findScalar(u8, word, '=') orelse return null;
    if (eq == 0) return null;
    const name = word[0..eq];
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return null;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return null;
    return name;
}

/// Variables de entorno que cambian QUÉ se ejecuta (o qué config lee git,
/// rg o el paginador): fuera. El resto (RUST_BACKTRACE, CI, MSWEA_*…) vale.
fn envNameAllowed(name: []const u8) bool {
    const denied = [_][]const u8{
        "PATH",           "PAGER",     "GIT_PAGER",      "MANPAGER",                "LESSOPEN",            "LESSCLOSE",    "EDITOR",              "VISUAL",
        "SHELL",          "MAKESHELL", "HOME",           "XDG_CONFIG_HOME",         "BASH_ENV",            "ENV",          "IFS",                 "SHELLOPTS",
        "BASHOPTS",       "PS4",       "PROMPT_COMMAND", "CDPATH",                  "RIPGREP_CONFIG_PATH", "GREP_OPTIONS",
        // Revisión 2026-11-01 (F3-runner-write-flags): opciones de los
        // corredores por el entorno (PYTEST_ADDOPTS=--basetemp=src), el
        // programa que corren (RUSTC_WRAPPER, GH_PAGER, NODE_OPTIONS
        // --require, CC) o dónde escriben (TMPDIR para tmp_path).
        "PYTHONPYCACHEPREFIX", "PYTHONSTARTUP",
        "PYTHONUSERBASE", "PERL5OPT",  "RUBYOPT",        "NODE_OPTIONS",            "GH_PAGER",            "GH_BROWSER",   "GH_EDITOR",           "BROWSER",
        "RUSTC",          "RUSTDOC",   "RUSTC_WRAPPER",  "RUSTC_WORKSPACE_WRAPPER", "RUSTFLAGS",           "RUSTDOCFLAGS", "GOFLAGS",             "GOTOOLCHAIN",
        "GOENV",          "CC",        "CXX",            "LD",                      "MAKEFLAGS",           "MFLAGS",       "MAKEFILES",           "GNUMAKEFLAGS",
        "TMPDIR",
    };
    if (inList(name, &denied)) return false;
    const prefixes = [_][]const u8{ "LD_", "DYLD_", "GIT_", "PYTEST_", "CARGO_", "npm_config_", "NPM_CONFIG_", "YARN_", "ZIG_", "CGO_", "BASH_FUNC_" };
    for (prefixes) |p| if (std.mem.startsWith(u8, name, p)) return false;
    return true;
}

fn pythonPathValueAllowed(val: []const u8) bool {
    if (val.len == 0) return false;
    var it = std.mem.splitScalar(u8, val, ':');
    while (it.next()) |seg| {
        if (!insideProject(seg)) return false;
    }
    return true;
}

fn envAssignmentAllowed(word: []const u8) bool {
    const name = assignmentName(word) orelse return false;
    if (!envNameAllowed(name)) return false;
    if (std.mem.eql(u8, name, "PYTHONPATH")) {
        return pythonPathValueAllowed(word[name.len + 1 ..]);
    }
    return true;
}

/// Nombre del binario: una palabra sin ruta o una ruta absoluta a un
/// directorio del sistema; `./x` o `node_modules/.bin/x` puede ser cualquier
/// programa (igual que en multitask).
fn commandName(word: []const u8) ?[]const u8 {
    const slash = std.mem.findScalarLast(u8, word, '/') orelse return word;
    const dir = word[0 .. slash + 1];
    const trusted = [_][]const u8{ "/bin/", "/usr/bin/", "/usr/local/bin/", "/opt/homebrew/bin/", "/sbin/", "/usr/sbin/" };
    for (trusted) |t| if (std.mem.eql(u8, dir, t)) return word[slash + 1 ..];
    return null;
}

/// ¿Es una lectura según el clasificador de multitask? Las palabras ya
/// vienen sin comillas: se vuelven a citar (comillas simples) para pasarlas
/// por él tal cual, sin las redirecciones (esas se revisan aquí).
fn readOnlyWords(a: Allocator, words: []const shell_lex.Word) bool {
    var buf: std.ArrayList(u8) = .empty;
    for (words, 0..) |w, idx| {
        if (idx > 0) buf.append(a, ' ') catch return false;
        buf.append(a, '\'') catch return false;
        for (w.text) |ch| {
            if (ch == '\'') {
                buf.appendSlice(a, "'\\''") catch return false;
            } else buf.append(a, ch) catch return false;
        }
        buf.append(a, '\'') catch return false;
    }
    return parallel_execution.isReadOnlyBashCommand(buf.items);
}

/// Palabras del shell que abren un tramo cuyo comando viene después.
const shell_keywords = [_][]const u8{ "if", "then", "else", "elif", "do", "while", "until", "!" };

fn wordsAllowed(a: Allocator, words_in: []const shell_lex.Word) bool {
    var w = words_in;
    while (w.len > 0 and inList(w[0].text, &shell_keywords)) w = w[1..];
    // Solo redirecciones (ya revisadas) o una palabra clave sola.
    if (w.len == 0) return true;
    const first = w[0].text;
    if (w.len == 1 and (std.mem.eql(u8, first, "done") or std.mem.eql(u8, first, "fi"))) return true;
    if (std.mem.eql(u8, first, "for")) return forHeader(w);
    // Con las asignaciones de cabeza, el clasificador de lecturas es más
    // estricto (solo las de presentación); sin ellas, manda la lista negra.
    if (readOnlyWords(a, w)) return true;
    const had_assignments = assignmentName(first) != null;
    while (w.len > 0) {
        if (assignmentName(w[0].text) == null) break;
        if (!envAssignmentAllowed(w[0].text)) return false;
        w = w[1..];
    }
    if (w.len == 0) return true;
    if (had_assignments and readOnlyWords(a, w)) return true;
    const bin = commandName(w[0].text) orelse return false;
    return binaryAllowed(a, bin, w[1..]);
}

/// `for NOMBRE in palabras…` (las palabras solo son una lista).
fn forHeader(w: []const shell_lex.Word) bool {
    if (w.len < 2 or assignmentName(w[1].text) != null) return false;
    for (w[1].text) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return w.len == 2 or std.mem.eql(u8, w[2].text, "in");
}

fn hasArg(args: []const shell_lex.Word, s: []const u8) bool {
    for (args) |arg| if (std.mem.eql(u8, arg.text, s)) return true;
    return false;
}

fn hasAnyArg(args: []const shell_lex.Word, list: []const []const u8) bool {
    for (args) |arg| if (inList(arg.text, list)) return true;
    return false;
}

/// Utilidades y builtins que no escriben archivos (las redirecciones ya se
/// revisaron aparte).
const harmless_bins = [_][]const u8{ "echo", "true", "false", ":", "sleep", "wait", "read", "unset", "[[", "df", "ps", "pgrep", "uptime", "nproc", "arch", "sw_vers", "lsof" };

/// Lo único que corre tras `xargs`: lectores a los que ninguna opción que
/// llegue por stdin (`-delete`, `-i`, `--pre=`, `-o`) les hace escribir o
/// ejecutar algo.
const xargs_safe_bins = [_][]const u8{ "wc", "cat", "head", "tail", "grep", "egrep", "fgrep", "ls", "stat", "du", "basename", "dirname", "realpath", "readlink", "md5", "md5sum", "shasum", "sha1sum", "sha256sum", "nl" };

/// ¿Alguna opción de `args` empieza (sin distinguir mayúsculas) con una de
/// `prefixes`? Cubre `--x valor` y `--x=valor`.
fn flagPrefixIn(args: []const shell_lex.Word, prefixes: []const []const u8) bool {
    for (args) |arg| {
        const t = arg.text;
        if (t.len < 2 or t[0] != '-') continue;
        for (prefixes) |p| if (std.ascii.startsWithIgnoreCase(t, p)) return true;
    }
    return false;
}

/// ¿Alguna opción es exactamente una de `names` (o `name=…`)?
fn flagNamed(args: []const shell_lex.Word, names: []const []const u8) bool {
    for (args) |arg| {
        const t = arg.text;
        const eq = std.mem.findScalar(u8, t, '=') orelse t.len;
        if (inList(t[0..eq], names)) return true;
    }
    return false;
}

fn binaryAllowed(a: Allocator, bin: []const u8, args: []const shell_lex.Word) bool {
    // Envoltorios: el comando de verdad viene después.
    if (std.mem.eql(u8, bin, "nohup")) return args.len > 0 and wordsAllowed(a, args);
    if (std.mem.eql(u8, bin, "time")) {
        var rest = args;
        while (rest.len > 0 and std.mem.eql(u8, rest[0].text, "-p")) rest = rest[1..];
        return rest.len > 0 and wordsAllowed(a, rest);
    }
    if (std.mem.eql(u8, bin, "timeout") or std.mem.eql(u8, bin, "gtimeout")) return timeoutAllowed(a, args);
    if (std.mem.eql(u8, bin, "env")) return envAllowed(a, args);
    if (std.mem.eql(u8, bin, "nice")) return niceAllowed(a, args);
    if (std.mem.eql(u8, bin, "command")) {
        // `command -v` ya lo acepta el clasificador de lecturas.
        return args.len > 0 and args[0].text.len > 0 and args[0].text[0] != '-' and wordsAllowed(a, args);
    }
    if (std.mem.eql(u8, bin, "xargs")) return xargsAllowed(a, args);
    // Builtins y utilidades sin escritura.
    if (inList(bin, &harmless_bins)) return true;
    if (std.mem.eql(u8, bin, "set")) return setAllowed(args);
    if (std.mem.eql(u8, bin, "printf")) return !printfSetsVar(args);
    if (std.mem.eql(u8, bin, "export")) return exportAllowed(args);
    if (std.mem.eql(u8, bin, "date")) return dateAllowed(args);
    if (std.mem.eql(u8, bin, "hostname")) return args.len == 0;
    if (std.mem.eql(u8, bin, "tee")) return teeAllowed(args);
    // Corredores de build/test/check.
    if (std.mem.eql(u8, bin, "cargo")) return cargoAllowed(args);
    if (std.mem.eql(u8, bin, "zig")) return zigAllowed(args);
    if (std.mem.eql(u8, bin, "go")) return goAllowed(args);
    if (inList(bin, &.{ "npm", "pnpm", "yarn", "bun" })) return pmAllowed(bin, args);
    if (inList(bin, &.{ "npx", "bunx" })) return npxAllowed(args);
    if (inList(bin, &js_tools)) return jsToolAllowed(bin, args);
    if (isPython(bin)) return pythonAllowed(args);
    if (inList(bin, &.{ "pytest", "py.test" })) return pytestAllowed(args);
    if (inList(bin, &.{ "mypy", "pyright", "flake8", "pylint" })) return pyLinterAllowed(bin, args);
    if (std.mem.eql(u8, bin, "ruff")) return ruffAllowed(args);
    if (std.mem.eql(u8, bin, "black")) return hasAnyArg(args, &.{ "--check", "--diff" });
    if (inList(bin, &.{ "pip", "pip3" })) return pipAllowed(args);
    if (std.mem.eql(u8, bin, "swift")) return swiftAllowed(args);
    if (std.mem.eql(u8, bin, "make") or std.mem.eql(u8, bin, "gmake")) return makeAllowed(args);
    if (std.mem.eql(u8, bin, "gh")) return ghAllowed(args);
    return false;
}

fn isDuration(text: []const u8) bool {
    if (text.len == 0) return false;
    var body = text;
    if (std.mem.findScalar(u8, "smhd", body[body.len - 1]) != null) body = body[0 .. body.len - 1];
    if (body.len == 0) return false;
    for (body) |c| if (!(std.ascii.isDigit(c) or c == '.')) return false;
    return true;
}

fn timeoutAllowed(a: Allocator, args: []const shell_lex.Word) bool {
    var i: usize = 0;
    while (i < args.len) {
        const t = args[i].text;
        if (inList(t, &.{ "--preserve-status", "--foreground", "-v", "--verbose" })) {
            i += 1;
        } else if (inList(t, &.{ "-s", "-k", "--signal", "--kill-after" })) {
            i += 2;
        } else if (std.mem.startsWith(u8, t, "--signal=") or std.mem.startsWith(u8, t, "--kill-after=") or
            ((std.mem.startsWith(u8, t, "-s") or std.mem.startsWith(u8, t, "-k")) and t.len > 2))
        {
            i += 1;
        } else break;
    }
    if (i >= args.len or !isDuration(args[i].text)) return false;
    return i + 1 < args.len and wordsAllowed(a, args[i + 1 ..]);
}

fn envAllowed(a: Allocator, args: []const shell_lex.Word) bool {
    var i: usize = 0;
    while (i < args.len) {
        const t = args[i].text;
        if (inList(t, &.{ "-i", "--ignore-environment", "-" })) {
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, t, "-u") or std.mem.eql(u8, t, "--unset")) {
            i += 2;
            continue;
        }
        if (std.mem.startsWith(u8, t, "--unset=") or (std.mem.startsWith(u8, t, "-u") and t.len > 2)) {
            i += 1;
            continue;
        }
        // -S parte cadenas en comandos, -C cambia de directorio, -P la ruta…
        if (t.len > 0 and t[0] == '-') return false;
        if (assignmentName(t) != null) {
            if (!envAssignmentAllowed(t)) return false;
            i += 1;
            continue;
        }
        break;
    }
    // `env` solo imprime el entorno.
    if (i >= args.len) return true;
    return wordsAllowed(a, args[i..]);
}

fn niceAllowed(a: Allocator, args: []const shell_lex.Word) bool {
    var i: usize = 0;
    while (i < args.len) {
        const t = args[i].text;
        if (std.mem.eql(u8, t, "-n")) {
            i += 2;
        } else if (std.mem.startsWith(u8, t, "-n") or std.mem.startsWith(u8, t, "--adjustment=") or
            (t.len > 1 and t[0] == '-' and allDigits(t[1..])))
        {
            i += 1;
        } else break;
    }
    return i < args.len and wordsAllowed(a, args[i..]);
}

fn xargsAllowed(a: Allocator, args: []const shell_lex.Word) bool {
    const value_opts = [_][]const u8{ "-n", "-I", "-P", "-L", "-d", "-E", "-s", "-a", "--max-args", "--max-procs", "--max-lines", "--delimiter", "--eof", "--replace", "--arg-file", "--max-chars" };
    const flag_opts = [_][]const u8{ "-0", "--null", "-r", "--no-run-if-empty", "-t", "--verbose", "-x", "--exit" };
    var i: usize = 0;
    while (i < args.len) {
        const t = args[i].text;
        if (std.mem.eql(u8, t, "--")) {
            i += 1;
            break;
        }
        if (inList(t, &value_opts)) {
            i += 2;
        } else if (inList(t, &flag_opts) or (std.mem.startsWith(u8, t, "--") and std.mem.findScalar(u8, t, '=') != null)) {
            i += 1;
        } else if (t.len > 2 and t[0] == '-' and std.mem.findScalar(u8, "nIPLdEs", t[1]) != null) {
            // Valor pegado: -n1, -I{}, -P4.
            i += 1;
        } else if (t.len > 0 and t[0] == '-') {
            return false;
        } else break;
    }
    // `xargs` solo corre echo.
    if (i >= args.len) return true;
    // Lo que llega por stdin se agrega como argumentos: solo lectores que
    // ninguna opción vuelve escritores (revisión 2026-11-01).
    const inner = commandName(args[i].text) orelse return false;
    if (!inList(inner, &xargs_safe_bins)) return false;
    return wordsAllowed(a, args[i..]);
}

/// `printf -v VAR` fija una variable del bash (podría ser PATH).
fn printfSetsVar(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg.text, "--")) break;
        if (std.mem.startsWith(u8, arg.text, "-v")) return true;
        if (arg.text.len == 0 or arg.text[0] != '-') break;
    }
    return false;
}

fn exportAllowed(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        const t = arg.text;
        if (std.mem.eql(u8, t, "-p")) continue;
        if (t.len > 0 and t[0] == '-') return false;
        if (assignmentName(t) != null) {
            if (!envAssignmentAllowed(t)) return false;
            continue;
        }
        if (t.len == 0) return false;
        for (t) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
        if (!envNameAllowed(t) or std.mem.eql(u8, t, "PYTHONPATH")) return false;
    }
    return true;
}

/// `date -s`/`--set` (o una fecha suelta MMDDhhmm) cambia la hora.
fn dateAllowed(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        const t = arg.text;
        if (std.mem.eql(u8, t, "-s") or std.mem.startsWith(u8, t, "--set")) return false;
        if (t.len > 0 and std.ascii.isDigit(t[0]) and digitsAndDots(t)) return false;
    }
    return true;
}

fn digitsAndDots(t: []const u8) bool {
    for (t) |c| if (!(std.ascii.isDigit(c) or c == '.')) return false;
    return true;
}

/// tee solo hacia /dev/null o scratch.
fn teeAllowed(args: []const shell_lex.Word) bool {
    var options_done = false;
    for (args) |arg| {
        const t = arg.text;
        if (!options_done and std.mem.eql(u8, t, "--")) {
            options_done = true;
            continue;
        }
        if (!options_done and t.len > 1 and t[0] == '-') {
            if (!inList(t, &.{ "-a", "--append", "-i", "--ignore-interrupts", "-p" })) return false;
            continue;
        }
        if (!writableTarget(t)) return false;
    }
    return true;
}

/// Opciones que reescriben fuentes o actualizan snapshots/golden files.
const rewriting_flags = [_][]const u8{ "--fix", "--write", "-u", "--updateSnapshot", "--update-snapshots", "--update", "-update", "--update-golden", "-update-golden", "--allow-dirty", "--allow-staged", "--allow-no-vcs" };

fn rewritingFlag(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        const t = arg.text;
        if (inList(t, &rewriting_flags)) return true;
        if (std.mem.startsWith(u8, t, "--update-") or std.mem.startsWith(u8, t, "--fix=")) return true;
    }
    return false;
}

fn cargoAllowed(args: []const shell_lex.Word) bool {
    var i: usize = 0;
    while (i < args.len) {
        const t = args[i].text;
        if (t.len > 0 and t[0] == '+') {
            // +toolchain
            i += 1;
        } else if (inList(t, &.{ "-q", "--quiet", "-v", "-vv", "--verbose", "--offline", "--locked", "--frozen" }) or
            std.mem.startsWith(u8, t, "--color="))
        {
            i += 1;
        } else if (std.mem.eql(u8, t, "--color")) {
            i += 2;
        } else if (std.mem.eql(u8, t, "-C")) {
            if (i + 1 >= args.len or !insideProject(args[i + 1].text)) return false;
            i += 2;
        } else if (std.mem.startsWith(u8, t, "-C") and t.len > 2) {
            const dir = if (t[2] == '=') t[3..] else t[2..];
            if (!insideProject(dir)) return false;
            i += 1;
        } else break;
    }
    if (i >= args.len) return false;
    const sub = args[i].text;
    const rest = args[i + 1 ..];
    if (rewritingFlag(rest)) return false;
    // `--config` puede cambiar el compilador (build.rustc-wrapper); los
    // directorios de salida escriben donde se diga; `-Z` abre opciones
    // inestables (`--out-dir`…). Límite conocido: sin `--locked`, cargo puede
    // refrescar Cargo.lock (metadatos, como los artefactos de target/).
    for (rest) |arg| if (std.mem.startsWith(u8, arg.text, "--config")) return false;
    if (flagPrefixIn(rest, &.{ "--target-dir", "--out-dir", "--artifact-dir", "--lockfile-path", "-Z" })) return false;
    const runs = [_][]const u8{ "check", "c", "test", "t", "build", "b", "bench", "doc", "d", "clippy", "tree", "metadata", "verify-project", "version", "--version", "-V", "locate-project", "pkgid", "read-manifest" };
    if (inList(sub, &runs)) return true;
    if (std.mem.eql(u8, sub, "nextest")) return rest.len > 0 and inList(rest[0].text, &.{ "run", "r", "list" });
    if (std.mem.eql(u8, sub, "fmt")) return hasArg(rest, "--check");
    return false;
}

fn zigAllowed(args: []const shell_lex.Word) bool {
    if (args.len == 0) return false;
    const sub = args[0].text;
    const rest = args[1..];
    if (std.mem.eql(u8, sub, "build")) return zigBuildAllowed(rest);
    if (std.mem.eql(u8, sub, "test")) {
        // -femit-bin=ruta escribe el binario donde se diga; --test-cmd corre
        // cualquier programa; los caches, donde se diga.
        for (rest) |arg| if (std.mem.startsWith(u8, arg.text, "-femit-")) return false;
        if (flagPrefixIn(rest, &.{ "--test-cmd", "--cache-dir", "--global-cache-dir" })) return false;
        return true;
    }
    if (inList(sub, &.{ "ast-check", "version", "env", "targets", "zen", "help", "--help", "-h", "libc" })) return true;
    if (std.mem.eql(u8, sub, "fmt")) return hasArg(rest, "--check") or hasArg(rest, "--stdin");
    return false;
}

/// `zig build [pasos]`: sí, salvo `-p/--prefix` (instala fuera de zig-out)
/// y pasos que corren la app, formatean, generan fuentes o instalan fuera
/// (run, fmt, install:*, update, gen…). `install` a secas deja zig-out.
fn zigBuildAllowed(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        const t = arg.text;
        // Lo que sigue a `--` va al paso run.
        if (std.mem.eql(u8, t, "--")) break;
        if (std.mem.eql(u8, t, "-p") or std.mem.startsWith(u8, t, "--prefix")) return false;
        if (std.mem.startsWith(u8, t, "--cache-dir") or std.mem.startsWith(u8, t, "--global-cache-dir")) return false;
        if (t.len > 0 and t[0] == '-') continue;
        if (stepWrites(t)) return false;
    }
    return true;
}

fn stepWrites(name: []const u8) bool {
    const exact = [_][]const u8{ "run", "fmt", "format", "fix", "update", "generate", "gen", "codegen", "clean", "uninstall", "deploy", "publish", "release" };
    if (inList(name, &exact)) return true;
    const prefixes = [_][]const u8{ "run:", "run-", "install:", "install-", "fmt:", "fmt-", "format:", "format-", "fix:", "fix-", "update:", "update-", "gen:", "gen-", "generate:", "generate-", "deploy", "publish", "release" };
    for (prefixes) |p| if (std.mem.startsWith(u8, name, p)) return true;
    return false;
}

fn goAllowed(args: []const shell_lex.Word) bool {
    var i: usize = 0;
    if (args.len >= 1 and std.mem.eql(u8, args[0].text, "-C")) {
        if (args.len < 2 or !insideProject(args[1].text)) return false;
        i = 2;
    }
    if (i >= args.len) return false;
    const sub = args[i].text;
    const rest = args[i + 1 ..];
    if (inList(sub, &.{ "test", "vet", "build", "list", "version", "doc" })) return !rewritingFlag(rest) and !goWritesFlag(rest);
    if (std.mem.eql(u8, sub, "env")) return !hasAnyArg(rest, &.{ "-w", "-u" });
    return false;
}

/// Opciones de go que escriben donde se diga (`-o`, perfiles, `-c`, el
/// corpus de `-fuzz`), corren otro programa (`-exec`, `-toolexec`,
/// `-vettool`) o tocan go.mod (`-mod=mod`, `-modfile`). `-args` pasa lo que
/// sigue al binario de pruebas: no se revisa, no corre.
fn goWritesFlag(args: []const shell_lex.Word) bool {
    const names = [_][]const u8{ "o", "c", "exec", "toolexec", "vettool", "modfile", "trace", "outputdir", "pkgdir", "fuzz", "args", "json-file" };
    for (args) |arg| {
        var t = arg.text;
        if (t.len < 2 or t[0] != '-') continue;
        t = t[1..];
        if (t[0] == '-') t = t[1..];
        const eq = std.mem.findScalar(u8, t, '=') orelse t.len;
        const name = t[0..eq];
        if (inList(name, &names) or std.mem.endsWith(u8, name, "profile")) return true;
        if (std.mem.eql(u8, name, "mod") and !std.mem.eql(u8, t[eq..], "=readonly") and !std.mem.eql(u8, t[eq..], "=vendor")) return true;
    }
    return false;
}

/// Nombre de script de package.json que solo prueba/compila/revisa:
/// test, lint, build, typecheck… (y `test:unit`, `lint:ci`), sin piezas
/// que reescriban (fix, format, write, update, snapshot, gen…).
fn scriptNameAllowed(name: []const u8) bool {
    const bad = [_][]const u8{ "fix", "format", "fmt", "write", "update", "updates", "snapshot", "snapshots", "prettier", "install", "deploy", "publish", "release", "clean", "migrate", "migration", "seed", "gen", "generate", "codegen", "upgrade", "bump", "u" };
    const good_first = [_][]const u8{ "test", "tests", "lint", "build", "typecheck", "types", "type", "tsc", "check", "checks", "ci", "e2e", "unit", "spec", "vitest", "jest" };
    var first: ?[]const u8 = null;
    var it = std.mem.tokenizeAny(u8, name, ":-_.");
    while (it.next()) |piece| {
        if (first == null) first = piece;
        if (inList(piece, &bad)) return false;
    }
    const f = first orelse return false;
    return inList(f, &good_first);
}

fn pmAllowed(bin: []const u8, args: []const shell_lex.Word) bool {
    const dir_opts = [_][]const u8{ "--prefix", "-C", "--dir", "--cwd" };
    const value_opts = [_][]const u8{ "-w", "--workspace", "--filter", "-F", "--loglevel" };
    const flag_opts = [_][]const u8{ "-s", "--silent", "-q", "--quiet", "-r", "--recursive", "--workspace-root", "--if-present", "--no-color" };
    var i: usize = 0;
    while (i < args.len) {
        const t = args[i].text;
        if (inList(t, &dir_opts)) {
            if (i + 1 >= args.len or !insideProject(args[i + 1].text)) return false;
            i += 2;
        } else if (inList(t, &value_opts)) {
            i += 2;
        } else if (std.mem.startsWith(u8, t, "-C") and t.len > 2) {
            const dir = if (t[2] == '=') t[3..] else t[2..];
            if (!insideProject(dir)) return false;
            i += 1;
        } else if (std.mem.startsWith(u8, t, "--") and std.mem.findScalar(u8, t, '=') != null) {
            const eq = std.mem.findScalar(u8, t, '=').?;
            const k = t[0..eq];
            if (inList(k, &.{ "--prefix", "--dir", "--cwd" }) and !insideProject(t[eq + 1 ..])) return false;
            i += 1;
        } else if (inList(t, &flag_opts)) {
            i += 1;
        } else if (std.mem.eql(u8, bin, "yarn") and std.mem.eql(u8, t, "workspace") and i + 1 < args.len) {
            i += 2;
        } else break;
    }
    if (i >= args.len) return false;
    const sub = args[i].text;
    const rest = args[i + 1 ..];
    if (rewritingFlag(rest)) return false;
    // Lo que va al script (jest, vitest…) tampoco escribe donde se diga.
    if (flagPrefixIn(rest, &js_output_flags)) return false;
    // `bun build` es el empaquetador (--outfile/--outdir), no un script.
    if (std.mem.eql(u8, bin, "bun") and std.mem.eql(u8, sub, "build")) return false;
    if (inList(sub, &.{ "test", "t", "tst" })) return true;
    if (inList(sub, &.{ "run", "run-script" })) {
        var j: usize = 0;
        while (j < rest.len and inList(rest[j].text, &.{ "--if-present", "-s", "--silent" })) j += 1;
        return j < rest.len and scriptNameAllowed(rest[j].text);
    }
    if (inList(sub, &.{ "exec", "dlx", "x" })) {
        var j: usize = 0;
        while (j < rest.len and std.mem.eql(u8, rest[j].text, "--")) j += 1;
        return j < rest.len and inList(rest[j].text, &js_tools) and jsToolAllowed(rest[j].text, rest[j + 1 ..]);
    }
    // yarn/pnpm/bun corren scripts sin `run` y herramientas locales por nombre.
    if (!std.mem.eql(u8, bin, "npm")) {
        if (inList(sub, &js_tools)) return jsToolAllowed(sub, rest);
        return scriptNameAllowed(sub);
    }
    return false;
}

const js_tools = [_][]const u8{ "tsc", "vitest", "jest", "mocha", "eslint", "prettier", "playwright" };

/// Opciones de los corredores de JS que escriben reportes, caches o
/// artefactos donde se diga (`--outputFile`, `--output`, `--outdir`…).
const js_output_flags = [_][]const u8{ "--output", "--outfile", "--outdir", "--out-dir", "--coveragedirectory", "--cachedirectory", "--cache-location", "--cache-file", "--reporter-option", "--coverage.reportsdirectory" };

fn jsToolAllowed(bin: []const u8, args: []const shell_lex.Word) bool {
    if (std.mem.eql(u8, bin, "tsc")) {
        // Con --noEmit no escribe salida; estas sí escriben (buildinfo,
        // trazas, tsconfig nuevo) o compilan proyectos con salida (-b).
        if (flagPrefixIn(args, &.{ "--tsbuildinfofile", "--incremental", "--build", "--generatetrace", "--generatecpuprofile", "--init", "--outfile", "--outdir" })) return false;
        if (flagNamed(args, &.{"-b"})) return false;
        for (args) |arg| {
            if (std.ascii.eqlIgnoreCase(arg.text, "--noemit") or std.ascii.eqlIgnoreCase(arg.text, "-noemit")) return true;
        }
        return false;
    }
    if (rewritingFlag(args)) return false;
    if (flagPrefixIn(args, &js_output_flags)) return false;
    if (std.mem.eql(u8, bin, "prettier")) {
        if (hasArg(args, "-w")) return false;
        return hasAnyArg(args, &.{ "--check", "-c", "--list-different", "-l" });
    }
    if (std.mem.eql(u8, bin, "eslint")) {
        for (args) |arg| {
            if (std.mem.eql(u8, arg.text, "-o") or std.mem.startsWith(u8, arg.text, "--output-file")) return false;
        }
        return true;
    }
    if (std.mem.eql(u8, bin, "playwright")) return args.len > 0 and std.mem.eql(u8, args[0].text, "test");
    return inList(bin, &.{ "vitest", "jest", "mocha" });
}

fn npxAllowed(args: []const shell_lex.Word) bool {
    var i: usize = 0;
    while (i < args.len and inList(args[i].text, &.{ "-y", "--yes", "--no", "--no-install", "-q", "--quiet", "--" })) i += 1;
    if (i >= args.len) return false;
    const tool = args[i].text;
    return inList(tool, &js_tools) and jsToolAllowed(tool, args[i + 1 ..]);
}

fn isPython(bin: []const u8) bool {
    if (std.mem.eql(u8, bin, "python") or std.mem.eql(u8, bin, "python3")) return true;
    if (!std.mem.startsWith(u8, bin, "python3.")) return false;
    return allDigits(bin["python3.".len..]);
}

fn pythonAllowed(args: []const shell_lex.Word) bool {
    var i: usize = 0;
    while (i < args.len and inList(args[i].text, &.{ "-B", "-u", "-q", "-b", "-bb", "-E", "-s", "-I", "-O", "-OO" })) i += 1;
    if (i >= args.len) return false;
    const t = args[i].text;
    if (inList(t, &.{ "--version", "-V", "-VV" })) return true;
    // Solo `-m módulo`: un script, `-c` o `-` (stdin/heredoc) pueden escribir.
    if (!std.mem.eql(u8, t, "-m") or i + 1 >= args.len) return false;
    const module = args[i + 1].text;
    const rest = args[i + 2 ..];
    if (std.mem.eql(u8, module, "pytest")) return pytestAllowed(rest);
    if (inList(module, &.{ "mypy", "flake8", "pylint", "pyright" })) return pyLinterAllowed(module, rest);
    if (inList(module, &.{ "unittest", "pyflakes", "pycodestyle" })) return true;
    if (std.mem.eql(u8, module, "ruff")) return ruffAllowed(rest);
    if (std.mem.eql(u8, module, "black")) return hasAnyArg(rest, &.{ "--check", "--diff" });
    if (std.mem.eql(u8, module, "pip")) return pipAllowed(rest);
    return false;
}

fn pytestAllowed(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        const t = arg.text;
        if (std.mem.startsWith(u8, t, "--snapshot-update") or std.mem.startsWith(u8, t, "--update") or
            std.mem.startsWith(u8, t, "--inline-snapshot") or std.mem.eql(u8, t, "--force-regen") or
            std.mem.eql(u8, t, "--regen-all")) return false;
        // `-o ini=…` y `-c archivo` cambian la configuración (cache_dir,
        // addopts); `-c`/`-o` pegados también.
        if (t.len >= 2 and t[0] == '-' and t[1] != '-' and (t[1] == 'o' or t[1] == 'c')) return false;
    }
    // --basetemp BORRA ese directorio; los reportes escriben donde se diga.
    return !flagPrefixIn(args, &.{ "--basetemp", "--junitxml", "--junit-xml", "--resultlog", "--result-log", "--report-log", "--html", "--json-report-file", "--cov-report", "--override-ini", "--config-file", "--debug", "--pastebin" });
}

/// mypy, pyright, flake8, pylint: revisan; estas opciones escriben
/// (reportes, stubs, baselines, caches) o instalan paquetes.
fn pyLinterAllowed(bin: []const u8, args: []const shell_lex.Word) bool {
    if (std.mem.eql(u8, bin, "mypy")) {
        if (flagPrefixIn(args, &.{ "--install-types", "--cache-dir", "--junit-xml" })) return false;
        for (args) |arg| if (std.mem.startsWith(u8, arg.text, "--") and std.mem.find(u8, arg.text, "-report") != null) return false;
        return true;
    }
    if (std.mem.eql(u8, bin, "pyright")) return !flagPrefixIn(args, &.{ "--createstub", "--writebaseline" });
    if (std.mem.eql(u8, bin, "flake8")) return !flagPrefixIn(args, &.{ "--output-file", "--tee" });
    if (std.mem.eql(u8, bin, "pylint")) {
        for (args) |arg| {
            const t = arg.text;
            if (std.mem.eql(u8, t, "--output") or std.mem.startsWith(u8, t, "--output=")) return false;
            if (std.mem.startsWith(u8, t, "--output-format") and std.mem.findScalar(u8, t, ':') != null) return false;
        }
        return true;
    }
    return false;
}

/// `swift build|test` sin carpetas de trabajo propias.
fn swiftAllowed(args: []const shell_lex.Word) bool {
    if (args.len == 0 or !inList(args[0].text, &.{ "build", "test", "--version", "-version" })) return false;
    return !flagPrefixIn(args[1..], &.{ "--scratch-path", "--build-path", "--cache-path", "--config-path", "--security-path", "--package-path" });
}

fn ruffAllowed(args: []const shell_lex.Word) bool {
    if (args.len == 0) return false;
    if (hasAnyArg(args, &.{ "--fix", "--unsafe-fixes", "--add-noqa", "--fix-only" })) return false;
    if (flagPrefixIn(args, &.{ "--output-file", "--cache-dir" }) or flagNamed(args, &.{"-o"})) return false;
    const sub = args[0].text;
    if (std.mem.eql(u8, sub, "check")) return true;
    if (std.mem.eql(u8, sub, "format")) return hasAnyArg(args[1..], &.{ "--check", "--diff" });
    return inList(sub, &.{ "--version", "-V", "version", "rule", "linter" });
}

fn pipAllowed(args: []const shell_lex.Word) bool {
    if (args.len == 0) return false;
    return inList(args[0].text, &.{ "list", "show", "freeze", "check", "--version", "-V" });
}

/// `make` con objetivos de prueba/revisión (test, check, lint…): `make`
/// solo (objetivo por defecto desconocido) o `make install` no.
fn makeAllowed(args: []const shell_lex.Word) bool {
    var targets: usize = 0;
    var i: usize = 0;
    while (i < args.len) {
        const t = args[i].text;
        if (inList(t, &.{ "-C", "-f", "--directory", "--file", "--makefile" })) {
            if (i + 1 >= args.len or !insideProject(args[i + 1].text)) return false;
            i += 2;
            continue;
        }
        if (std.mem.startsWith(u8, t, "-C") and t.len > 2) {
            const p = if (t[2] == '=') t[3..] else t[2..];
            if (!insideProject(p)) return false;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, t, "-f") and t.len > 2) {
            const p = if (t[2] == '=') t[3..] else t[2..];
            if (!insideProject(p)) return false;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, t, "--directory=") or std.mem.startsWith(u8, t, "--file=") or std.mem.startsWith(u8, t, "--makefile=")) {
            const eq = std.mem.findScalar(u8, t, '=').?;
            if (!insideProject(t[eq + 1 ..])) return false;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, t, "-j")) {
            i += 1;
            if (i < args.len and allDigits(args[i].text)) i += 1;
            continue;
        }
        if (t.len > 0 and t[0] == '-') {
            const flags = [_][]const u8{ "-k", "-s", "--silent", "--quiet", "-B", "--always-make", "--keep-going", "-w", "--no-print-directory" };
            if (inList(t, &flags) or std.mem.startsWith(u8, t, "-j") or
                std.mem.startsWith(u8, t, "--jobs"))
            {
                i += 1;
                continue;
            }
            return false;
        }
        if (assignmentName(t) != null) {
            if (!envAssignmentAllowed(t)) return false;
            i += 1;
            continue;
        }
        if (!makeTargetAllowed(t)) return false;
        targets += 1;
        i += 1;
    }
    return targets > 0;
}

fn makeTargetAllowed(name: []const u8) bool {
    const bad = [_][]const u8{ "fix", "format", "fmt", "write", "update", "install", "deploy", "publish", "release", "clean", "gen", "generate", "codegen", "snapshot", "snapshots" };
    const good_first = [_][]const u8{ "test", "tests", "check", "checks", "lint", "typecheck", "vet", "unit", "unittest" };
    var first: ?[]const u8 = null;
    var it = std.mem.tokenizeAny(u8, name, ":-_.");
    while (it.next()) |piece| {
        if (first == null) first = piece;
        if (inList(piece, &bad)) return false;
    }
    const f = first orelse return false;
    return inList(f, &good_first);
}

/// GitHub CLI de solo lectura: ver/listar PRs, issues, runs, releases.
fn ghAllowed(args: []const shell_lex.Word) bool {
    if (args.len == 0) return false;
    const sub = args[0].text;
    if (std.mem.eql(u8, sub, "status")) return true;
    if (args.len < 2) return false;
    const action = args[1].text;
    if (std.mem.eql(u8, sub, "pr")) return inList(action, &.{ "view", "list", "diff", "checks", "status" });
    if (std.mem.eql(u8, sub, "issue")) return inList(action, &.{ "view", "list", "status" });
    if (std.mem.eql(u8, sub, "run")) return inList(action, &.{ "view", "list" });
    if (std.mem.eql(u8, sub, "repo")) return std.mem.eql(u8, action, "view");
    if (std.mem.eql(u8, sub, "release")) return inList(action, &.{ "view", "list" });
    return false;
}
