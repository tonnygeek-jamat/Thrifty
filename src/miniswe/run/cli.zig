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

/// stdout + stdin incremental de un binario. readLine() lee chunks de stdin
/// hasta encontrar '\n' o EOF (sin bloquear leyendo todo hasta EOF en TTY).
pub const CliIo = struct {
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    io: std.Io,
    out_buf: []u8,
    writer: std.Io.File.Writer,
    stdin_buf: std.ArrayList(u8) = .empty,
    stdin_pos: usize = 0,
    stdin_eof: bool = false,

    pub fn init(alloc: std.mem.Allocator) !*CliIo {
        const self = try alloc.create(CliIo);
        const th = try alloc.create(std.Io.Threaded);
        th.* = std.Io.Threaded.init(alloc, .{});
        const buf = try alloc.alloc(u8, 64 * 1024);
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

    /// Escribe tres tramos con un único flush (frame envuelto en ?2026h/?2026l).
    pub fn writeWrapped(self: *CliIo, prefix: []const u8, body: []const u8, suffix: []const u8) void {
        self.writer.interface.writeAll(prefix) catch return;
        self.writer.interface.writeAll(body) catch return;
        self.writer.interface.writeAll(suffix) catch return;
        self.writer.interface.flush() catch return;
    }

    pub fn print(self: *CliIo, comptime fmt: []const u8, args: anytype) void {
        self.writer.interface.print(fmt, args) catch return;
        self.writer.interface.flush() catch return;
    }

    fn readChunkFromStdin(self: *CliIo) bool {
        if (self.stdin_eof) return false;
        var buf: [4096]u8 = undefined;
        const n = std.posix.read(std.posix.STDIN_FILENO, &buf) catch {
            self.stdin_eof = true;
            return false;
        };
        if (n == 0) {
            self.stdin_eof = true;
            return false;
        }
        self.stdin_buf.appendSlice(self.alloc, buf[0..n]) catch return false;
        return true;
    }

    /// Siguiente línea de stdin sin el salto final; null en EOF.
    pub fn readLine(self: *CliIo) ?[]const u8 {
        while (true) {
            const avail = self.stdin_buf.items[self.stdin_pos..];
            if (std.mem.indexOfScalar(u8, avail, '\n')) |nl| {
                const line = std.mem.trimEnd(u8, avail[0..nl], "\r");
                self.stdin_pos += nl + 1;
                return line;
            }
            if (self.stdin_eof) {
                if (avail.len == 0) return null;
                const line = std.mem.trimEnd(u8, avail, "\r");
                self.stdin_pos = self.stdin_buf.items.len;
                return line;
            }
            if (!self.readChunkFromStdin() and !self.stdin_eof) return null;
        }
    }

    /// Resto completo de stdin hasta EOF sin newlines finales.
    pub fn readRemaining(self: *CliIo) []const u8 {
        while (!self.stdin_eof) {
            if (!self.readChunkFromStdin()) break;
        }
        const data = self.stdin_buf.items;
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
    if (argv.len == 0) return error.SpawnFailed;
    var envp: std.ArrayList(?[*:0]const u8) = .empty;
    defer envp.deinit(alloc);
    var env_strs: std.ArrayList([:0]u8) = .empty;
    defer {
        for (env_strs.items) |s| alloc.free(s);
        env_strs.deinit(alloc);
    }
    var it = env.iterator();
    while (it.next()) |e| {
        const printed = try std.fmt.allocPrint(alloc, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.* });
        defer alloc.free(printed);
        const z = try dupeZ(alloc, printed);
        try env_strs.append(alloc, z);
        try envp.append(alloc, z.ptr);
    }
    try envp.append(alloc, null);
    var argvz: std.ArrayList(?[*:0]const u8) = .empty;
    defer argvz.deinit(alloc);
    var arg_strs: std.ArrayList([:0]u8) = .empty;
    defer {
        for (arg_strs.items) |s| alloc.free(s);
        arg_strs.deinit(alloc);
    }
    for (argv) |a| {
        const z = try dupeZ(alloc, a);
        try arg_strs.append(alloc, z);
        try argvz.append(alloc, z.ptr);
    }
    try argvz.append(alloc, null);
    var pid: std.c.pid_t = 0;
    const rc = std.c.posix_spawnp(&pid, argvz.items[0].?, null, null, @ptrCast(argvz.items.ptr), @ptrCast(envp.items.ptr));
    if (rc != 0) return error.SpawnFailed;
    var status: c_int = 0;
    while (true) {
        const w = std.c.waitpid(pid, &status, 0);
        if (w == -1 and std.posix.errno(w) == .INTR) continue;
        if (w < 0) return error.WaitFailed;
        break;
    }
    const ustatus: u32 = @bitCast(status);
    if (std.posix.W.IFEXITED(ustatus)) return std.posix.W.EXITSTATUS(ustatus);
    if (std.posix.W.IFSIGNALED(ustatus)) {
        const sig: u32 = @backingInt(std.posix.W.TERMSIG(ustatus));
        return @intCast(@min(128 +| sig, 255));
    }
    return 1;
}

/// Argumentos del proceso como slice (via Args.Iterator).
pub fn collectArgs(alloc: std.mem.Allocator, args: std.process.Args) ![]const []const u8 {
    var it = std.process.Args.Iterator.init(args);
    var out: std.ArrayList([]const u8) = .empty;
    while (it.next()) |s| try out.append(alloc, s);
    return out.items;
}
