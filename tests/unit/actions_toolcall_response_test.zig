//! CONTRATO unit:actions-toolcall-response — clon exacto de
//! minisweagent/models/utils/actions_toolcall_response.py
//! (BASH_TOOL_RESPONSE_API plano, parse_toolcall_actions_response con
//! call_id||id, format_toolcall_observation_messages formato
//! function_call_output/message, finish_reason_from_responses_api).
//! Espejo de tests/models/test_truncation_finish_reason.py y test_portkey_response_model.py.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const atr = miniswe.models.actions_toolcall_response;

fn fc(alloc: std.mem.Allocator, id: []const u8, name: []const u8, args: []const u8) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "type", .{ .string = "function_call" });
    try o.put(alloc, "call_id", .{ .string = id });
    try o.put(alloc, "name", .{ .string = name });
    try o.put(alloc, "arguments", .{ .string = args });
    return .{ .object = o };
}

// ---------- BASH_TOOL_RESPONSE_API ----------

test "bashToolResponseApi: definición FLAT (sin 'function' anidado)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tool = try atr.bashToolResponseApi(a);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"type":"function","name":"bash","description":"Execute a bash command",
        \\ "parameters":{
        \\   "type":"object",
        \\   "properties":{"command":{"type":"string","description":"The bash command to execute"}},
        \\   "required":["command"]
        \\ }}
    ), tool);
}

// ---------- finish_reason_from_responses_api ----------

test "finishReasonFromResponsesApi: status pasa tal cual; incomplete+max_output_tokens = length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // sin status (objeto vacío o null) -> null
    try std.testing.expect((try atr.finishReasonFromResponsesApi(a, try helpers.parseJson(a, "{}"))) == null);
    try std.testing.expect((try atr.finishReasonFromResponsesApi(a, .null)) == null);
    // status normal pasa verbatim
    try std.testing.expectEqualStrings(
        "completed",
        (try atr.finishReasonFromResponsesApi(a, try helpers.parseJson(a, "{\"status\":\"completed\"}"))).?,
    );
    // incomplete + max_output_tokens -> "length"
    try std.testing.expectEqualStrings(
        "length",
        (try atr.finishReasonFromResponsesApi(a, try helpers.parseJson(a,
            \\{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}
        ))).?,
    );
    // incomplete por otra razón NO es length
    try std.testing.expectEqualStrings(
        "incomplete",
        (try atr.finishReasonFromResponsesApi(a, try helpers.parseJson(a,
            \\{"status":"incomplete","incomplete_details":{"reason":"content_filter"}}
        ))).?,
    );
}

// ---------- parse_toolcall_actions_response ----------

test "parse: sin function_call items -> FormatError con mensaje exacto (has_tool_calls=false)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // lista vacía O items que no son function_call (p.ej. solo un message)
    const items = try helpers.parseJson(a,
        \\[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"hola"}]}]
    );
    const out = try atr.parseToolcallActionsResponse(a, items.array.items, "{{ error }}", null);
    try std.testing.expect(out == .format_error);
    const fe = out.format_error;
    // formato Responses: {"type":"message","role":"user","content":[{"type":"input_text","text":...}]}
    try std.testing.expectEqualStrings("message", helpers.str(fe.object.get("type").?));
    try std.testing.expectEqualStrings("user", helpers.str(fe.object.get("role").?));
    const text = helpers.str(fe.object.get("content").?.array.items[0].object.get("text").?);
    try std.testing.expectEqualStrings(
        "No tool calls found in the response. Every response MUST include at least one tool call.",
        text,
    );
    try std.testing.expectEqualStrings(
        "FormatError",
        helpers.str(fe.object.get("extra").?.object.get("interrupt_type").?),
    );
}

test "parse: function_call válido -> acción con command y tool_call_id=call_id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]std.json.Value{try fc(a, "call_abc", "bash", "{\"command\":\"echo test\"}")};
    const out = try atr.parseToolcallActionsResponse(a, &items, "{{ error }}", null);
    try std.testing.expect(out == .actions);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"command\":\"echo test\",\"tool_call_id\":\"call_abc\"}"),
        out.actions[0],
    );
}

test "parse: call_id ausente -> fallback a id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "type", .{ .string = "function_call" });
    try o.put(a, "id", .{ .string = "id_sin_call" });
    try o.put(a, "name", .{ .string = "bash" });
    try o.put(a, "arguments", .{ .string = "{\"command\":\"ls\"}" });
    const items = [_]std.json.Value{.{ .object = o }};
    const out = try atr.parseToolcallActionsResponse(a, &items, "{{ error }}", null);
    try std.testing.expectEqualStrings("id_sin_call", helpers.str(out.actions[0].object.get("tool_call_id").?));
}

test "parse: errores por llamada con los textos exactos del parser chat" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // herramienta desconocida
    const out1 = try atr.parseToolcallActionsResponse(
        a,
        &[_]std.json.Value{try fc(a, "c1", "search", "{\"command\":\"x\"}")},
        "{{ error }}",
        null,
    );
    try std.testing.expectEqualStrings(
        "Unknown tool 'search'.",
        helpers.str(out1.format_error.object.get("content").?.array.items[0].object.get("text").?),
    );
    // arguments no JSON -> prefijo + missing command
    const out2 = try atr.parseToolcallActionsResponse(
        a,
        &[_]std.json.Value{try fc(a, "c1", "bash", "no-json")},
        "{{ error }}",
        null,
    );
    const text2 = helpers.str(out2.format_error.object.get("content").?.array.items[0].object.get("text").?);
    try std.testing.expect(std.mem.startsWith(u8, text2, "Error parsing tool call arguments: "));
    try std.testing.expect(std.mem.indexOf(u8, text2, "Missing 'command' argument in bash tool call.") != null);
    // dict sin command
    const out3 = try atr.parseToolcallActionsResponse(
        a,
        &[_]std.json.Value{try fc(a, "c1", "bash", "{\"foo\":1}")},
        "{{ error }}",
        null,
    );
    try std.testing.expectEqualStrings(
        "Missing 'command' argument in bash tool call.",
        helpers.str(out3.format_error.object.get("content").?.array.items[0].object.get("text").?),
    );
}

test "parse: múltiples function_calls en orden; los no-function_call se ignoran" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msg = try helpers.parseJson(a,
        \\{"type":"message","role":"assistant","content":[{"type":"output_text","text":"p"}]}
    );
    const items = [_]std.json.Value{
        msg,
        try fc(a, "c1", "bash", "{\"command\":\"echo uno\"}"),
        try fc(a, "c2", "bash", "{\"command\":\"echo dos\"}"),
    };
    const out = try atr.parseToolcallActionsResponse(a, &items, "{{ error }}", null);
    try std.testing.expectEqual(@as(usize, 2), out.actions.len);
    try std.testing.expectEqualStrings("echo uno", helpers.str(out.actions[0].object.get("command").?));
    try std.testing.expectEqualStrings("c2", helpers.str(out.actions[1].object.get("tool_call_id").?));
}

test "parse: template_kwargs (finish_reason) disponibles en el template de error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kwargs = try helpers.parseJson(a, "{\"finish_reason\":\"length\"}");
    const out = try atr.parseToolcallActionsResponse(
        a,
        &[_]std.json.Value{},
        "{% if finish_reason is defined %}{{finish_reason}}{% endif %}|{{error}}",
        kwargs,
    );
    try std.testing.expectEqualStrings(
        "length|No tool calls found in the response. Every response MUST include at least one tool call.",
        helpers.str(out.format_error.object.get("content").?.array.items[0].object.get("text").?),
    );
}

// ---------- format_toolcall_observation_messages (variante Responses) ----------

const DEFAULT_TPL = "<returncode>{{output.returncode}}</returncode>\n<output>\n{{output.output}}</output>";

test "format observations: acción con tool_call_id -> function_call_output con call_id y output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actions = [_]std.json.Value{try helpers.parseJson(a,
        \\{"command":"echo hi","tool_call_id":"call_resp_0_0"}
    )};
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"hi\n","returncode":0,"exception_info":""}
    )};
    const msgs = try atr.formatToolcallObservationMessages(a, &actions, &outputs, DEFAULT_TPL, null, "");
    try std.testing.expectEqual(@as(usize, 1), msgs.len);
    const m = msgs[0];
    try std.testing.expectEqualStrings("function_call_output", helpers.str(m.object.get("type").?));
    try std.testing.expectEqualStrings("call_resp_0_0", helpers.str(m.object.get("call_id").?));
    try std.testing.expectEqualStrings(
        "<returncode>0</returncode>\n<output>\nhi\n</output>",
        helpers.str(m.object.get("output").?),
    );
    const extra = m.object.get("extra").?;
    try std.testing.expectEqualStrings("hi\n", helpers.str(extra.object.get("raw_output").?));
    try std.testing.expectEqual(@as(i64, 0), helpers.i64v(extra.object.get("returncode").?));
    try std.testing.expect(extra.object.get("timestamp").? == .float);
}

test "format observations: acción sin tool_call_id -> message con input_text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actions = [_]std.json.Value{try helpers.parseJson(a, "{\"command\":\"echo hola\"}")};
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"hola\n","returncode":0,"exception_info":""}
    )};
    const msgs = try atr.formatToolcallObservationMessages(a, &actions, &outputs, DEFAULT_TPL, null, "");
    const m = msgs[0];
    try std.testing.expectEqualStrings("message", helpers.str(m.object.get("type").?));
    try std.testing.expectEqualStrings("user", helpers.str(m.object.get("role").?));
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\[{"type":"input_text","text":"<returncode>0</returncode>\n<output>\nhola\n</output>"}]
    ), m.object.get("content").?);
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
    const msgs = try atr.formatToolcallObservationMessages(a, &actions, &outputs, DEFAULT_TPL, null, "");
    try std.testing.expectEqual(@as(usize, 2), msgs.len);
    const extra = msgs[1].object.get("extra").?;
    try std.testing.expectEqual(@as(i64, -1), helpers.i64v(extra.object.get("returncode").?));
    try std.testing.expectEqualStrings("action was not executed", helpers.str(extra.object.get("exception_info").?));
}

test "QUIRK: multimodal_regex se acepta pero NO se aplica (como en Python)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actions = [_]std.json.Value{try helpers.parseJson(a, "{\"command\":\"x\"}")};
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"mira <MSWEA_MULTIMODAL_CONTENT><CONTENT_TYPE>image_url</CONTENT_TYPE>img</MSWEA_MULTIMODAL_CONTENT>","returncode":0,"exception_info":""}
    )};
    const msgs = try atr.formatToolcallObservationMessages(
        a,
        &actions,
        &outputs,
        "{{output.output}}",
        null,
        miniswe.models.openai_multimodal.default_multimodal_regex,
    );
    // el contenido NO se expande: sigue un único input_text con el tag original
    const content = msgs[0].object.get("content").?;
    try std.testing.expect(content == .array);
    try std.testing.expectEqual(@as(usize, 1), content.array.items.len);
    try std.testing.expect(std.mem.indexOf(
        u8,
        helpers.str(content.array.items[0].object.get("text").?),
        "<MSWEA_MULTIMODAL_CONTENT>",
    ) != null);
}
