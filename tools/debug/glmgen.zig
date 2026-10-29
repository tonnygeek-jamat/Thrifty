const std = @import("std");
const miniswe = @import("src/miniswe.zig");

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
        std.debug.print("sin GLM_API_KEY en el entorno\n", .{});
        return;
    }
    // prompt SIN ninguna palabra con tilde: obliga al modelo a GENERAR acentos
    const body =
        \\{"model":"glm-5.3-flash","messages":[{"role":"user","content":"Usa la tool bash con un echo que escriba esta frase exacta en el command: La luna es el unico cuerpo que acompana a la Tierra. Luego de esa frase, escribe la palabra satelite y la palabra dia, PERO con sus tildes correctas del castellano."}],"tools":[{"type":"function","function":{"name":"bash","description":"ejecuta bash","parameters":{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}}}]}
    ;
    const res = try miniswe.httpclient.post(a, "https://open.bigmodel.cn/api/coding/paas/v4/chat/completions", body, .{
        .headers = &.{.{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{key}) }},
    });
    std.debug.print("status={d}\n", .{res.status});
    var idx: usize = 0;
    var found: usize = 0;
    while (true) {
        idx = std.mem.indexOfPos(u8, res.body, idx, "sat") orelse break;
        std.debug.print("sat offset {d}: ", .{idx});
        for (res.body[idx .. idx + 14]) |c| std.debug.print("{x} ", .{c});
        std.debug.print("\n", .{});
        idx += 3;
        found += 1;
    }
    if (found == 0) {
        std.debug.print("arguments: {s}\n", .{res.body[0..@min(500, res.body.len)]});
    }
}
