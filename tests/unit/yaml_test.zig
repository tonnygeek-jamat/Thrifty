//! CONTRATO unit:yaml — parser YAML del subconjunto EXACTO que usan los configs
//! builtin de mini-swe-agent (config/*.yaml): mapas anidados por indentación,
//! escalares planos/citados, ints/floats/bools/null, listas por guiones,
//! block scalar `|` (clip) y comentarios.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const yaml = miniswe.yaml;

test "escalares básicos con tipado Python-like" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\a: 1
        \\b: hello
        \\c: true
        \\d: false
        \\e: null
        \\f: 3.
        \\g: 0.5
        \\h: -10
        \\i: 0
        \\j: 0.0
        \\
    ;
    const v = try yaml.parse(a, src);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"a":1,"b":"hello","c":true,"d":false,"e":null,"f":3.0,"g":0.5,"h":-10,"i":0,"j":0.0}
    ), v);
}

test "comillas preservan strings que parecen números/bools; sin comillas son bools (YAML 1.1)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\single: 'off'
        \\single_num: '1'
        \\single_bool: 'true'
        \\double: "42"
        \\plain_off: off
        \\plain_yes: yes
        \\plain_on: On
        \\
    ;
    const v = try yaml.parse(a, src);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"single":"off","single_num":"1","single_bool":"true","double":"42",
        \\ "plain_off":false,"plain_yes":true,"plain_on":true}
    ), v);
}

test "mapas anidados por indentación" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\agent:
        \\  system_template: You are
        \\  step_limit: 0
        \\  cost_limit: 3.
        \\environment:
        \\  env:
        \\    PAGER: cat
        \\    TQDM_DISABLE: '1'
        \\model:
        \\  model_kwargs:
        \\    drop_params: true
        \\
    ;
    const v = try yaml.parse(a, src);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"agent":{"system_template":"You are","step_limit":0,"cost_limit":3.0},
        \\ "environment":{"env":{"PAGER":"cat","TQDM_DISABLE":"1"}},
        \\ "model":{"model_kwargs":{"drop_params":true}}}
    ), v);
}

test "comentarios se ignoran" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\# comentario inicial
        \\a: 1 # comentario al final
        \\b: dos
        \\
    ;
    const v = try yaml.parse(a, src);
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":1,\"b\":\"dos\"}"), v);
}

test "block scalar | conserva saltos de línea y termina con exactamente un \\n" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\template: |
        \\  linea 1
        \\  linea 2
        \\
    ;
    const v = try yaml.parse(a, src);
    const t = v.object.get("template").?;
    try std.testing.expectEqualStrings("linea 1\nlinea 2\n", helpers.str(t));
}

test "block scalar conserva indentación relativa y líneas vacías internas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\tpl: |
        \\  a
        \\
        \\    b
        \\
    ;
    const v = try yaml.parse(a, src);
    try std.testing.expectEqualStrings("a\n\n  b\n", helpers.str(v.object.get("tpl").?));
}

test "listas con guiones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\whitelist:
        \\  - ^ls
        \\  - ^cat
        \\empty_list: []
        \\
    ;
    const v = try yaml.parse(a, src);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"whitelist":["^ls","^cat"],"empty_list":[]}
    ), v);
}

test "lista anidada bajo key (estilo mini.yaml)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\rules:
        \\  - Directory changes are not persistent
        \\  - Submit with echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT
        \\
    ;
    const v = try yaml.parse(a, src);
    const rules = v.object.get("rules").?;
    try std.testing.expect(rules == .array);
    try std.testing.expectEqual(@as(usize, 2), rules.array.items.len);
    try std.testing.expectEqualStrings("Directory changes are not persistent", helpers.str(rules.array.items[0]));
}

test "valor vacío se interpreta como null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try yaml.parse(a, "a:\nb: 1\n");
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":null,\"b\":1}"), v);
}

test "~ también es null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try yaml.parse(a, "a: ~\nb: null\n");
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":null,\"b\":null}"), v);
}

test "listas flow JSON-style no vacías (interpreter de swebench.yaml)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try yaml.parse(a,
        \\interpreter: ["bash", "-c"]
        \\empty: []
        \\mixed: [1, "dos", true]
        \\
    );
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"interpreter":["bash","-c"],"empty":[],"mixed":[1,"dos",true]}
    ), v);
}

test "mapas flow (style {cost_limit: 1.0})" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try yaml.parse(a,
        \\agent: {cost_limit: 1.0, mode: yolo}
        \\top: 2
        \\
    );
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"agent":{"cost_limit":1.0,"mode":"yolo"},"top":2}
    ), v);
}

test "líneas en blanco entre claves de primer nivel se ignoran (swebench.yaml)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try yaml.parse(a,
        \\agent:
        \\  step_limit: 250
        \\
        \\environment:
        \\  cwd: "/testbed"
        \\
        \\model:
        \\  model_name: "anthropic/claude-sonnet-4-5-20250929"
        \\
    );
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"agent":{"step_limit":250},
        \\ "environment":{"cwd":"/testbed"},
        \\ "model":{"model_name":"anthropic/claude-sonnet-4-5-20250929"}}
    ), v);
}

test "documento tipo mini.yaml (estructura completa)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\agent:
        \\  system_template: |
        \\    You are a helpful assistant that can interact with a computer.
        \\  instance_template: |
        \\    Please solve this issue: {{task}}
        \\
        \\    <system_information>
        \\    {{system}} {{release}} {{version}} {{machine}}
        \\    </system_information>
        \\  step_limit: 0
        \\  cost_limit: 3.
        \\  mode: confirm
        \\environment:
        \\  env:
        \\    PAGER: cat
        \\    MANPAGER: cat
        \\    LESS: -R
        \\    PIP_PROGRESS_BAR: 'off'
        \\    TQDM_DISABLE: '1'
        \\model:
        \\  observation_template: |
        \\    {%- if output.output | length < 10000 -%}
        \\    {
        \\      "returncode": {{ output.returncode }},
        \\      "output": {{ output.output | tojson }}
        \\    }
        \\    {%- endif -%}
        \\  model_kwargs:
        \\    drop_params: true
        \\
    ;
    const v = try yaml.parse(a, src);
    const agent = v.object.get("agent").?;
    try std.testing.expectEqual(@as(i64, 0), helpers.i64v(agent.object.get("step_limit").?));
    try std.testing.expectEqual(@as(f64, 3.0), helpers.f64v(agent.object.get("cost_limit").?));
    try std.testing.expect(agent.object.get("cost_limit").? == .float);
    try std.testing.expectEqualStrings("confirm", helpers.str(agent.object.get("mode").?));
    try std.testing.expectEqualStrings(
        "You are a helpful assistant that can interact with a computer.\n",
        helpers.str(agent.object.get("system_template").?),
    );
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(agent.object.get("instance_template").?), "{{task}}") != null);
    const env = v.object.get("environment").?.object.get("env").?;
    try std.testing.expectEqualStrings("cat", helpers.str(env.object.get("PAGER").?));
    try std.testing.expectEqualStrings("-R", helpers.str(env.object.get("LESS").?));
    try std.testing.expectEqualStrings("1", helpers.str(env.object.get("TQDM_DISABLE").?));
    const model = v.object.get("model").?;
    try std.testing.expect(helpers.boolv(model.object.get("model_kwargs").?.object.get("drop_params").?));
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(model.object.get("observation_template").?), "tojson") != null);
}

test "lista de mapas con mapa y lista anidados (outputs de un config custom)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc =
        \\model:
        \\  outputs:
        \\    - role: assistant
        \\      content: fin
        \\      extra:
        \\        actions:
        \\          - command: echo hi
        \\        cost: 1.0
    ;
    const v = try yaml.parse(a, doc);
    const outputs = v.object.get("model").?.object.get("outputs").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expectEqualStrings("assistant", helpers.str(outputs[0].object.get("role").?));
    try std.testing.expectEqualStrings("fin", helpers.str(outputs[0].object.get("content").?));
    const extra = outputs[0].object.get("extra").?;
    try std.testing.expectEqual(@as(f64, 1.0), helpers.f64v(extra.object.get("cost").?));
    const actions = extra.object.get("actions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), actions.len);
    try std.testing.expectEqualStrings("echo hi", helpers.str(actions[0].object.get("command").?));
}

test "soporte de document separator ---, folded >, comillas simples escapadas y rechazo de tabs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc =
        \\---
        \\title: 'It''s fine'
        \\folded: >
        \\  first line
        \\  second line
        \\
        \\  new paragraph
        \\...
    ;
    const v = try yaml.parse(a, doc);
    try std.testing.expectEqualStrings("It's fine", helpers.str(v.object.get("title").?));
    try std.testing.expectEqualStrings("first line second line\nnew paragraph\n", helpers.str(v.object.get("folded").?));

    // Tabs para indentación deben ser rechazados
    const invalid_tab = "key:\n\tvalue: 123\n";
    try std.testing.expectError(error.YamlParse, yaml.parse(a, invalid_tab));
}
