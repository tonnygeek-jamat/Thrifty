//! Radio obligatorio tras editar una definición.
//!
//! Cuando un comando cambia la firma de una función (o la renombra o la
//! borra), sus callers siguen llamando a la firma vieja: el arnés corre
//! `codegraph impact` sobre el símbolo VIEJO y anexa sus dependientes
//! directos a la salida que ve el modelo, sin esperar a que el modelo se
//! acuerde de pedirlo. Codegraph no reindexa al consultar, así que justo
//! después de la edición el grafo todavía describe el código de antes (lo que
//! se quiere); luego `sync` lo pone al día para las consultas siguientes.
//!
//! Solo cuenta la firma: los cambios dentro del cuerpo no rompen a quien
//! llama, y anexar el radio en cada edición sería ruido que se reenvía en
//! cada request del turno.
const std = @import("std");
const edit_watch = @import("edit_watch.zig");

const Allocator = std.mem.Allocator;

/// Símbolos por comando (una edición que toca muchas firmas a la vez no
/// necesita un radio por cada una para avisar del problema).
pub const max_symbols: usize = 3;
/// Dependientes listados por símbolo; el resto se resume con un contador.
pub const max_listed: usize = 40;
/// Deja el índice al día después del radio (el radio sale del de antes).
pub const sync_command = "codegraph sync -q";

pub const Definition = struct {
    name: []const u8,
    path: []const u8,
    /// Línea (1-based) de la definición en el contenido de ANTES; 0 si no se
    /// sabe. cbm la usa para no mezclar homónimos del mismo archivo.
    line: u32 = 0,
};

const keywords = [_][]const u8{ "fn", "def", "function", "func" };
const modifiers = [_][]const u8{
    "pub",    "async",    "const",  "unsafe",  "extern", "\"C\"",     "export",   "default",
    "inline", "noinline", "static", "private", "public", "protected", "override", "abstract",
};

fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

/// Nombre que define la línea, o null. Reconoce `fn` (Rust, Zig), `def`
/// (Python), `function` (JS/TS) y `func` (Go, con receptor) tras
/// modificadores como pub, pub(crate), async, export o extern "C".
pub fn definitionName(line: []const u8) ?[]const u8 {
    return keywordDefinition(line) orelse arrowName(line) orelse methodName(line);
}

/// `fn`/`def`/`function`/`func` tras modificadores.
fn keywordDefinition(line: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, line, " \t");
    var words: usize = 0;
    while (words < 8) : (words += 1) {
        const end = std.mem.indexOfAny(u8, rest, " \t(") orelse return null;
        const word = rest[0..end];
        rest = rest[end..];
        // `function*` (generador de JS) lleva el asterisco pegado.
        if (inList(&keywords, std.mem.trimEnd(u8, word, "*"))) return nameAfterKeyword(rest);
        if (!inList(&modifiers, word)) return null;
        // pub(crate), pub(super)...
        if (rest.len > 0 and rest[0] == '(') {
            const close = std.mem.indexOfScalar(u8, rest, ')') orelse return null;
            rest = rest[close + 1 ..];
        }
        rest = std.mem.trimStart(u8, rest, " \t");
    }
    return null;
}

/// Modificadores de métodos y propiedades de clase de TS/JS.
const member_modifiers = [_][]const u8{ "public", "private", "protected", "static", "async", "override", "abstract", "readonly", "get", "set", "declare", "export", "default" };
/// Lo que parece `nombre(...) {` pero es control de flujo o una llamada.
const not_methods = [_][]const u8{
    "if",   "for",  "while",  "switch",      "catch", "return", "function", "new",     "await", "typeof",
    "else", "do",   "try",    "constructor", "super", "this",   "with",     "yield",   "throw", "delete",
    "void", "elif", "except", "match",       "loop",  "unless", "until",    "foreach", "using", "lock",
};
/// Ligaduras de una arrow (`const f = () =>`).
const binding_words = [_][]const u8{ "const", "let", "var" };

fn identEnd(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len and isIdent(s[i])) i += 1;
    return i;
}

/// Largo del nombre de un miembro de clase al inicio de `s`: un
/// identificador, o `#privado` (codegraph lo nombra con el `#`). 0 si no hay.
fn memberNameEnd(s: []const u8) usize {
    if (s.len > 1 and s[0] == '#' and isIdentStart(s[1])) return 1 + identEnd(s[1..]);
    if (s.len > 0 and isIdentStart(s[0])) return identEnd(s);
    return 0;
}

/// `const f = (...) =>`, `export const f = async (x) =>`,
/// `private handle = (e) =>`, `const f: Fn = (x) =>`. Una función anónima
/// (`const f = function () {`) no cuenta, como antes.
fn arrowName(line: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, line, "=>") == null) return null;
    var rest = std.mem.trimStart(u8, line, " \t");
    var bound = false;
    var words: usize = 0;
    while (words < 6) : (words += 1) {
        const end = identEnd(rest);
        if (end == 0 or end >= rest.len or (rest[end] != ' ' and rest[end] != '\t')) break;
        const word = rest[0..end];
        if (inList(&binding_words, word) or inList(&member_modifiers, word)) {
            bound = true;
            rest = std.mem.trimStart(u8, rest[end..], " \t");
            continue;
        }
        break;
    }
    if (rest.len == 0) return null;
    const n = memberNameEnd(rest);
    if (n == 0) return null;
    const name = rest[0..n];
    if (!bound) {
        // Campo de clase sin modificador (`handle = (e) => {`). Una línea que
        // termina en `,` es un parámetro con default o una propiedad.
        if (std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " \t\r"), ",")) return null;
        if (inList(&not_methods, name) or inList(&keywords, name) or inList(&modifiers, name)) return null;
    }
    var tail = std.mem.trimStart(u8, rest[n..], " \t");
    // Tipo anotado: `f: Handler = (...) =>`.
    if (tail.len > 0 and tail[0] == ':') {
        const eq = std.mem.indexOf(u8, tail, " = ") orelse return null;
        tail = tail[eq + 1 ..];
    }
    if (tail.len < 2 or tail[0] != '=' or tail[1] == '=' or tail[1] == '>') return null;
    var after = std.mem.trimStart(u8, tail[1..], " \t");
    if (std.mem.startsWith(u8, after, "async ") or std.mem.startsWith(u8, after, "async(")) after = std.mem.trimStart(u8, after["async".len..], " \t");
    if (after.len == 0) return null;
    if (after[0] == '<') {
        // Genérico de arrow (`<T,>(`, `<T extends X>(`, `<T>(`), no JSX.
        const close = std.mem.indexOfScalar(u8, after, '>') orelse return null;
        const inner = after[1..close];
        const generic_shape = std.mem.indexOfScalar(u8, inner, ',') != null or std.mem.indexOf(u8, inner, " extends ") != null or
            (identEnd(inner) == inner.len and inner.len > 0);
        if (!generic_shape or close + 1 >= after.len or after[close + 1] != '(') return null;
        after = after[close + 1 ..];
    }
    if (after[0] == '(') {
        // Los parámetros cierran y lo siguiente es `=>` (o `: Tipo =>`):
        // `(await x).filter((m) => …)` es una expresión, no una arrow.
        var depth: usize = 0;
        var k: usize = 0;
        while (k < after.len) : (k += 1) {
            if (after[k] == '(') depth += 1;
            if (after[k] == ')') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        if (k >= after.len) return null;
        const rest_after = std.mem.trimStart(u8, after[k + 1 ..], " \t");
        if (std.mem.startsWith(u8, rest_after, "=>")) return name;
        if (rest_after.len > 0 and rest_after[0] == ':') {
            const arrow = std.mem.indexOf(u8, rest_after, "=>") orelse return null;
            // Un tipo de retorno no lleva `(` ni `=` sueltos antes del `=>`.
            if (std.mem.indexOfAny(u8, rest_after[1..arrow], "=") == null) return name;
        }
        return null;
    }
    // Un solo parámetro sin paréntesis: `x => …` (solo con `const`/modificador:
    // sin ellos es demasiado parecido a una reasignación).
    if (!bound) return null;
    const p = identEnd(after);
    if (p > 0 and std.mem.startsWith(u8, std.mem.trimStart(u8, after[p..], " \t"), "=>")) return name;
    return null;
}

/// Método de clase u objeto: `async chargeLot(a: A): Promise<B> {`,
/// `static from<T>(x: T) {`. Una llamada con callback
/// (`describe('x', () => {`) no cierra su paréntesis en la línea; una
/// firma de varias líneas solo cuenta con un modificador (`async foo(`).
/// Modificadores que solo lleva un método (no `export`/`default`, que
/// también preceden a `export default defineConfig(`).
const method_only_modifiers = [_][]const u8{ "public", "private", "protected", "static", "async", "override", "abstract", "get", "set" };

fn methodName(line: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, line, " \t");
    // Comentarios y bloques JSDoc (` * render() {`).
    if (std.mem.startsWith(u8, rest, "*") or std.mem.startsWith(u8, rest, "//") or std.mem.startsWith(u8, rest, "/*")) return null;
    var had_mod = false;
    var words: usize = 0;
    while (words < 6) : (words += 1) {
        const end = identEnd(rest);
        if (end == 0 or end >= rest.len or (rest[end] != ' ' and rest[end] != '\t')) break;
        if (!inList(&member_modifiers, rest[0..end])) break;
        if (inList(&method_only_modifiers, rest[0..end])) had_mod = true;
        rest = std.mem.trimStart(u8, rest[end..], " \t");
    }
    if (rest.len > 0 and rest[0] == '*') rest = std.mem.trimStart(u8, rest[1..], " \t");
    const n = memberNameEnd(rest);
    if (n == 0) return null;
    const name = rest[0..n];
    if (inList(&not_methods, name) or inList(&keywords, name) or inList(&modifiers, name)) return null;
    var tail = rest[n..];
    // Miembro opcional de interface: `refund?(id: string): void;`.
    if (tail.len > 1 and tail[0] == '?' and tail[1] == '(') tail = tail[1..];
    if (tail.len > 0 and tail[0] == '<') {
        var depth: usize = 0;
        var k: usize = 0;
        while (k < tail.len) : (k += 1) {
            if (tail[k] == '<') depth += 1;
            if (tail[k] == '>') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        if (k >= tail.len) return null;
        tail = tail[k + 1 ..];
    }
    if (tail.len == 0 or tail[0] != '(') return null;
    var depth: usize = 0;
    var close: ?usize = null;
    for (tail, 0..) |c, k| {
        if (c == '(') depth += 1;
        if (c == ')') {
            depth -= 1;
            if (depth == 0) {
                close = k;
                break;
            }
        }
    }
    const end_t = std.mem.trimEnd(u8, tail, " \t\r");
    const c = close orelse {
        // Parámetros en varias líneas.
        if (had_mod and (std.mem.endsWith(u8, end_t, "(") or std.mem.endsWith(u8, end_t, ","))) return name;
        return null;
    };
    const after = std.mem.trim(u8, tail[c + 1 ..], " \t\r");
    if (std.mem.eql(u8, after, "{")) return name;
    if (after.len > 1 and after[0] == ':' and std.mem.endsWith(u8, after, "{")) return name;
    // Firma sin cuerpo: miembro de interface (`charge(a: number): void;`),
    // método abstracto o sobrecarga. `foo(bar);` sin tipo ni modificador es
    // una llamada.
    if (after.len > 2 and after[0] == ':' and std.mem.endsWith(u8, after, ";") and std.mem.indexOf(u8, after, " = ") == null) return name;
    if (had_mod and std.mem.eql(u8, after, ";")) return name;
    return null;
}

/// Arrow con los parámetros en varias líneas:
///   export const price = (
///     amount: number,
///   ) => amount * 1.16;
/// Se une la ventana hasta el primer `=>` y se valida como una arrow de una
/// línea (`const x = (\n  <div/>\n);` no cierra en `) =>` y no cuenta).
fn multilineArrowName(lines: []const []const u8, i: usize) ?[]const u8 {
    const first = std.mem.trim(u8, lines[i], " \t\r");
    if (std.mem.indexOf(u8, first, "=>") != null) return null;
    if (!std.mem.endsWith(u8, first, "(") or std.mem.indexOfScalar(u8, first, '=') == null) return null;
    var buf: [2048]u8 = undefined;
    var len: usize = 0;
    var j = i;
    var closed = false;
    while (j < lines.len and j < i + 8) : (j += 1) {
        const piece = std.mem.trim(u8, lines[j], " \t\r");
        if (len + piece.len + 1 > buf.len) return null;
        if (j > i) {
            buf[len] = ' ';
            len += 1;
        }
        @memcpy(buf[len .. len + piece.len], piece);
        len += piece.len;
        if (std.mem.indexOf(u8, piece, "=>") != null) {
            closed = true;
            break;
        }
    }
    if (!closed) return null;
    const got = arrowName(buf[0..len]) orelse return null;
    // El nombre está en la primera línea: se devuelve como slice de ella.
    const off = @intFromPtr(got.ptr) - @intFromPtr(&buf);
    if (off + got.len > first.len) return null;
    return first[off .. off + got.len];
}

fn nameAfterKeyword(after: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, after, " \t");
    // Receptor de Go: func (s *Server) Handle(
    if (rest.len > 0 and rest[0] == '(') {
        const close = std.mem.indexOfScalar(u8, rest, ')') orelse return null;
        rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
    }
    // Generador de JS: function* name(
    if (rest.len > 0 and rest[0] == '*') rest = std.mem.trimStart(u8, rest[1..], " \t");
    if (rest.len == 0 or !isIdentStart(rest[0])) return null;
    var i: usize = 0;
    while (i < rest.len and isIdent(rest[i])) i += 1;
    const name = rest[0..i];
    const tail = std.mem.trimStart(u8, rest[i..], " \t");
    if (tail.len == 0 or (tail[0] != '(' and tail[0] != '<' and tail[0] != '[')) return null;
    return name;
}

const Signature = struct {
    name: []const u8,
    /// Líneas de la firma sin sangría, unidas por "\n" (una firma de varias
    /// líneas cambia aunque la del nombre siga igual).
    text: []u8,
    /// Línea 1-based donde empieza.
    line: u32 = 0,
};

fn opensBody(line: []const u8) bool {
    const t = std.mem.trimEnd(u8, line, " \t\r");
    return std.mem.indexOfScalar(u8, t, '{') != null or std.mem.endsWith(u8, t, ":") or std.mem.endsWith(u8, t, ";");
}

fn signatures(alloc: Allocator, content: []const u8) !std.ArrayList(Signature) {
    return signaturesLang(alloc, content, .generic);
}

/// Familia de sintaxis de un archivo, por extensión. `generic` es lo de
/// siempre (Rust, Zig, Go, Python, TS/JS); las otras tienen su detector
/// (pendiente #5 de Grepy.md: codegraph 1.6.2 indexa Kotlin, Ruby, Java, C#
/// y C++, y el radio no veía sus definiciones).
pub const Lang = enum { generic, kotlin, ruby, cfamily };

pub fn langOf(path: []const u8) Lang {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".kt") or std.mem.eql(u8, ext, ".kts")) return .kotlin;
    if (std.mem.eql(u8, ext, ".rb") or std.mem.eql(u8, ext, ".rake")) return .ruby;
    for ([_][]const u8{ ".java", ".cs", ".c", ".h", ".cc", ".cpp", ".cxx", ".hpp", ".hh", ".hxx", ".m", ".mm" }) |e| {
        if (std.mem.eql(u8, ext, e)) return .cfamily;
    }
    return .generic;
}

/// Nombre que define la línea en un lenguaje concreto.
pub fn definitionNameFor(line: []const u8, lang: Lang) ?[]const u8 {
    return switch (lang) {
        .generic => definitionName(line),
        .kotlin => kotlinName(line),
        .ruby => rubyName(line),
        .cfamily => typedName(line),
    };
}

const kotlin_modifiers = [_][]const u8{
    "public",   "private",     "protected", "internal", "open",     "override", "abstract", "final",
    "suspend",  "inline",      "operator",  "infix",    "tailrec",  "external", "actual",   "expect",
    "noinline", "crossinline", "data",      "const",    "lateinit",
};

/// Kotlin: `[modificadores] fun [<T>] [Receptor.]nombre(`.
fn kotlinName(line: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, line, " \t");
    var words: usize = 0;
    while (words < 10) : (words += 1) {
        // Anotaciones: `@JvmStatic fun …`.
        if (rest.len > 0 and rest[0] == '@') {
            const sp = std.mem.indexOfAny(u8, rest, " \t") orelse return null;
            rest = std.mem.trimStart(u8, rest[sp..], " \t");
            continue;
        }
        const end = identEnd(rest);
        if (end == 0 or end >= rest.len) return null;
        const word = rest[0..end];
        rest = std.mem.trimStart(u8, rest[end..], " \t");
        if (std.mem.eql(u8, word, "fun")) break;
        if (!inList(&kotlin_modifiers, word)) return null;
    } else return null;
    if (rest.len > 0 and rest[0] == '<') {
        const close = std.mem.indexOfScalar(u8, rest, '>') orelse return null;
        rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
    }
    // Receptor de una función de extensión: el nombre es lo último antes de `(`.
    const paren = std.mem.indexOfScalar(u8, rest, '(') orelse return null;
    var head = std.mem.trimEnd(u8, rest[0..paren], " \t");
    if (std.mem.lastIndexOfScalar(u8, head, '.')) |dot| head = head[dot + 1 ..];
    if (head.len == 0 or !isIdentStart(head[0]) or identEnd(head) != head.len) return null;
    return head;
}

/// Ruby: `def nombre`, `def nombre(args)`, `def nombre args`, `def
/// self.nombre`, con `?`, `!` o `=` al final del nombre.
fn rubyName(line: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, t, "def ")) return null;
    var rest = std.mem.trimStart(u8, t["def ".len..], " \t");
    // `self.` u otro receptor.
    const end_name = std.mem.indexOfAny(u8, rest, " \t(;") orelse rest.len;
    var full = rest[0..end_name];
    if (std.mem.lastIndexOfScalar(u8, full, '.')) |dot| full = full[dot + 1 ..];
    if (full.len == 0 or !isIdentStart(full[0])) return null;
    var n = identEnd(full);
    if (n < full.len and (full[n] == '?' or full[n] == '!' or full[n] == '=')) n += 1;
    if (n != full.len) return null;
    rest = full;
    return rest;
}

/// Palabras que preceden a una llamada o a control de flujo, nunca a una
/// definición tipada.
const typed_not_before = [_][]const u8{
    "return", "new",    "throw",  "else",  "case", "delete", "goto",  "co_return", "co_await", "await",
    "yield",  "typeof", "sizeof", "using", "lock", "assert", "print", "echo",
};
/// Modificadores de Java/C#/C++/ObjC: no son el tipo de retorno.
const typed_modifiers = [_][]const u8{
    "public",   "private", "protected", "internal",  "static",     "final",    "abstract",  "synchronized",
    "native",   "virtual", "override",  "sealed",    "async",      "extern",   "inline",    "constexpr",
    "explicit", "friend",  "unsafe",    "partial",   "readonly",   "volatile", "transient", "strictfp",
    "default",  "new",     "consteval", "constinit", "__declspec", "template",
};
const control_names = [_][]const u8{ "if", "for", "while", "switch", "catch", "foreach", "using", "lock", "sizeof", "return", "elif", "until", "with", "fixed", "checked", "unchecked", "nameof", "typeof", "decltype", "alignof", "static_assert", "defined" };

/// Java, C#, C/C++: `[@Anot] [modificadores] Tipo [Clase::]nombre(params)
/// [const|throws X|: init] {` o `=> expr;`, y prototipos/abstractos
/// terminados en `;` cuyos parámetros son declaraciones (`int x`), no
/// valores (`Foo v(10);` es una variable).
fn typedName(line: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, rest, "//") or std.mem.startsWith(u8, rest, "*") or std.mem.startsWith(u8, rest, "/*") or std.mem.startsWith(u8, rest, "#")) return null;
    // Anotaciones (`@Override`, `@GetMapping("/x")`) y atributos (`[HttpGet]`).
    while (rest.len > 0 and (rest[0] == '@' or rest[0] == '[')) {
        if (rest[0] == '[') {
            const close = std.mem.indexOfScalar(u8, rest, ']') orelse return null;
            rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
            continue;
        }
        var k: usize = 1;
        while (k < rest.len and (isIdent(rest[k]) or rest[k] == '.')) k += 1;
        if (k < rest.len and rest[k] == '(') {
            const close = std.mem.indexOfScalar(u8, rest[k..], ')') orelse return null;
            k += close + 1;
        }
        rest = std.mem.trimStart(u8, rest[k..], " \t");
    }
    const paren = std.mem.indexOfScalar(u8, rest, '(') orelse return null;
    const prefix = std.mem.trimEnd(u8, rest[0..paren], " \t");
    if (prefix.len == 0) return null;
    // Una asignación, un acceso a miembro o un operador antes del nombre es
    // una llamada (`x = f(`, `obj.f(`, `p->f(`).
    if (std.mem.indexOfAny(u8, prefix, "=+-/%!|^?\"'{};,") != null and std.mem.indexOf(u8, prefix, "->") == null) {
        // `,` solo vale dentro de un genérico (`Map<K, V> f(`).
        if (!genericCommasOnly(prefix)) return null;
    }
    if (std.mem.indexOf(u8, prefix, "->") != null) return null;
    // El nombre: el último identificador (con `Clase::` o `~` delante).
    const ne: usize = prefix.len;
    var ns: usize = ne;
    while (ns > 0 and isIdent(prefix[ns - 1])) ns -= 1;
    if (ns == ne or !isIdentStart(prefix[ns])) return null;
    const name = prefix[ns..ne];
    if (inList(&control_names, name) or inList(&typed_not_before, name) or inList(&typed_modifiers, name)) return null;
    var before = std.mem.trimEnd(u8, prefix[0..ns], " \t");
    // `Clase::nombre`, `Clase<T>::nombre`, `~Clase`.
    if (std.mem.endsWith(u8, before, "::")) {
        before = before[0 .. before.len - 2];
        while (before.len > 0 and (isIdent(before[before.len - 1]) or before[before.len - 1] == '>' or before[before.len - 1] == '<' or before[before.len - 1] == ':')) before = before[0 .. before.len - 1];
        before = std.mem.trimEnd(u8, before, " \t");
    }
    if (before.len > 0 and before[before.len - 1] == '.') return null;
    if (std.mem.endsWith(u8, before, "~")) return null;
    // Debe quedar un tipo de retorno que no sea solo modificadores.
    var has_type = false;
    var tok_it = std.mem.tokenizeAny(u8, before, " \t");
    var first = true;
    while (tok_it.next()) |tok0| {
        const tok = std.mem.trim(u8, tok0, "*&");
        if (tok.len == 0) {
            has_type = true;
            continue;
        }
        if (first and (inList(&typed_not_before, tok) or inList(&control_names, tok))) return null;
        first = false;
        if (inList(&typed_modifiers, tok)) continue;
        has_type = true;
    }
    if (!has_type) return null;
    // Lo que sigue a los parámetros.
    var depth: usize = 0;
    var close: ?usize = null;
    const tail = rest[paren..];
    for (tail, 0..) |c, k| {
        if (c == '(') depth += 1;
        if (c == ')') {
            depth -= 1;
            if (depth == 0) {
                close = k;
                break;
            }
        }
    }
    const c = close orelse {
        // Parámetros en varias líneas: `Tipo nombre(` al final de la línea.
        const t = std.mem.trimEnd(u8, tail, " \t\r");
        if (std.mem.endsWith(u8, t, "(") or std.mem.endsWith(u8, t, ",")) return name;
        return null;
    };
    const params = tail[1..c];
    var after = std.mem.trim(u8, tail[c + 1 ..], " \t\r");
    // Calificadores tras los parámetros.
    var guard: usize = 0;
    while (guard < 6) : (guard += 1) {
        var matched = false;
        for ([_][]const u8{ "const", "override", "final", "noexcept", "volatile", "&&", "&", "mutable" }) |q| {
            if (std.mem.startsWith(u8, after, q) and (after.len == q.len or !isIdent(after[q.len]))) {
                after = std.mem.trimStart(u8, after[q.len..], " \t");
                matched = true;
            }
        }
        if (!matched) break;
    }
    if (after.len == 0) return null;
    if (after[0] == '{') return name;
    if (std.mem.startsWith(u8, after, "=>")) return name;
    if (std.mem.startsWith(u8, after, "throws ") and std.mem.endsWith(u8, after, "{")) return name;
    if (std.mem.startsWith(u8, after, "->") and std.mem.endsWith(u8, after, "{")) return name;
    // Lista de inicialización (`: a(x) {`) o encadenado de C# (`: base(x) {`).
    if (after[0] == ':' and std.mem.endsWith(u8, after, "{")) return name;
    // Prototipos, abstractos, `= 0;`, `= default;`.
    const decl = std.mem.eql(u8, after, ";") or std.mem.eql(u8, after, "= 0;") or std.mem.eql(u8, after, "= default;") or std.mem.eql(u8, after, "= delete;") or
        (std.mem.startsWith(u8, after, "throws ") and std.mem.endsWith(u8, after, ";"));
    if (decl and paramsAreDeclarations(params)) return name;
    return null;
}

/// ¿Las comas del prefijo están todas dentro de `<…>`?
fn genericCommasOnly(prefix: []const u8) bool {
    var depth: usize = 0;
    for (prefix) |ch| {
        switch (ch) {
            '<' => depth += 1,
            '>' => depth -|= 1,
            ',' => if (depth == 0) return false,
            '=', '+', '-', '/', '%', '!', '|', '^', '?', '"', '\'', '{', '}', ';' => return false,
            else => {},
        }
    }
    return true;
}

/// `()`, `void` o parámetros con tipo y nombre (`int x, char* y`): un
/// prototipo. `(10)`, `(a, b)` o `("x")` son valores: una variable o una
/// llamada.
fn paramsAreDeclarations(params: []const u8) bool {
    const t = std.mem.trim(u8, params, " \t");
    if (t.len == 0 or std.mem.eql(u8, t, "void")) return true;
    var it = std.mem.splitScalar(u8, t, ',');
    while (it.next()) |p0| {
        const p = std.mem.trim(u8, p0, " \t");
        if (p.len == 0) return false;
        if (p[0] == '"' or p[0] == '\'' or std.ascii.isDigit(p[0])) return false;
        // Al menos dos piezas (tipo y nombre), sin contar `= default`.
        const decl = if (std.mem.indexOfScalar(u8, p, '=')) |eq| std.mem.trimEnd(u8, p[0..eq], " \t") else p;
        var pieces: usize = 0;
        var pit = std.mem.tokenizeAny(u8, decl, " \t*&");
        while (pit.next()) |_| pieces += 1;
        if (pieces < 2) return false;
    }
    return true;
}

/// Firma de los lenguajes con detector propio: desde la línea del nombre
/// hasta que cierran los paréntesis, cortada en el cuerpo (`{`, `=>`, el
/// `=` de Kotlin). En Ruby o en un `fun f() = …` la línea no abre `{`, y la
/// ventana genérica se comía el cuerpo de lo que seguía.
fn signatureTextLang(alloc: Allocator, lines: []const []const u8, i: usize, lang: Lang) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    var depth: isize = 0;
    var opened = false;
    var j = i;
    while (j < lines.len and j < i + 8) : (j += 1) {
        var piece = std.mem.trim(u8, lines[j], " \t\r");
        if (j > i) try text.append(alloc, '\n');
        var cut: ?usize = null;
        for (piece, 0..) |ch, k| {
            if (ch == '(') {
                depth += 1;
                opened = true;
            } else if (ch == ')') {
                depth -= 1;
            } else if (opened and depth == 0) {
                if (ch == '{') {
                    cut = k;
                    break;
                }
                if (ch == '=' and (k + 1 >= piece.len or piece[k + 1] != '=')) {
                    cut = if (k + 1 < piece.len and piece[k + 1] == '>') k + 2 else k + 1;
                    break;
                }
            }
        }
        if (cut) |k| piece = std.mem.trimEnd(u8, piece[0..k], " \t");
        try text.appendSlice(alloc, piece);
        if (cut != null) break;
        // Sin paréntesis (Ruby `def x args`) o ya cerrados: la firma es la línea.
        if (!opened or depth <= 0) break;
        _ = lang;
    }
    return text.toOwnedSlice(alloc);
}

fn signaturesLang(alloc: Allocator, content: []const u8, lang: Lang) !std.ArrayList(Signature) {
    var out: std.ArrayList(Signature) = .empty;
    errdefer freeSignatures(alloc, &out);
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |l| try lines.append(alloc, l);
    if (lang != .generic) {
        for (lines.items, 0..) |line, i| {
            const name = definitionNameFor(line, lang) orelse continue;
            const text = try signatureTextLang(alloc, lines.items, i, lang);
            errdefer alloc.free(text);
            try out.append(alloc, .{ .name = name, .text = text, .line = @intCast(i + 1) });
        }
        return out;
    }
    for (lines.items, 0..) |line, i| {
        const name = definitionName(line) orelse multilineArrowName(lines.items, i) orelse continue;
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(alloc);
        var j = i;
        while (j < lines.items.len and j < i + 8) : (j += 1) {
            if (j > i) try text.append(alloc, '\n');
            const piece = std.mem.trim(u8, lines.items[j], " \t\r");
            // Una arrow termina su firma en `=>`: lo que sigue es cuerpo, y
            // editarlo no rompe a quien llama.
            if (std.mem.indexOf(u8, piece, "=>")) |arrow| {
                try text.appendSlice(alloc, piece[0 .. arrow + 2]);
                break;
            }
            try text.appendSlice(alloc, piece);
            if (opensBody(lines.items[j])) break;
        }
        try out.append(alloc, .{ .name = name, .text = try text.toOwnedSlice(alloc), .line = @intCast(i + 1) });
    }
    return out;
}

fn freeSignatures(alloc: Allocator, list: *std.ArrayList(Signature)) void {
    for (list.items) |s| alloc.free(s.text);
    list.deinit(alloc);
}

/// Definiciones cuya firma cambió o desapareció en los archivos editados.
/// Nombres y rutas apuntan a la memoria de `changes`; el slice es del
/// llamador. Un archivo nuevo no tiene callers todavía.
pub fn changedDefinitions(alloc: Allocator, changes: []const edit_watch.Change) ![]Definition {
    var out: std.ArrayList(Definition) = .empty;
    errdefer out.deinit(alloc);
    for (changes) |change| {
        const before = change.before orelse continue;
        const lang = langOf(change.path);
        var old = try signaturesLang(alloc, before, lang);
        defer freeSignatures(alloc, &old);
        var new: std.ArrayList(Signature) = if (change.after) |after| try signaturesLang(alloc, after, lang) else .empty;
        defer freeSignatures(alloc, &new);
        for (old.items) |sig| {
            if (out.items.len >= max_symbols) return out.toOwnedSlice(alloc);
            const kept = for (new.items) |n| {
                if (std.mem.eql(u8, n.name, sig.name) and std.mem.eql(u8, n.text, sig.text)) break true;
            } else false;
            if (kept) continue;
            const seen = for (out.items) |d| {
                if (std.mem.eql(u8, d.name, sig.name) and std.mem.eql(u8, d.path, change.path)) break true;
            } else false;
            if (!seen) try out.append(alloc, .{ .name = sig.name, .path = change.path, .line = sig.line });
        }
    }
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// Cambios de lo que una función devuelve o lanza (pendiente #6 de Grepy.md):
// la firma sigue igual, pero sus `return`/`throw`/`raise`/`Err(` cambiaron.
// Quien maneja su resultado puede romperse sin que el compilador lo diga.
// Solo salidas explícitas: la última expresión de Rust/Ruby es casi siempre
// todo el cálculo, y contarla dispararía en cada edición del final del
// cuerpo (el contrato «solo el cuerpo: sin radio» fija ese caso).
// ---------------------------------------------------------------------------

/// Símbolos por comando con esta línea (además de los de firma).
pub const max_exit_symbols: usize = 2;

fn isExitLine(line: []const u8) bool {
    const t = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, t, "//") or std.mem.startsWith(u8, t, "#") or std.mem.startsWith(u8, t, "*")) return false;
    // La palabra entera en cualquier punto (`if (x) throw …`, `{ return x; }`).
    for ([_][]const u8{ "return", "throw", "raise" }) |kw| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, t, from, kw)) |k| {
            from = k + kw.len;
            const before_ok = k == 0 or !isIdent(t[k - 1]) and t[k - 1] != '.';
            const after_ok = k + kw.len == t.len or !isIdent(t[k + kw.len]);
            if (before_ok and after_ok) return true;
        }
    }
    return std.mem.indexOf(u8, t, "Err(") != null;
}

/// Líneas del cuerpo de la definición que empieza en `start` (índice 0).
/// Llaves para casi todo; sangría para Python; `end` para Ruby; un cuerpo de
/// expresión (`fun f() = …`, `=> …`) es su propia línea.
fn bodyRange(lines: []const []const u8, start: usize, path: []const u8) struct { from: usize, to: usize } {
    const ext = std.fs.path.extension(path);
    const indent_of = struct {
        fn f(l: []const u8) usize {
            var n: usize = 0;
            while (n < l.len and (l[n] == ' ' or l[n] == '\t')) n += 1;
            return n;
        }
    }.f;
    if (std.mem.eql(u8, ext, ".py") or std.mem.eql(u8, ext, ".rb")) {
        const base = indent_of(lines[start]);
        var j = start + 1;
        while (j < lines.len) : (j += 1) {
            const t = std.mem.trim(u8, lines[j], " \t\r");
            if (t.len == 0) continue;
            if (indent_of(lines[j]) <= base) break;
        }
        return .{ .from = start + 1, .to = j };
    }
    var depth: isize = 0;
    var opened = false;
    var j = start;
    while (j < lines.len and j < start + 2000) : (j += 1) {
        var in_str: u8 = 0;
        const l = lines[j];
        var k: usize = 0;
        while (k < l.len) : (k += 1) {
            const c = l[k];
            if (in_str != 0) {
                if (c == '\\') {
                    k += 1;
                } else if (c == in_str) in_str = 0;
                continue;
            }
            if (c == '"' or c == '\'' or c == '`') {
                in_str = c;
            } else if (c == '/' and k + 1 < l.len and l[k + 1] == '/') {
                break;
            } else if (c == '{') {
                depth += 1;
                opened = true;
            } else if (c == '}') {
                depth -= 1;
            }
        }
        if (opened and depth <= 0) return .{ .from = start, .to = j + 1 };
        // Cuerpo de expresión sin llaves en la línea de la firma.
        if (!opened and j == start and (std.mem.indexOf(u8, l, "=>") != null or std.mem.indexOf(u8, l, ") =") != null or std.mem.indexOf(u8, l, "): ") != null and std.mem.indexOf(u8, l, " = ") != null)) {
            return .{ .from = start, .to = start + 1 };
        }
        if (!opened and j > start + 8) break;
    }
    return .{ .from = start, .to = start };
}

fn exitLines(alloc: Allocator, lines: []const []const u8, start: usize, path: []const u8) ![]u8 {
    const r = bodyRange(lines, start, path);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var j = r.from;
    while (j < r.to) : (j += 1) {
        const l = lines[j];
        // Cuerpo de expresión: lo que sigue al `=>` / `=` es lo que devuelve.
        if (j == start) {
            if (std.mem.indexOf(u8, l, "=>")) |k| {
                try out.appendSlice(alloc, std.mem.trim(u8, l[k + 2 ..], " \t\r{"));
                try out.append(alloc, '\n');
            } else if (std.mem.indexOf(u8, l, " = ")) |k| if (std.mem.lastIndexOfScalar(u8, l[0..k], ')') != null) {
                try out.appendSlice(alloc, std.mem.trim(u8, l[k + 3 ..], " \t\r{"));
                try out.append(alloc, '\n');
            };
            continue;
        }
        if (!isExitLine(l)) continue;
        try out.appendSlice(alloc, std.mem.trim(u8, l, " \t\r"));
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

/// Definiciones con la MISMA firma cuyo `return`/`throw`/`raise`/`Err(`
/// cambió (sin las que cambiaron de firma: esas ya tienen su radio).
pub fn changedExits(alloc: Allocator, changes: []const edit_watch.Change) ![]Definition {
    var out: std.ArrayList(Definition) = .empty;
    errdefer out.deinit(alloc);
    for (changes) |change| {
        const before = change.before orelse continue;
        const after = change.after orelse continue;
        const lang = langOf(change.path);
        var old = try signaturesLang(alloc, before, lang);
        defer freeSignatures(alloc, &old);
        var new = try signaturesLang(alloc, after, lang);
        defer freeSignatures(alloc, &new);
        var bl: std.ArrayList([]const u8) = .empty;
        defer bl.deinit(alloc);
        var al: std.ArrayList([]const u8) = .empty;
        defer al.deinit(alloc);
        var it_b = std.mem.splitScalar(u8, before, '\n');
        while (it_b.next()) |l| try bl.append(alloc, l);
        var it_a = std.mem.splitScalar(u8, after, '\n');
        while (it_a.next()) |l| try al.append(alloc, l);
        for (old.items) |sig| {
            if (out.items.len >= max_exit_symbols) return out.toOwnedSlice(alloc);
            const twin = for (new.items) |n| {
                if (std.mem.eql(u8, n.name, sig.name) and std.mem.eql(u8, n.text, sig.text)) break n;
            } else continue;
            // Un nombre repetido en el archivo: no se sabe cuál es cuál.
            var same: usize = 0;
            for (old.items) |o| {
                if (std.mem.eql(u8, o.name, sig.name)) same += 1;
            }
            if (same != 1) continue;
            const e0 = try exitLines(alloc, bl.items, sig.line - 1, change.path);
            defer alloc.free(e0);
            const e1 = try exitLines(alloc, al.items, twin.line - 1, change.path);
            defer alloc.free(e1);
            if (std.mem.eql(u8, e0, e1)) continue;
            try out.append(alloc, .{ .name = sig.name, .path = change.path, .line = sig.line });
        }
    }
    return out.toOwnedSlice(alloc);
}

/// La línea para una definición cuyo resultado cambió, con sus callers
/// directos (JSON de `impactCommand`). null si nadie la llama o el JSON no
/// se entiende: ahí no hay a quién avisar.
pub fn summarizeExitChange(alloc: Allocator, def: Definition, json_text: []const u8) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var direct: std.ArrayList(Sym) = .empty;
    if (!try collectAffected(a, json_text, def, &direct)) return null;
    if (direct.items.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "This edit changed what {s} returns or throws ({s}:{d}) without changing its signature. {d} direct caller{s} handle{s} its result: ", .{
        def.name,                               def.path,                               def.line, direct.items.len,
        if (direct.items.len == 1) "" else "s", if (direct.items.len == 1) "s" else "",
    });
    for (direct.items[0..@min(direct.items.len, max_indirect_listed)], 0..) |d, k| {
        if (k > 0) try out.appendSlice(alloc, ", ");
        try out.print(alloc, "{s} ({s})", .{ d.name, d.file });
    }
    if (direct.items.len > max_indirect_listed) try out.print(alloc, " (+{d} more)", .{direct.items.len - max_indirect_listed});
    try out.appendSlice(alloc, "; check that they still handle the new result.");
    return try out.toOwnedSlice(alloc);
}

/// ¿Las líneas del dependiente (el que empieza en `start_line` del
/// contenido de antes) que nombran a `name` ya no existen tal cual después?
/// Así se ve que el comando corrigió sus llamadas. Una llamada en varias
/// líneas cuya primera línea no cambió cuenta como no corregida.
fn callLinesRewritten(before: ?[]const u8, after: []const u8, name: []const u8, start_line: i64, path: []const u8) bool {
    const b = before orelse return false;
    if (start_line <= 0) return false;
    var buf: [4096][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, b, '\n');
    while (it.next()) |l| {
        if (n == buf.len) return false;
        buf[n] = l;
        n += 1;
    }
    const s: usize = @intCast(start_line - 1);
    if (s >= n) return false;
    const r = bodyRange(buf[0..n], s, path);
    const to = if (r.to > r.from) r.to else @min(n, s + 1);
    var calls: usize = 0;
    var j = if (r.to > r.from) r.from else s;
    while (j < to) : (j += 1) {
        const line = std.mem.trim(u8, buf[j], " \t\r");
        if (std.mem.indexOf(u8, line, name) == null) continue;
        calls += 1;
        if (std.mem.indexOf(u8, after, line) != null) return false;
    }
    return calls > 0;
}

/// Cita un valor para /bin/sh (mismo criterio que Grepy).
fn appendQuoted(alloc: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(alloc, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, ch);
    }
    try out.append(alloc, '\'');
}

/// Dependientes directos (depth 1: los que llaman a la firma vieja), en
/// JSON para resumirlos sin depender del formato de texto de codegraph.
pub fn impactCommand(alloc: Allocator, def: Definition) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "codegraph impact ");
    try appendQuoted(alloc, &out, def.name);
    try out.appendSlice(alloc, " --file ");
    try appendQuoted(alloc, &out, def.path);
    try out.appendSlice(alloc, " --depth 1 --json");
    return out.toOwnedSlice(alloc);
}

/// Dependientes hasta `depth` niveles (para la línea de indirectos).
pub fn impactCommandDepth(alloc: Allocator, def: Definition, depth: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "codegraph impact ");
    try appendQuoted(alloc, &out, def.name);
    try out.appendSlice(alloc, " --file ");
    try appendQuoted(alloc, &out, def.path);
    try out.print(alloc, " --depth {d} --json", .{depth});
    return out.toOwnedSlice(alloc);
}

/// Indirectos que se nombran en la línea del radio.
pub const max_indirect_listed: usize = 5;

const Sym = struct { name: []const u8, file: []const u8 };

fn collectAffected(a: Allocator, json_text: []const u8, def: Definition, out: *std.ArrayList(Sym)) !bool {
    const start = std.mem.indexOfScalar(u8, json_text, '{') orelse return false;
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, json_text[start..], .{}) catch return false;
    const defs = field(root, "definitions") orelse return false;
    if (defs != .array) return false;
    for (defs.array.items) |entry| {
        if (field(entry, "filteredOut")) |fo| if (fo == .bool and fo.bool) continue;
        const aff = field(entry, "affected") orelse continue;
        if (aff != .array) continue;
        for (aff.array.items) |x| {
            const kind = strField(x, "kind");
            if (std.mem.eql(u8, kind, "file") or std.mem.eql(u8, kind, "module")) continue;
            const name = strField(x, "name");
            const file = strField(x, "filePath");
            if (name.len == 0) continue;
            if (std.mem.eql(u8, name, def.name) and std.mem.eql(u8, file, def.path)) continue;
            const seen = for (out.items) |o| {
                if (std.mem.eql(u8, o.name, name) and std.mem.eql(u8, o.file, file)) break true;
            } else false;
            if (!seen) try out.append(a, .{ .name = name, .file = file });
        }
    }
    return true;
}

/// La línea de dependientes indirectos (pendiente #7 de Grepy.md: el radio
/// era solo de profundidad 1). `direct_json` es el impact de profundidad 1;
/// `deep_json`, el de profundidad 2. null si no hay indirectos o si algún
/// JSON no se entiende.
pub fn indirectNote(alloc: Allocator, def: Definition, direct_json: []const u8, deep_json: []const u8) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var direct: std.ArrayList(Sym) = .empty;
    var deep: std.ArrayList(Sym) = .empty;
    if (!try collectAffected(a, direct_json, def, &direct)) return null;
    if (!try collectAffected(a, deep_json, def, &deep)) return null;
    if (direct.items.len == 0) return null;
    var extra: std.ArrayList(Sym) = .empty;
    for (deep.items) |d| {
        const is_direct = for (direct.items) |x| {
            if (std.mem.eql(u8, x.name, d.name) and std.mem.eql(u8, x.file, d.file)) break true;
        } else false;
        if (!is_direct) try extra.append(a, d);
    }
    if (extra.items.len == 0) return null;
    var files: std.ArrayList([]const u8) = .empty;
    for (extra.items) |e| {
        const seen = for (files.items) |f| {
            if (std.mem.eql(u8, f, e.file)) break true;
        } else false;
        if (!seen) try files.append(a, e.file);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "One level further, {d} more symbol{s} in {d} file{s} call those dependents: ", .{
        extra.items.len, if (extra.items.len == 1) "" else "s",
        files.items.len, if (files.items.len == 1) "" else "s",
    });
    for (extra.items[0..@min(extra.items.len, max_indirect_listed)], 0..) |e, k| {
        if (k > 0) try out.appendSlice(alloc, ", ");
        try out.print(alloc, "{s} ({s})", .{ e.name, e.file });
    }
    if (extra.items.len > max_indirect_listed) try out.print(alloc, " (+{d} more)", .{extra.items.len - max_indirect_listed});
    try out.appendSlice(alloc, ". They break too only if the change leaks through the dependents' own signatures.");
    return try out.toOwnedSlice(alloc);
}

/// Etiqueta de la fila del transcript, con la forma de Grepy.
pub fn label(alloc: Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "graph impact '{s}'", .{name});
}

fn field(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn strField(v: std.json.Value, key: []const u8) []const u8 {
    const f = field(v, key) orelse return "";
    return if (f == .string) f.string else "";
}

fn intField(v: std.json.Value, key: []const u8) i64 {
    const f = field(v, key) orelse return 0;
    return if (f == .integer) f.integer else 0;
}

/// Resumen para el modelo (y la fila del transcript) a partir del JSON de
/// `impactCommand`. null si codegraph no conoce el símbolo (lenguaje sin
/// gramática, archivo fuera del índice): ahí no hay nada útil que decir.
pub fn summarize(alloc: Allocator, def: Definition, json_text: []const u8) !?[]u8 {
    return summarizeWithChanges(alloc, def, json_text, &.{});
}

pub fn summarizeWithChanges(alloc: Allocator, def: Definition, json_text: []const u8, changes: []const edit_watch.Change) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const start = std.mem.indexOfScalar(u8, json_text, '{') orelse return null;
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, json_text[start..], .{}) catch return null;
    if (field(root, "filteredOut")) |fo| {
        if (fo == .bool and fo.bool) return null;
    }
    const defs = field(root, "definitions") orelse return null;
    if (defs != .array or defs.array.items.len == 0) return null;

    const Group = struct { file: []const u8, updated_in_this_command: bool, names: std.ArrayList(u8) };
    var groups: std.ArrayList(Group) = .empty;
    var total: usize = 0;
    var updated_total: usize = 0;
    var old_group_count: usize = 0;
    var listed: usize = 0;
    var where: []const u8 = def.path;
    var located = false;
    for (defs.array.items) |entry| {
        if (field(entry, "filteredOut")) |fo| {
            if (fo == .bool and fo.bool) continue;
        }
        const d = field(entry, "definition") orelse continue;
        const id = strField(d, "id");
        if (!located) {
            located = true;
            // cbm no da la línea de la definición: entonces solo el archivo.
            const line = intField(d, "startLine");
            where = if (line > 0) try std.fmt.allocPrint(a, "{s}:{d}", .{ strField(d, "filePath"), line }) else strField(d, "filePath");
        }
        const affected = field(entry, "affected") orelse continue;
        if (affected != .array) continue;
        for (affected.array.items) |dep| {
            if (std.mem.eql(u8, strField(dep, "id"), id)) continue;
            const file = strField(dep, "filePath");
            var changed_in_command = false;
            var old_name_absent = false;
            for (changes) |ch| {
                if (std.mem.eql(u8, ch.path, file)) {
                    changed_in_command = true;
                    if (ch.after) |after| {
                        if (std.mem.indexOf(u8, after, def.name) == null) {
                            old_name_absent = true;
                        }
                    }
                    break;
                }
            }
            // Cambio de firma con los callers corregidos en el mismo comando
            // (sesión real del 2026-11-01: el radio decía "still use the
            // old definition" de 4 callers ya actualizados).
            const calls_rewritten = changed_in_command and !old_name_absent and for (changes) |ch| {
                if (std.mem.eql(u8, ch.path, file)) {
                    if (ch.after) |after| break callLinesRewritten(ch.before, after, def.name, intField(dep, "startLine"), file);
                    break false;
                }
            } else false;
            if (changed_in_command and (old_name_absent or calls_rewritten)) {
                updated_total += 1;
                if (listed >= max_listed) continue;
                listed += 1;
                const updated_group = for (groups.items) |*g| {
                    if (std.mem.eql(u8, g.file, file) and g.updated_in_this_command) break g;
                } else blk: {
                    try groups.append(a, .{ .file = file, .updated_in_this_command = true, .names = .empty });
                    break :blk &groups.items[groups.items.len - 1];
                };
                if (updated_group.names.items.len > 0) try updated_group.names.appendSlice(a, ", ");
                try updated_group.names.print(a, "{s}:{d}", .{ strField(dep, "name"), intField(dep, "startLine") });
                continue;
            }
            total += 1;
            if (listed >= max_listed) continue;
            listed += 1;
            const group = for (groups.items) |*g| {
                if (std.mem.eql(u8, g.file, file) and !g.updated_in_this_command) break g;
            } else blk: {
                try groups.append(a, .{ .file = file, .updated_in_this_command = false, .names = .empty });
                old_group_count += 1;
                break :blk &groups.items[groups.items.len - 1];
            };
            if (group.names.items.len > 0) try group.names.appendSlice(a, ", ");
            try group.names.print(a, "{s}:{d}", .{ strField(dep, "name"), intField(dep, "startLine") });
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (total == 0 and updated_total > 0) {
        try out.print(alloc, "This edit changed the definition of {s} ({s}). {d} direct dependent{s} {s} updated in the same command:", .{
            def.name,
            where,
            updated_total,
            if (updated_total == 1) "" else "s",
            if (updated_total == 1) "was" else "were",
        });
        for (groups.items) |g| try out.print(alloc, "\n{s}: {s}", .{ g.file, g.names.items });
        return try out.toOwnedSlice(alloc);
    }
    if (total == 0) {
        try out.print(alloc, "This edit changed the definition of {s} ({s}). No other code calls it, so nothing else needs updating.", .{ def.name, where });
        return try out.toOwnedSlice(alloc);
    }
    try out.print(alloc, "This edit changed the definition of {s} ({s}). {d} direct dependent{s} in {d} file{s} still {s} the old definition; update the ones the change breaks:", .{
        def.name,                          where,
        total,                             if (total == 1) "" else "s",
        old_group_count,                   if (old_group_count == 1) "" else "s",
        if (total == 1) "uses" else "use",
    });
    // Primero lo que sigue roto; los ya corregidos van aparte (antes salían
    // mezclados en la misma lista).
    for (groups.items) |g| if (!g.updated_in_this_command) try out.print(alloc, "\n{s}: {s}", .{ g.file, g.names.items });
    if (total > listed) try out.print(alloc, "\n... +{d} more (Grepy graph impact for the full list)", .{total - listed});
    if (updated_total > 0) {
        try out.print(alloc, "\nUpdated in the same command: {d} dependent{s}:", .{ updated_total, if (updated_total == 1) "" else "s" });
        for (groups.items) |g| if (g.updated_in_this_command) try out.print(alloc, "\n{s}: {s}", .{ g.file, g.names.items });
    }
    return try out.toOwnedSlice(alloc);
}
