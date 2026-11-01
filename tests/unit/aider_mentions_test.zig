//! CONTRATO unit:aider-mentions — AIDER F2, mapas de los archivos que nombra
//! el usuario (2026-11-01).
//!
//! Con la bandera AIDER (MSWEA_AIDER) encendida, cuando el mensaje del
//! usuario nombra un archivo largo (≥ `min_lines` líneas) del proyecto, la
//! nota del arnés de ese turno lleva su mapa de Grepy (símbolos con número
//! de línea), como hace aider con los archivos mencionados. Un `graph
//! <archivo>` posterior sobre ese mismo contenido contesta con una nota
//! corta ("ya está arriba") en vez de repetir el mapa.
//!
//! Módulo puro `aider.mentions` (la parte que no toca la app):
//! - `extractCandidates`: referencias a archivos en el mensaje (prosa en
//!   español o inglés, UTF-8). Una ruta lleva '/' y termina en extensión;
//!   un nombre suelto lleva una extensión de código de la lista. Se quitan
//!   backticks, comillas, paréntesis, puntuación final, sufijos `:línea` y
//!   `#L12`. Nunca: URLs, versiones, números, dominios, "e.g.", nombres de
//!   tecnologías ("Node.js"), rutas con un componente `..`, rutas de `~`.
//!   Sin duplicados, en el orden de la primera mención, con tope.
//! - `resolve`: rutas relativas al proyecto, en orden de mención, a lo más
//!   `max_files`; absolutas solo bajo el cwd; nombres sueltos solo si el
//!   resolver da UNA coincidencia (en la raíz gana); ruta parcial por
//!   sufijo único. Nada que el resolver devuelva sale del proyecto.
//! - `FsResolver`: el resolver real sobre un directorio. Archivo regular
//!   bajo la raíz (un symlink que escapa no cuenta); búsqueda de nombre
//!   acotada que salta .git, node_modules, zig-out, .zig-cache…, no sigue
//!   symlinks y da null si hay ambigüedad o se pasa del tope de entradas.
//! - `renderAttachment`, `alreadyAboveNote`: el texto (inglés) que lee el
//!   modelo. `AttachedMaps`: qué mapa quedó arriba y con qué contenido.
const std = @import("std");
const miniswe = @import("miniswe");
const mentions = miniswe.aider.mentions;
const testing = std.testing;
const Candidate = mentions.Candidate;

fn has(h: []const u8, n: []const u8) bool {
    return std.mem.indexOf(u8, h, n) != null;
}

fn expectHas(h: []const u8, n: []const u8) !void {
    if (!has(h, n)) {
        std.debug.print("\n--- falta: {s}\n--- en:\n{s}\n", .{ n, h });
        return error.TestExpectedSubstring;
    }
}

const Want = struct { text: []const u8, kind: mentions.Kind };

fn expectCandidates(text: []const u8, want: []const Want) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try mentions.extractCandidates(arena.allocator(), text);
    var ok = got.len == want.len;
    if (ok) for (got, want) |g, w| {
        if (!std.mem.eql(u8, g.text, w.text) or g.kind != w.kind) ok = false;
    };
    if (!ok) {
        std.debug.print("\n--- mensaje: {s}\n--- esperado:", .{text});
        for (want) |w| std.debug.print(" [{s} {s}]", .{ @tagName(w.kind), w.text });
        std.debug.print("\n--- obtenido:", .{});
        for (got) |g| std.debug.print(" [{s} {s}]", .{ @tagName(g.kind), g.text });
        std.debug.print("\n", .{});
        return error.TestUnexpectedCandidates;
    }
}

fn path(t: []const u8) Want {
    return .{ .text = t, .kind = .path };
}

fn base(t: []const u8) Want {
    return .{ .text = t, .kind = .basename };
}

// ---------------------------------------------------------------- extracción

test "constantes: archivos de 200+ líneas, a lo más 2 por mensaje" {
    try testing.expectEqual(@as(usize, 200), mentions.min_lines);
    try testing.expectEqual(@as(usize, 2), mentions.max_files);
}

test "extracción: rutas en prosa española de uso real" {
    try expectCandidates("Revisa src/app/composer.rs y explícame cómo arma el prompt.", &.{path("src/app/composer.rs")});
    try expectCandidates("En src/miniswe/tui/app.zig, ¿dónde se arma la nota del arnés?", &.{path("src/miniswe/tui/app.zig")});
    try expectCandidates("¿Qué hace src/miniswe/grepy.zig?", &.{path("src/miniswe/grepy.zig")});
    try expectCandidates("¡Arregla src/x.zig!", &.{path("src/x.zig")});
    try expectCandidates("Compara «src/a.zig» con “src/b.zig”…", &.{ path("src/a.zig"), path("src/b.zig") });
    try expectCandidates("el bug está en src/models/litellm.zig\ny en src/run/mini.zig.", &.{ path("src/models/litellm.zig"), path("src/run/mini.zig") });
    try expectCandidates("Look at desktop/src/App.tsx and fix the header", &.{path("desktop/src/App.tsx")});
    try expectCandidates("documenta docs/diseño.md por favor", &.{path("docs/diseño.md")});
}

test "extracción: backticks, comillas, paréntesis, ./, sufijos de línea y puntuación final" {
    try expectCandidates("mira `tests/a_test.zig`", &.{path("tests/a_test.zig")});
    try expectCandidates("(src/x.zig)", &.{path("src/x.zig")});
    try expectCandidates("[app](src/miniswe/tui/app.zig)", &.{path("src/miniswe/tui/app.zig")});
    try expectCandidates("\"src/q.zig\" y 'src/p.zig'", &.{ path("src/q.zig"), path("src/p.zig") });
    try expectCandidates("abre ./src/y.zig", &.{path("src/y.zig")});
    try expectCandidates("abre ./src//w.zig o src/./v.zig", &.{ path("src/w.zig"), path("src/v.zig") });
    try expectCandidates("falla en src/x.ts:120", &.{path("src/x.ts")});
    try expectCandidates("src/z.rs:10:5: error", &.{path("src/z.rs")});
    try expectCandidates("ver src/w.go:10-20.", &.{path("src/w.go")});
    try expectCandidates("ver src/v.py#L12-L30", &.{path("src/v.py")});
    try expectCandidates("src/u.zig. src/t.zig; src/s.zig? src/r.zig: src/o.zig...", &.{
        path("src/u.zig"), path("src/t.zig"), path("src/s.zig"), path("src/r.zig"), path("src/o.zig"),
    });
    try expectCandidates("**src/bold.zig**", &.{path("src/bold.zig")});
    try expectCandidates("@src/at.zig", &.{path("src/at.zig")});
    try expectCandidates("file=src/eq.zig", &.{path("src/eq.zig")});
    // Una ruta con '/' no necesita extensión de la lista.
    try expectCandidates("api/schema.proto", &.{path("api/schema.proto")});
}

test "extracción: nombres sueltos con extensión de código" {
    try expectCandidates("lee `grepy.zig`", &.{base("grepy.zig")});
    try expectCandidates("lee grepy_read.zig y build.zig", &.{ base("grepy_read.zig"), base("build.zig") });
    try expectCandidates("README.md, Cargo.toml y package.json.", &.{ base("README.md"), base("Cargo.toml"), base("package.json") });
    try expectCandidates("next.config.js", &.{base("next.config.js")});
    try expectCandidates("App.TSX", &.{base("App.TSX")});
    try expectCandidates("settings.yaml config.yml main.py lib.rs util.go x.c x.h a.cpp", &.{
        base("settings.yaml"), base("config.yml"), base("main.py"), base("lib.rs"),
        base("util.go"),       base("x.c"),        base("x.h"),     base("a.cpp"),
    });
    try expectCandidates(".eslintrc.json", &.{base(".eslintrc.json")});
}

test "extracción: lo que no es un archivo no es candidato" {
    const not_files = [_][]const u8{
        "v1.2",                                       "3.14",
        "example.com",                                "e.g.",
        "i.e.",                                       "etc.",
        "Node.js",                                    "Vue.js",
        "next.js",                                    "http://x.com/a.zig",
        "https://github.com/o/r/blob/main/src/x.zig", "file:///tmp/a.zig",
        "www.foo.com/x.js",                           "foo@bar.py",
        "and/or",                                     "TCP/IP",
        "1/2.5",                                      "1/2.5x",
        ".zig",                                       "*.zig",
        "src/**/*.zig",                               "~/x.zig",
        "$HOME/x.zig",                                "a=b",
        "release/v1.2",                               "v2.0.1.sh",
        "1.js",                                       "archivo.exe",
        "src/",                                       "C:\\x\\y.zig",
        "a:b/c.zig",                                  "",
        "x.zigé",
        "notes.txt",
    };
    for (not_files) |t| try expectCandidates(t, &.{});
    try expectCandidates("Ver https://ziglang.org/documentation/0.17.0/std.html (e.g. v1.2, 3.14) y Node.js.", &.{});
}

test "extracción: un componente '..' se rechaza siempre" {
    try expectCandidates("../secret.zig", &.{});
    try expectCandidates("src/../../etc/passwd.md", &.{});
    try expectCandidates("a/../b.zig", &.{});
    try expectCandidates("lee ../../x/y.zig y src/ok.zig", &.{path("src/ok.zig")});
    try expectCandidates("foo..bar.zig", &.{});
}

test "extracción: rutas absolutas pasan como path (el resolver decide)" {
    try expectCandidates("abre /Users/me/proj/src/x.zig", &.{path("/Users/me/proj/src/x.zig")});
    try expectCandidates("abre //Users//me/./proj/x.zig", &.{path("/Users/me/proj/x.zig")});
}

test "extracción: sin duplicados y en el orden de la primera mención" {
    try expectCandidates("src/b.zig src/a.zig ./src/b.zig `src/a.zig` src/b.zig:3 b.zig b.zig", &.{
        path("src/b.zig"), path("src/a.zig"), base("b.zig"),
    });
    try expectCandidates("./x.zig y x.zig", &.{ path("x.zig"), base("x.zig") });
}

test "extracción: UTF-8 inválido, acentos pegados y vacíos no revientan" {
    try expectCandidates("\xff\xfe src/x.zig \xc3", &.{path("src/x.zig")});
    try expectCandidates("ñsrc/a.zig", &.{path("ñsrc/a.zig")});
    try expectCandidates("¿src/q.zig?", &.{path("src/q.zig")});
    try expectCandidates("   \n\t  ", &.{});
    try expectCandidates("\xe2\x80", &.{});
}

test "extracción: tope de candidatos en un pegado enorme" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msg: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 200) : (i += 1) try msg.print(a, "src/f{d}.zig ", .{i});
    const got = try mentions.extractCandidates(a, msg.items);
    try testing.expectEqual(mentions.max_candidates, got.len);
    try testing.expectEqualStrings("src/f0.zig", got[0].text);
}

test "extracción sin fugas con testing.allocator" {
    const got = try mentions.extractCandidates(testing.allocator, "src/a.zig ./src//b.zig c.zig src/a.zig https://x.y/z.zig");
    defer mentions.freeCandidates(testing.allocator, got);
    try testing.expectEqual(@as(usize, 3), got.len);
}

// ---------------------------------------------------------------- resolve

/// Árbol de archivos de mentira: rutas relativas al proyecto.
const FakeFs = struct {
    files: []const []const u8,
    /// Lo que devuelve findBasename para cualquier nombre (null = buscar).
    forced: ?[]const u8 = null,
    lookups: usize = 0,

    fn exists(ctx: *anyopaque, rel: []const u8) bool {
        const self: *FakeFs = @ptrCast(@alignCast(ctx));
        for (self.files) |f| if (std.mem.eql(u8, f, rel)) return true;
        return false;
    }

    fn findBasename(ctx: *anyopaque, a: std.mem.Allocator, name: []const u8) anyerror!?[]const u8 {
        const self: *FakeFs = @ptrCast(@alignCast(ctx));
        self.lookups += 1;
        if (self.forced) |f| return try a.dupe(u8, f);
        var found: ?[]const u8 = null;
        for (self.files) |f| {
            if (!std.mem.eql(u8, std.fs.path.basename(f), name)) continue;
            if (found != null) return null;
            found = f;
        }
        return if (found) |f| try a.dupe(u8, f) else null;
    }

    fn resolver(self: *FakeFs) mentions.Resolver {
        return .{ .ctx = self, .exists = exists, .findBasename = findBasename };
    }
};

fn resolveText(a: std.mem.Allocator, cwd: []const u8, text: []const u8, fs: *FakeFs, max: usize) ![]const []const u8 {
    const cands = try mentions.extractCandidates(a, text);
    return mentions.resolve(a, cwd, cands, fs.resolver(), max);
}

fn expectPaths(got: []const []const u8, want: []const []const u8) !void {
    var ok = got.len == want.len;
    if (ok) for (got, want) |g, w| {
        if (!std.mem.eql(u8, g, w)) ok = false;
    };
    if (!ok) {
        std.debug.print("\n--- esperado:", .{});
        for (want) |w| std.debug.print(" {s}", .{w});
        std.debug.print("\n--- obtenido:", .{});
        for (got) |g| std.debug.print(" {s}", .{g});
        std.debug.print("\n", .{});
        return error.TestUnexpectedPaths;
    }
}

test "resolve: orden de mención, tope max_files y sin duplicados" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fs: FakeFs = .{ .files = &.{ "src/a.zig", "src/b.zig", "src/c.zig" } };
    try expectPaths(try resolveText(a, "/proj", "Revisa src/c.zig, src/a.zig y src/b.zig", &fs, mentions.max_files), &.{ "src/c.zig", "src/a.zig" });
    try expectPaths(try resolveText(a, "/proj", "src/a.zig ./src/a.zig a.zig src/b.zig", &fs, 5), &.{ "src/a.zig", "src/b.zig" });
    try expectPaths(try resolveText(a, "/proj", "src/a.zig", &fs, 0), &.{});
}

test "resolve: los que no existen se saltan sin gastar cupo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fs: FakeFs = .{ .files = &.{ "src/a.zig", "src/b.zig" } };
    try expectPaths(try resolveText(a, "/proj", "src/missing.zig src/a.zig nada.zig src/b.zig", &fs, 2), &.{ "src/a.zig", "src/b.zig" });
}

test "resolve: absolutas solo bajo el cwd (con frontera de componente)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fs: FakeFs = .{ .files = &.{ "src/a.zig", "passwd.md" } };
    try expectPaths(try resolveText(a, "/proj", "/proj/src/a.zig", &fs, 2), &.{"src/a.zig"});
    try expectPaths(try resolveText(a, "/proj/", "/proj/src/a.zig", &fs, 2), &.{"src/a.zig"});
    try expectPaths(try resolveText(a, "/proj", "/projX/src/a.zig", &fs, 2), &.{});
    try expectPaths(try resolveText(a, "/proj", "/etc/passwd.md", &fs, 2), &.{});
    try expectPaths(try resolveText(a, "/", "/src/a.zig", &fs, 2), &.{"src/a.zig"});
}

test "resolve: nombre suelto → coincidencia única; ambiguo o ausente → nada; la raíz gana" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fs: FakeFs = .{ .files = &.{ "src/miniswe/grepy.zig", "src/a/util.zig", "src/b/util.zig", "build.zig", "tools/build.zig" } };
    try expectPaths(try resolveText(a, "/proj", "lee `grepy.zig`", &fs, 2), &.{"src/miniswe/grepy.zig"});
    try expectPaths(try resolveText(a, "/proj", "util.zig", &fs, 2), &.{});
    try expectPaths(try resolveText(a, "/proj", "nope.zig", &fs, 2), &.{});
    fs.lookups = 0;
    try expectPaths(try resolveText(a, "/proj", "build.zig", &fs, 2), &.{"build.zig"});
    try testing.expectEqual(@as(usize, 0), fs.lookups);
}

test "resolve: ruta parcial por sufijo único (frontera de componente)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fs: FakeFs = .{ .files = &.{"src/miniswe/tui/app.zig"} };
    try expectPaths(try resolveText(a, "/proj", "en tui/app.zig", &fs, 2), &.{"src/miniswe/tui/app.zig"});
    try expectPaths(try resolveText(a, "/proj", "en ui/app.zig", &fs, 2), &.{});
    // Las absolutas no buscan por sufijo.
    try expectPaths(try resolveText(a, "/proj", "/proj/tui/app.zig", &fs, 2), &.{});
}

test "resolve: lo que devuelva el resolver nunca sale del proyecto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = [_][]const u8{ "../outside.zig", "/etc/x.zig", "src/../../x.zig", "", "src/./x.zig" };
    for (bad) |b| {
        var fs: FakeFs = .{ .files = &.{ "../outside.zig", "/etc/x.zig", "src/../../x.zig", "", "src/./x.zig" }, .forced = b };
        try expectPaths(try resolveText(a, "/proj", "x.zig outside.zig", &fs, 2), &.{});
    }
    // Y debe existir: un findBasename que inventa no cuela.
    var liar: FakeFs = .{ .files = &.{}, .forced = "src/ghost.zig" };
    try expectPaths(try resolveText(a, "/proj", "ghost.zig", &liar, 2), &.{});
}

test "resolve sin fugas con testing.allocator" {
    var fs: FakeFs = .{ .files = &.{ "src/miniswe/tui/app.zig", "src/b.zig", "README.md" } };
    const cands = try mentions.extractCandidates(testing.allocator, "tui/app.zig README.md x.zig src/b.zig /proj/src/b.zig");
    defer mentions.freeCandidates(testing.allocator, cands);
    const got = try mentions.resolve(testing.allocator, "/proj", cands, fs.resolver(), 5);
    defer mentions.freePaths(testing.allocator, got);
    try expectPaths(got, &.{ "src/miniswe/tui/app.zig", "README.md", "src/b.zig" });
}

// ---------------------------------------------------------------- FsResolver

const Tree = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,

    fn init(a: std.mem.Allocator) !Tree {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = testing.io;
        const d = tmp.dir;
        try d.createDirPath(io, "root/src/miniswe");
        try d.createDirPath(io, "root/src/dir.zig");
        try d.createDirPath(io, "root/a");
        try d.createDirPath(io, "root/b");
        try d.createDirPath(io, "root/node_modules/pkg");
        try d.createDirPath(io, "root/.git/objects");
        try d.createDirPath(io, "root/zig-out/bin");
        try d.createDirPath(io, "root/.github/workflows");
        try d.createDirPath(io, "outside");
        const files = [_][]const u8{
            "root/src/real.zig",            "root/src/miniswe/grepy.zig",
            "root/a/util.zig",              "root/b/util.zig",
            "root/node_modules/pkg/dep.js", "root/.git/objects/obj.zig",
            "root/zig-out/bin/out.zig",     "root/.github/workflows/ci.yml",
            "outside/secret.zig",           "root/build.zig",
        };
        for (files) |f| try d.writeFile(io, .{ .sub_path = f, .data = "const x = 1;\n" });
        // Symlinks: uno que escapa (archivo), uno que escapa (carpeta), uno adentro.
        try d.symLink(io, "../outside/secret.zig", "root/link.zig", .{});
        try d.symLink(io, "../outside", "root/ext", .{ .is_directory = true });
        try d.symLink(io, "src/real.zig", "root/alias.zig", .{});
        const top = try d.realPathFileAlloc(io, ".", a);
        defer a.free(top);
        return .{ .tmp = tmp, .root = try std.fmt.allocPrint(a, "{s}/root", .{top}) };
    }

    fn deinit(self: *Tree, a: std.mem.Allocator) void {
        a.free(self.root);
        self.tmp.cleanup();
    }
};

test "FsResolver.exists: archivo regular bajo la raíz; carpetas, ausentes y symlinks que escapan no" {
    const a = testing.allocator;
    var tree = try Tree.init(a);
    defer tree.deinit(a);
    var fsr = try mentions.FsResolver.init(a, tree.root);
    defer fsr.deinit();
    const r = fsr.resolver();
    try testing.expect(r.exists(r.ctx, "src/real.zig"));
    try testing.expect(r.exists(r.ctx, "src/miniswe/grepy.zig"));
    try testing.expect(r.exists(r.ctx, "alias.zig"));
    try testing.expect(!r.exists(r.ctx, "src/dir.zig"));
    try testing.expect(!r.exists(r.ctx, "nope.zig"));
    try testing.expect(!r.exists(r.ctx, "link.zig"));
    try testing.expect(!r.exists(r.ctx, "ext/secret.zig"));
    try testing.expect(!r.exists(r.ctx, "../outside/secret.zig"));
    try testing.expect(!r.exists(r.ctx, "src/../../outside/secret.zig"));
    try testing.expect(!r.exists(r.ctx, "/etc/hosts"));
    try testing.expect(!r.exists(r.ctx, ""));
    try testing.expect(!r.exists(r.ctx, "src/real.zig\x00x"));
}

test "FsResolver.findBasename: único, ambiguo, carpetas excluidas, sin seguir symlinks y con tope" {
    const a = testing.allocator;
    var tree = try Tree.init(a);
    defer tree.deinit(a);
    var fsr = try mentions.FsResolver.init(a, tree.root);
    defer fsr.deinit();
    const r = fsr.resolver();

    const grepy = (try r.findBasename(r.ctx, a, "grepy.zig")).?;
    defer a.free(grepy);
    try testing.expectEqualStrings("src/miniswe/grepy.zig", grepy);
    const ci = (try r.findBasename(r.ctx, a, "ci.yml")).?;
    defer a.free(ci);
    try testing.expectEqualStrings(".github/workflows/ci.yml", ci);

    try testing.expectEqual(@as(?[]const u8, null), try r.findBasename(r.ctx, a, "util.zig"));
    try testing.expectEqual(@as(?[]const u8, null), try r.findBasename(r.ctx, a, "dep.js"));
    try testing.expectEqual(@as(?[]const u8, null), try r.findBasename(r.ctx, a, "obj.zig"));
    try testing.expectEqual(@as(?[]const u8, null), try r.findBasename(r.ctx, a, "out.zig"));
    try testing.expectEqual(@as(?[]const u8, null), try r.findBasename(r.ctx, a, "secret.zig"));
    try testing.expectEqual(@as(?[]const u8, null), try r.findBasename(r.ctx, a, "link.zig"));
    try testing.expectEqual(@as(?[]const u8, null), try r.findBasename(r.ctx, a, "dir.zig"));
    try testing.expectEqual(@as(?[]const u8, null), try r.findBasename(r.ctx, a, "missing.zig"));
    try testing.expectEqual(@as(?[]const u8, null), try r.findBasename(r.ctx, a, "src/real.zig"));
    try testing.expectEqual(@as(?[]const u8, null), try r.findBasename(r.ctx, a, ".."));

    // Con un tope de entradas que no alcanza, no se adivina: null.
    fsr.max_entries = 3;
    try testing.expectEqual(@as(?[]const u8, null), try r.findBasename(r.ctx, a, "grepy.zig"));
}

test "FsResolver + extractCandidates + resolve de punta a punta" {
    const a = testing.allocator;
    var tree = try Tree.init(a);
    defer tree.deinit(a);
    var fsr = try mentions.FsResolver.init(a, tree.root);
    defer fsr.deinit();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const msg = try std.fmt.allocPrint(aa, "Revisa link.zig, {s}/src/real.zig y explícame `grepy.zig` y util.zig", .{fsr.root_real});
    const cands = try mentions.extractCandidates(aa, msg);
    const got = try mentions.resolve(aa, fsr.root_real, cands, fsr.resolver(), mentions.max_files);
    try expectPaths(got, &.{ "src/real.zig", "src/miniswe/grepy.zig" });
}

// ---------------------------------------------------------------- textos

test "renderAttachment: encabezado corto + el mapa de Grepy tal cual" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map_text = "src/x.zig — 812 lines, 2 symbols\n  10-40  fn a\n  50-90  fn b\nRead a part: sed -n 'A,Bp' src/x.zig (A = a line above), or graph node <name> with path for one symbol and its callers.";
    const got = try mentions.renderAttachment(a, "src/x.zig", 812, map_text);
    try testing.expectEqualStrings(
        "You named src/x.zig (812 lines). Its Grepy map (symbols with line numbers) is below; read only the lines you need:\n" ++ map_text,
        got,
    );
    // Los saltos de línea del final del mapa no se arrastran.
    const trimmed = try mentions.renderAttachment(a, "a.zig", 300, "a.zig — map\n\n");
    try testing.expectEqualStrings("You named a.zig (300 lines). Its Grepy map (symbols with line numbers) is below; read only the lines you need:\na.zig — map", trimmed);
}

test "alreadyAboveNote: nota corta en inglés que apunta a leer por líneas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try mentions.alreadyAboveNote(arena.allocator(), "src/x.zig");
    try expectHas(got, "src/x.zig");
    try expectHas(got, "already above");
    try expectHas(got, "sed -n 'A,Bp' src/x.zig");
    try testing.expect(got.len < 220);
}

test "AttachedMaps: arriba solo con el mismo contenido y con su turno en el contexto" {
    const a = testing.allocator;
    var maps: mentions.AttachedMaps = .{};
    defer maps.deinit(a);
    try maps.record(a, "/proj/src/x.zig", "const a = 1;\n", 0);
    try maps.record(a, "/proj/src/y.zig", "const b = 2;\n", 1);
    const valid = [_]bool{ true, false };
    try testing.expect(maps.isAbove("/proj/src/x.zig", "const a = 1;\n", &valid));
    try testing.expect(!maps.isAbove("/proj/src/x.zig", "const a = 2;\n", &valid));
    try testing.expect(!maps.isAbove("/proj/src/y.zig", "const b = 2;\n", &valid));
    try testing.expect(!maps.isAbove("/proj/src/z.zig", "", &valid));
    try testing.expect(!maps.isAbove("/proj/src/x.zig", "const a = 1;\n", &.{}));
    // Registrar otra vez actualiza el contenido y el turno.
    try maps.record(a, "/proj/src/x.zig", "const a = 3;\n", 1);
    try testing.expect(!maps.isAbove("/proj/src/x.zig", "const a = 3;\n", &valid));
    try testing.expect(maps.isAbove("/proj/src/x.zig", "const a = 3;\n", &.{ true, true }));
    maps.clear(a);
    try testing.expect(!maps.isAbove("/proj/src/x.zig", "const a = 3;\n", &.{ true, true }));
}

test "mapRepeatNote: la respuesta de graph cuando el mapa completo ya está arriba sin cambios" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try mentions.mapRepeatNote(arena.allocator(), "src/x.zig");
    try testing.expectEqualStrings(
        "The map of 'src/x.zig' is already in your context above (the file has not changed since). Read only the lines you need.",
        got,
    );
}

// ---------------------------------------------------------------- revisión 2026-11-01
// F2-submit-latency: un pegado (traza de Node con 16 marcos) resolvía cada
// candidato con un recorrido nuevo del árbol, antes de pintar el prompt.
// Ahora todos los nombres de una misma resolución salen de UN recorrido.

test "FsResolver: muchos nombres que no están cuestan un solo recorrido" {
    const a = testing.allocator;
    var tree = try Tree.init(a);
    defer tree.deinit(a);
    var fsr = try mentions.FsResolver.init(a, tree.root);
    defer fsr.deinit();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const trace =
        \\TypeError: Cannot read properties of undefined (reading 'x')
        \\    at Object.<anonymous> (internal/modules/cjs/loader.js:1063:30)
        \\    at Module._compile (internal/modules/cjs/helpers.js:1100:14)
        \\    at Module.load (internal/modules/esm/translators.js:10:1)
        \\    at run (internal/main/run_main_module.js:17:47)
        \\    at a (node_modules/express/lib/router/index.js:284:7)
        \\    at b (node_modules/express/lib/router/layer.js:95:5)
        \\    at c (node_modules/express/lib/router/route.js:137:13)
        \\    at d (node_modules/body-parser/lib/read.js:130:5)
        \\    at e (node_modules/raw-body/index.js:224:16)
        \\    at f (lib/internal/streams/readable.js:1:1)
        \\    at g (lib/internal/process/task_queues.js:82:21)
        \\    at h (lib/events.js:1:1)
        \\    at i (lib/net.js:1:1)
        \\    at j (lib/_http_server.js:1:1)
        \\    at k (lib/_http_common.js:1:1)
        \\    at l (lib/internal/timers.js:1:1)
        \\ y además mira grepy.zig y util.zig
    ;
    const cands = try mentions.extractCandidates(aa, trace);
    try testing.expect(cands.len >= 16);
    const got = try mentions.resolve(aa, fsr.root_real, cands, fsr.resolver(), mentions.max_files);
    // Lo que sí está se sigue resolviendo igual (util.zig es ambiguo).
    try expectPaths(got, &.{"src/miniswe/grepy.zig"});
    try testing.expectEqual(@as(usize, 1), fsr.walks);
    // Y otra búsqueda en el mismo resolver no vuelve a recorrer.
    try testing.expectEqual(@as(?[]const u8, null), try fsr.resolver().findBasename(fsr.resolver().ctx, a, "nada.zig"));
    try testing.expectEqual(@as(usize, 1), fsr.walks);
}

// zig-attachment-native-blocks-cbm-map: el adjunto sale del mapa rápido
// (codegraph o nativo); si `graph node` usaría otro motor indexado (cbm para
// .zig/.rs), el adjunto NO vale por ese mapa: un graph pedido después trae
// el del motor, no la nota corta.
test "attachmentStandsForGraph: el adjunto vale por el graph solo si sale del mismo motor" {
    try testing.expect(mentions.attachmentStandsForGraph("native", "native"));
    try testing.expect(mentions.attachmentStandsForGraph("codegraph", "codegraph"));
    // graph con codegraph cae al nativo si el índice no describe el archivo:
    // igual que el adjunto.
    try testing.expect(mentions.attachmentStandsForGraph("native", "codegraph"));
    try testing.expect(!mentions.attachmentStandsForGraph("native", "cbm"));
    try testing.expect(!mentions.attachmentStandsForGraph("codegraph", "cbm"));
    try testing.expect(mentions.attachmentStandsForGraph("cbm", "cbm"));
    // Lo que queda para un segundo adjunto: un mínimo útil.
    try testing.expect(mentions.min_attachment_cp > 0 and mentions.min_attachment_cp < 9_500);
}
