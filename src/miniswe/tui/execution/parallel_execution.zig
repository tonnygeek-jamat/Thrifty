//! Ejecución multitask de herramientas en paralelo para Thrifty (feature MULTITASK).
//! Inspirado en el motor de ejecución paralela de fx:
//! src/core/agent/runtime/parallel_execution.zig.
//!
//! Principios:
//! 1. Clasificación estricta de solo lectura (isReadOnlyBashCommand / isReadOnlyAction)
//!    sobre el lexer de shell (palabras sin comillas); lo que el guard destructivo
//!    marca nunca entra en un grupo.
//! 2. Semántica de barrera (Leading Parallel Group): las acciones de lectura consecutivas
//!    corren en paralelo; cualquier comando mutador actúa como barrera secuencial aislada.
//! 3. Aislamiento total: cada slot tiene su propia ArenaAllocator y proceso independiente;
//!    lo que sale del grupo (salidas e interrupciones) se copia a la memoria del dueño.
//! 4. Un resultado por comando y en su índice (fx materializeParallelAttempt): terminó,
//!    falló o no llegó a correr; un fallo o un Esc nunca mueven ni pisan a los hermanos.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const exceptions = @import("../../exceptions.zig");
const environments = @import("../../environments.zig");
const serialize_mod = @import("../../serialize.zig");
const io_mod = @import("../shared/io.zig");
const shell_lex = @import("shell_lex.zig");
const procrun = @import("../../procrun.zig");
const command_guard = @import("command_guard.zig");

pub const GroupKind = enum {
    none,
    read_only,
    mutating,
};

pub const LeadingGroup = struct {
    kind: GroupKind = .none,
    len: usize = 0,
};

/// ¿El comando bash solo lee? Se analiza con el lexer de shell (palabras ya
/// sin comillas) y cada comando simple tiene que ser una lectura conocida:
/// ante cualquier duda (sintaxis que el lexer no analiza, un binario fuera de
/// la lista, una opción que escribe o ejecuta otro programa) la respuesta es
/// no, y la acción corre sola por el camino normal.
pub fn isReadOnlyBashCommand(raw_cmd: []const u8) bool {
    // La entrega del arnés nunca se adelanta en un grupo.
    if (std.mem.indexOf(u8, raw_cmd, "COMPLETE_TASK") != null) return false;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const parsed = (shell_lex.parse(arena.allocator(), raw_cmd) catch return false) orelse return false;
    if (parsed.simples.len == 0) return false;
    for (parsed.ops) |op| if (!operatorAllowed(op)) return false;
    for (parsed.simples) |simple| if (!isReadOnlySimple(simple)) return false;
    return true;
}

/// Cada comando corre en un bash nuevo: `cd X && …`, `a; b` o `a || b`
/// con lecturas en todos los tramos siguen siendo una lectura. En segundo
/// plano (`&`) no: el proceso sobreviviría al comando.
fn operatorAllowed(op: shell_lex.Op) bool {
    return switch (op) {
        .pipe, .pipe_all, .and_if, .or_if, .seq => true,
        .background => false,
    };
}

/// Redirecciones que no escriben archivos: entrada (`<`, `<<<`), duplicar
/// descriptores (`2>&1`, `>&2`) y tirar la salida a /dev/null.
fn redirectAllowed(r: shell_lex.Redirect) bool {
    const op = r.op;
    if (std.mem.eql(u8, op, "<") or std.mem.eql(u8, op, "<<<")) return true;
    if (std.mem.eql(u8, op, ">&") or std.mem.eql(u8, op, "<&")) {
        if (std.mem.eql(u8, r.target, "-") or allDigits(r.target)) return true;
        return std.mem.eql(u8, op, ">&") and std.mem.eql(u8, r.target, "/dev/null");
    }
    const writes = [_][]const u8{ ">", ">>", ">|", "&>", "&>>" };
    for (writes) |w| {
        if (std.mem.eql(u8, op, w)) return std.mem.eql(u8, r.target, "/dev/null");
    }
    // `<>` abre (y crea) para escribir.
    return false;
}

fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn isReadOnlySimple(simple: shell_lex.Simple) bool {
    for (simple.redirects) |r| if (!redirectAllowed(r)) return false;
    var words = simple.words;
    while (words.len > 0 and assignmentName(words[0].text) != null) : (words = words[1..]) {
        if (!safeAssignment(words[0].text)) return false;
    }
    if (words.len == 0) return false;
    for (words) |w| if (std.mem.indexOf(u8, w.text, "COMPLETE_TASK") != null) return false;
    const bin = commandName(words[0].text) orelse return false;
    return binaryReadOnly(bin, words[1..]);
}

/// `NOMBRE=valor` al inicio de un comando simple: el nombre, si lo es.
fn assignmentName(word: []const u8) ?[]const u8 {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return null;
    if (eq == 0) return null;
    const name = word[0..eq];
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return null;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return null;
    return name;
}

/// Variables que solo cambian cómo se muestra la salida. PATH, LD_*, DYLD_*,
/// GIT_* (GIT_EXTERNAL_DIFF, GIT_CONFIG_*) cambian QUÉ se ejecuta: fuera.
fn safeAssignment(word: []const u8) bool {
    const name = assignmentName(word) orelse return false;
    const value = word[name.len + 1 ..];
    const display = [_][]const u8{ "LANG", "LANGUAGE", "TZ", "COLUMNS", "LINES", "NO_COLOR", "CLICOLOR", "CLICOLOR_FORCE", "TERM", "GREP_COLOR", "GREP_COLORS", "LESS" };
    for (display) |safe| if (std.mem.eql(u8, name, safe)) return true;
    if (std.mem.startsWith(u8, name, "LC_")) return true;
    // Un paginador sin TTY no corre, pero solo se acepta el inofensivo.
    const pagers = [_][]const u8{ "PAGER", "GIT_PAGER", "MANPAGER" };
    for (pagers) |pager| {
        if (std.mem.eql(u8, name, pager)) return value.len == 0 or std.mem.eql(u8, value, "cat");
    }
    return false;
}

/// Nombre del binario: una palabra sin ruta, o una ruta absoluta a un
/// directorio del sistema. `./cat` o `node_modules/.bin/rg` pueden ser
/// cualquier programa con nombre de herramienta: null.
fn commandName(word: []const u8) ?[]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, word, '/') orelse return word;
    const dir = word[0 .. slash + 1];
    const trusted = [_][]const u8{ "/bin/", "/usr/bin/", "/usr/local/bin/", "/opt/homebrew/bin/", "/sbin/", "/usr/sbin/" };
    for (trusted) |t| if (std.mem.eql(u8, dir, t)) return word[slash + 1 ..];
    return null;
}

/// Lecturas sin opciones peligrosas: cualquier argumento vale.
const plain_reads = [_][]const u8{
    "cat",     "head",      "wc",        "ls",      "pwd",      "which",   "whereis",  "echo",
    "nl",      "true",      "false",     "cut",     "tr",       "column",  "jq",       "grep",
    "egrep",   "fgrep",     "stat",      "du",      "realpath", "dirname", "basename", "readlink",
    "seq",     "uname",     "whoami",    "id",      "printenv", "md5",     "md5sum",   "shasum",
    "sha1sum", "sha256sum", "sha512sum", "strings", "cmp",      "comm",    "paste",    "fold",
    "fmt",     "expand",    "unexpand",  "rev",     "tac",      "test",    "[",        "od",
    "hexdump", "type",
};

fn binaryReadOnly(bin: []const u8, args: []const shell_lex.Word) bool {
    for (plain_reads) |name| if (std.mem.eql(u8, bin, name)) return true;
    // Cambiar de directorio solo afecta al bash de este comando.
    if (std.mem.eql(u8, bin, "cd") or std.mem.eql(u8, bin, "pushd") or std.mem.eql(u8, bin, "popd")) return true;
    if (std.mem.eql(u8, bin, "printf")) return printfReadOnly(args);
    if (std.mem.eql(u8, bin, "sed")) return sedReadOnly(args);
    if (std.mem.eql(u8, bin, "awk") or std.mem.eql(u8, bin, "gawk") or std.mem.eql(u8, bin, "mawk") or std.mem.eql(u8, bin, "nawk")) return awkReadOnly(args);
    if (std.mem.eql(u8, bin, "tail")) return tailReadOnly(args);
    if (std.mem.eql(u8, bin, "diff")) return diffReadOnly(args);
    if (std.mem.eql(u8, bin, "sort")) return sortReadOnly(args);
    if (std.mem.eql(u8, bin, "uniq")) return positionalCount(args) <= 1;
    if (std.mem.eql(u8, bin, "xxd")) return positionalCount(args) <= 1;
    if (std.mem.eql(u8, bin, "find")) return findReadOnly(args);
    if (std.mem.eql(u8, bin, "rg")) return rgReadOnly(args);
    if (std.mem.eql(u8, bin, "file")) return fileReadOnly(args);
    if (std.mem.eql(u8, bin, "tree")) return treeReadOnly(args);
    if (std.mem.eql(u8, bin, "command")) return commandLookupOnly(args);
    if (std.mem.eql(u8, bin, "git")) return gitReadOnly(args);
    return false;
}

/// Opción corta agrupada (`-qf`), no un número (`-20`) ni `-` solo.
fn shortCluster(arg: []const u8) ?[]const u8 {
    if (arg.len < 2 or arg[0] != '-' or arg[1] == '-') return null;
    if (std.ascii.isDigit(arg[1])) return null;
    return arg[1..];
}

/// Argumentos que no son opciones. `-` (stdin) cuenta: en `uniq - out` el
/// segundo es el archivo que se escribe.
fn positionalCount(args: []const shell_lex.Word) usize {
    var n: usize = 0;
    var options_done = false;
    for (args) |arg| {
        const text = arg.text;
        if (!options_done and std.mem.eql(u8, text, "--")) {
            options_done = true;
            continue;
        }
        if (!options_done and text.len > 1 and text[0] == '-') continue;
        n += 1;
    }
    return n;
}

/// `tail -f/-F/--follow` espera para siempre, también agrupado (`-qf`,
/// `-fn 5`), abreviado (`--fol`) o tras una cuenta (`-100f`, `+10f`).
fn tailReadOnly(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        const text = arg.text;
        if (std.mem.startsWith(u8, text, "--f")) return false;
        if (text.len > 1 and (text[0] == '-' or text[0] == '+') and std.ascii.isDigit(text[1])) {
            if (std.mem.indexOfAny(u8, text, "fF") != null) return false;
            continue;
        }
        const cluster = shortCluster(text) orelse continue;
        for (cluster) |c| {
            if (c == 'f' or c == 'F') return false;
            // -n/-c/-s llevan su valor pegado: lo que sigue ya no son opciones.
            if (c == 'n' or c == 'c' or c == 's') break;
        }
    }
    return true;
}

/// `sort -o` escribe (también `-uo`, `--output`, `--out`) y
/// `--compress-program` ejecuta otro programa (también abreviado).
fn sortReadOnly(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        const text = arg.text;
        if (std.mem.startsWith(u8, text, "--o") or std.mem.startsWith(u8, text, "--co")) return false;
        const cluster = shortCluster(text) orelse continue;
        for (cluster) |c| {
            if (c == 'o') return false;
            // -k/-t/-S/-T llevan su valor pegado.
            if (c == 'k' or c == 't' or c == 'S' or c == 'T') break;
        }
    }
    return true;
}

/// `printf -v VAR` fija una variable del bash: en una cadena podría
/// cambiar PATH para el comando siguiente.
fn printfReadOnly(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg.text, "--")) break;
        if (std.mem.startsWith(u8, arg.text, "-v")) return false;
        if (arg.text.len == 0 or arg.text[0] != '-') break;
    }
    return true;
}

/// sed que solo imprime: sin `-i` (edita en sitio), sin `-f` (script que no
/// se ve) y con un script de comandos que no escriben (`w`, `s///w`), no
/// ejecutan (`e`, `s///e`) ni leen otros archivos (`r`, `R`).
fn sedReadOnly(args: []const shell_lex.Word) bool {
    var script_seen = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const text = args[i].text;
        if (std.mem.eql(u8, text, "--")) {
            if (!script_seen) {
                if (i + 1 >= args.len or !sedScriptReadOnly(args[i + 1].text)) return false;
                script_seen = true;
            }
            break;
        }
        if (std.mem.startsWith(u8, text, "--")) {
            if (std.mem.startsWith(u8, text, "--expression=")) {
                if (!sedScriptReadOnly(text["--expression=".len..])) return false;
                script_seen = true;
                continue;
            }
            if (std.mem.eql(u8, text, "--expression")) {
                i += 1;
                if (i >= args.len or !sedScriptReadOnly(args[i].text)) return false;
                script_seen = true;
                continue;
            }
            const harmless = [_][]const u8{ "--quiet", "--silent", "--regexp-extended", "--posix", "--null-data", "--separate", "--unbuffered", "--debug", "--sandbox" };
            var ok = false;
            for (harmless) |h| {
                if (std.mem.eql(u8, text, h)) ok = true;
            }
            if (std.mem.startsWith(u8, text, "--line-length=")) ok = true;
            if (!ok) return false;
            continue;
        }
        if (shortCluster(text)) |cluster| {
            var j: usize = 0;
            while (j < cluster.len) : (j += 1) {
                switch (cluster[j]) {
                    'n', 'E', 'r', 's', 'u', 'z' => {},
                    'e' => {
                        const rest = cluster[j + 1 ..];
                        if (rest.len > 0) {
                            if (!sedScriptReadOnly(rest)) return false;
                        } else {
                            i += 1;
                            if (i >= args.len or !sedScriptReadOnly(args[i].text)) return false;
                        }
                        script_seen = true;
                        break;
                    },
                    'l' => return false,
                    else => return false,
                }
            }
            continue;
        }
        if (!script_seen) {
            if (!sedScriptReadOnly(text)) return false;
            script_seen = true;
        }
    }
    return script_seen;
}

/// Script de sed con comandos que solo leen y escriben a stdout.
fn sedScriptReadOnly(script: []const u8) bool {
    var i: usize = 0;
    while (true) {
        while (i < script.len and (script[i] == ' ' or script[i] == '\t' or script[i] == '\n' or script[i] == ';')) i += 1;
        if (i >= script.len) return true;
        if (script[i] == '}') {
            i += 1;
            continue;
        }
        i = sedAddress(script, i) orelse return false;
        if (i < script.len and script[i] == ',') {
            i += 1;
            if (i < script.len and (script[i] == '+' or script[i] == '~')) {
                i += 1;
                const digits_start = i;
                while (i < script.len and std.ascii.isDigit(script[i])) i += 1;
                if (i == digits_start) return false;
            } else {
                const after = sedAddress(script, i) orelse return false;
                if (after == i) return false;
                i = after;
            }
        }
        while (i < script.len and (script[i] == ' ' or script[i] == '\t')) i += 1;
        if (i < script.len and script[i] == '!') i += 1;
        while (i < script.len and (script[i] == ' ' or script[i] == '\t')) i += 1;
        if (i >= script.len) return false;
        const cmd = script[i];
        i += 1;
        switch (cmd) {
            '{' => continue,
            'p', 'P', '=', 'n', 'N', 'd', 'D', 'g', 'G', 'h', 'H', 'x', 'z', 'F' => {},
            'l', 'q', 'Q' => {
                while (i < script.len and (script[i] == ' ' or std.ascii.isDigit(script[i]))) i += 1;
            },
            's' => i = sedSubstitute(script, i) orelse return false,
            'y' => {
                const delim_at = i;
                if (delim_at >= script.len) return false;
                const delim = script[delim_at];
                if (delim == '\\' or delim == '\n') return false;
                const mid = sedDelimited(script, delim_at + 1, delim) orelse return false;
                i = sedDelimited(script, mid, delim) orelse return false;
            },
            else => return false,
        }
        while (i < script.len and (script[i] == ' ' or script[i] == '\t')) i += 1;
        if (i < script.len and script[i] != ';' and script[i] != '\n' and script[i] != '}') return false;
    }
}

/// Dirección opcional en `i`: número (`5`, `0~4`), `$`, `/regex/` (con
/// flags I/M) o `\cregexc`. Devuelve dónde termina (igual a `i` si no hay).
fn sedAddress(script: []const u8, start: usize) ?usize {
    var i = start;
    if (i >= script.len) return i;
    const c = script[i];
    if (std.ascii.isDigit(c)) {
        while (i < script.len and std.ascii.isDigit(script[i])) i += 1;
        if (i < script.len and script[i] == '~') {
            i += 1;
            while (i < script.len and std.ascii.isDigit(script[i])) i += 1;
        }
        return i;
    }
    if (c == '$') return i + 1;
    if (c == '/' or c == '\\') {
        var delim: u8 = '/';
        if (c == '\\') {
            if (i + 1 >= script.len) return null;
            delim = script[i + 1];
            i += 1;
        }
        i = sedDelimited(script, i + 1, delim) orelse return null;
        while (i < script.len and (script[i] == 'I' or script[i] == 'M')) i += 1;
        return i;
    }
    return i;
}

/// Salta texto hasta el `delim` sin escapar y devuelve la posición tras él.
fn sedDelimited(script: []const u8, start: usize, delim: u8) ?usize {
    var i = start;
    while (i < script.len) {
        if (script[i] == '\\') {
            i += 2;
            continue;
        }
        if (script[i] == '\n') return null;
        if (script[i] == delim) return i + 1;
        i += 1;
    }
    return null;
}

/// `s/re/repl/flags` con flags que no escriben ni ejecutan (sin `w`/`e`).
fn sedSubstitute(script: []const u8, start: usize) ?usize {
    if (start >= script.len) return null;
    const delim = script[start];
    if (delim == '\\' or delim == '\n' or delim == ' ') return null;
    const mid = sedDelimited(script, start + 1, delim) orelse return null;
    var i = sedDelimited(script, mid, delim) orelse return null;
    while (i < script.len) : (i += 1) {
        const f = script[i];
        if (f == 'g' or f == 'p' or f == 'i' or f == 'I' or f == 'm' or f == 'M' or std.ascii.isDigit(f)) continue;
        if (f == 'w' or f == 'W' or f == 'e') return null;
        break;
    }
    return i;
}

/// awk que solo imprime a stdout: sin `-f` (programa que no se ve), sin
/// `-i`/`-l`/`-E` (extensiones de gawk, `-i inplace` edita en sitio) y un
/// programa sin redirecciones ni pipes, sin `system`, `getline` ni `@load`.
fn awkReadOnly(args: []const shell_lex.Word) bool {
    var program_seen = false;
    var options_done = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const text = args[i].text;
        if (program_seen) {
            if (!options_done and std.mem.eql(u8, text, "--")) {
                options_done = true;
                continue;
            }
            if (!options_done and text.len > 1 and text[0] == '-') return false;
            continue;
        }
        if (std.mem.eql(u8, text, "--")) {
            options_done = true;
            continue;
        }
        if (std.mem.startsWith(u8, text, "-F") or std.mem.startsWith(u8, text, "-v")) {
            if (text.len == 2) i += 1;
            continue;
        }
        if (text.len > 1 and text[0] == '-') return false;
        if (!awkProgramReadOnly(text)) return false;
        program_seen = true;
    }
    return program_seen;
}

/// Recorre el programa distinguiendo strings, regex y operadores: `>` es
/// una comparación salvo dentro de un `print`/`printf` (ahí redirige a un
/// archivo); `|` fuera de strings y regex (que no sea `||`) es un pipe a un
/// comando; `@` carga extensiones. Llamadas que ejecutan o leen comandos
/// quedan fuera aunque aparezcan en un string.
fn awkProgramReadOnly(program: []const u8) bool {
    const calls = [_][]const u8{ "system", "getline", "close", "fflush" };
    for (calls) |name| if (std.mem.indexOf(u8, program, name) != null) return false;
    var i: usize = 0;
    var in_print = false;
    // Si lo siguiente es un operando, `/` abre una regex; si no, divide.
    var expect_operand = true;
    while (i < program.len) {
        const c = program[i];
        switch (c) {
            '"' => {
                i += 1;
                while (i < program.len and program[i] != '"') : (i += 1) {
                    if (program[i] == '\\') i += 1;
                }
                if (i >= program.len) return false;
                i += 1;
                expect_operand = false;
                continue;
            },
            '/' => {
                if (expect_operand) {
                    i += 1;
                    while (i < program.len and program[i] != '/') : (i += 1) {
                        if (program[i] == '\\') i += 1;
                        if (i < program.len and program[i] == '\n') return false;
                    }
                    if (i >= program.len) return false;
                    i += 1;
                    expect_operand = false;
                    continue;
                }
                expect_operand = true;
            },
            '>' => {
                if (in_print) return false;
                expect_operand = true;
            },
            '|' => {
                if (i + 1 < program.len and program[i + 1] == '|') {
                    i += 2;
                    expect_operand = true;
                    continue;
                }
                return false;
            },
            '@' => return false,
            '#' => {
                while (i < program.len and program[i] != '\n') i += 1;
                continue;
            },
            '\\' => {
                if (i + 1 < program.len and program[i + 1] == '\n') {
                    i += 2;
                    continue;
                }
                if (i + 2 < program.len and program[i + 1] == '\r' and program[i + 2] == '\n') {
                    i += 3;
                    continue;
                }
            },
            ';', '\n', '{', '}' => {
                in_print = false;
                expect_operand = true;
            },
            ' ', '\t' => {},
            ')', ']' => expect_operand = false,
            else => {
                if (std.ascii.isAlphabetic(c) or c == '_') {
                    const start = i;
                    while (i < program.len and (std.ascii.isAlphanumeric(program[i]) or program[i] == '_')) i += 1;
                    const ident = program[start..i];
                    if (std.mem.eql(u8, ident, "print") or std.mem.eql(u8, ident, "printf")) {
                        in_print = true;
                        expect_operand = true;
                    } else {
                        expect_operand = false;
                    }
                    continue;
                }
                if (std.ascii.isDigit(c)) {
                    while (i < program.len and (std.ascii.isAlphanumeric(program[i]) or program[i] == '.')) i += 1;
                    expect_operand = false;
                    continue;
                }
                // Operadores, `$`, `(`, `,`: lo que sigue es un operando.
                expect_operand = true;
            },
        }
        i += 1;
    }
    return true;
}

/// Algunas variantes de diff escriben con `-o`/`--output`.
fn diffReadOnly(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg.text, "--output") or std.mem.eql(u8, arg.text, "-o")) return false;
    }
    return true;
}

fn findReadOnly(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        const text = arg.text;
        if (std.mem.eql(u8, text, "-delete") or std.mem.eql(u8, text, "-fls") or
            std.mem.startsWith(u8, text, "-exec") or std.mem.startsWith(u8, text, "-ok") or
            std.mem.startsWith(u8, text, "-fprint")) return false;
    }
    return true;
}

/// `--pre` y `--hostname-bin` ejecutan el programa que se les dé.
fn rgReadOnly(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        const text = arg.text;
        if (std.mem.startsWith(u8, text, "--pre") or std.mem.startsWith(u8, text, "--hostname-bin")) return false;
    }
    return true;
}

/// `file -C` compila un archivo mágico (escribe `.mgc`).
fn fileReadOnly(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        const text = arg.text;
        if (std.mem.startsWith(u8, text, "--comp")) return false;
        const cluster = shortCluster(text) orelse continue;
        for (cluster) |c| {
            if (c == 'C') return false;
            if (c == 'm' or c == 'f' or c == 'F' or c == 'e' or c == 'P') break;
        }
    }
    return true;
}

/// `tree -o archivo` escribe la salida.
fn treeReadOnly(args: []const shell_lex.Word) bool {
    for (args) |arg| {
        const text = arg.text;
        if (std.mem.startsWith(u8, text, "--o")) return false;
        const cluster = shortCluster(text) orelse continue;
        for (cluster) |c| {
            if (c == 'o') return false;
            if (c == 'L' or c == 'P' or c == 'I' or c == 'H' or c == 'T') break;
        }
    }
    return true;
}

/// `command -v x` busca; `command x` lo ejecuta.
fn commandLookupOnly(args: []const shell_lex.Word) bool {
    if (args.len == 0) return false;
    return std.mem.eql(u8, args[0].text, "-v") or std.mem.eql(u8, args[0].text, "-V");
}

const git_reads = [_][]const u8{
    "status",   "diff", "log",      "show",     "blame",    "ls-files",   "ls-tree",  "rev-parse",
    "rev-list", "grep", "describe", "shortlog", "cat-file", "merge-base", "name-rev",
};

/// `git branch` que solo lista: sin nombres que crear ni opciones que
/// borren, muevan o cambien el upstream. Los argumentos posicionales solo
/// valen tras una opción que toma un commit (`--contains X`) o con
/// `--list` (patrones).
fn gitBranchListsOnly(args: []const shell_lex.Word) bool {
    const flags = [_][]const u8{ "-a", "--all", "-r", "--remotes", "-v", "-vv", "--verbose", "--show-current", "-l", "--list", "-i", "--ignore-case", "--no-color", "--no-column" };
    const takes_commit = [_][]const u8{ "--contains", "--no-contains", "--merged", "--no-merged", "--points-at" };
    var listing = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const text = args[i].text;
        var known = false;
        for (flags) |f| {
            if (std.mem.eql(u8, text, f)) known = true;
        }
        if (std.mem.eql(u8, text, "-l") or std.mem.eql(u8, text, "--list")) listing = true;
        if (known) continue;
        var commit_flag = false;
        for (takes_commit) |f| {
            if (std.mem.eql(u8, text, f)) commit_flag = true;
            if (std.mem.startsWith(u8, text, f) and text.len > f.len and text[f.len] == '=') known = true;
        }
        if (commit_flag) {
            i += 1;
            continue;
        }
        if (known or std.mem.startsWith(u8, text, "--sort=") or std.mem.startsWith(u8, text, "--format=") or
            std.mem.startsWith(u8, text, "--color=") or std.mem.startsWith(u8, text, "--column=")) continue;
        if (text.len > 0 and text[0] == '-') return false;
        if (!listing) return false;
    }
    return true;
}

/// Subcomandos de git con forma de listado (`git remote -v`, `git stash
/// list`, `git worktree list`, `git reflog`): solo esas formas.
fn gitListingOnly(sub: []const u8, args: []const shell_lex.Word) bool {
    if (std.mem.eql(u8, sub, "branch")) return gitBranchListsOnly(args);
    const first: []const u8 = if (args.len > 0) args[0].text else "";
    if (std.mem.eql(u8, sub, "remote")) {
        return args.len == 0 or std.mem.eql(u8, first, "-v") or std.mem.eql(u8, first, "--verbose") or
            std.mem.eql(u8, first, "get-url");
    }
    if (std.mem.eql(u8, sub, "stash")) return std.mem.eql(u8, first, "list") or std.mem.eql(u8, first, "show");
    if (std.mem.eql(u8, sub, "worktree")) return std.mem.eql(u8, first, "list");
    if (std.mem.eql(u8, sub, "reflog")) {
        return args.len == 0 or std.mem.eql(u8, first, "show") or (first.len > 0 and first[0] == '-');
    }
    return false;
}

/// git solo con subcomandos de inspección. Fuera: `-c` (config arbitraria),
/// `--ext-diff`/`--textconv` (programas externos), `--output` (escribe) y
/// `git grep -O` (abre un paginador/editor con los resultados).
fn gitReadOnly(args: []const shell_lex.Word) bool {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const text = args[i].text;
        if (std.mem.eql(u8, text, "-C")) {
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, text, "--no-pager") or std.mem.eql(u8, text, "-P") or
            std.mem.startsWith(u8, text, "--git-dir=") or std.mem.startsWith(u8, text, "--work-tree=")) continue;
        if (text.len > 0 and text[0] == '-') return false;
        break;
    }
    if (i >= args.len) return false;
    const sub = args[i].text;
    var known = false;
    for (git_reads) |name| {
        if (std.mem.eql(u8, sub, name)) known = true;
    }
    if (!known) return gitListingOnly(sub, args[i + 1 ..]);
    const is_grep = std.mem.eql(u8, sub, "grep");
    for (args[i + 1 ..]) |arg| {
        const text = arg.text;
        if (std.mem.startsWith(u8, text, "--output") or std.mem.eql(u8, text, "--ext-diff") or
            std.mem.eql(u8, text, "--textconv")) return false;
        if (is_grep and std.mem.startsWith(u8, text, "--open")) return false;
        if (is_grep) {
            if (shortCluster(text)) |cluster| {
                if (std.mem.indexOfScalar(u8, cluster, 'O') != null) return false;
            }
        }
    }
    return true;
}

/// Comprueba si una acción del modelo es puramente de lectura (Grepy o
/// comando bash de lectura). Un comando que el guard destructivo marca nunca
/// cuenta como lectura: el grupo paralelo y la confirmación no pueden
/// discrepar, aunque la lista de lecturas crezca.
pub fn isReadOnlyAction(action: Value) bool {
    if (action != .object) return false;
    // Un call vetado no corre: se atiende solo, fuera de cualquier grupo.
    if (action.object.get("rejected") != null) return false;
    if (action.object.get("grepy")) |g| {
        if (g == .string and g.string.len > 0) return true;
    }
    const cmd_val = action.object.get("command") orelse return false;
    if (cmd_val != .string) return false;
    if (command_guard.isDestructiveCommand(cmd_val.string)) return false;
    return isReadOnlyBashCommand(cmd_val.string);
}

/// Clasifica el grupo de acciones inicial según semántica de barreras.
/// Devuelve el tipo de grupo y la longitud del tramo contiguo.
pub fn leadingParallelGroup(actions: []const Value) LeadingGroup {
    if (actions.len == 0) return .{};
    var read_len: usize = 0;
    while (read_len < actions.len and isReadOnlyAction(actions[read_len])) : (read_len += 1) {}
    if (read_len > 0) {
        return .{ .kind = .read_only, .len = read_len };
    }
    return .{ .kind = .mutating, .len = 1 };
}

/// Valor de THRIFTY_MULTITASK: on/off en sus formas comunes (1/0, true/false,
/// on/off, yes/no, sin distinguir mayúsculas). null si no se entiende: el
/// binario avisa y deja el valor de la config, en vez de apagar en silencio.
pub fn parseSwitch(raw: []const u8) ?bool {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const on = [_][]const u8{ "1", "true", "on", "yes" };
    const off = [_][]const u8{ "0", "false", "off", "no" };
    for (on) |word| if (std.ascii.eqlIgnoreCase(text, word)) return true;
    for (off) |word| if (std.ascii.eqlIgnoreCase(text, word)) return false;
    return null;
}

/// Comandos de un grupo corriendo a la vez como máximo (fx acota los grupos
/// que gastan recursos del host). Los demás esperan su turno dentro del grupo.
pub const max_in_flight: usize = 8;

comptime {
    // Cada comando vivo se anota en procrun para matarlo si la TUI muere: un
    // grupo lleno no puede agotar esa tabla.
    std.debug.assert(max_in_flight * 2 <= procrun.max_live_groups);
    // Dos grupos llenos (uno por cada ThriftyApp de un proceso con
    // subagentes) más el indexador de Grepy y su primer build.
    std.debug.assert(max_in_flight * 2 + 4 <= procrun.max_live_groups);
}

/// Lo que pasó con un comando del grupo (fx ParallelToolAttempt), ya en la
/// memoria del dueño: sobrevive a la arena del hilo que lo corrió.
pub const Attempt = union(enum) {
    completed: Completed,
    /// El entorno no pudo correrlo (p. ej. SpawnFailed): no hay salida.
    failed: anyerror,
    /// Esc llegó antes de que arrancara.
    cancelled,
};

pub const Completed = struct {
    out: Value,
    /// La entrega (Submitted) que levantó su salida, copiada al dueño.
    interrupt: ?exceptions.Interrupt = null,
};

const SlotState = enum { pending, started, cancelled, spawn_failed };

pub const SlotVisualStatus = enum(u8) {
    pending = 0,
    running = 1,
    completed = 2,
    failed = 3,
    cancelled = 4,
};

pub const default_heavy_limit: usize = 2;

const Slot = struct {
    arena: std.heap.ArenaAllocator,
    cmd: []const u8,
    /// Tope de este comando en segundos (0 = el del entorno). El dueño lo
    /// fija antes de `pump`: las llamadas a Grepy llevan el del arnés.
    timeout_s: u32 = 0,
    /// Proceso pesado en RAM/CPU (p. ej. `semble` ~1 GB): respeta su propio
    /// semáforo (`heavy_limit`) sin frenar lecturas ligeras del mismo lote.
    heavy: bool = false,
    thread: ?std.Thread = null,
    /// Solo lo escribe el dueño.
    state: SlotState = .pending,
    /// Estado visual publicado atómicamente por el hilo trabajador (0 = en
    /// curso/pendiente, 2 = completado, 3 = fallido, 4 = cancelado).
    done_status: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// Abort de Esc y la interrupción que levante el entorno, por comando:
    /// cada hilo escribe solo en la suya.
    ib: exceptions.InterruptBuffer = .{},
    /// Progreso vivo de este worker (pid, bytes, silencio, subproceso).
    live_progress: procrun.LiveProgress = .{},
    // Los escribe el hilo; el dueño los lee después del join.
    result: ?Value = null,
    err: ?anyerror = null,
    cancelled_before_start: bool = false,
    /// El abort ya estaba levantado cuando falló (fx owner_cancelled_at_error):
    /// solo así un error cuenta como cancelación. Un fallo propio que
    /// precede al Esc sigue siendo un fallo.
    aborted_at_error: bool = false,
};

/// Ejecutor de un grupo de comandos de lectura (fx runParallelCalls). El
/// dueño (el hilo de la TUI) lo conduce para poder seguir pintando:
/// `pump` arranca hilos hasta `limit` a la vez, `wait` duerme hasta que
/// alguno termine (o venza el tick de repintado), y cuando `done` da true,
/// `join` y `attempt` entregan cada resultado en su índice.
pub const Group = struct {
    slots: []Slot,
    env: environments.Environment,
    cwd: []const u8,
    limit: usize,
    heavy_limit: usize = default_heavy_limit,
    /// Comandos terminados: palabra del futex donde duerme el dueño.
    finished: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    heavy_finished: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    started: usize = 0,
    heavy_started: usize = 0,
    settled_non_started: usize = 0,
    aborted: bool = false,
    spawn_attempts: usize = 0,
    /// Contratos: los intentos de spawn en [first, first+count) fallan.
    failed_spawns_for_testing: struct { first: usize = 0, count: usize = 0 } = .{},
    wake_fd: std.c.fd_t = -1,

    pub fn init(alloc: Allocator, env: environments.Environment, cwd: []const u8, cmds: []const []const u8, limit: usize) Allocator.Error!Group {
        const slots = try alloc.alloc(Slot, cmds.len);
        for (slots, cmds) |*slot, cmd| {
            slot.* = .{ .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator), .cmd = cmd };
        }
        return .{ .slots = slots, .env = env, .cwd = cwd, .limit = @max(limit, 1) };
    }

    /// Mata lo que siga corriendo (rutas de error), espera a cada hilo y
    /// libera las arenas.
    pub fn deinit(self: *Group, alloc: Allocator) void {
        if (!self.done()) self.abort();
        self.join();
        for (self.slots) |*slot| slot.arena.deinit();
        alloc.free(self.slots);
        self.slots = &.{};
    }

    fn inFlight(self: *const Group) usize {
        return self.started - self.finished.load(.acquire);
    }

    fn heavyInFlight(self: *const Group) usize {
        return self.heavy_started - self.heavy_finished.load(.acquire);
    }

    /// Arranca los comandos pendientes mientras haya cupo. Los slots `heavy`
    /// respetan `heavy_limit` sin bloquear el arranque de slots ligeros que
    /// vengan detrás en el mismo lote.
    pub fn pump(self: *Group) void {
        for (self.slots) |*slot| {
            if (slot.state != .pending) continue;
            if (self.aborted) {
                slot.state = .cancelled;
                self.settled_non_started += 1;
                continue;
            }
            const in_flight = self.inFlight();
            if (in_flight >= self.limit) return;
            if (slot.heavy and self.heavyInFlight() >= @max(self.heavy_limit, 1)) continue;
            const attempt_no = self.spawn_attempts;
            self.spawn_attempts += 1;
            const forced = attempt_no >= self.failed_spawns_for_testing.first and
                attempt_no < self.failed_spawns_for_testing.first + self.failed_spawns_for_testing.count;
            const spawned: std.Thread.SpawnError!std.Thread = if (forced)
                error.SystemResources
            else
                std.Thread.spawn(.{}, workerMain, .{ self, slot });
            slot.thread = spawned catch |err| {
                if (in_flight > 0) return;
                slot.state = .spawn_failed;
                slot.err = err;
                self.settled_non_started += 1;
                continue;
            };
            slot.state = .started;
            self.started += 1;
            if (slot.heavy) self.heavy_started += 1;
        }
    }

    /// Esc: corta lo que corre y lo pendiente ya no arranca.
    pub fn abort(self: *Group) void {
        self.aborted = true;
        for (self.slots) |*slot| slot.ib.abort.store(true, .release);
    }

    /// Todos los comandos terminaron o quedaron sin correr.
    pub fn done(self: *const Group) bool {
        return self.settledCount() == self.slots.len;
    }

    /// Comandos que ya no corren (terminados o que no arrancarán).
    pub fn settledCount(self: *const Group) usize {
        return self.finished.load(.acquire) + self.settled_non_started;
    }

    /// Duerme hasta que termine algún comando o pasen `timeout_ms` (el tick
    /// de repintado de la TUI): no hay sondeo con sleep fijo.
    /// `pump` ya arrancó lo que pudo: si quedó un spawn por reintentar, se
    /// reintenta cuando termine un hermano, no en un bucle sin dormir.
    pub fn wait(self: *Group, timeout_ms: u64) void {
        const seen = self.finished.load(.acquire);
        if (self.done()) return;
        std.Io.futexWaitTimeout(io_mod.getIo(), u32, &self.finished.raw, seen, .{ .duration = .{
            .raw = std.Io.Duration.fromMilliseconds(@intCast(timeout_ms)),
            .clock = .awake,
        } }) catch {};
    }

    pub fn join(self: *Group) void {
        for (self.slots) |*slot| {
            if (slot.thread) |thread| {
                thread.join();
                slot.thread = null;
            }
        }
    }

    /// Resultado del comando `index`, copiado a `alloc`. Solo tras `join`.
    pub fn attempt(self: *Group, alloc: Allocator, index: usize) Allocator.Error!Attempt {
        const slot = &self.slots[index];
        switch (slot.state) {
            .pending, .cancelled => return .cancelled,
            .spawn_failed => return .{ .failed = slot.err orelse error.SpawnFailed },
            .started => {},
        }
        if (slot.cancelled_before_start) return .cancelled;
        if (slot.err) |err| {
            if (slot.aborted_at_error) return .cancelled;
            return .{ .failed = err };
        }
        const out = try serialize_mod.deepCopy(alloc, slot.result orelse return .{ .failed = error.NoResult });
        var interrupt: ?exceptions.Interrupt = null;
        if (slot.ib.take()) |taken| {
            const messages = try alloc.alloc(Value, taken.messages.len);
            for (taken.messages, 0..) |message, i| messages[i] = try serialize_mod.deepCopy(alloc, message);
            interrupt = .{ .err = taken.err, .messages = messages };
        }
        return .{ .completed = .{ .out = out, .interrupt = interrupt } };
    }

    /// Estado visual seguro para leer desde el hilo de la UI entre `pump` y `join`.
    pub fn slotVisualStatus(self: *const Group, index: usize) SlotVisualStatus {
        if (index >= self.slots.len) return .pending;
        const slot = &self.slots[index];
        return switch (slot.done_status.load(.acquire)) {
            2 => .completed,
            3 => .failed,
            4 => .cancelled,
            else => switch (slot.state) {
                .pending => .pending,
                .started => .running,
                .cancelled => .cancelled,
                .spawn_failed => .failed,
            },
        };
    }
};

fn workerMain(group: *Group, slot: *Slot) void {
    defer {
        const visual_code: u8 = if (slot.cancelled_before_start or slot.aborted_at_error)
            @backingInt(SlotVisualStatus.cancelled)
        else if (slot.err != null)
            @backingInt(SlotVisualStatus.failed)
        else
            @backingInt(SlotVisualStatus.completed);
        slot.done_status.store(visual_code, .release);
        if (slot.heavy) _ = group.heavy_finished.fetchAdd(1, .release);
        _ = group.finished.fetchAdd(1, .release);
        std.Io.futexWake(io_mod.getIo(), u32, &group.finished.raw, std.math.maxInt(u32));
        if (group.wake_fd >= 0) {
            const one: [1]u8 = .{1};
            _ = std.c.write(group.wake_fd, &one, 1);
        }
    }
    if (slot.ib.aborted()) {
        slot.cancelled_before_start = true;
        return;
    }
    const alloc = slot.arena.allocator();
    var command_obj: std.json.ObjectMap = .empty;
    command_obj.put(alloc, "command", .{ .string = slot.cmd }) catch {
        slot.err = error.OutOfMemory;
        return;
    };
    if (slot.timeout_s > 0) {
        command_obj.put(alloc, "timeout", .{ .integer = slot.timeout_s }) catch {
            slot.err = error.OutOfMemory;
            return;
        };
    }
    slot.ib.command_progress = &slot.live_progress;
    defer slot.ib.command_progress = null;
    var extra_env = std.process.Environ.Map.init(alloc);
    extra_env.put("GIT_OPTIONAL_LOCKS", "0") catch {
        slot.err = error.OutOfMemory;
        return;
    };
    slot.result = group.env.execute(alloc, .{ .object = command_obj }, group.cwd, &extra_env, &slot.ib) catch |err| {
        slot.err = err;
        slot.aborted_at_error = slot.ib.aborted();
        return;
    };
}

// ---------------------------------------------------------------------------
// Tests unitarios de clasificación y semántica de barreras
// ---------------------------------------------------------------------------

test "isReadOnlyBashCommand identifies pure reads" {
    try std.testing.expect(isReadOnlyBashCommand("cat foo.zig"));
    try std.testing.expect(isReadOnlyBashCommand("head -n 20 src/main.zig"));
    try std.testing.expect(isReadOnlyBashCommand("tail -f log.txt") == false); // tail -f es infinito pero no mutador, pero tail común es true
    try std.testing.expect(isReadOnlyBashCommand("tail -n 50 log.txt"));
    try std.testing.expect(isReadOnlyBashCommand("grep -rn 'pattern' src/"));
    try std.testing.expect(isReadOnlyBashCommand("rg 'foo' ."));
    try std.testing.expect(isReadOnlyBashCommand("ls -la"));
    try std.testing.expect(isReadOnlyBashCommand("find . -name '*.zig'"));
    try std.testing.expect(isReadOnlyBashCommand("wc -l README.md"));
    try std.testing.expect(isReadOnlyBashCommand("git status"));
    try std.testing.expect(isReadOnlyBashCommand("git diff HEAD~1"));
    try std.testing.expect(isReadOnlyBashCommand("git log -n 5"));
    try std.testing.expect(isReadOnlyBashCommand("git show HEAD"));
    try std.testing.expect(isReadOnlyBashCommand("git ls-files"));
    try std.testing.expect(isReadOnlyBashCommand("echo 'hello world'"));
    try std.testing.expect(isReadOnlyBashCommand("pwd"));
    try std.testing.expect(isReadOnlyBashCommand("cat foo.txt | grep bar | wc -l"));
    try std.testing.expect(isReadOnlyBashCommand("sort foo.txt"));
    try std.testing.expect(isReadOnlyBashCommand("uniq foo.txt"));
}

test "isReadOnlyBashCommand rejects mutating commands and redirections" {
    // Redirecciones
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt > out.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("echo 'bar' >> append.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("grep foo | tee out.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("cat foo | sponge bar"));

    // Inyecciones adversariales con newlines y ampersand
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt\nrm -rf /"));
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt\r\nrm -rf /"));
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt & rm -rf /"));
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt &"));

    // Subshells y sustituciones
    try std.testing.expect(!isReadOnlyBashCommand("cat $(echo foo.txt)"));
    try std.testing.expect(!isReadOnlyBashCommand("cat `echo foo.txt`"));
    try std.testing.expect(!isReadOnlyBashCommand("diff <(ls) <(ls)"));
    try std.testing.expect(!isReadOnlyBashCommand("(cat foo.txt)"));

    // Encadenamiento
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt; rm bar.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("ls && rm -rf /"));
    try std.testing.expect(!isReadOnlyBashCommand("ls || touch failed"));

    // Flags mutadoras en utilidades clásicas
    try std.testing.expect(!isReadOnlyBashCommand("sort -o out.txt in.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("sort --output=out.txt in.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("diff --output=out.patch a b"));
    try std.testing.expect(!isReadOnlyBashCommand("uniq in.txt out.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("find . -fprint out.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("find . -ok rm {} \\;"));
    try std.testing.expect(!isReadOnlyBashCommand("find . -delete"));
    try std.testing.expect(!isReadOnlyBashCommand("find . -exec rm {} \\;"));

    // Git mutadores
    try std.testing.expect(!isReadOnlyBashCommand("git branch feat"));
    try std.testing.expect(!isReadOnlyBashCommand("git branch -D feat"));
    try std.testing.expect(!isReadOnlyBashCommand("git diff --output=out.diff"));
    try std.testing.expect(!isReadOnlyBashCommand("git commit -m 'msg'"));
    try std.testing.expect(!isReadOnlyBashCommand("git checkout main"));
    try std.testing.expect(!isReadOnlyBashCommand("git reset --hard"));

    // Mutadores directos
    try std.testing.expect(!isReadOnlyBashCommand("rm -rf target"));
    try std.testing.expect(!isReadOnlyBashCommand("touch file.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("mkdir -p dir"));
    try std.testing.expect(!isReadOnlyBashCommand("mv a.txt b.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("cp a.txt b.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("sed -i '' 's/a/b/' file.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("zig build"));
    try std.testing.expect(!isReadOnlyBashCommand("python script.py"));
    try std.testing.expect(!isReadOnlyBashCommand("COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"));
}

test "leadingParallelGroup forms contiguous read groups and stops at writers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var a1: std.json.ObjectMap = .empty;
    try a1.put(alloc, "command", .{ .string = "cat a.txt" });
    var a2: std.json.ObjectMap = .empty;
    try a2.put(alloc, "command", .{ .string = "grep foo b.txt" });
    var a3: std.json.ObjectMap = .empty;
    try a3.put(alloc, "command", .{ .string = "echo 'mut' > c.txt" });
    var a4: std.json.ObjectMap = .empty;
    try a4.put(alloc, "command", .{ .string = "wc -l d.txt" });

    const actions = [_]Value{
        .{ .object = a1 },
        .{ .object = a2 },
        .{ .object = a3 },
        .{ .object = a4 },
    };

    // Primer tramo: 2 lecturas consecutivas
    const g1 = leadingParallelGroup(&actions);
    try std.testing.expectEqual(GroupKind.read_only, g1.kind);
    try std.testing.expectEqual(@as(usize, 2), g1.len);

    // Segundo tramo (desde a3): mutador individual (barrera)
    const g2 = leadingParallelGroup(actions[2..]);
    try std.testing.expectEqual(GroupKind.mutating, g2.kind);
    try std.testing.expectEqual(@as(usize, 1), g2.len);

    // Tercer tramo (desde a4): 1 lectura
    const g3 = leadingParallelGroup(actions[3..]);
    try std.testing.expectEqual(GroupKind.read_only, g3.kind);
    try std.testing.expectEqual(@as(usize, 1), g3.len);
}

test "Group: slots heavy respetan heavy_limit sin frenar lecturas ligeras" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const local_env = try environments.local.LocalEnvironment.init(alloc, .{ .cwd = "." });
    const cmds = [_][]const u8{
        "sleep 0.25 && echo h1",
        "sleep 0.25 && echo h2",
        "sleep 0.25 && echo h3",
        "echo fast1",
        "echo fast2",
    };
    var g = try Group.init(alloc, .{ .local = local_env }, ".", &cmds, 6);
    defer g.deinit(alloc);
    g.heavy_limit = 2;
    g.slots[0].heavy = true;
    g.slots[1].heavy = true;
    g.slots[2].heavy = true;

    g.pump();
    // Los 2 primeros heavy arrancan, el 3ro queda pendiente, pero fast1 y fast2 YA arrancaron.
    try std.testing.expectEqual(SlotState.started, g.slots[0].state);
    try std.testing.expectEqual(SlotState.started, g.slots[1].state);
    try std.testing.expectEqual(SlotState.pending, g.slots[2].state);
    try std.testing.expectEqual(SlotState.started, g.slots[3].state);
    try std.testing.expectEqual(SlotState.started, g.slots[4].state);

    while (!g.done()) {
        g.pump();
        g.wait(20);
    }
    g.join();
    for (0..cmds.len) |i| {
        const res = try g.attempt(alloc, i);
        try std.testing.expect(res == .completed);
    }
}
