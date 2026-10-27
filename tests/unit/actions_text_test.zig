//! CONTRATO unit:actions-text — clon exacto de minisweagent/models/utils/actions_text.py
//! (parse_regex_actions + format_observation_messages, el formato de mini-swe-agent v1).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const actions_text = miniswe.models.actions_text;

fn oneToolRegex() []const u8 {
    return actions_text.DEFAULT_ACTION_REGEX;
}

test "DEFAULT_ACTION_REGEX: regex exacto de mswea_bash_command" {
    try std.testing.expectEqualStrings(
        "(?s)```mswea_bash_command\\s*\\n(.*?)\\n```",
        actions_text.DEFAULT_ACTION_REGEX,
    );
}

test "DEFAULT_FORMAT_ERROR_TEMPLATE exacto" {
    try std.testing.expectEqualStrings(
        "Please always provide EXACTLY ONE action in triple backticks, found {{actions|length}} actions.",
        actions_text.DEFAULT_FORMAT_ERROR_TEMPLATE,
    );
}

test "parseRegexActions: exactamente un bloque -> una acción" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "THOUGHT: reviso los archivos\n\n```mswea_bash_command\necho 'hello world'\n```\n";
    const out = try actions_text.parseRegexActions(a, content, oneToolRegex(), "{{ error }}", null);
    try std.testing.expect(out == .actions);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"command\":\"echo 'hello world'\"}"), out.actions[0]);
}

test "parseRegexActions: la acción se strippa" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "```mswea_bash_command\n   ls -la   \n```";
    const out = try actions_text.parseRegexActions(a, content, oneToolRegex(), "{{ error }}", null);
    try std.testing.expectEqualStrings("ls -la", helpers.str(out.actions[0].object.get("command").?));
}

test "parseRegexActions: DOTALL permite comandos multilínea (heredoc)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "```mswea_bash_command\ncat <<'EOF' > f.py\nprint(1)\nEOF\n```";
    const out = try actions_text.parseRegexActions(a, content, oneToolRegex(), "{{ error }}", null);
    try std.testing.expectEqualStrings(
        "cat <<'EOF' > f.py\nprint(1)\nEOF",
        helpers.str(out.actions[0].object.get("command").?),
    );
}

test "parseRegexActions: cero acciones -> FormatError con n_actions y model_response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "no tengo ni idea de cómo formatear";
    const out = try actions_text.parseRegexActions(a, content, oneToolRegex(), actions_text.DEFAULT_FORMAT_ERROR_TEMPLATE, null);
    try std.testing.expect(out == .format_error);
    const fe = out.format_error;
    try std.testing.expectEqualStrings("user", helpers.str(fe.object.get("role").?));
    try std.testing.expectEqualStrings(
        "Please always provide EXACTLY ONE action in triple backticks, found 0 actions.",
        helpers.str(fe.object.get("content").?),
    );
    const extra = fe.object.get("extra").?;
    try std.testing.expectEqualStrings("FormatError", helpers.str(extra.object.get("interrupt_type").?));
    try std.testing.expectEqual(@as(i64, 0), helpers.i64v(extra.object.get("n_actions").?));
    try std.testing.expectEqualStrings(content, helpers.str(extra.object.get("model_response").?));
}

test "parseRegexActions: dos acciones -> FormatError 'found 2'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "```mswea_bash_command\necho 1\n```\ntexto\n```mswea_bash_command\necho 2\n```";
    const out = try actions_text.parseRegexActions(a, content, oneToolRegex(), actions_text.DEFAULT_FORMAT_ERROR_TEMPLATE, null);
    try std.testing.expect(out == .format_error);
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(out.format_error.object.get("content").?), "found 2 actions") != null);
    try std.testing.expectEqual(@as(i64, 2), helpers.i64v(out.format_error.object.get("extra").?.object.get("n_actions").?));
}

test "parseRegexActions: template_kwargs expuestos al template de error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kwargs = try helpers.parseJson(a, "{\"finish_reason\":\"length\"}");
    const out = try actions_text.parseRegexActions(
        a,
        "sin bloques",
        oneToolRegex(),
        "{% if finish_reason is defined and finish_reason == \"length\" %}truncated{% else %}bad{% endif %} ({{actions|length}})",
        kwargs,
    );
    try std.testing.expectEqualStrings("truncated (0)", helpers.str(out.format_error.object.get("content").?));
}

test "formatObservationMessages: mensajes user con extra raw_output/returncode/timestamp/exception_info" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tpl = "<returncode>{{output.returncode}}</returncode>\n<output>\n{{output.output}}</output>";
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"x\n","returncode":0,"exception_info":""}
    )};
    const msgs = try actions_text.formatObservationMessages(a, &outputs, tpl, null, "");
    try std.testing.expectEqual(@as(usize, 1), msgs.len);
    const m = msgs[0];
    try std.testing.expectEqualStrings("user", helpers.str(m.object.get("role").?));
    try std.testing.expectEqualStrings("<returncode>0</returncode>\n<output>\nx\n</output>", helpers.str(m.object.get("content").?));
    const extra = m.object.get("extra").?;
    try std.testing.expectEqualStrings("x\n", helpers.str(extra.object.get("raw_output").?));
    try std.testing.expectEqual(@as(i64, 0), helpers.i64v(extra.object.get("returncode").?));
    try std.testing.expect(extra.object.get("timestamp").? == .float);
    try std.testing.expectEqualStrings("", helpers.str(extra.object.get("exception_info").?));
}

test "formatObservationMessages: template_vars disponibles además de output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tpl = "{{output.returncode}}/{{task}}";
    const vars = try helpers.parseJson(a, "{\"task\":\"mi tarea\"}");
    const outputs = [_]std.json.Value{try helpers.parseJson(a, "{\"output\":\"\",\"returncode\":2,\"exception_info\":\"\"}")};
    const msgs = try actions_text.formatObservationMessages(a, &outputs, tpl, vars, "");
    try std.testing.expectEqualStrings("2/mi tarea", helpers.str(msgs[0].object.get("content").?));
}

test "formatObservationMessages: output con exception_info entra al extra" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"parcial","returncode":-1,"exception_info":"An error occurred","extra":{"exception_type":"TimeoutExpired"}}
    )};
    const msgs = try actions_text.formatObservationMessages(a, &outputs, "{{output.exception_info}}", null, "");
    const extra = msgs[0].object.get("extra").?;
    try std.testing.expectEqualStrings("An error occurred", helpers.str(extra.object.get("exception_info").?));
    // el extra del output se fusiona al extra del mensaje
    try std.testing.expectEqualStrings("TimeoutExpired", helpers.str(extra.object.get("exception_type").?));
}

// ---------- variables {{error}} y {{actions}} del template de error ----------

test "parseRegexActions: el template ve {{error}} exacto y {{actions|length}}" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "```mswea_bash_command\necho 1\n```\n```mswea_bash_command\necho 2\n```";
    const out = try actions_text.parseRegexActions(
        a,
        content,
        oneToolRegex(),
        "E={{error}} N={{actions|length}}",
        null,
    );
    try std.testing.expect(out == .format_error);
    // error_msg exacto de actions_text.py:26 y la lista de acciones encontradas
    try std.testing.expectEqualStrings(
        "E=Expected exactly 1 action, found 2. N=2",
        helpers.str(out.format_error.object.get("content").?),
    );
}
