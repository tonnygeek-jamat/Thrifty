//! CONTRATO unit:fix-utf8-plantillas — UTF-8 en plantillas, salida de
//! comandos y reparación de mojibake (lote utf8-plantillas, parte 1).
//!
//! - tojson-utf8-invalido: `tojson` copiaba crudos los bytes de continuación
//!   sueltos (body con UTF-8 inválido → 400 en cada turno siguiente) y llegaba
//!   al assert de utf8Decode con una secuencia truncada al final (panic). La
//!   salida de los comandos no se saneaba y el recorte de 16 KB cortaba por
//!   byte. Ahora: `utf8safe` (errors="replace" de Python), tojson siempre
//!   UTF-8 válido y el recorte avanza a la frontera de carácter.
//! - plantillas-bytes-vs-chars: `| length`, los índices y los slices contaban
//!   bytes; con salidas multibyte la plantilla elegía otra rama que Jinja y
//!   cortaba caracteres por la mitad (y, con `| tojson`, panic).
//! - repair-mojibake-panic: repairMojibake con un texto que termina a mitad
//!   de un carácter de 3-4 bytes llegaba al assert de utf8Decode2/3.
//!
//! Los valores dorados salen de Python 3 (`bytes.decode("utf-8", "replace")`)
//! y de jinja2 3.1.6.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const utf8safe = miniswe.utf8safe;
const template = miniswe.template;
const exceptions = miniswe.exceptions;
const local = miniswe.environments.local;
const procrun = miniswe.procrun;
const app_mod = miniswe.tui.app;
const testing = std.testing;

const R = utf8safe.replacement;

fn repeat(alloc: std.mem.Allocator, piece: []const u8, n: usize) ![]u8 {
    const out = try alloc.alloc(u8, piece.len * n);
    for (0..n) |i| @memcpy(out[i * piece.len ..][0..piece.len], piece);
    return out;
}

fn expectValidJson(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    try testing.expect(std.unicode.utf8ValidateSlice(text));
    return try std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{});
}

fn renderWith(alloc: std.mem.Allocator, src: []const u8, name: []const u8, value: []const u8) ![]const u8 {
    var vars: std.json.ObjectMap = .empty;
    try vars.put(alloc, name, .{ .string = value });
    return template.render(alloc, src, .{ .object = vars });
}

fn renderObservation(alloc: std.mem.Allocator, src: []const u8, output: []const u8) ![]const u8 {
    var out: std.json.ObjectMap = .empty;
    try out.put(alloc, "output", .{ .string = output });
    try out.put(alloc, "returncode", .{ .integer = 0 });
    try out.put(alloc, "exception_info", .{ .string = "" });
    var vars: std.json.ObjectMap = .empty;
    try vars.put(alloc, "output", .{ .object = out });
    return template.render(alloc, src, .{ .object = vars });
}

fn builtinObservationTemplate(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    const spec = try std.fmt.allocPrint(alloc, "builtin:{s}", .{name});
    const cfg = try miniswe.config.getConfigFromSpec(alloc, spec, null);
    return cfg.object.get("model").?.object.get("observation_template").?.string;
}

fn cmd(alloc: std.mem.Allocator, command: []const u8) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", .{ .string = command });
    return .{ .object = o };
}

// ---------- tojson-utf8-invalido ----------

test "tojson-utf8-invalido: sanitizeDupe es el decode('utf-8', 'replace') de Python" {
    const a = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "A\x80B\xffC", "A" ++ R ++ "B" ++ R ++ "C" },
        .{ "a\xe2\x82", "a" ++ R },
        .{ "\xe2\x82A", R ++ "A" },
        .{ "\xed\xa0\x80", R ++ R ++ R }, // surrogate: tres subpartes
        .{ "\xf0\x9f\x98", R }, // emoji truncado: una subparte
        .{ "\xe0\x80", R ++ R }, // E0 exige A0-BF de segundo byte
        .{ "\xc0\xaf", R ++ R }, // overlong
        .{ "\xf4\x90\x80\x80", R ++ R ++ R ++ R }, // > U+10FFFF
        .{ "é─🎶", "é─🎶" },
        .{ "", "" },
    };
    for (cases) |case| {
        const got = try utf8safe.sanitizeDupe(a, case[0]);
        defer a.free(got);
        try testing.expectEqualStrings(case[1], got);
        try testing.expect(std.unicode.utf8ValidateSlice(got));
    }
}

test "tojson-utf8-invalido: conteo, pasos y fronteras sin salir del slice" {
    try testing.expectEqual(@as(usize, 6), utf8safe.countCodepoints("─é🎶abc"));
    try testing.expectEqual(@as(usize, 5), utf8safe.countCodepoints("A\x80B\xffC"));
    try testing.expectEqual(@as(usize, 2), utf8safe.countCodepoints("a\xe2\x82"));
    try testing.expectEqual(@as(usize, 4), utf8safe.countCodepoints("abcd"));
    try testing.expectEqual(@as(?u3, 3), utf8safe.validSeqLen("─", 0));
    try testing.expectEqual(@as(?u3, null), utf8safe.validSeqLen("\xe2\x94", 0));
    try testing.expectEqual(@as(?u3, null), utf8safe.validSeqLen("\x94", 0));
    try testing.expectEqual(@as(usize, 2), utf8safe.step("\xe2\x94", 0));
    // "a─b": el byte 2 está dentro del ─ (bytes 1..4).
    try testing.expectEqual(@as(usize, 4), utf8safe.forwardBoundary("a─b", 2));
    try testing.expectEqual(@as(usize, 1), utf8safe.backwardBoundary("a─b", 2));
    try testing.expectEqual(@as(usize, 0), utf8safe.forwardBoundary("a─b", 0));
    try testing.expectEqual(@as(usize, 5), utf8safe.forwardBoundary("a─b", 5));
    try testing.expectEqual(@as(usize, 4), utf8safe.byteOffsetOfCodepoint("a─b", 2));
    try testing.expectEqual(@as(usize, 5), utf8safe.byteOffsetOfCodepoint("a─b", 99));
}

test "tojson-utf8-invalido: tojson nunca emite UTF-8 inválido ni hace panic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        // Secuencias truncadas al final: antes, assert de utf8Decode2/3.
        .{ "a\xe2\x82", "\"a\\u00e2\\u0082\"" },
        .{ "a\xf0\x9f\x98", "\"a\\u00f0\\u009f\\u0098\"" },
        .{ "caf\xe9!", "\"caf\\u00e9!\"" },
        // Continuación suelta: antes salía cruda (body inválido).
        .{ "A\x80B\xffC", "\"A\\u0080B\\u00ffC\"" },
        .{ "\xc3", "\"\\u00c3\"" },
        // UTF-8 válido: sigue saliendo crudo (mojibake de zai).
        .{ "é─🎶", "\"é─🎶\"" },
    };
    for (cases) |case| {
        const got = try template.tojson(a, .{ .string = case[0] });
        try testing.expectEqualStrings(case[1], got);
        _ = try expectValidJson(a, got);
    }
    // Decodificado, cada byte suelto es su code point latin-1 (lo de hoy
    // para un lead inválido).
    const v = try expectValidJson(a, try template.tojson(a, .{ .string = "A\x80B\xffC" }));
    try testing.expectEqualStrings("A\u{80}B\u{ff}C", v.string);
}

test "tojson-utf8-invalido: LocalEnvironment sanea la salida como errors='replace'" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try local.LocalEnvironment.init(a, .{});
    const out = try env.execute(a, try cmd(a, "printf 'A\\200B\\377C'"), "", null, &exceptions.InterruptBuffer{});
    try testing.expectEqualStrings("A\xEF\xBF\xBDB\xEF\xBF\xBDC", helpers.str(out.object.get("output").?));
    // La entrega de COMPLETE_TASK sale de la salida ya saneada.
    var ib = exceptions.InterruptBuffer{};
    _ = try env.execute(a, try cmd(a, "printf 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\\nfin \\342\\206'"), "", null, &ib);
    const taken = ib.take() orelse return error.NoSubmission;
    try testing.expect(taken.err == error.Submitted);
    try testing.expectEqualStrings("fin " ++ R, helpers.msgText(taken.messages[0]));
}

test "tojson-utf8-invalido: los parciales de Esc y timeout también se sanean" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const aborted = try procrun.abortedDict(a, "parcial \xe2\x94");
    try testing.expectEqualStrings("parcial " ++ R, aborted.object.get("output").?.string);
    const timeout = try procrun.timeoutDict(a, "sleep 9", 1, "x\xffy");
    try testing.expectEqualStrings("x" ++ R ++ "y", timeout.object.get("output").?.string);
}

test "tojson-utf8-invalido: el recorte de 16 KB corta en frontera de carácter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 6000 × '─' = 18000 B: cortar los últimos 16000 por byte deja la cola
    // empezando a mitad de un '─' (18000 - 16000 = 2000, 2000 % 3 = 2).
    const text = try repeat(a, "─", 6000);
    const capped = try app_mod.ThriftyApp.capModelOutputForTesting(a, text, 16_000);
    try testing.expect(std.unicode.utf8ValidateSlice(capped));
    const marker = "... [output truncated: the first 2001 bytes were omitted] ...\n";
    try testing.expect(std.mem.startsWith(u8, capped, marker));
    try testing.expect(std.mem.startsWith(u8, capped[marker.len..], "─"));
    try testing.expectEqual(@as(usize, 15_999), capped.len - marker.len);
    // print('é' * 20000): 40001 B; el corte por byte (24001) caía en el
    // segundo byte de una 'é'. Ahora la cola empieza en una 'é' completa.
    const e = try std.mem.concat(a, u8, &.{ try repeat(a, "é", 20_000), "\n" });
    const capped_e = try app_mod.ThriftyApp.capModelOutputForTesting(a, e, 16_000);
    try testing.expect(std.unicode.utf8ValidateSlice(capped_e));
    const at = std.mem.indexOf(u8, capped_e, "] ...\n").? + "] ...\n".len;
    try testing.expect(std.mem.startsWith(u8, capped_e[at..], "é"));
    // Lo que cabe no se toca.
    try testing.expectEqualStrings("corto", try app_mod.ThriftyApp.capModelOutputForTesting(a, "corto", 16_000));
}

// ---------- plantillas-bytes-vs-chars ----------

test "plantillas-bytes-vs-chars: length, índices y slices cuentan code points (jinja2)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = "─é🎶abc";
    try testing.expectEqualStrings("6", try renderWith(a, "{{ s|length }}", "s", s));
    try testing.expectEqualStrings("─é", try renderWith(a, "{{ s[:2] }}", "s", s));
    try testing.expectEqualStrings("🎶abc", try renderWith(a, "{{ s[-4:] }}", "s", s));
    try testing.expectEqualStrings("é🎶a", try renderWith(a, "{{ s[1:4] }}", "s", s));
    try testing.expectEqualStrings("🎶", try renderWith(a, "{{ s[2] }}", "s", s));
    try testing.expectEqualStrings("c", try renderWith(a, "{{ s[-1] }}", "s", s));
    try testing.expectEqualStrings("\"─é\"", try renderWith(a, "{{ s[:2] | tojson }}", "s", s));
    // UTF-8 inválido: cada subparte cuenta 1, como tras decode(errors="replace").
    try testing.expectEqualStrings("5", try renderWith(a, "{{ s|length }}", "s", "A\x80B\xffC"));
    // ASCII: lo de siempre.
    try testing.expectEqualStrings("abcde", try renderWith(a, "{{ s[:5] }}", "s", "abcdefghij"));
    try testing.expectEqualStrings("fghij", try renderWith(a, "{{ s[-5:] }}", "s", "abcdefghij"));
    try testing.expectEqualStrings("10", try renderWith(a, "{{ s|length }}", "s", "abcdefghij"));
}

test "plantillas-bytes-vs-chars: observation_template de mini.yaml con salidas multibyte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tpl = try builtinObservationTemplate(a, "mini.yaml");

    // 3400 '─' = 10200 B pero 3400 caracteres: rama corta, como Python
    // (antes: rama larga y panic en tojson con el head cortado).
    const short = try repeat(a, "─", 3400);
    const r1 = try expectValidJson(a, try renderObservation(a, tpl, short));
    try testing.expect(r1.object.get("output_head") == null);
    try testing.expectEqualStrings(short, r1.object.get("output").?.string);

    // 4998 'a' + 3000 '─' = 13998 B, 7998 caracteres: rama corta sin panic.
    const mixed = try std.mem.concat(a, u8, &.{ try repeat(a, "a", 4998), try repeat(a, "─", 3000) });
    const r2 = try expectValidJson(a, try renderObservation(a, tpl, mixed));
    try testing.expectEqualStrings(mixed, r2.object.get("output").?.string);

    // 12000 '─': rama larga con 5000 caracteres completos a cada lado.
    const long = try repeat(a, "─", 12000);
    const r3 = try expectValidJson(a, try renderObservation(a, tpl, long));
    try testing.expectEqualStrings(try repeat(a, "─", 5000), r3.object.get("output_head").?.string);
    try testing.expectEqualStrings(try repeat(a, "─", 5000), r3.object.get("output_tail").?.string);
    try testing.expectEqual(@as(i64, 2000), r3.object.get("elided_chars").?.integer);
}

test "plantillas-bytes-vs-chars: default.yaml manda completa una salida de 6000 'é'" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tpl = try builtinObservationTemplate(a, "default.yaml");
    const text = try repeat(a, "é", 6000);
    const out = try renderObservation(a, tpl, text);
    try testing.expect(std.unicode.utf8ValidateSlice(out));
    try testing.expect(std.mem.indexOf(u8, out, "<warning>") == null);
    try testing.expect(std.mem.indexOf(u8, out, text) != null);
    // Una salida ASCII larga sigue yendo por la rama de siempre.
    const ascii = try renderObservation(a, tpl, try repeat(a, "a", 12_000));
    try testing.expect(std.mem.indexOf(u8, ascii, "2000 characters elided") != null);
}

// ---------- repair-mojibake-panic ----------

test "repair-mojibake-panic: texto truncado a mitad de carácter vuelve intacto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const truncated = [_][]const u8{
        "Ã© resumen \xE2\x86",
        "Ã© fin \xF0\x9F\x98",
        "Ã© fin \xF0\x9F",
        "Ã© x \xE2",
    };
    for (truncated) |text| {
        try testing.expectEqualStrings(text, try app_mod.ThriftyApp.repairMojibakeForTesting(a, text));
    }
    // La reparación válida no cambia.
    try testing.expectEqualStrings(
        "¡Hola! Ya verifiqué el entorno → ok",
        try app_mod.ThriftyApp.repairMojibakeForTesting(a, "Â¡Hola! Ya verifiquÃ© el entorno → ok"),
    );
    // Con el saneo en la fuente, el byte truncado llega como U+FFFD: corta el
    // tramo y el resto se repara.
    try testing.expectEqualStrings(
        "é resumen " ++ R,
        try app_mod.ThriftyApp.repairMojibakeForTesting(a, "Ã© resumen " ++ R),
    );
}

test "repair-mojibake-panic: una respuesta truncada con mojibake no tumba el turno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app = try app_mod.ThriftyApp.init(a, .{ .replies = &.{"Ã© resumen \xE2\x86"}, .rows = 24, .cols = 80 });
    defer app.deinit();
    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, t, "resumen") != null);
}

// ---------- formaterror-contradice-prompt ----------

const format_error = miniswe.tui.format_error;

fn renderFormatError(alloc: std.mem.Allocator, tpl: []const u8, err_text: []const u8, has_tool_calls: bool, finish_reason: ?[]const u8) ![]const u8 {
    var vars: std.json.ObjectMap = .empty;
    if (finish_reason) |fr| try vars.put(alloc, "finish_reason", .{ .string = fr });
    try vars.put(alloc, "error", .{ .string = err_text });
    try vars.put(alloc, "actions", .{ .array = std.json.Array.init(alloc) });
    try vars.put(alloc, "has_tool_calls", .{ .bool = has_tool_calls });
    return template.render(alloc, tpl, .{ .object = vars });
}

fn batchGuidanceIn(text: []const u8) ?[]const u8 {
    for ([_][]const u8{ "COMPLETE_TASK", "bash tool", "Every response" }) |bad| {
        if (std.mem.indexOf(u8, text, bad) != null) return bad;
    }
    return null;
}

fn expectNoBatchGuidance(text: []const u8) !void {
    if (batchGuidanceIn(text)) |bad| {
        std.debug.print("\n--- «{s}» en:\n{s}\n", .{ bad, text });
        return error.BatchGuidanceLeaked;
    }
}

test "formaterror-contradice-prompt: las tres ramas del template de la TUI, sin bash ni COMPLETE_TASK" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tpl = format_error.default_template;

    // Respuesta vacía: el texto fijo del parser («Every response MUST…») no
    // entra; dice lo mismo que el system prompt.
    const empty = try renderFormatError(a, tpl, "No tool calls found in the response. Every response MUST include at least one tool call.", false, null);
    try testing.expectEqualStrings(
        "Your previous reply was empty. Either call a tool to continue, or answer the user in plain text; a reply without tool calls ends your turn.",
        empty,
    );
    try testing.expect(std.mem.indexOf(u8, miniswe.tui.system_prompt.default_template, "A reply without tool calls ends your turn") != null);
    try expectNoBatchGuidance(empty);

    // Tool call malformada: el error real y cómo arreglarlo.
    const calls = try renderFormatError(a, tpl, "Unknown tool 'foo'.", true, "tool_calls");
    try testing.expect(std.mem.startsWith(u8, calls, "Your tool call could not be run:\n\n<error>\nUnknown tool 'foo'.\n</error>\n\nFix the call"));
    try expectNoBatchGuidance(calls);

    // Cortada por el límite de tokens.
    const cut = try renderFormatError(a, tpl, "x", false, "length");
    try testing.expect(std.mem.startsWith(u8, cut, "Your previous reply was cut off by the output token limit (finish_reason=length)."));
    try expectNoBatchGuidance(cut);
    const cut_calls = try renderFormatError(a, tpl, "x", false, "tool_calls");
    try testing.expect(std.mem.indexOf(u8, cut_calls, "(finish_reason=tool_calls)") != null);

    // Sin '\n' sobrante en ninguna rama.
    for ([_][]const u8{ empty, calls, cut }) |text| try testing.expect(!std.mem.endsWith(u8, text, "\n"));

    // Lo que se arregla: el template batch de mini.yaml decía todo eso.
    const cfg = try miniswe.config.getConfigFromSpec(a, "builtin:mini.yaml", null);
    const batch = cfg.object.get("model").?.object.get("format_error_template").?.string;
    const old = try renderFormatError(a, batch, "No tool calls found in the response.", false, null);
    try testing.expect(batchGuidanceIn(old) != null);
}

test "formaterror-contradice-prompt: el veto de Grepy pide Grepy y no una tool call de bash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = try helpers.parseJson(a,
        \\[{"id": "c1", "type": "function", "function": {"name": "bash", "arguments": "{\"command\": \"grep -rn x .\"}"}}]
    );
    const toolcall = miniswe.models.actions_toolcall;
    const res = try toolcall.parseToolcallActionsWith(a, calls.array.items, format_error.default_template, null, .{ .forbid_bash_search = true });
    try testing.expect(res == .format_error);
    const content = helpers.msgText(res.format_error);
    try testing.expect(std.mem.indexOf(u8, content, "Grepy") != null);
    try testing.expect(std.mem.indexOf(u8, content, "Fix the call") != null);
    try testing.expect(std.mem.indexOf(u8, content, "bash tool call") == null);
    try expectNoBatchGuidance(content);
}

test "formaterror-contradice-prompt: tui_format_error_template del YAML y apply solo en los modelos con tools" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const AgentConfig = miniswe.agents.default.AgentConfig;

    const own = try AgentConfig.fromValue(a, try helpers.parseJson(a, "{\"tui_format_error_template\": \"FE-PROPIO {{ error }}\"}"));
    try testing.expectEqualStrings("FE-PROPIO {{ error }}", own.tui_format_error_template.?);
    try testing.expectEqualStrings("FE-PROPIO {{ error }}", format_error.resolve(own.tui_format_error_template));
    const none = try AgentConfig.fromValue(a, try helpers.parseJson(a, "{}"));
    try testing.expect(none.tui_format_error_template == null);
    try testing.expectEqualStrings(format_error.default_template, format_error.resolve(none.tui_format_error_template));
    // dump() sigue con sus 7 claves (contrato del batch).
    try testing.expectEqual(@as(usize, 7), (try own.dump(a)).object.count());

    var env = try helpers.makeEnv(a, &.{.{ "OPENAI_API_KEY", "fake-key" }});
    const cfg = try helpers.parseJson(a, "{\"cost_tracking\": \"ignore_errors\", \"format_error_template\": \"BATCH {{ error }}\"}");
    const chat = try miniswe.models.getModel(a, "openai/fake", &cfg, &env, .{});
    try testing.expectEqualStrings("BATCH {{ error }}", chat.litellm.opts.format_error_template);
    format_error.apply(chat, format_error.default_template);
    try testing.expectEqualStrings(format_error.default_template, chat.litellm.opts.format_error_template);

    // Textbased: otro protocolo (bloques ```), su template no se toca.
    const tb_cfg = try helpers.parseJson(a, "{\"model_class\": \"litellm_textbased\", \"cost_tracking\": \"ignore_errors\", \"format_error_template\": \"BATCH {{ error }}\"}");
    const textbased = try miniswe.models.getModel(a, "openai/fake", &tb_cfg, &env, .{});
    format_error.apply(textbased, format_error.default_template);
    try testing.expectEqualStrings("BATCH {{ error }}", textbased.litellm_textbased.inner.opts.format_error_template);
    // Deterministas: sin format error template; apply no hace nada.
    const det = try miniswe.models.test_models.DeterministicModel.init(a, .{});
    format_error.apply(.{ .deterministic = det }, format_error.default_template);
}

// ---------- textos-espanol-al-modelo ----------

test "textos-espanol-al-modelo: los marcadores que van al modelo están en inglés" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const summary = miniswe.tui.compaction.summary;

    // Opción B del dueño: sólo los marcadores sin contrato. El del recorte
    // de salida (antes «[salida recortada: N B]») y los dos de la
    // transcripción de compactación; la directiva y el digest siguen en
    // español hasta el rediseño de handles-no-pedidos.
    try testing.expectEqualStrings("[output omitted to fit the compaction budget]", summary.truncated_marker);
    try testing.expectEqualStrings("[…earlier part omitted…]\n", summary.earlier_omitted_marker);
    for ([_][]const u8{ summary.truncated_marker, summary.earlier_omitted_marker }) |marker| {
        for ([_][]const u8{ "salida", "omitida", "recortada", "tramo" }) |es| {
            try testing.expect(std.mem.indexOf(u8, marker, es) == null);
        }
    }

    // El marcador del recorte de 16 KB, dentro de capModelOutput.
    const capped = try app_mod.ThriftyApp.capModelOutputForTesting(a, try repeat(a, "x", 20_000), 16_000);
    try testing.expect(std.mem.startsWith(u8, capped, "... [output truncated: the first 4000 bytes were omitted] ...\n"));
    try testing.expect(std.mem.indexOf(u8, capped, "salida recortada") == null);
}

test "textos-espanol-al-modelo: la transcripción de compactación recortada lleva el marcador en inglés" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const summary = miniswe.tui.compaction.summary;

    var items: std.ArrayList(std.json.Value) = .empty;
    var user: std.json.ObjectMap = .empty;
    try user.put(a, "role", .{ .string = "user" });
    const long = try repeat(a, "tarea ", 50); // 300 B: > max_chars del presupuesto
    try user.put(a, "content", .{ .string = long });
    try items.append(a, .{ .object = user });

    // Presupuesto mínimo: ni la transcripción completa ni la recortada
    // caben, así que se queda la cola con el encabezado «earlier part».
    const text = try summary.buildBoundedTranscript(a, items.items, .{ .max_input_tokens = 10 });
    try testing.expect(std.mem.indexOf(u8, text, summary.earlier_omitted_marker) != null);
    try testing.expect(std.mem.indexOf(u8, text, "tramo anterior") == null);
}

test "no-utf8-como-arreglo: request y sesiones reviven texto sin bytes crudos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var invalid = try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"abc\\u0000def\"}");
    try invalid.object.put(a, "content", .{ .string = "abc\xffdef\xc3" });
    try miniswe.utf8safe.sanitizeValue(a, &invalid);
    try testing.expect(std.unicode.utf8ValidateSlice(invalid.object.get("content").?.string));
    try testing.expectEqualStrings("abc\u{FFFD}def\u{FFFD}", invalid.object.get("content").?.string);

    var bytes: std.json.Array = .init(a);
    for ("abc\xff") |byte| try bytes.append(.{ .integer = byte });
    var legacy: std.json.ObjectMap = .empty;
    try legacy.put(a, "role", .{ .string = "user" });
    try legacy.put(a, "content", .{ .array = bytes });
    var message: std.json.Value = .{ .object = legacy };
    miniswe.utf8safe.reviveByteArrays(a, &message);
    try testing.expectEqualStrings("abc\u{FFFD}", message.object.get("content").?.string);
}
