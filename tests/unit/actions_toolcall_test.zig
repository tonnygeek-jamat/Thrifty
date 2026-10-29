//! CONTRATO unit:actions-toolcall — clon exacto de minisweagent/models/utils/actions_toolcall.py
//! (BASH_TOOL, parse_toolcall_actions, format_toolcall_observation_messages).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const actions_toolcall = miniswe.models.actions_toolcall;

fn tc(alloc: std.mem.Allocator, id: []const u8, name: []const u8, args: []const u8) !std.json.Value {
    var fnv: std.json.ObjectMap = .empty;
    try fnv.put(alloc, "name", .{ .string = name });
    try fnv.put(alloc, "arguments", .{ .string = args });
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "id", .{ .string = id });
    try o.put(alloc, "type", .{ .string = "function" });
    try o.put(alloc, "function", .{ .object = fnv });
    return .{ .object = o };
}

test "bashTool: definición JSON exacta de la herramienta bash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tool = try actions_toolcall.bashTool(a);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"type":"function","function":{
        \\  "name":"bash",
        \\  "description":"Execute a bash command",
        \\  "parameters":{
        \\    "type":"object",
        \\    "properties":{"command":{"type":"string","description":"The bash command to execute"}},
        \\    "required":["command"]
        \\  }
        \\}}
    ), tool);
}

// ---------- parse_toolcall_actions ----------

test "parse: sin tool calls -> FormatError con mensaje exacto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try actions_toolcall.parseToolcallActions(a, &[_]std.json.Value{}, "{{ error }}", null);
    try std.testing.expect(out == .format_error);
    const fe = out.format_error;
    try std.testing.expectEqualStrings("user", helpers.str(fe.object.get("role").?));
    try std.testing.expectEqualStrings(
        "No tool calls found in the response. Every response MUST include at least one tool call.",
        helpers.str(fe.object.get("content").?),
    );
    try std.testing.expectEqualStrings(
        "FormatError",
        helpers.str(fe.object.get("extra").?.object.get("interrupt_type").?),
    );
}

test "parse: tool call válido -> acción con command y tool_call_id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{try tc(a, "call_1", "bash", "{\"command\":\"ls -la\"}")};
    const out = try actions_toolcall.parseToolcallActions(a, &calls, "{{ error }}", null);
    try std.testing.expect(out == .actions);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"command\":\"ls -la\",\"tool_call_id\":\"call_1\"}"),
        out.actions[0],
    );
}

test "parse: herramienta desconocida -> 'Unknown tool'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{try tc(a, "c1", "search", "{\"command\":\"x\"}")};
    const out = try actions_toolcall.parseToolcallActions(a, &calls, "{{ error }}", null);
    try std.testing.expect(out == .format_error);
    try std.testing.expectEqualStrings("Unknown tool 'search'.", helpers.str(out.format_error.object.get("content").?));
}

test "parse: JSON de arguments inválido -> 'Error parsing tool call arguments'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{try tc(a, "c1", "bash", "esto no es json")};
    const out = try actions_toolcall.parseToolcallActions(a, &calls, "{{ error }}", null);
    try std.testing.expect(out == .format_error);
    const content = helpers.str(out.format_error.object.get("content").?);
    try std.testing.expect(std.mem.startsWith(u8, content, "Error parsing tool call arguments: "));
    try std.testing.expect(std.mem.endsWith(u8, content, "."));
    // args inválidos => además falta 'command'
    try std.testing.expect(std.mem.indexOf(u8, content, "Missing 'command' argument in bash tool call.") != null);
}

test "parse: JSON inválido + herramienta desconocida -> ambos mensajes concatenados" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{try tc(a, "c1", "search", "no-json")};
    const out = try actions_toolcall.parseToolcallActions(a, &calls, "{{ error }}", null);
    const content = helpers.str(out.format_error.object.get("content").?);
    try std.testing.expect(std.mem.startsWith(u8, content, "Error parsing tool call arguments: "));
    try std.testing.expect(std.mem.indexOf(u8, content, "Unknown tool 'search'.") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "Missing 'command' argument in bash tool call.") != null);
}

test "parse: sin 'command' en args dict o args no dict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls1 = [_]std.json.Value{try tc(a, "c1", "bash", "{\"foo\":1}")};
    const out1 = try actions_toolcall.parseToolcallActions(a, &calls1, "{{ error }}", null);
    try std.testing.expectEqualStrings(
        "Missing 'command' argument in bash tool call.",
        helpers.str(out1.format_error.object.get("content").?),
    );
    const calls2 = [_]std.json.Value{try tc(a, "c1", "bash", "[1,2]")};
    const out2 = try actions_toolcall.parseToolcallActions(a, &calls2, "{{ error }}", null);
    try std.testing.expectEqualStrings(
        "Missing 'command' argument in bash tool call.",
        helpers.str(out2.format_error.object.get("content").?),
    );
}

test "parse: múltiples tool calls -> acciones en orden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{
        try tc(a, "c1", "bash", "{\"command\":\"echo uno\"}"),
        try tc(a, "c2", "bash", "{\"command\":\"echo dos\"}"),
    };
    const out = try actions_toolcall.parseToolcallActions(a, &calls, "{{ error }}", null);
    try std.testing.expectEqual(@as(usize, 2), out.actions.len);
    try std.testing.expectEqualStrings("echo uno", helpers.str(out.actions[0].object.get("command").?));
    try std.testing.expectEqualStrings("c1", helpers.str(out.actions[0].object.get("tool_call_id").?));
    try std.testing.expectEqualStrings("echo dos", helpers.str(out.actions[1].object.get("command").?));
}

test "parse: template_kwargs (finish_reason) disponible en el template de error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kwargs = try helpers.parseJson(a, "{\"finish_reason\":\"length\"}");
    const out = try actions_toolcall.parseToolcallActions(
        a,
        &[_]std.json.Value{},
        "{% if finish_reason is defined %}{{finish_reason}}{% endif %}|{{error}}",
        kwargs,
    );
    try std.testing.expectEqualStrings(
        "length|No tool calls found in the response. Every response MUST include at least one tool call.",
        helpers.str(out.format_error.object.get("content").?),
    );
}

// ---------- format_toolcall_observation_messages ----------

const DEFAULT_TPL = "<returncode>{{output.returncode}}</returncode>\n<output>\n{{output.output}}</output>";

test "format observations: mensaje tool con tool_call_id y extra completo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actions = [_]std.json.Value{try helpers.parseJson(a,
        \\{"command":"echo hi","tool_call_id":"call_abc"}
    )};
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"hi\n","returncode":0,"exception_info":""}
    )};
    const msgs = try actions_toolcall.formatToolcallObservationMessages(a, &actions, &outputs, DEFAULT_TPL, null, "");
    try std.testing.expectEqual(@as(usize, 1), msgs.len);
    const m = msgs[0];
    try std.testing.expectEqualStrings("tool", helpers.str(m.object.get("role").?));
    try std.testing.expectEqualStrings("call_abc", helpers.str(m.object.get("tool_call_id").?));
    try std.testing.expectEqualStrings("<returncode>0</returncode>\n<output>\nhi\n</output>", helpers.str(m.object.get("content").?));
    const extra = m.object.get("extra").?;
    try std.testing.expectEqualStrings("hi\n", helpers.str(extra.object.get("raw_output").?));
    try std.testing.expectEqual(@as(i64, 0), helpers.i64v(extra.object.get("returncode").?));
    try std.testing.expect(extra.object.get("timestamp").? == .float);
    try std.testing.expectEqualStrings("", helpers.str(extra.object.get("exception_info").?));
}

test "format observations: acción sin tool_call_id -> rol user (comando humano)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actions = [_]std.json.Value{try helpers.parseJson(a, "{\"command\":\"echo hola\"}")};
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"hola\n","returncode":0,"exception_info":""}
    )};
    const msgs = try actions_toolcall.formatToolcallObservationMessages(a, &actions, &outputs, DEFAULT_TPL, null, "");
    try std.testing.expectEqualStrings("user", helpers.str(msgs[0].object.get("role").?));
    try std.testing.expect(msgs[0].object.get("tool_call_id") == null);
}

test "format observations: padding 'action was not executed' cuando faltan outputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actions = [_]std.json.Value{
        try helpers.parseJson(a, "{\"command\":\"a1\",\"tool_call_id\":\"c1\"}"),
        try helpers.parseJson(a, "{\"command\":\"a2\",\"tool_call_id\":\"c2\"}"),
    };
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"ok","returncode":0,"exception_info":""}
    )};
    const msgs = try actions_toolcall.formatToolcallObservationMessages(a, &actions, &outputs, DEFAULT_TPL, null, "");
    try std.testing.expectEqual(@as(usize, 2), msgs.len);
    const m2 = msgs[1];
    const extra = m2.object.get("extra").?;
    try std.testing.expectEqual(@as(i64, -1), helpers.i64v(extra.object.get("returncode").?));
    try std.testing.expectEqualStrings("action was not executed", helpers.str(extra.object.get("exception_info").?));
    try std.testing.expectEqualStrings("", helpers.str(extra.object.get("raw_output").?));
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(m2.object.get("content").?), "<returncode>-1</returncode>") != null);
}

test "format observations: extra del output se fusiona" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actions = [_]std.json.Value{try helpers.parseJson(a, "{\"command\":\"x\",\"tool_call_id\":\"c1\"}")};
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"","returncode":-1,"exception_info":"boom","extra":{"exception_type":"TimeoutExpired"}}
    )};
    const msgs = try actions_toolcall.formatToolcallObservationMessages(a, &actions, &outputs, DEFAULT_TPL, null, "");
    const extra = msgs[0].object.get("extra").?;
    try std.testing.expectEqualStrings("TimeoutExpired", helpers.str(extra.object.get("exception_type").?));
}

test "format observations: template_vars disponibles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actions = [_]std.json.Value{try helpers.parseJson(a, "{\"command\":\"x\",\"tool_call_id\":\"c1\"}")};
    const outputs = [_]std.json.Value{try helpers.parseJson(a, "{\"output\":\"\",\"returncode\":4,\"exception_info\":\"\"}")};
    const vars = try helpers.parseJson(a, "{\"model_name\":\"deterministic\"}");
    const msgs = try actions_toolcall.formatToolcallObservationMessages(
        a,
        &actions,
        &outputs,
        "{{output.returncode}}:{{model_name}}",
        vars,
        "",
    );
    try std.testing.expectEqualStrings("4:deterministic", helpers.str(msgs[0].object.get("content").?));
}

// ---------- {{has_tool_calls}} y atomicidad del parseo ----------

test "parse: {{has_tool_calls}} False sin calls / True con calls rotas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out0 = try actions_toolcall.parseToolcallActions(a, &[_]std.json.Value{}, "HTC={{has_tool_calls}}", null);
    try std.testing.expectEqualStrings("HTC=False", helpers.str(out0.format_error.object.get("content").?));

    const calls = [_]std.json.Value{try tc(a, "c1", "bash", "{\"foo\":1}")};
    const out1 = try actions_toolcall.parseToolcallActions(a, &calls, "HTC={{has_tool_calls}}", null);
    try std.testing.expectEqualStrings("HTC=True", helpers.str(out1.format_error.object.get("content").?));
}

test "parse: call válido seguido de call inválido -> FormatError (sin acciones parciales)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{
        try tc(a, "c1", "bash", "{\"command\":\"echo valido\"}"),
        try tc(a, "c2", "bash", "no-json"),
    };
    // el loop de actions_toolcall.py:87-102 aborta en el segundo call; nada parcial
    const out = try actions_toolcall.parseToolcallActions(a, &calls, "{{ error }}", null);
    try std.testing.expect(out == .format_error);
    try std.testing.expect(std.mem.startsWith(
        u8,
        helpers.str(out.format_error.object.get("content").?),
        "Error parsing tool call arguments: ",
    ));
}

// ---------- Grepy: el buscador unificado ----------

test "grepyTool: esquema con los cinco modos y el veto en la descripcion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tool = try actions_toolcall.grepyTool(a);
    const fnv = tool.object.get("function").?.object;
    try std.testing.expectEqualStrings("Grepy", helpers.str(fnv.get("name").?));
    const desc = helpers.str(fnv.get("description").?);
    try std.testing.expect(std.mem.indexOf(u8, desc, "ONLY way to search") != null);
    const props = fnv.get("parameters").?.object.get("properties").?.object;
    const modes = props.get("mode").?.object.get("enum").?;
    try std.testing.expectEqual(@as(usize, 5), modes.array.items.len);
    try std.testing.expectEqualStrings("exact", modes.array.items[0].string);
    try std.testing.expectEqualStrings("filename", modes.array.items[1].string);
    try std.testing.expectEqualStrings("concept", modes.array.items[2].string);
    try std.testing.expectEqualStrings("graph", modes.array.items[3].string);
    try std.testing.expectEqualStrings("auto", modes.array.items[4].string);
}

test "parse: Grepy se traduce al comando del buscador" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{try tc(a, "call_1", "Grepy",
        \\{"query":"usageOf","mode":"exact","path":"src"}
    )};
    const res = try actions_toolcall.parseToolcallActions(a, &calls, "tpl", null);
    try std.testing.expectEqual(@as(usize, 1), res.actions.len);
    const act = res.actions[0].object;
    try std.testing.expectEqualStrings(
        "rg -n --hidden --max-columns=4096 --glob='!node_modules/**' --glob='!.git/**' -- 'usageOf' 'src'",
        helpers.str(act.get("command").?),
    );
    try std.testing.expectEqualStrings("call_1", helpers.str(act.get("tool_call_id").?));
}

test "parse: Grepy con modo desconocido es FormatError, no un comando" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{try tc(a, "call_1", "Grepy",
        \\{"query":"x","mode":"rg"}
    )};
    const res = try actions_toolcall.parseToolcallActions(a, &calls, "err={{error}}", null);
    switch (res) {
        .format_error => {},
        .actions => return error.TestUnexpectedResult,
    }
}

test "parse: Grepy lleva la etiqueta de display para el TUI" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{try tc(a, "call_1", "Grepy",
        \\{"query":"toast popup","mode":"concept"}
    )};
    const res = try actions_toolcall.parseToolcallActions(a, &calls, "tpl", null);
    const act = res.actions[0].object;
    try std.testing.expectEqualStrings("concept 'toast popup'", helpers.str(act.get("grepy").?));
    // bash no lleva etiqueta: el TUI sigue pintando "Ran <cmd>".
    const b = [_]std.json.Value{try tc(a, "c2", "bash", "{\"command\":\"ls\"}")};
    const rb = try actions_toolcall.parseToolcallActions(a, &b, "tpl", null);
    try std.testing.expect(rb.actions[0].object.get("grepy") == null);
}

test "parse: con Grepy activo, buscar con bash es FormatError que nombra Grepy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{try tc(a, "c1", "bash",
        \\{"command":"grep -rn \"fade-in-up\" src/"}
    )};
    const out = try actions_toolcall.parseToolcallActionsWith(a, &calls, "{{ error }}", null, .{ .forbid_bash_search = true });
    try std.testing.expect(out == .format_error);
    const msg = helpers.str(out.format_error.object.get("content").?);
    try std.testing.expect(std.mem.indexOf(u8, msg, "'grep'") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "Grepy") != null);
}

test "parse: con Grepy activo, filtrar una salida con grep sigue permitido" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{try tc(a, "c1", "bash",
        \\{"command":"git log --oneline | grep fix"}
    )};
    const out = try actions_toolcall.parseToolcallActionsWith(a, &calls, "{{ error }}", null, .{ .forbid_bash_search = true });
    try std.testing.expect(out == .actions);
}

test "parse: sin Grepy, bash puede usar grep (modo bash intacto)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{try tc(a, "c1", "bash",
        \\{"command":"grep -rn x src/"}
    )};
    const out = try actions_toolcall.parseToolcallActions(a, &calls, "{{ error }}", null);
    try std.testing.expect(out == .actions);
}
