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
