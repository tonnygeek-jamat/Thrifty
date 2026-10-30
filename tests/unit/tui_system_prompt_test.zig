//! CONTRATO unit:tui-system-prompt — el system prompt de la TUI.
//!
//! La TUI no usa el instance_template de mini-swe-agent, así que su system
//! prompt es todo lo que el modelo sabe del arnés: que del otro lado hay una
//! persona, cuándo actuar y cuándo solo contestar, y qué cierra su turno. Sin
//! eso un saludo se volvía una exploración del repo.
//!
//! El entorno real (cwd, sistema, locale, timeout) NO va en el system prompt:
//! va como `environmentNote` en la nota de harness del primer turno del
//! usuario. Con el cwd dentro del prefijo, dos proyectos distintos rompían el
//! cache de prompt del proveedor; sin él, el prefijo es byte-idéntico siempre.
const std = @import("std");
const miniswe = @import("miniswe");
const sp = miniswe.tui.system_prompt;
const testing = std.testing;

fn vars(alloc: std.mem.Allocator, pairs: []const [2][]const u8, timeout: i64) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    for (pairs) |p| try o.put(alloc, p[0], .{ .string = p[1] });
    try o.put(alloc, "timeout", .{ .integer = timeout });
    return .{ .object = o };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn expectMissing(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("\n--- sobra: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedContains;
    }
}

test "de fábrica: el prefijo no depende del proyecto (cache entre sesiones)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try sp.render(a, null, try vars(a, &.{
        .{ "cwd", "/Users/dev/oxi-gui" },
        .{ "system", "Darwin" },
        .{ "LANG", "es_MX.UTF-8" },
    }, 30));
    try testing.expect(std.mem.startsWith(u8, out, "You are Thrifty, a coding agent in the user's terminal.\n"));
    // Nada que varíe por proyecto o máquina dentro del prefijo del cache.
    try expectMissing(out, "/Users/dev/oxi-gui");
    try expectMissing(out, "working in");
    try expectMissing(out, "user locale");
    try expectMissing(out, "sed -i");
    try expectMissing(out, "killed after");
    // Sin plantilla a medias.
    try expectMissing(out, "{{");
    try expectMissing(out, "{%");
}

test "environmentNote: cwd, sistema, locale y timeout del primer turno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const note = try sp.environmentNote(a, try vars(a, &.{
        .{ "cwd", "/Users/dev/oxi-gui" },
        .{ "system", "Darwin" },
        .{ "LANG", "es_MX.UTF-8" },
    }, 30));
    try testing.expect(std.mem.startsWith(u8, note, "Working directory: /Users/dev/oxi-gui (system: Darwin, user locale es_MX).\n"));
    try expectContains(note, "(cd doesn't persist) and is killed after 30 s.");
    try expectContains(note, "On macOS use sed -i ''.");
    try expectMissing(note, "{{");
}

test "de fábrica: separa charla de trabajo y dice qué cierra el turno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try sp.render(a, null, try vars(a, &.{ .{ "cwd", "/r" }, .{ "system", "Darwin" } }, 30));
    // Charla: sin herramientas.
    try expectContains(out, "Greetings, small talk, thanks or general questions: reply briefly and directly, without tools.");
    // Lo que no se entiende se pregunta; no se busca en el repo.
    try expectContains(out, "ask one short question; don't search the code to decode it.");
    // Trabajo: de punta a punta, sin pedir permiso para lo rutinario.
    try expectContains(out, "carry them out end to end (inspect, edit the files, run or test the result) without asking about routine steps");
    try expectContains(out, "Questions about this project: check the code before answering.");
    // Cierre del turno: una respuesta sin tool calls lo termina.
    try expectContains(out, "A reply without tool calls ends your turn");
    try expectContains(out, "in the user's language.");
}

test "Linux, locale C y sin timeout: la nota no promete lo que no aplica" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const note = try sp.environmentNote(a, try vars(a, &.{
        .{ "cwd", "/srv/app" },
        .{ "system", "Linux" },
        .{ "LANG", "C.UTF-8" },
    }, 0));
    try expectContains(note, "Working directory: /srv/app (system: Linux).\n");
    try expectMissing(note, "user locale");
    try expectMissing(note, "sed -i ''");
    try expectMissing(note, "killed after");
    try expectContains(note, "(cd doesn't persist). Read files by line range");
}

test "locale: LC_ALL > LC_MESSAGES > LANG; C y POSIX no cuentan" {
    try testing.expectEqualStrings("es_MX", sp.localeOf("es_MX.UTF-8"));
    try testing.expectEqualStrings("de_DE", sp.localeOf("de_DE@euro"));
    try testing.expectEqualStrings("en", sp.localeOf("en"));
    try testing.expectEqualStrings("", sp.localeOf("C"));
    try testing.expectEqualStrings("", sp.localeOf("POSIX"));
    try testing.expectEqualStrings("", sp.localeOf(""));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try vars(a, &.{ .{ "LC_ALL", "fr_FR.UTF-8" }, .{ "LC_MESSAGES", "pt_BR.UTF-8" }, .{ "LANG", "es_MX.UTF-8" } }, 0);
    try testing.expectEqualStrings("fr_FR", sp.localeFromVars(all.object));
    const c_all = try vars(a, &.{ .{ "LC_ALL", "C" }, .{ "LC_MESSAGES", "pt_BR.UTF-8" }, .{ "LANG", "es_MX.UTF-8" } }, 0);
    try testing.expectEqualStrings("pt_BR", sp.localeFromVars(c_all.object));
    const lang = try vars(a, &.{.{ "LANG", "es_MX.UTF-8" }}, 0);
    try testing.expectEqualStrings("es_MX", sp.localeFromVars(lang.object));
    const none = try vars(a, &.{}, 0);
    try testing.expectEqualStrings("", sp.localeFromVars(none.object));
}

test "byte-estable: mismas variables, mismo prompt (prefijo del cache)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try vars(a, &.{ .{ "cwd", "/r" }, .{ "system", "Darwin" }, .{ "LANG", "es_MX.UTF-8" } }, 30);
    const first = try sp.render(a, null, v);
    const second = try sp.render(a, null, v);
    try testing.expectEqualStrings(first, second);
    // render no ensucia las variables del llamador (las usa el bloque Grepy).
    try testing.expect(v.object.get("locale") == null);
}

test "agent.tui_system_template del YAML lo reemplaza" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try miniswe.yaml.parse(a,
        \\agent:
        \\  system_template: "You are a helpful assistant."
        \\  tui_system_template: "Soy el arnés en {{cwd}} ({{locale}}), timeout {{timeout}}."
    );
    const conf = try miniswe.agents.default.AgentConfig.fromValue(a, doc.object.get("agent").?);
    const out = try sp.render(a, conf.tui_system_template, try vars(a, &.{ .{ "cwd", "/r" }, .{ "LANG", "es_MX.UTF-8" } }, 30));
    try testing.expectEqualStrings("Soy el arnés en /r (es_MX), timeout 30.", out);
}

test "un YAML propio sin tui_system_template usa el de fábrica (no el system_template batch)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Forma del mini.yaml del usuario: reemplaza al builtin completo.
    const doc = try miniswe.yaml.parse(a,
        \\agent:
        \\  system_template: |
        \\    You are a helpful assistant that can interact with a computer.
        \\  step_limit: 0
    );
    const conf = try miniswe.agents.default.AgentConfig.fromValue(a, doc.object.get("agent").?);
    try testing.expect(conf.tui_system_template == null);
    const out = try sp.render(a, conf.tui_system_template, try vars(a, &.{ .{ "cwd", "/r" }, .{ "system", "Darwin" } }, 30));
    try testing.expect(std.mem.startsWith(u8, out, "You are Thrifty"));
    try expectMissing(out, "helpful assistant");
    // El builtin tampoco lo trae: el de fábrica vive en el código.
    const builtin_cfg = try miniswe.config.getConfigFromSpec(a, "mini", null);
    const builtin_conf = try miniswe.agents.default.AgentConfig.fromValue(a, builtin_cfg.object.get("agent").?);
    try testing.expect(builtin_conf.tui_system_template == null);
}

test "con las variables del entorno local real (cwd, uname, timeout)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try miniswe.environments.local.LocalEnvironment.init(a, .{ .cwd = "/tmp/proyecto", .timeout = 45 });
    const note = try sp.environmentNote(a, try env.getTemplateVars(a));
    try expectContains(note, "Working directory: /tmp/proyecto (");
    try expectContains(note, "killed after 45 s.");
    try expectMissing(note, "{{");
}
