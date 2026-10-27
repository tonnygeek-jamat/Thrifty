//! Utilidades compartidas por los binarios (mini, mini-extra, mini-hello-world):
//! entorno del proceso, stdout, stdin perezoso (líneas/resto) y spawn+wait.
const std = @import("std");
const EnvMap = std.process.Environ.Map;

/// Mapa de entorno del proceso construido desde std.c.environ.
pub fn processEnvMap(alloc: std.mem.Allocator) !EnvMap {
    var m = EnvMap.init(alloc);
    const e = std.c.environ;
    var i: usize = 0;
    while (e[i]) |entry| : (i += 1) {
        const s = std.mem.span(entry);
        if (std.mem.indexOfScalar(u8, s, '=')) |eq| {
            try m.put(s[0..eq], s[eq + 1 ..]);
        }
    }
    return m;
}

/// stdout + stdin perezoso de un binario. El stdin se lee COMPLETO la primera
/// vez que se necesita (flujo pipeado/no interactivo) y luego se sirve por
/// líneas o por resto hasta EOF.
pub const CliIo = struct {
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    io: std.Io,
    out_buf: []u8,
    writer: std.Io.File.Writer,
    stdin_data: ?[]const u8 = null,
    stdin_pos: usize = 0,

    pub fn init(alloc: std.mem.Allocator) !*CliIo {
        const self = try alloc.create(CliIo);
        const th = try alloc.create(std.Io.Threaded);
        th.* = std.Io.Threaded.init(alloc, .{});
        const buf = try alloc.alloc(u8, 8192);
        const f = std.Io.File.stdout();
        self.* = .{
            .alloc = alloc,
            .threaded = th,
            .io = th.io(),
            .out_buf = buf,
            .writer = f.writer(th.io(), buf),
        };
        return self;
    }

    /// UN único writer persistente: cada File.Writer nuevo escribiría desde
    /// su propia posición 0 (escrituras posicionales) y se pisarían.
    pub fn write(self: *CliIo, bytes: []const u8) void {
        self.writer.interface.writeAll(bytes) catch return;
        self.writer.interface.flush() catch return;
    }

    pub fn print(self: *CliIo, comptime fmt: []const u8, args: anytype) void {
        self.writer.interface.print(fmt, args) catch return;
        self.writer.interface.flush() catch return;
    }

    fn ensureStdin(self: *CliIo) void {
        if (self.stdin_data != null) return;
        var rbuf: [8192]u8 = undefined;
        var in = std.Io.File.stdin();
        var r = in.reader(self.io, &rbuf);
        var data: std.ArrayList(u8) = .empty;
        while (true) {
            const n = r.interface.readSliceShort(&rbuf) catch break;
            if (n == 0) break;
            data.appendSlice(self.alloc, rbuf[0..n]) catch break;
        }
        self.stdin_data = data.items;
    }

    /// Siguiente línea de stdin sin el salto final; null en EOF.
    pub fn readLine(self: *CliIo) ?[]const u8 {
        self.ensureStdin();
        const data = self.stdin_data.?;
        if (self.stdin_pos >= data.len) return null;
        const rest = data[self.stdin_pos..];
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        self.stdin_pos += nl + 1;
        const line = std.mem.trimEnd(u8, rest[0..nl], "\r");
        return line;
    }

    /// Resto completo de stdin hasta EOF sin newlines finales.
    pub fn readRemaining(self: *CliIo) []const u8 {
        self.ensureStdin();
        const data = self.stdin_data.?;
        const rest = data[@min(self.stdin_pos, data.len)..];
        self.stdin_pos = data.len;
        return std.mem.trimEnd(u8, rest, "\r\n");
    }
};

/// Adaptadores IO para run.config / agents.interactive sobre CliIo.
pub fn cliReadLine(ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?[]const u8 {
    _ = alloc;
    const c: *CliIo = @ptrCast(@alignCast(ctx));
    return c.readLine();
}

pub fn cliWrite(ctx: *anyopaque, bytes: []const u8) void {
    const c: *CliIo = @ptrCast(@alignCast(ctx));
    c.write(bytes);
}

fn dupeZ(alloc: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const out = try alloc.allocSentinel(u8, s.len, 0);
    @memcpy(out, s);
    return out;
}

/// spawn + wait heredando stdio (config edit con $EDITOR).
pub fn spawnWait(alloc: std.mem.Allocator, argv: []const []const u8, env: *EnvMap) !u8 {
    var envp: std.ArrayList(?[*:0]const u8) = .empty;
    var it = env.iterator();
    while (it.next()) |e| {
        const printed = try std.fmt.allocPrint(alloc, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.* });
        try envp.append(alloc, (try dupeZ(alloc, printed)).ptr);
    }
    try envp.append(alloc, null);
    var argvz: std.ArrayList(?[*:0]const u8) = .empty;
    for (argv) |a| try argvz.append(alloc, (try dupeZ(alloc, a)).ptr);
    try argvz.append(alloc, null);
    var pid: std.c.pid_t = 0;
    const rc = std.c.posix_spawnp(&pid, argvz.items[0].?, null, null, @ptrCast(argvz.items.ptr), @ptrCast(envp.items.ptr));
    if (rc != 0) return error.SpawnFailed;
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    const code: u8 = @intCast(@as(u32, @intCast(status >> 8)) & 0xff);
    return code;
}

/// Argumentos del proceso como slice (via Args.Iterator).
pub fn collectArgs(alloc: std.mem.Allocator, args: std.process.Args) ![]const []const u8 {
    var it = std.process.Args.Iterator.init(args);
    var out: std.ArrayList([]const u8) = .empty;
    while (it.next()) |s| try out.append(alloc, s);
    return out.items;
}
