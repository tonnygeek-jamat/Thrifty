//! CONTRATO unit:edit-radius — radio obligatorio tras editar una definición.
//!
//! El arnés solo edita con bash, así que nadie le avisa al modelo que una
//! firma que cambió deja callers rotos. Este contrato fija las piezas puras:
//! qué línea es una definición, qué edición cambia una firma (y cuál no), el
//! comando de codegraph y el resumen que viaja al modelo.
const std = @import("std");
const miniswe = @import("miniswe");
const er = miniswe.tui.edit_radius;
const edit_watch = miniswe.tui.edit_watch;
const testing = std.testing;

fn expectName(expected: []const u8, line: []const u8) !void {
    const got = er.definitionName(line) orelse {
        std.debug.print("\n--- sin nombre para: «{s}»\n", .{line});
        return error.TestExpectedName;
    };
    try testing.expectEqualStrings(expected, got);
}

test "definiciones: Rust, Zig, Python, JS/TS y Go con sus modificadores" {
    try expectName("load_unified", "pub fn load_unified() -> UnifiedSecrets {");
    try expectName("run", "    pub(crate) async fn run<T: Send>(self, t: T) {");
    try expectName("method", "    fn method(&self) -> u8 {");
    try expectName("raw", "pub unsafe extern \"C\" fn raw(x: i32) -> i32 {");
    try expectName("render", "pub fn render(alloc: std.mem.Allocator, src: []const u8) ![]u8 {");
    try expectName("entry", "export fn entry() void {");
    try expectName("load", "def load(path):");
    try expectName("fetch", "    async def fetch(self, url: str) -> bytes:");
    try expectName("handler", "export default function handler(req, res) {");
    try expectName("gen", "function* gen() {");
    try expectName("Handle", "func (s *Server) Handle(w http.ResponseWriter, r *http.Request) {");
    try expectName("Map", "func Map[T any](xs []T) []T {");
}

test "definiciones: comentarios, llamadas y lambdas no cuentan" {
    for ([_][]const u8{
        "// pub fn load_unified() -> UnifiedSecrets {",
        "# def load(path):",
        "return fn_call(x);",
        "let f = fn(x) { x };",
        "obj.def(1)",
        "fn(",
        "    load_unified();",
        "pub struct Config {",
        "const f = function () {",
    }) |line| {
        if (er.definitionName(line)) |name| {
            std.debug.print("\n--- «{s}» dio «{s}»\n", .{ line, name });
            return error.TestUnexpectedName;
        }
    }
}

fn change(path: []const u8, before: ?[]const u8, after: ?[]const u8) edit_watch.Change {
    return .{ .path = @constCast(path), .before = if (before) |b| @constCast(b) else null, .after = if (after) |a| @constCast(a) else null };
}

fn names(alloc: std.mem.Allocator, changes: []const edit_watch.Change) ![]const u8 {
    const defs = try er.changedDefinitions(alloc, changes);
    defer alloc.free(defs);
    var out: std.ArrayList(u8) = .empty;
    for (defs, 0..) |d, i| {
        if (i > 0) try out.append(alloc, ',');
        try out.print(alloc, "{s}@{s}", .{ d.name, d.path });
    }
    return out.toOwnedSlice(alloc);
}

const lib_before =
    \\pub fn load_config(path: &str) -> String {
    \\    path.to_string()
    \\}
    \\
    \\pub fn start() -> String {
    \\    load_config("a")
    \\}
    \\
;

test "cambiar la firma dispara el radio; cambiar solo el cuerpo no" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const signature =
        \\pub fn load_config(path: &str, strict: bool) -> String {
        \\    path.to_string()
        \\}
        \\
        \\pub fn start() -> String {
        \\    load_config("a", true)
        \\}
        \\
    ;
    try testing.expectEqualStrings("load_config@src/lib.rs", try names(a, &.{change("src/lib.rs", lib_before, signature)}));
    const body_only =
        \\pub fn load_config(path: &str) -> String {
        \\    path.trim().to_string()
        \\}
        \\
        \\pub fn start() -> String {
        \\    load_config("b")
        \\}
        \\
    ;
    try testing.expectEqualStrings("", try names(a, &.{change("src/lib.rs", lib_before, body_only)}));
    // Reindentar no cambia la firma.
    const reindented = try std.mem.replaceOwned(u8, a, lib_before, "pub fn start", "  pub fn start");
    try testing.expectEqualStrings("", try names(a, &.{change("src/lib.rs", lib_before, reindented)}));
}

test "firma de varias líneas, renombre y borrado cuentan; un archivo nuevo no" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const multi_before =
        \\pub fn connect(
        \\    host: &str,
        \\    port: u16,
        \\) -> Conn {
        \\    todo!()
        \\}
        \\
    ;
    const multi_after =
        \\pub fn connect(
        \\    host: &str,
        \\    port: u16,
        \\    tls: bool,
        \\) -> Conn {
        \\    todo!()
        \\}
        \\
    ;
    try testing.expectEqualStrings("connect@src/net.rs", try names(a, &.{change("src/net.rs", multi_before, multi_after)}));
    const renamed = try std.mem.replaceOwned(u8, a, lib_before, "pub fn load_config(", "pub fn load_settings(");
    try testing.expectEqualStrings("load_config@src/lib.rs", try names(a, &.{change("src/lib.rs", lib_before, renamed)}));
    // Archivo borrado: sus definiciones desaparecen.
    try testing.expectEqualStrings("load_config@src/lib.rs,start@src/lib.rs", try names(a, &.{change("src/lib.rs", lib_before, null)}));
    // Archivo nuevo: nadie lo llama todavía.
    try testing.expectEqualStrings("", try names(a, &.{change("src/new.rs", null, lib_before)}));
}

test "tope de símbolos por comando" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = "fn a(x: u8) {}\nfn b(x: u8) {}\nfn c(x: u8) {}\nfn d(x: u8) {}\nfn e(x: u8) {}\n";
    const defs = try er.changedDefinitions(a, &.{change("src/m.rs", before, null)});
    try testing.expectEqual(er.max_symbols, defs.len);
}

test "comando: dependientes directos en JSON, con valores citados" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "codegraph impact 'load_config' --file 'src/lib.rs' --depth 1 --json",
        try er.impactCommand(a, .{ .name = "load_config", .path = "src/lib.rs" }),
    );
    try testing.expectEqualStrings(
        "codegraph impact 'f' --file 'it'\\''s/a.rs' --depth 1 --json",
        try er.impactCommand(a, .{ .name = "f", .path = "it's/a.rs" }),
    );
    try testing.expectEqualStrings("graph impact 'load_config'", try er.label(a, "load_config"));
    try testing.expectEqualStrings("codegraph sync -q", er.sync_command);
}

/// Forma real de `codegraph impact --depth 1 --json` (codegraph 1.6), con un
/// dependiente más para ver la agrupación por archivo.
const impact_json =
    \\{"symbol": "load_config", "depth": 1, "targets": [{"name": "load_config", "kind": "function", "filePath": "src/lib.rs", "startLine": 1, "id": "function:aaa", "qualifiedName": "load_config", "language": "rust"}], "ambiguous": false, "aggregation": "definition", "file": "src/lib.rs", "filteredOut": false,
    \\ "definitions": [{"definition": {"name": "load_config", "kind": "function", "filePath": "src/lib.rs", "startLine": 1, "id": "function:aaa", "qualifiedName": "load_config", "language": "rust"}, "roots": ["function:aaa"], "nodeCount": 4, "edgeCount": 3,
    \\   "affected": [{"id": "function:aaa", "name": "load_config", "kind": "function", "filePath": "src/lib.rs", "startLine": 1},
    \\                {"id": "function:bbb", "name": "helper", "kind": "function", "filePath": "src/main.rs", "startLine": 3},
    \\                {"id": "function:ccc", "name": "start", "kind": "function", "filePath": "src/lib.rs", "startLine": 5},
    \\                {"id": "function:ddd", "name": "boot", "kind": "function", "filePath": "src/main.rs", "startLine": 12}],
    \\   "edges": []}],
    \\ "nodeCount": 4, "edgeCount": 3, "affected": []}
;

test "resumen: dependientes directos agrupados por archivo, sin el propio símbolo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = (try er.summarize(a, .{ .name = "load_config", .path = "src/lib.rs" }, impact_json)) orelse return error.TestExpectedSummary;
    try testing.expectEqualStrings(
        "This edit changed the definition of load_config (src/lib.rs:1). 3 direct dependents in 2 files still use the old definition; update the ones the change breaks:\n" ++
            "src/main.rs: helper:3, boot:12\n" ++
            "src/lib.rs: start:5",
        text,
    );
}

test "resumen: sin dependientes lo dice; símbolo desconocido no dice nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const alone =
        \\{"definitions": [{"definition": {"name": "solo", "filePath": "src/a.rs", "startLine": 7, "id": "x"}, "affected": [{"id": "x", "name": "solo", "filePath": "src/a.rs", "startLine": 7}]}]}
    ;
    const text = (try er.summarize(a, .{ .name = "solo", .path = "src/a.rs" }, alone)) orelse return error.TestExpectedSummary;
    try testing.expectEqualStrings("This edit changed the definition of solo (src/a.rs:7). No other code calls it, so nothing else needs updating.", text);
    // codegraph sin el símbolo (lenguaje sin gramática, archivo fuera del índice).
    try testing.expect((try er.summarize(a, .{ .name = "x", .path = "a.md" }, "ℹ Symbol \"x\" not found\n")) == null);
    try testing.expect((try er.summarize(a, .{ .name = "x", .path = "a.rs" }, "{\"definitions\": []}")) == null);
}

test "resumen: con muchos dependientes lista el tope y cuenta el resto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var json: std.ArrayList(u8) = .empty;
    try json.appendSlice(a, "{\"definitions\": [{\"definition\": {\"name\": \"hub\", \"filePath\": \"src/hub.rs\", \"startLine\": 1, \"id\": \"h\"}, \"affected\": [");
    const n = er.max_listed + 5;
    for (0..n) |i| {
        if (i > 0) try json.append(a, ',');
        try json.print(a, "{{\"id\": \"d{d}\", \"name\": \"f{d}\", \"filePath\": \"src/m{d}.rs\", \"startLine\": {d}}}", .{ i, i, i % 3, i + 1 });
    }
    try json.appendSlice(a, "]}]}");
    const text = (try er.summarize(a, .{ .name = "hub", .path = "src/hub.rs" }, json.items)) orelse return error.TestExpectedSummary;
    try testing.expect(std.mem.indexOf(u8, text, "45 direct dependents in 3 files") != null);
    try testing.expect(std.mem.endsWith(u8, text, "... +5 more (Grepy graph impact for the full list)"));
}

test "resumen: filteredOut devuelve null y no asocia homonimos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const filtered_json =
        \\{"symbol": "foo", "filteredOut": true, "definitions": [{"definition": {"name": "foo", "filePath": "other/foo.rs", "startLine": 1, "id": "f"}, "affected": [{"id": "b", "name": "bar", "filePath": "other/bar.rs", "startLine": 2}]}]}
    ;
    try testing.expect((try er.summarize(a, .{ .name = "foo", .path = "src/foo.zig" }, filtered_json)) == null);
}

test "resumen: caller actualizado en changes se descarta y 1 dependiente usa 'uses'" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"definitions": [{"definition": {"name": "old_name", "filePath": "src/def.rs", "startLine": 1, "id": "d"}, "affected": [
        \\  {"id": "d", "name": "old_name", "filePath": "src/def.rs", "startLine": 1},
        \\  {"id": "c1", "name": "caller1", "filePath": "src/caller1.rs", "startLine": 10},
        \\  {"id": "c2", "name": "caller2", "filePath": "src/caller2.rs", "startLine": 20}
        \\]}]}
    ;
    // caller1 fue actualizado y ya no tiene "old_name"; caller2 no está en changes
    const chs = [_]edit_watch.Change{
        .{ .path = @constCast("src/caller1.rs"), .before = @constCast("old_name()"), .after = @constCast("new_name()") },
    };
    const text = (try er.summarizeWithChanges(a, .{ .name = "old_name", .path = "src/def.rs" }, json, &chs)) orelse return error.TestExpectedSummary;
    // caller2 sigue usando la firma vieja; caller1 ya se actualizó y se
    // reporta por separado para no afirmar que todavía está roto.
    try testing.expect(std.mem.indexOf(u8, text, "1 direct dependent in 1 file still uses the old definition") != null);
    try testing.expect(std.mem.indexOf(u8, text, "src/caller2.rs: caller2:20") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Updated in the same command: 1 dependent") != null);
    try testing.expect(std.mem.indexOf(u8, text, "src/caller1.rs: caller1:10") != null);
}

test "resumen: renombrar y actualizar todos los callers no dice que siguen rotos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"definitions": [{"definition": {"name": "old_name", "filePath": "src/def.rs", "startLine": 1, "id": "d"}, "affected": [
        \\  {"id": "c1", "name": "caller1", "filePath": "src/caller1.rs", "startLine": 10}
        \\]}]}
    ;
    const chs = [_]edit_watch.Change{
        .{ .path = @constCast("src/caller1.rs"), .before = @constCast("old_name()"), .after = @constCast("new_name()") },
    };
    const text = (try er.summarizeWithChanges(a, .{ .name = "old_name", .path = "src/def.rs" }, json, &chs)) orelse return error.TestExpectedSummary;
    try testing.expect(std.mem.indexOf(u8, text, "1 direct dependent was updated in the same command") != null);
    try testing.expect(std.mem.indexOf(u8, text, "still use the old definition") == null);
}
