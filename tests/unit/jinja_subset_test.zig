//! CONTRATO unit:jinja-subset — el subconjunto Jinja documentado y validado.
const std = @import("std");
const testing = std.testing;
const miniswe = @import("miniswe");
const template = miniswe.template;

fn render(alloc: std.mem.Allocator, src: []const u8, vars_src: []const u8) ![]const u8 {
    const vars = try std.json.parseFromSliceLeaky(std.json.Value, alloc, vars_src, .{});
    return template.render(alloc, src, vars);
}

fn checkBuiltinYaml(alloc: std.mem.Allocator, name: []const u8) !void {
    const spec = try std.fmt.allocPrint(alloc, "builtin:{s}", .{name});
    const cfg = try miniswe.config.getConfigFromSpec(alloc, spec, null);
    try checkTemplateStrings(alloc, cfg);
}

fn checkTemplateStrings(alloc: std.mem.Allocator, value: std.json.Value) error{ OutOfMemory, InvalidBuiltinTemplate }!void {
    switch (value) {
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                if (!std.mem.endsWith(u8, entry.key_ptr.*, "_template")) continue;
                if (entry.value_ptr.* != .string) return error.InvalidBuiltinTemplate;
                const s = entry.value_ptr.*.string;
                if (try template.check(alloc, s)) |problem| {
                    std.debug.print("builtin template: line {d}: {s}\n", .{ problem.line, problem.reason });
                    return error.InvalidBuiltinTemplate;
                }
            }
        },
        else => {},
    }
}

test "jinja-subset: comentarios y whitespace control" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("ab", try render(a, "a{# nota #}b", "{}"));
    try testing.expectEqualStrings("ab", try render(a, "a {#- x -#} b", "{}"));
}

test "jinja-subset: filtros con argumentos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("x", try render(a, "{{ \" x \" | trim }}", "{}"));
    try testing.expectEqualStrings("foo", try render(a, "{{ \"xxfooxx\" | trim(\"x\") }}", "{}"));
    try testing.expectEqualStrings("d", try render(a, "{{ missing | default(\"d\") }}", "{}"));
    try testing.expectEqualStrings("d", try render(a, "{{ \"\" | default(\"d\", true) }}", "{}"));
    try testing.expectEqualStrings("", try render(a, "{{ \"\" | default(\"d\") }}", "{}"));
    try testing.expectEqualStrings("a+b", try render(a, "{{ \"a-b\" | replace(\"-\", \"+\") }}", "{}"));
    try testing.expectEqualStrings("a+b-c", try render(a, "{{ \"a-b-c\" | replace(\"-\", \"+\", 1) }}", "{}"));
}

test "jinja-subset: concatenación con ~ y precedencia" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("n=6", try render(a, "{{ \"n=\" ~ 2 * 3 }}", "{}"));
    try testing.expectEqualStrings("123", try render(a, "{{ 1 ~ 2 ~ 3 }}", "{}"));
}

test "jinja-subset: check reporta línea y construcción no soportada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loop = try template.check(a, "{% for x in y %}{% endfor %}");
    try testing.expect(loop != null);
    try testing.expectEqual(@as(usize, 1), loop.?.line);
    try testing.expect(std.mem.indexOf(u8, loop.?.reason, "for") != null);

    const unknown = try template.check(a, "{% if false %}{{ x | frobnicate }}{% endif %}");
    try testing.expect(unknown != null);
    try testing.expect(std.mem.indexOf(u8, unknown.?.reason, "unknown filter") != null);

    const second_line = try template.check(a, "ok\n{% for x in y %}");
    try testing.expect(second_line != null);
    try testing.expectEqual(@as(usize, 2), second_line.?.line);
}

test "jinja-subset: todos los templates builtin y de fábrica pasan check" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{
        "default.yaml",
        "mini.yaml",
        "mini_textbased.yaml",
        "benchmarks/programbench.yaml",
        "benchmarks/swebench.yaml",
        "benchmarks/swebench_xml.yaml",
        "benchmarks/swebench_modal.yaml",
        "benchmarks/swebench_backticks.yaml",
    };
    for (names) |name| {
        try checkBuiltinYaml(a, name);
    }
    const code_templates = [_][]const u8{
        miniswe.models.litellm.DEFAULT_OBSERVATION_TEMPLATE,
        miniswe.models.litellm.DEFAULT_FORMAT_ERROR_TEMPLATE,
        miniswe.models.actions_text.DEFAULT_FORMAT_ERROR_TEMPLATE,
        miniswe.tui.system_prompt.default_template,
        miniswe.tui.format_error.default_template,
    };
    for (code_templates) |src| try testing.expect((try template.check(a, src)) == null);
}
