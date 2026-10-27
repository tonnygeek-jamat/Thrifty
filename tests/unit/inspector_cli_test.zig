//! CONTRATO unit:inspector-cli - sesion CLI del inspector de trayectorias
//! (equivalente funcional del TUI textual): navegacion por pasos y
//! trayectorias con comandos de linea, toggle de reasoning y reload.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const inspector = miniswe.run.inspector;

// ---------- IO scripteado ----------

const ScriptIO = struct {
    alloc: std.mem.Allocator,
    inputs: []const []const u8,
    in_pos: usize = 0,
    output: std.ArrayList(u8) = .empty,

    fn readLine(ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?[]const u8 {
        _ = alloc;
        const self: *ScriptIO = @ptrCast(@alignCast(ctx));
        if (self.in_pos >= self.inputs.len) return null;
        const line = self.inputs[self.in_pos];
        self.in_pos += 1;
        return line;
    }

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *ScriptIO = @ptrCast(@alignCast(ctx));
        self.output.appendSlice(self.alloc, bytes) catch {};
    }

    fn io(self: *ScriptIO) inspector.IO {
        return .{ .ctx = self, .readLine = readLine, .write = write };
    }
};

fn writeTraj(a: std.mem.Allocator, path: []const u8, msgs_json: []const u8) !void {
    const full = try std.fmt.allocPrint(a,
        \\{{
        \\  "trajectory_format": "mini-swe-agent-1.1",
        \\  "info": {{"exit_status": "Submitted"}},
        \\  "messages": {s}
        \\}}
    , .{msgs_json});
    try helpers.writeFile(a, path, full);
}

test "Session: navegacion n/p/0/$ con cabecera de paso y mensajes por rol" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const t1 = try std.fmt.allocPrint(a, "{s}/a.traj.json", .{rel});
    try writeTraj(a, t1,
        \\[
        \\ {"role": "system", "content": "sys"},
        \\ {"role": "user", "content": "tarea"},
        \\ {"role": "assistant", "content": "pienso", "extra": {"actions": [{"command": "echo 1"}]}},
        \\ {"role": "user", "content": "obs 1"},
        \\ {"role": "assistant", "content": "fin", "extra": {"actions": [{"command": "echo 2"}]}},
        \\ {"role": "user", "content": "obs 2"}
        \\]
    );

    var io = ScriptIO{ .alloc = a, .inputs = &.{} };
    io.inputs = &.{ "p", "n", "n", "$", "0", "q" };
    const session = try inspector.Session.init(a, &[_][]const u8{t1}, io.io(), false);
    try session.run();

    const out = io.output.items;
    // 3 pasos: [system,user], [assistant,obs1], [assistant,obs2]
    // p en 0 se mantiene; n->2; n->3(clamp); $->3; 0->1
    try std.testing.expect(std.mem.indexOf(u8, out, "a.traj.json Step 1/3") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "a.traj.json Step 2/3") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "a.traj.json Step 3/3") != null);
    // mensajes con su rol
    try std.testing.expect(std.mem.indexOf(u8, out, "[system] sys") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[assistant] pienso") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[user] obs 2") != null);
    // sin q explícito en la salida (comando silencioso)
}

test "Session: reasoning oculto por defecto y visible con show_reasoning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const t1 = try std.fmt.allocPrint(a, "{s}/r.traj.json", .{rel});
    try writeTraj(a, t1,
        \\[
        \\ {"role": "system", "content": "sys"},
        \\ {"role": "user", "content": "t"},
        \\ {"role": "assistant", "content": "resp", "extra": {"reasoning": "pensamiento oculto"}}
        \\]
    );

    // oculto (navegar al paso del assistant)
    {
        var io = ScriptIO{ .alloc = a, .inputs = &.{ "n", "q" } };
        const session = try inspector.Session.init(a, &[_][]const u8{t1}, io.io(), false);
        try session.run();
        try std.testing.expect(std.mem.indexOf(u8, io.output.items, "pensamiento oculto") == null);
        try std.testing.expect(std.mem.indexOf(u8, io.output.items, "[assistant] resp") != null);
    }
    // visible
    {
        var io = ScriptIO{ .alloc = a, .inputs = &.{ "n", "q" } };
        const session = try inspector.Session.init(a, &[_][]const u8{t1}, io.io(), true);
        try session.run();
        try std.testing.expect(std.mem.indexOf(u8, io.output.items, "Reasoning: pensamiento oculto") != null);
    }
}

test "Session: t/T navegan entre trayectorias y r recarga desde disco" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const t1 = try std.fmt.allocPrint(a, "{s}/uno.traj.json", .{rel});
    const t2 = try std.fmt.allocPrint(a, "{s}/dos.traj.json", .{rel});
    try writeTraj(a, t1,
        \\[{"role": "system", "content": "del-uno"}]
    );
    try writeTraj(a, t2,
        \\[{"role": "system", "content": "del-dos"}]
    );

    var io = ScriptIO{ .alloc = a, .inputs = &.{ "t", "T", "t", "q" } };
    const session = try inspector.Session.init(a, &[_][]const u8{ t1, t2 }, io.io(), false);
    try session.run();
    const out = io.output.items;
    // empieza en uno, t->dos, T->uno, t->dos
    try std.testing.expect(std.mem.indexOf(u8, out, "uno.traj.json") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "dos.traj.json") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "del-dos") != null);

    // reload: sobreescribir dos y volver a cargar
    try writeTraj(a, t2,
        \\[{"role": "system", "content": "del-dos-actualizado"}]
    );
    var io2 = ScriptIO{ .alloc = a, .inputs = &.{ "t", "r", "q" } };
    const session2 = try inspector.Session.init(a, &[_][]const u8{ t1, t2 }, io2.io(), false);
    try session2.run();
    try std.testing.expect(std.mem.indexOf(u8, io2.output.items, "del-dos-actualizado") != null);
}

test "Session: EOF (stdin cerrado) termina la sesion sin q" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const t1 = try std.fmt.allocPrint(a, "{s}/eof.traj.json", .{rel});
    try writeTraj(a, t1,
        \\[{"role": "system", "content": "s"}]
    );
    var io = ScriptIO{ .alloc = a, .inputs = &.{"n"} };
    const session = try inspector.Session.init(a, &[_][]const u8{t1}, io.io(), false);
    try session.run(); // un solo comando y luego null -> debe terminar limpio
    try std.testing.expect(std.mem.indexOf(u8, io.output.items, "Step 1/1") != null);
}
