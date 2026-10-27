const std = @import("std");
const miniswe = @import("src/miniswe.zig");
const Value = std.json.Value;

fn glmKey() []const u8 {
    const e = std.c.environ;
    var i: usize = 0;
    while (e[i]) |entry| : (i += 1) {
        const s2 = std.mem.span(entry);
        if (std.mem.startsWith(u8, s2, "GLM_API_KEY=")) return s2["GLM_API_KEY=".len..];
    }
    return "";
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena.allocator();
    const key = glmKey();
    if (key.len == 0) {
        std.debug.print("sin GLM_API_KEY\n", .{});
        return;
    }
    const fs = miniswe.fsutil;
    const raw = try fs.readFileAlloc(a, "/tmp/mswea-luna2/traj.json");
    const d = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
    const msgs = d.object.get("messages").?.array.items;

    // replicar el request de la primera llamada: system + user + tools
    var body: std.json.ObjectMap = .empty;
    try body.put(a, "model", .{ .string = "glm-5.3-flash" });
    var marr = std.json.Array.init(a);
    // replicar la SEGUNDA llamada: todo hasta la observacion (sin el asistente final)
    for (msgs, 0..) |m, i| {
        const role = if (m == .object) (if (m.object.get("role")) |r| (if (r == .string) r.string else "") else "") else "";
        if (std.mem.eql(u8, role, "exit")) break;
        if (i >= 4) break; // system, user, asistente(1a accion), observacion
        var clean: std.json.ObjectMap = .empty;
        var it = m.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "extra")) continue;
            try clean.put(a, e.key_ptr.*, e.value_ptr.*);
        }
        try marr.append(.{ .object = clean });
    }
    try body.put(a, "messages", .{ .array = marr });
    const tools_str =
        \\[{"type":"function","function":{"name":"bash","description":"Execute a bash command in the terminal.","parameters":{"type":"object","properties":{"command":{"type":"string","description":"The bash command to run."}},"required":["command"]}}}]
    ;
    const tools_val = try std.json.parseFromSliceLeaky(Value, a, tools_str, .{});
    try body.put(a, "tools", tools_val);

    const body_str = try miniswe.template.tojson(a, .{ .object = body });
    const res = try miniswe.httpclient.post(a, "https://open.bigmodel.cn/api/coding/paas/v4/chat/completions", body_str, .{
        .headers = &.{.{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{key}) }},
    });
    std.debug.print("status={d} body_len={d}\n", .{ res.status, res.body.len });
    var idx: usize = 0;
    while (true) {
        idx = std.mem.indexOfPos(u8, res.body, idx, "sat") orelse break;
        std.debug.print("sat offset {d}: ", .{idx});
        for (res.body[idx .. idx + 14]) |c| std.debug.print("{x} ", .{c});
        std.debug.print("\n", .{});
        idx += 3;
    }
    // tambien mostrar el arguments crudo
    if (std.mem.indexOf(u8, res.body, "\"arguments\"")) |ai| {
        std.debug.print("arguments raw: {s}\n", .{res.body[ai .. @min(ai + 220, res.body.len)]});
    }
}
