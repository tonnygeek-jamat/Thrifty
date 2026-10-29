//! CONTRATO unit:template — motor de plantillas Jinja2 (StrictUndefined) con el
//! subconjunto EXACTO que usan default.yaml, mini.yaml y los templates internos
//! ({{ expr }}, rutas con puntos, filtros length/tojson, if/elif/else/endif,
//! set, comparaciones, and/or/not, in, is defined, slicing, + -, {%- -%}).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const template = miniswe.template;

fn render(alloc: std.mem.Allocator, src: []const u8, vars_src: []const u8) ![]const u8 {
    const vars = if (vars_src.len == 0) std.json.Value{ .object = .empty } else try helpers.parseJson(alloc, vars_src);
    return template.render(alloc, src, vars);
}

test "sustitución de variable simple y ruta con puntos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("hola", try render(a, "{{task}}", "{\"task\":\"hola\"}"));
    try std.testing.expectEqualStrings(
        "rc=0 out=hi",
        try render(a, "rc={{output.returncode}} out={{output.output}}", "{\"output\":{\"returncode\":0,\"output\":\"hi\"}}"),
    );
}

test "números: enteros sin decimal, flotantes con al menos un decimal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("42", try render(a, "{{x}}", "{\"x\":42}"));
    try std.testing.expectEqualStrings("2.0", try render(a, "{{x}}", "{\"x\":2.0}"));
    try std.testing.expectEqualStrings("2.5", try render(a, "{{x}}", "{\"x\":2.5}"));
    try std.testing.expectEqualStrings("0.1", try render(a, "{{x}}", "{\"x\":0.1}"));
    try std.testing.expectEqualStrings("Calls: 2, Cost: 2.0", try render(a, "Calls: {{n}}, Cost: {{c}}", "{\"n\":2,\"c\":2.0}"));
}

test "StrictUndefined: variable inexistente lanza UndefinedVariable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.UndefinedVariable, render(a, "{{inexistente}}", "{}"));
    try std.testing.expectError(error.UndefinedVariable, render(a, "{{a.b}}", "{\"a\":{\"x\":1}}"));
}

test "if / elif / else / endif con == y !=" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("mac", try render(a, "{% if system == \"Darwin\" %}mac{% else %}otro{% endif %}", "{\"system\":\"Darwin\"}"));
    try std.testing.expectEqualStrings("otro", try render(a, "{% if system == \"Darwin\" %}mac{% else %}otro{% endif %}", "{\"system\":\"Linux\"}"));
    try std.testing.expectEqualStrings("a", try render(a, "{% if x == 1 %}a{% elif x == 2 %}b{% else %}c{% endif %}", "{\"x\":1}"));
    try std.testing.expectEqualStrings("b", try render(a, "{% if x == 1 %}a{% elif x == 2 %}b{% else %}c{% endif %}", "{\"x\":2}"));
    try std.testing.expectEqualStrings("c", try render(a, "{% if x == 1 %}a{% elif x == 2 %}b{% else %}c{% endif %}", "{\"x\":3}"));
    try std.testing.expectEqualStrings("ne", try render(a, "{% if x != 1 %}ne{% endif %}", "{\"x\":2}"));
}

test "'is defined' permite ramas para variables opcionales" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("length", try render(a, "{% if finish_reason is defined %}{{finish_reason}}{% endif %}", "{\"finish_reason\":\"length\"}"));
    try std.testing.expectEqualStrings("", try render(a, "{% if finish_reason is defined %}{{finish_reason}}{% endif %}", "{}"));
}

test "'in' sobre listas y substrings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("yes", try render(a, "{% if finish_reason in [\"length\", \"tool_calls\"] %}yes{% else %}no{% endif %}", "{\"finish_reason\":\"length\"}"));
    try std.testing.expectEqualStrings("no", try render(a, "{% if finish_reason in [\"length\", \"tool_calls\"] %}yes{% else %}no{% endif %}", "{\"finish_reason\":\"stop\"}"));
    try std.testing.expectEqualStrings("si", try render(a, "{% if \"err\" in m %}si{% endif %}", "{\"m\":\"error\"}"));
}

test "and / or / not y comparaciones < <= > >=" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("ok", try render(a, "{% if n > 1 and n < 5 %}ok{% endif %}", "{\"n\":3}"));
    try std.testing.expectEqualStrings("ok", try render(a, "{% if n >= 3 or false %}ok{% endif %}", "{\"n\":3}"));
    try std.testing.expectEqualStrings("ok", try render(a, "{% if not falsy %}ok{% endif %}", "{\"falsy\":false}"));
    try std.testing.expectEqualStrings("ok", try render(a, "{% if s | length <= 5 %}ok{% endif %}", "{\"s\":\"hola\"}"));
}

test "filtros length (string y lista)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("4", try render(a, "{{ s | length }}", "{\"s\":\"hola\"}"));
    try std.testing.expectEqualStrings("2", try render(a, "{{ actions | length }}", "{\"actions\":[1,2]}"));
    try std.testing.expectEqualStrings(
        "found 3 actions",
        try render(a, "found {{actions|length}} actions", "{\"actions\":[1,2,3]}"),
    );
}

test "filtro tojson: codificación JSON estilo Python json.dumps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\"hello\\n\"", try render(a, "{{ x | tojson }}", "{\"x\":\"hello\\n\"}"));
    try std.testing.expectEqualStrings("\"con \\\"comillas\\\"\"", try render(a, "{{ x | tojson }}", "{\"x\":\"con \\\"comillas\\\"\"}"));
    try std.testing.expectEqualStrings("1", try render(a, "{{ x | tojson }}", "{\"x\":1}"));
    // dicts: separadores por defecto de json.dumps (", " y ": ")
    try std.testing.expectEqualStrings("{\"a\": 1, \"b\": \"x\"}", try render(a, "{{ x | tojson }}", "{\"x\":{\"a\":1,\"b\":\"x\"}}"));
}

test "set con aritmética y uso posterior" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("2", try render(a, "{% set x = 5 - 3 %}{{x}}", "{}"));
    try std.testing.expectEqualStrings(
        "5 characters elided",
        try render(a, "{%- set elided = n | length - 5 -%}{{ elided }} characters elided", "{\"n\":\"abcdefghij\"}"),
    );
    try std.testing.expectEqualStrings("3", try render(a, "{{ 1 + 2 }}", "{}"));
}

test "slicing de strings [:n] y [-n:]" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("abcde", try render(a, "{{ s[:5] }}", "{\"s\":\"abcdefghij\"}"));
    try std.testing.expectEqualStrings("fghij", try render(a, "{{ s[-5:] }}", "{\"s\":\"abcdefghij\"}"));
}

test "control de espacios {%- -%} y {{- -}}" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // sin control: saltos de línea alrededor se conservan
    try std.testing.expectEqualStrings("\nx\n", try render(a, "\n{% if true %}x{% endif %}\n", "{}"));
    // con control: se recortan
    try std.testing.expectEqualStrings("x", try render(a, "{%- if true -%}x{%- endif -%}", "{}"));
    try std.testing.expectEqualStrings("ab", try render(a, "a{{- \"b\" -}}", "{}"));
}

test "template default de observación (el de LitellmModelConfig/DeterministicModel)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tpl = "{% if output.exception_info %}<exception>{{output.exception_info}}</exception>\n{% endif %}<returncode>{{output.returncode}}</returncode>\n<output>\n{{output.output}}</output>";
    // sin excepción: el bloque if desaparece ("" es falsy)
    try std.testing.expectEqualStrings(
        "<returncode>0</returncode>\n<output>\nx\n</output>",
        try render(a, tpl, "{\"output\":{\"output\":\"x\\n\",\"returncode\":0,\"exception_info\":\"\"}}"),
    );
    // con excepción: aparece <exception>...</exception>\n antes del returncode
    try std.testing.expectEqualStrings(
        "<exception>boom</exception>\n<returncode>0</returncode>\n<output>\nx\n</output>",
        try render(a, tpl, "{\"output\":{\"output\":\"x\\n\",\"returncode\":0,\"exception_info\":\"boom\"}}"),
    );
}

test "template de error por defecto {{ error }}" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "No tool calls found.",
        try render(a, "{{ error }}", "{\"error\":\"No tool calls found.\"}"),
    );
}

test "template JSON de mini.yaml con tojson y length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tpl = "{%- if output.output | length < 10000 -%}\n{\n  \"returncode\": {{ output.returncode }},\n  \"output\": {{ output.output | tojson }}\n}{%- endif -%}";
    const out = try render(a, tpl, "{\"output\":{\"output\":\"hello\\n\",\"returncode\":0}}");
    try std.testing.expect(std.mem.indexOf(u8, out, "\"returncode\": 0,") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"output\": \"hello\\n\"") != null);
    // rama else (mini.yaml): salida larga elidida
    const tpl2 = "{%- if output.output | length < 10 -%}corto{%- else -%}largo{%- endif -%}";
    try std.testing.expectEqualStrings("largo", try render(a, tpl2, "{\"output\":{\"output\":\"0123456789\"}}"));
    try std.testing.expectEqualStrings("corto", try render(a, tpl2, "{\"output\":{\"output\":\"01\"}}"));
}

test "sintaxis inválida lanza TemplateSyntaxError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.TemplateSyntaxError, render(a, "{% if x %}sin endif", "{\"x\":1}"));
    try std.testing.expectError(error.TemplateSyntaxError, render(a, "{{ x ", "{\"x\":1}"));
}

test "paréntesis y 'not <var>': la condición EXACTA de mini.yaml (issue #894)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tpl = "{% if finish_reason is defined and (finish_reason == \"length\" or (finish_reason == \"tool_calls\" and not has_tool_calls)) %}cut off{% else %}real error{% endif %}";
    // truncamiento real
    try std.testing.expectEqualStrings("cut off", try render(a, tpl, "{\"finish_reason\":\"length\"}"));
    // tool_calls SIN calls => truncado
    try std.testing.expectEqualStrings(
        "cut off",
        try render(a, tpl, "{\"finish_reason\":\"tool_calls\",\"has_tool_calls\":false}"),
    );
    // tool_calls CON calls => error real del modelo
    try std.testing.expectEqualStrings(
        "real error",
        try render(a, tpl, "{\"finish_reason\":\"tool_calls\",\"has_tool_calls\":true}"),
    );
    // otro finish_reason o indefinido => error real
    try std.testing.expectEqualStrings("real error", try render(a, tpl, "{\"finish_reason\":\"stop\"}"));
    try std.testing.expectEqualStrings("real error", try render(a, tpl, "{}"));
}

test "format_error_template completo de mini.yaml: rama truncado vs rama error real" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tpl =
        \\{% if finish_reason is defined and (finish_reason == "length" or (finish_reason == "tool_calls" and not has_tool_calls)) -%}
        \\Your previous response reached the output token limit (finish_reason={{ finish_reason }}) before you produced a tool call, so it was cut off. Respond more concisely and finish with exactly one bash tool call. If you need to think more, do so briefly.
        \\{%- else -%}
        \\Tool call error:
        \\
        \\<error>
        \\{{error}}
        \\</error>
        \\
        \\Here is general guidance on how to submit correct toolcalls:
        \\
        \\Every response needs to use the 'bash' tool at least once to execute commands.
        \\
        \\Call the bash tool with your command as the argument:
        \\- Tool: bash
        \\- Arguments: {"command": "your_command_here"}
        \\
        \\If you want to end the task, please issue the following command: `echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT`
        \\without any other command.
        \\{%- endif %}
    ;
    // rama truncado
    const truncated = try render(a, tpl, "{\"finish_reason\":\"length\"}");
    try std.testing.expect(std.mem.startsWith(
        u8,
        truncated,
        "Your previous response reached the output token limit (finish_reason=length) before you produced a tool call",
    ));
    // rama error real: <error> con el mensaje y la guía completa
    const real = try render(a, tpl, "{\"error\":\"Unknown tool 'search'.\"}");
    try std.testing.expect(std.mem.startsWith(u8, real, "Tool call error:"));
    try std.testing.expect(std.mem.indexOf(u8, real, "<error>\nUnknown tool 'search'.\n</error>") != null);
    try std.testing.expect(std.mem.indexOf(u8, real, "Every response needs to use the 'bash' tool at least once") != null);
    try std.testing.expect(std.mem.indexOf(u8, real, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT") != null);
}

test "slice + filtro encadenados: {{ s[:5] | tojson }} produce JSON citado" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\"abcde\"", try render(a, "{{ s[:5] | tojson }}", "{\"s\":\"abcdefghij\"}"));
    try std.testing.expectEqualStrings("\"fghij\"", try render(a, "{{ s[-5:] | tojson }}", "{\"s\":\"abcdefghij\"}"));
}

// ---------------------------------------------------------------------------
// Invariante de cache: el system prompt no depende de nada volátil
//
// El proveedor cachea por PREFIJO. Si el system prompt cambia entre turnos, el
// cache se cae desde el token 0 y cada request paga la conversación entera a
// precio de entrada nueva. La regla del harness de DeepSeek es "lo que cambia
// seguido se ANEXA como mensaje user al final" (time-context, avisos de
// skills); este contrato fija la otra mitad: nada volátil en la cabeza.
//
// Se renderiza la plantilla REAL que reparte la TUI (builtin mini.yaml) con dos
// juegos de variables que difieren en todo lo que se le podría colar -- reloj,
// fecha, hora, cwd, rama, sesión, host, usuario, modelo, costo, contador de
// llamadas -- y se exige el mismo texto byte a byte.
//
// Ver PORT_CACHE_HIT_DSH.md.
// ---------------------------------------------------------------------------

fn systemPromptVars(a: std.mem.Allocator, vary: bool) !std.json.Value {
    var v: std.json.ObjectMap = .empty;
    // Las que el binario pasa de verdad (mini_tui.zig).
    try v.put(a, "task", .{ .string = if (vary) "otra tarea" else "" });
    try v.put(a, "n_model_calls", .{ .integer = if (vary) 42 else 0 });
    try v.put(a, "model_cost", .{ .float = if (vary) 1.23 else 0 });
    try v.put(a, "elapsed_seconds", .{ .integer = if (vary) 999 else 0 });
    try v.put(a, "model_name", .{ .string = if (vary) "openai/gpt-5" else "zai/glm-5.3-flash" });
    // Sinks volátiles plausibles: si alguien los usa arriba, esto truena.
    try v.put(a, "now", .{ .string = if (vary) "1980-01-01T00:00:00Z" else "2026-10-27T00:48:00Z" });
    try v.put(a, "timestamp", .{ .string = if (vary) "1980-01-01T00:00:00Z" else "2026-10-27T00:48:00Z" });
    try v.put(a, "date", .{ .string = if (vary) "1980-01-01" else "2026-10-27" });
    try v.put(a, "time", .{ .string = if (vary) "00:00" else "00:48" });
    try v.put(a, "cwd", .{ .string = if (vary) "/home/otro/proyecto" else "/Users/tonnydev/Documents/TonnyDev/Thrifty" });
    try v.put(a, "git_branch", .{ .string = if (vary) "dev" else "main" });
    try v.put(a, "session_id", .{ .string = if (vary) "sesion-b" else "sesion-a" });
    try v.put(a, "hostname", .{ .string = if (vary) "otra-maquina" else "mbp-de-tonny" });
    try v.put(a, "user", .{ .string = if (vary) "otro" else "tonnydev" });
    return .{ .object = v };
}

fn systemTemplateOf(cfg: std.json.Value) ![]const u8 {
    if (cfg != .object) return error.ConfigSinAgent;
    const agent = cfg.object.get("agent") orelse return error.ConfigSinAgent;
    if (agent != .object) return error.ConfigSinAgent;
    const tpl = agent.object.get("system_template") orelse return error.ConfigSinAgent;
    if (tpl != .string) return error.ConfigSinAgent;
    return tpl.string;
}

test "el system prompt del arnés no se mueve con el reloj, el cwd ni el modelo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIG_DIR", "/nonexistent-dir-xyz" }});
    const cfg = try miniswe.config.getConfigFromSpec(a, "builtin:mini.yaml", &env);
    const tpl = try systemTemplateOf(cfg);

    const one = try template.render(a, tpl, try systemPromptVars(a, false));
    const two = try template.render(a, tpl, try systemPromptVars(a, true));
    if (!std.mem.eql(u8, one, two)) {
        std.debug.print("\nsystem prompt A: {s}\nsystem prompt B: {s}\n", .{ one, two });
    }
    try std.testing.expectEqualStrings(one, two);

    // Ningún placeholder sin resolver: si la plantilla pide una variable que
    // el arnés no pasa, sale {{...}} literal, el modelo lee llaves y el
    // prefijo cambia en cuanto alguien llene esa variable.
    try std.testing.expect(std.mem.indexOf(u8, one, "{{") == null);
}

test "tojson con UTF-8 truncado o invalido no aborta con assert ni emite bytes crudos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Secuencia truncada al final (primeros 2 bytes de '€' U+20AC: \xe2\x82)
    const truncated = "abc\xe2\x82";
    const res_truncated = try template.tojson(a, .{ .string = truncated });
    // Verifica que sea JSON valido y no termine en panic
    try std.testing.expect(res_truncated[0] == '"');
    try std.testing.expect(res_truncated[res_truncated.len - 1] == '"');
    try std.testing.expect(std.mem.indexOf(u8, res_truncated, "\\u00e2\\u0082") != null);

    // 2. Byte invalido / Latin-1 \xff
    const latin = "hola\xffmundo";
    const res_latin = try template.tojson(a, .{ .string = latin });
    try std.testing.expect(std.mem.indexOf(u8, res_latin, "\\u00ff") != null);
}

test "plantillas: length y slices operan sobre puntos de codigo Unicode (Jinja2 parity)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // '─' es U+2500 (3 bytes en UTF-8: \xe2\x94\x80)
    // 10 caracteres '─' son 30 bytes, pero length debe ser 10
    const str10 = "──────────";
    try std.testing.expectEqual(@as(usize, 30), str10.len);

    const out_len = try render(a, "{{ s | length }}", "{\"s\":\"──────────\"}");
    try std.testing.expectEqualStrings("10", out_len);

    // Slices operan sobre puntos de codigo
    const out_slice_lo = try render(a, "{{ s[:3] }}", "{\"s\":\"──────────\"}");
    try std.testing.expectEqualStrings("───", out_slice_lo);

    const out_slice_hi = try render(a, "{{ s[-3:] }}", "{\"s\":\"──────────\"}");
    try std.testing.expectEqualStrings("───", out_slice_hi);

    // Indexacion opera sobre punto de codigo
    const out_idx = try render(a, "{{ s[1] }}", "{\"s\":\"abcde\"}");
    try std.testing.expectEqualStrings("b", out_idx);
}

test "el guardián muerde: una plantilla volátil SÍ cambia con esos dos juegos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tpl = "cwd={{cwd}} now={{now}} modelo={{model_name}}";
    const one = try template.render(a, tpl, try systemPromptVars(a, false));
    const two = try template.render(a, tpl, try systemPromptVars(a, true));
    try std.testing.expect(!std.mem.eql(u8, one, two));
}

test "plantillas: soporte de comentarios {# ... #} y filtros trim, default, lower, upper" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Comentarios
    const out_comm = try render(a, "hello {# este es un comentario #}world", "{}");
    try std.testing.expectEqualStrings("hello world", out_comm);

    // Filtro trim
    const out_trim = try render(a, "{{ s | trim }}", "{\"s\":\"  espacios  \"}");
    try std.testing.expectEqualStrings("espacios", out_trim);

    // Filtro lower / upper
    const out_low = try render(a, "{{ s | lower }}", "{\"s\":\"ABC\"}");
    try std.testing.expectEqualStrings("abc", out_low);
    const out_up = try render(a, "{{ s | upper }}", "{\"s\":\"abc\"}");
    try std.testing.expectEqualStrings("ABC", out_up);
}
