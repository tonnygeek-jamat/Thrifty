//! CONTRATO unit:aider-conventions — convenciones del proyecto en la nota del
//! primer turno (AIDER F4, 2026-11-01).
//!
//! aider carga CONVENTIONS.md como archivo de solo lectura para que el modelo
//! siga las reglas del proyecto desde el primer mensaje. Con la bandera
//! MSWEA_AIDER, Thrifty mete en la nota del primer turno el primer archivo de
//! convenciones con contenido real. Módulo `aider.conventions`:
//! - candidatos en orden de prioridad: AGENTS.md, CONVENTIONS.md, CLAUDE.md;
//! - `isSubstantive`: vacío, solo espacios, menos de 64 bytes útiles o solo
//!   remisiones ("@AGENTS.md", "See AGENTS.md", imports @ de Claude Code;
//!   las reales de los repos del usuario miden 10-11 bytes) no cuentan;
//! - `find`: primero el cwd (por prioridad); si nada sirve, sube por los
//!   padres hasta la raíz del repo (el directorio con .git, incluido; .git
//!   puede ser archivo, como en worktrees); fuera de un repo solo mira el cwd;
//!   nunca sube por encima de HOME (HOME incluido) ni de la raíz; gana el
//!   directorio más cercano;
//! - se salta lo que no es archivo regular (directorios, FIFOs: abrir un FIFO
//!   colgaría el arranque), los enlaces simbólicos que salen del repo (o del
//!   cwd fuera de un repo), lo que pasa de 1 MiB y lo que no es UTF-8 válido;
//!   nunca falla por IO (un cwd inexistente da null), solo por memoria;
//! - `rel_path` es relativo al cwd ("AGENTS.md", "../AGENTS.md"), aunque el
//!   cwd llegue por un enlace simbólico;
//! - `render`: bloque en inglés para el modelo
//!   "Project conventions from <rel_path> (follow them):\n<contenido>", con
//!   CRLF→LF, sin BOM, sin espacios al final de las líneas ni líneas en blanco
//!   al principio o al final; recortado a `max_bytes` (6000) en límite de
//!   línea, sin partir nunca un carácter UTF-8, y si se recortó una última
//!   línea "(<N> more lines not shown; read <rel_path> for the rest.)"
//!   ("1 more line" en singular).
const std = @import("std");
const miniswe = @import("miniswe");
const conv = miniswe.aider.conventions;
const testing = std.testing;

fn has(h: []const u8, n: []const u8) bool {
    return std.mem.indexOf(u8, h, n) != null;
}

fn expectHas(h: []const u8, n: []const u8) !void {
    if (!has(h, n)) {
        std.debug.print("\n--- falta: {s}\n--- en:\n{s}\n", .{ n, h });
        return error.TestExpectedSubstring;
    }
}

fn expectLacks(h: []const u8, n: []const u8) !void {
    if (has(h, n)) {
        std.debug.print("\n--- sobra: {s}\n--- en:\n{s}\n", .{ n, h });
        return error.TestUnexpectedSubstring;
    }
}

/// Convenciones con contenido real (> 64 bytes, no es una remisión).
const real_rules =
    \\# Conventions
    \\
    \\- Code comments in Spanish; text the model reads in English.
    \\- Run `zig build unit:<name>` for the step you touched, never the full suite.
    \\
;

const other_rules =
    \\# Other rules
    \\
    \\- Use unmanaged ArrayList with .empty and pass the allocator explicitly.
    \\- Never edit existing contracts under tests/.
    \\
;

/// Árbol temporal con su ruta absoluta canónica.
const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,

    fn init() !Fx {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Fx) void {
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn mkdir(self: *Fx, sub: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, sub);
    }

    fn write(self: *Fx, sub: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub)) |d| try self.mkdir(d);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = sub, .data = data });
    }

    fn link(self: *Fx, target: []const u8, sub: []const u8) !void {
        try self.tmp.dir.symLink(testing.io, target, sub, .{});
    }

    /// `find` con HOME = raíz del tmp: la prueba no ve nada fuera de su árbol
    /// (el tmp de `zig build` vive dentro del propio repo de Thrifty).
    fn find(self: *Fx, a: std.mem.Allocator, sub: []const u8) !?conv.Found {
        return conv.find(a, try self.abs(a, sub), self.root);
    }

    /// Ruta absoluta de `sub` (vive en `a`).
    fn abs(self: *Fx, a: std.mem.Allocator, sub: []const u8) ![]u8 {
        if (sub.len == 0) return a.dupe(u8, self.root);
        return std.fmt.allocPrint(a, "{s}/{s}", .{ self.root, sub });
    }
};

fn expectFound(found: ?conv.Found, rel_path: []const u8, content: []const u8) !void {
    const f = found orelse {
        std.debug.print("\n--- se esperaba {s} y no se encontró nada\n", .{rel_path});
        return error.TestExpectedFound;
    };
    try testing.expectEqualStrings(rel_path, f.rel_path);
    try testing.expectEqualStrings(content, f.content);
}

// ---------------------------------------------------------------- isSubstantive

test "isSubstantive: vacío, espacios, remisiones reales de 10-11 bytes y contenido corto no cuentan" {
    try testing.expect(!conv.isSubstantive(""));
    try testing.expect(!conv.isSubstantive(" \n\t\r\n  \n"));
    // Remisiones reales de los repos del usuario (10-11 bytes).
    try testing.expect(!conv.isSubstantive("@AGENTS.md"));
    try testing.expect(!conv.isSubstantive("@AGENTS.md\n"));
    try testing.expect(!conv.isSubstantive("@./AGENTS.md"));
    try testing.expect(!conv.isSubstantive("See AGENTS.md\n"));
    try testing.expect(!conv.isSubstantive("\xEF\xBB\xBF@AGENTS.md\r\n"));
    // Corto pero no remisión: menos de 64 bytes útiles tras recortar.
    try testing.expect(!conv.isSubstantive("   Use tabs.\n\n\n"));
    const a63: [63]u8 = @splat('a');
    const a64: [64]u8 = @splat('a');
    try testing.expect(!conv.isSubstantive("\n  " ++ a63 ++ "  \n"));
    try testing.expect(conv.isSubstantive("\n  " ++ a64 ++ "  \n"));
    try testing.expect(conv.isSubstantive(real_rules));
}

test "isSubstantive: solo remisiones largas (imports @ y frases cortas que nombran un .md) no cuentan" {
    // Varios imports @ de Claude Code: pasa de 64 bytes, pero solo remite.
    try testing.expect(!conv.isSubstantive(
        \\@AGENTS.md
        \\@docs/architecture/OVERVIEW.md
        \\@~/.claude/my-project-instructions.md
        \\
    ));
    // Un título y una frase de remisión.
    try testing.expect(!conv.isSubstantive(
        \\# Instructions for coding agents in this repository
        \\
        \\See [AGENTS.md](./AGENTS.md) for all the project rules.
        \\
    ));
    try testing.expect(!conv.isSubstantive("Please read `CONVENTIONS.md` before you start working on this repository.\n"));
    // Una remisión más reglas reales sí cuenta.
    try testing.expect(conv.isSubstantive(
        \\See AGENTS.md for the long version.
        \\
        \\- Never commit generated files; run the formatter before every change.
        \\
    ));
    // Un import @ con espacios no es un import: es texto.
    try testing.expect(conv.isSubstantive("@team please keep every public function documented and covered by a unit contract test.\n"));
}

// ---------------------------------------------------------------- find

test "find: prioridad AGENTS.md > CONVENTIONS.md > CLAUDE.md en el cwd" {
    var fx = try Fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try fx.write("p1/AGENTS.md", real_rules);
    try fx.write("p1/CONVENTIONS.md", other_rules);
    try fx.write("p1/CLAUDE.md", other_rules);
    try expectFound(try fx.find(a, "p1"), "AGENTS.md", real_rules);

    try fx.write("p2/CONVENTIONS.md", real_rules);
    try fx.write("p2/CLAUDE.md", other_rules);
    try expectFound(try fx.find(a, "p2"), "CONVENTIONS.md", real_rules);

    try fx.write("p3/CLAUDE.md", real_rules);
    try expectFound(try fx.find(a, "p3"), "CLAUDE.md", real_rules);

    try testing.expectEqual(@as(usize, 3), conv.candidates.len);
    try testing.expectEqualStrings("AGENTS.md", conv.candidates[0]);
    try testing.expectEqualStrings("CONVENTIONS.md", conv.candidates[1]);
    try testing.expectEqualStrings("CLAUDE.md", conv.candidates[2]);
    try testing.expectEqual(@as(usize, 6000), conv.max_bytes);
}

test "find: una remisión se salta y gana el archivo con contenido (mismo directorio o raíz del repo)" {
    var fx = try Fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // AGENTS.md remite a CLAUDE.md: gana CLAUDE.md aunque tenga menos prioridad.
    try fx.write("same/AGENTS.md", "See CLAUDE.md\n");
    try fx.write("same/CLAUDE.md", real_rules);
    try expectFound(try fx.find(a, "same"), "CLAUDE.md", real_rules);

    // CLAUDE.md "@AGENTS.md" en el cwd; el AGENTS.md real está en la raíz del repo.
    try fx.mkdir("repo/.git");
    try fx.write("repo/AGENTS.md", real_rules);
    try fx.write("repo/app/CLAUDE.md", "@AGENTS.md\n");
    try expectFound(try fx.find(a, "repo/app"), "../AGENTS.md", real_rules);
}

test "find: sube desde un subdirectorio hasta la raíz del repo (.git incluido) y gana el más cercano" {
    var fx = try Fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try fx.mkdir("repo/.git");
    try fx.write("repo/AGENTS.md", real_rules);
    try fx.mkdir("repo/src/deep");
    try expectFound(try fx.find(a, "repo/src/deep"), "../../AGENTS.md", real_rules);
    // En la raíz misma: relativo directo.
    try expectFound(try fx.find(a, "repo"), "AGENTS.md", real_rules);

    // Un CONVENTIONS.md más cerca gana al AGENTS.md de la raíz.
    try fx.write("repo/src/CONVENTIONS.md", other_rules);
    try expectFound(try fx.find(a, "repo/src/deep"), "../CONVENTIONS.md", other_rules);

    // .git como archivo (worktree o submódulo) también marca la raíz.
    try fx.write("wt/.git", "gitdir: /somewhere/else/.git/worktrees/wt\n");
    try fx.write("wt/CLAUDE.md", real_rules);
    try fx.mkdir("wt/pkg");
    try expectFound(try fx.find(a, "wt/pkg"), "../CLAUDE.md", real_rules);
}

test "find: no sube más allá de la raíz del repo; fuera de un repo solo mira el cwd" {
    var fx = try Fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // outer/AGENTS.md queda por encima de la raíz del repo (outer/repo).
    try fx.write("outer/AGENTS.md", real_rules);
    try fx.mkdir("outer/repo/.git");
    try fx.mkdir("outer/repo/sub");
    try testing.expect((try fx.find(a, "outer/repo/sub")) == null);
    try testing.expect((try fx.find(a, "outer/repo")) == null);

    // Sin .git en ningún padre: el AGENTS.md del padre no se usa.
    try fx.write("loose/AGENTS.md", real_rules);
    try fx.mkdir("loose/child");
    try testing.expect((try fx.find(a, "loose/child")) == null);
    try expectFound(try fx.find(a, "loose"), "AGENTS.md", real_rules);

    // Un cwd que no existe: null, sin error.
    try testing.expect((try fx.find(a, "does/not/exist")) == null);
}

test "find: nunca sube por encima de HOME (HOME incluido)" {
    var fx = try Fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // El .git y el AGENTS.md están por encima de HOME: no se ven.
    try fx.mkdir("top/.git");
    try fx.write("top/AGENTS.md", real_rules);
    try fx.mkdir("top/home/proj/sub");
    const home = try fx.abs(a, "top/home");
    try testing.expect((try conv.find(a, try fx.abs(a, "top/home/proj/sub"), home)) == null);
    // HOME con barra final: mismo resultado.
    const home_slash = try std.fmt.allocPrint(a, "{s}/", .{home});
    try testing.expect((try conv.find(a, try fx.abs(a, "top/home/proj/sub"), home_slash)) == null);
    // Sin el tope de HOME sí sube hasta top.
    try expectFound(try conv.find(a, try fx.abs(a, "top/home/proj/sub"), null), "../../../AGENTS.md", real_rules);

    // HOME que es la raíz de un repo (dotfiles): HOME se mira, nada por encima.
    try fx.mkdir("h2/home/.git");
    try fx.write("h2/home/CLAUDE.md", real_rules);
    try fx.mkdir("h2/home/work");
    try expectFound(try conv.find(a, try fx.abs(a, "h2/home/work"), try fx.abs(a, "h2/home")), "../CLAUDE.md", real_rules);
}

test "find: se salta lo que pasa de 1 MiB, lo que no es UTF-8 y lo que no es archivo regular" {
    var fx = try Fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Más de 1 MiB.
    const big = try a.alloc(u8, (1 << 20) + 1);
    @memset(big, 'x');
    try fx.write("big/AGENTS.md", big);
    try fx.write("big/CONVENTIONS.md", real_rules);
    try expectFound(try fx.find(a, "big"), "CONVENTIONS.md", real_rules);
    // Exactamente 1 MiB todavía vale.
    const edge = try a.alloc(u8, 1 << 20);
    @memset(edge, 'y');
    try fx.write("edge/AGENTS.md", edge);
    const got_edge = (try fx.find(a, "edge")) orelse return error.TestExpectedFound;
    try testing.expectEqualStrings("AGENTS.md", got_edge.rel_path);
    try testing.expectEqual(@as(usize, 1 << 20), got_edge.content.len);

    // Bytes que no son UTF-8.
    try fx.write("bin/AGENTS.md", real_rules ++ "\xff\xfe broken \xc3\n");
    try fx.write("bin/CLAUDE.md", other_rules);
    try expectFound(try fx.find(a, "bin"), "CLAUDE.md", other_rules);

    // Un directorio con el nombre del candidato.
    try fx.mkdir("dir/AGENTS.md");
    try fx.write("dir/CONVENTIONS.md", other_rules);
    try expectFound(try fx.find(a, "dir"), "CONVENTIONS.md", other_rules);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "find: un FIFO con nombre de candidato se salta sin abrirlo (no cuelga)" {
    var fx = try Fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try fx.mkdir("fifo");
    const fifo_path = try std.fmt.allocPrintSentinel(a, "{s}/fifo/AGENTS.md", .{fx.root}, 0);
    try testing.expectEqual(@as(c_int, 0), mkfifo(fifo_path, 0o600));
    try fx.write("fifo/CLAUDE.md", real_rules);
    try expectFound(try fx.find(a, "fifo"), "CLAUDE.md", real_rules);
}

test "find: enlaces simbólicos — dentro del repo valen, los que salen del repo se saltan" {
    var fx = try Fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try fx.write("secret/notes.md", real_rules);
    try fx.mkdir("repo/.git");
    try fx.write("repo/docs/agents.md", other_rules);

    // AGENTS.md → archivo dentro del repo: vale, con el contenido del destino.
    try fx.mkdir("repo/a");
    try fx.link("../docs/agents.md", "repo/a/AGENTS.md");
    try expectFound(try fx.find(a, "repo/a"), "AGENTS.md", other_rules);

    // AGENTS.md → archivo fuera del repo (relativo y absoluto): se salta.
    try fx.mkdir("repo/b");
    try fx.link("../../secret/notes.md", "repo/b/AGENTS.md");
    try fx.link(try fx.abs(a, "secret/notes.md"), "repo/b/CONVENTIONS.md");
    try fx.write("repo/b/CLAUDE.md", "# Local\n\n- Prefer small pure functions and table-driven unit tests for every module.\n");
    const got = (try fx.find(a, "repo/b")) orelse return error.TestExpectedFound;
    try testing.expectEqualStrings("CLAUDE.md", got.rel_path);

    // Fuera de un repo el límite es el cwd: un enlace al padre se salta.
    try fx.write("loose/real.md", real_rules);
    try fx.mkdir("loose/cwd");
    try fx.link("../real.md", "loose/cwd/AGENTS.md");
    try testing.expect((try fx.find(a, "loose/cwd")) == null);

    // Enlace roto y enlace a un directorio: se saltan sin error.
    try fx.mkdir("repo/c");
    try fx.link("missing.md", "repo/c/AGENTS.md");
    try fx.link("../docs", "repo/c/CONVENTIONS.md");
    try testing.expect((try fx.find(a, "repo/c")) == null);
}

test "find: cwd que llega por un enlace simbólico; rel_path sigue siendo relativo al cwd" {
    var fx = try Fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try fx.mkdir("repo/.git");
    try fx.write("repo/AGENTS.md", real_rules);
    try fx.mkdir("repo/pkg/inner");
    try fx.link(try fx.abs(a, "repo/pkg/inner"), "shortcut");
    try expectFound(try fx.find(a, "shortcut"), "../../AGENTS.md", real_rules);
}

test "find: Found.deinit libera todo con el asignador de pruebas (sin fugas)" {
    var fx = try Fx.init();
    defer fx.deinit();
    try fx.mkdir("repo/.git");
    try fx.write("repo/CONVENTIONS.md", real_rules);
    try fx.mkdir("repo/x");
    const cwd = try std.fmt.allocPrint(testing.allocator, "{s}/repo/x", .{fx.root});
    defer testing.allocator.free(cwd);
    const got = (try conv.find(testing.allocator, cwd, fx.root)) orelse return error.TestExpectedFound;
    defer got.deinit(testing.allocator);
    try testing.expectEqualStrings("../CONVENTIONS.md", got.rel_path);
    try testing.expectEqualStrings(real_rules, got.content);
    // Sin hallazgo tampoco queda nada colgando.
    try testing.expect((try conv.find(testing.allocator, fx.root, fx.root)) == null);
}

// ---------------------------------------------------------------- render

test "render: formato, CRLF→LF, sin BOM ni espacios finales, sin pie cuando cabe" {
    const a = testing.allocator;
    const out = try conv.render(a, .{
        .rel_path = "../AGENTS.md",
        .content = "\xEF\xBB\xBF\r\n\r\n# Rules  \r\n\r\n- Spanish comments.\t\r\n- English notes.   \r\n\r\n\r\n  \r\n",
    });
    defer a.free(out);
    try testing.expectEqualStrings(
        "Project conventions from ../AGENTS.md (follow them):\n# Rules\n\n- Spanish comments.\n- English notes.",
        out,
    );
    try expectLacks(out, "\r");
    try expectLacks(out, "more lines not shown");
}

test "render: conserva la sangría de la primera línea y las líneas en blanco internas" {
    const a = testing.allocator;
    const out = try conv.render(a, .{ .rel_path = "CLAUDE.md", .content = "\n\n    indented code\n\n\nnext\n" });
    defer a.free(out);
    try testing.expectEqualStrings("Project conventions from CLAUDE.md (follow them):\n    indented code\n\n\nnext", out);
}

/// Exactamente `total` bytes (>= 60) de líneas ASCII no vacías de 60 bytes
/// ("line 0007 xxx...x\n"); la última absorbe el resto (60-119 bytes) y
/// termina en '\n'.
fn asciiLines(a: std.mem.Allocator, total: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (total - out.items.len >= 120) : (i += 1) {
        try out.print(a, "line {d:0>4} ", .{i}); // 10 bytes
        try out.appendNTimes(a, 'x', 49);
        try out.append(a, '\n');
    }
    const rest = total - out.items.len;
    try out.appendNTimes(a, 'z', rest - 1);
    try out.append(a, '\n');
    return out.toOwnedSlice(a);
}

fn kept(out: []const u8) []const u8 {
    const header_end = std.mem.indexOfScalar(u8, out, '\n').? + 1;
    const footer = std.mem.lastIndexOf(u8, out, "\n(") orelse out.len;
    return out[header_end..footer];
}

test "render: recorta en límite de línea cuando el corte cae a mitad de un carácter UTF-8 (acentos, emoji)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Los primeros 5990 bytes son líneas ASCII; la línea siguiente lleva
    // acentos y emoji de 4 bytes, y el byte 6000 cae a mitad de su "ñ".
    const prefix = try asciiLines(a, 5990);
    const utf8_line = "acción: ñandú 🚀🚀 – añadir pruebas"; // cruza el byte 6000
    const tail = "- última regla\n- otra más\n";
    const content = try std.mem.concat(a, u8, &.{ prefix, utf8_line, "\n", tail });
    try testing.expect(content.len > conv.max_bytes);
    // El byte 6000 cae dentro de una secuencia multibyte.
    try testing.expectEqual(@as(usize, 5990), prefix.len);
    try testing.expect(content[conv.max_bytes] & 0xC0 == 0x80);

    const out = try conv.render(a, .{ .rel_path = "AGENTS.md", .content = content });
    try testing.expect(std.unicode.utf8ValidateSlice(out));
    try testing.expect(std.mem.startsWith(u8, out, "Project conventions from AGENTS.md (follow them):\n"));
    const body = kept(out);
    try testing.expect(body.len <= conv.max_bytes);
    // Se quedaron exactamente las líneas ASCII completas; la línea UTF-8 no se partió.
    try testing.expectEqualStrings(std.mem.trimEnd(u8, prefix, "\n"), body);
    try expectLacks(out, "ñandú");
    // 3 líneas fuera: la de UTF-8 y las dos del final.
    try testing.expect(std.mem.endsWith(u8, out, "\n(3 more lines not shown; read AGENTS.md for the rest.)"));
}

test "render: una línea que acaba justo en max_bytes se queda; un byte más ya no" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // max_bytes + 1 bytes con '\n' final: la última línea completa termina
    // justo en el byte max_bytes.
    const fit = try asciiLines(a, conv.max_bytes + 1);
    const c1 = try std.mem.concat(a, u8, &.{ fit, "rest line\n" });
    const o1 = try conv.render(a, .{ .rel_path = "CONVENTIONS.md", .content = c1 });
    try testing.expectEqual(conv.max_bytes, kept(o1).len);
    try testing.expectEqualStrings(fit[0..conv.max_bytes], kept(o1));
    try testing.expect(std.mem.endsWith(u8, o1, "\n(1 more line not shown; read CONVENTIONS.md for the rest.)"));

    // Un byte más: esa línea ya no cabe y se va entera.
    const over = try asciiLines(a, conv.max_bytes + 2);
    const c2 = try std.mem.concat(a, u8, &.{ over, "rest line\n" });
    const o2 = try conv.render(a, .{ .rel_path = "CONVENTIONS.md", .content = c2 });
    const last_nl = std.mem.lastIndexOfScalar(u8, over[0 .. over.len - 1], '\n').?;
    try testing.expectEqualStrings(over[0..last_nl], kept(o2));
    try testing.expect(std.mem.endsWith(u8, o2, "\n(2 more lines not shown; read CONVENTIONS.md for the rest.)"));

    // Un cuerpo de exactamente max_bytes cabe: sin pie.
    const o3 = try conv.render(a, .{ .rel_path = "CONVENTIONS.md", .content = fit });
    try expectLacks(o3, "not shown");
    try testing.expectEqualStrings(fit[0..conv.max_bytes], kept(o3));
}

test "render: una sola línea enorme se corta en límite de carácter UTF-8, nunca a medias" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // "a" + "é🙂"×N: el byte max_bytes cae dentro de un emoji de 4 bytes.
    var line: std.ArrayList(u8) = .empty;
    try line.append(a, 'a');
    while (line.items.len < conv.max_bytes + 500) try line.appendSlice(a, "é🙂");
    const content = try std.mem.concat(a, u8, &.{ line.items, "\nsecond\n" });
    try testing.expect(content[conv.max_bytes] & 0xC0 == 0x80);
    const out = try conv.render(a, .{ .rel_path = "CLAUDE.md", .content = content });
    try testing.expect(std.unicode.utf8ValidateSlice(out));
    const body = kept(out);
    try testing.expect(body.len <= conv.max_bytes);
    try testing.expect(body.len > conv.max_bytes - 6);
    try testing.expect(std.mem.endsWith(u8, out, "\n(2 more lines not shown; read CLAUDE.md for the rest.)"));
}

test "render + find: el bloque del primer turno sale del archivo hallado" {
    var fx = try Fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try fx.mkdir("repo/.git");
    try fx.write("repo/AGENTS.md", "# Rules\r\n\r\n- Code comments in Spanish; text the model reads in English.\r\n- Keep every change additive.\r\n");
    try fx.mkdir("repo/src");
    const found = (try fx.find(a, "repo/src")) orelse return error.TestExpectedFound;
    const out = try conv.render(a, found);
    try testing.expectEqualStrings(
        "Project conventions from ../AGENTS.md (follow them):\n# Rules\n\n- Code comments in Spanish; text the model reads in English.\n- Keep every change additive.",
        out,
    );
}

test "truncated: dice si render recortó, con el mismo normalizado (BOM, CRLF, espacios y blancos al borde)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Exactamente max_bytes de cuerpo, con BOM, CRLF, espacios finales y
    // líneas en blanco al borde: cabe, sin pie.
    const fit = try asciiLines(a, conv.max_bytes + 1);
    var crlf: std.ArrayList(u8) = .empty;
    try crlf.appendSlice(a, "\xEF\xBB\xBF\r\n\r\n");
    var it = std.mem.splitScalar(u8, fit[0..conv.max_bytes], '\n');
    while (it.next()) |l| {
        try crlf.appendSlice(a, l);
        try crlf.appendSlice(a, "  \r\n");
    }
    try crlf.appendSlice(a, "\r\n\r\n");
    const f1: conv.Found = .{ .rel_path = "AGENTS.md", .content = crlf.items };
    try expectLacks(try conv.render(a, f1), "not shown");
    try testing.expect(!conv.truncated(f1));

    // Un byte más de cuerpo: render pone el pie y truncated lo dice.
    const f2: conv.Found = .{ .rel_path = "AGENTS.md", .content = try std.mem.concat(a, u8, &.{ fit, "x\n" }) };
    try expectHas(try conv.render(a, f2), "not shown");
    try testing.expect(conv.truncated(f2));
    // Corto: nada.
    try testing.expect(!conv.truncated(.{ .rel_path = "AGENTS.md", .content = "# Rules\n\n- one\n" }));
}
