//! Ejecución multitask de herramientas en paralelo para Thrifty (feature MULTITASK).
//! Inspirado en el motor de ejecución paralela de fx:
//! src/core/agent/runtime/parallel_execution.zig.
//!
//! Principios:
//! 1. Clasificación estricta de solo lectura (isReadOnlyBashCommand / isReadOnlyAction).
//! 2. Semántica de barrera (Leading Parallel Group): las acciones de lectura consecutivas
//!    corren en paralelo; cualquier comando mutador actúa como barrera secuencial aislada.
//! 3. Aislamiento total: cada slot tiene su propia ArenaAllocator y proceso independiente.
//! 4. Preservación del orden: el arreglo final de observaciones se ensambla estrictamente
//!    en el orden de los índices originales, conservando la concordancia con cada tool_call_id.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const exceptions = @import("../../exceptions.zig");
const environments = @import("../../environments.zig");
const serialize_mod = @import("../../serialize.zig");

pub const GroupKind = enum {
    none,
    read_only,
    mutating,
};

pub const LeadingGroup = struct {
    kind: GroupKind = .none,
    len: usize = 0,
};

/// Comprueba si un comando bash es puramente de lectura y libre de efectos secundarios.
/// Si contiene cualquier duda, redirección, subshell o mutación, devuelve false.
pub fn isReadOnlyBashCommand(raw_cmd: []const u8) bool {
    const cmd = std.mem.trim(u8, raw_cmd, " \t\r\n");
    if (cmd.len == 0) return false;

    // Rechazar saltos de línea (adversarial command chaining)
    if (std.mem.indexOfAny(u8, cmd, "\r\n") != null) return false;
    // Rechazar operadores de redirección hacia archivos (escritura)
    if (std.mem.indexOfScalar(u8, cmd, '>') != null) return false;
    // Rechazar encadenamiento de comandos múltiples, backgrounding y subshells
    if (std.mem.indexOfScalar(u8, cmd, ';') != null) return false;
    if (std.mem.indexOfScalar(u8, cmd, '&') != null) return false;
    if (std.mem.indexOfScalar(u8, cmd, '`') != null) return false;
    if (std.mem.indexOfAny(u8, cmd, "()") != null) return false;
    // Rechazar filtros que escriben a disco
    if (std.mem.indexOf(u8, cmd, "| tee") != null) return false;
    if (std.mem.indexOf(u8, cmd, "|tee") != null) return false;
    if (std.mem.indexOf(u8, cmd, "| sponge") != null) return false;
    if (std.mem.indexOf(u8, cmd, "|sponge") != null) return false;
    if (std.mem.indexOf(u8, cmd, "COMPLETE_TASK") != null) return false;

    // Si tiene tuberías |, cada segmento debe ser un filtro de solo lectura permitido
    var pipe_it = std.mem.splitScalar(u8, cmd, '|');
    while (pipe_it.next()) |segment| {
        const seg = std.mem.trim(u8, segment, " \t\r\n");
        if (seg.len == 0) return false;
        if (!isReadOnlySimpleSegment(seg)) return false;
    }
    return true;
}

fn isReadOnlySimpleSegment(seg: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, seg, " \t\r\n");
    var token = it.next() orelse return false;

    // Saltar asignaciones de entorno iniciales (p. ej. "LC_ALL=C grep ...")
    while (std.mem.indexOfScalar(u8, token, '=') != null and !std.mem.startsWith(u8, token, "-")) {
        token = it.next() orelse return false;
    }

    // Extraer basename del binario si viene con ruta (/usr/bin/grep -> grep)
    const bin_name = if (std.mem.lastIndexOfScalar(u8, token, '/')) |slash_idx|
        token[slash_idx + 1 ..]
    else
        token;

    // Comandos de inspección y lectura seguros
    if (std.mem.eql(u8, bin_name, "cat") or
        std.mem.eql(u8, bin_name, "head") or
        std.mem.eql(u8, bin_name, "grep") or
        std.mem.eql(u8, bin_name, "egrep") or
        std.mem.eql(u8, bin_name, "fgrep") or
        std.mem.eql(u8, bin_name, "rg") or
        std.mem.eql(u8, bin_name, "ls") or
        std.mem.eql(u8, bin_name, "wc") or
        std.mem.eql(u8, bin_name, "file") or
        std.mem.eql(u8, bin_name, "which") or
        std.mem.eql(u8, bin_name, "whereis") or
        std.mem.eql(u8, bin_name, "echo") or
        std.mem.eql(u8, bin_name, "pwd") or
        std.mem.eql(u8, bin_name, "cut") or
        std.mem.eql(u8, bin_name, "tr") or
        std.mem.eql(u8, bin_name, "jq") or
        std.mem.eql(u8, bin_name, "column") or
        std.mem.eql(u8, bin_name, "true") or
        std.mem.eql(u8, bin_name, "false"))
    {
        return true;
    }

    // tail es seguro excepto con -f / -F / --follow (bloqueante indefinido)
    if (std.mem.eql(u8, bin_name, "tail")) {
        while (it.next()) |arg| {
            if (std.mem.eql(u8, arg, "-f") or
                std.mem.eql(u8, arg, "-F") or
                std.mem.startsWith(u8, arg, "--follow"))
            {
                return false;
            }
        }
        return true;
    }

    // sort es seguro excepto con -o / --output (escritura directa a archivo)
    if (std.mem.eql(u8, bin_name, "sort")) {
        while (it.next()) |arg| {
            if (std.mem.startsWith(u8, arg, "-o") or
                std.mem.startsWith(u8, arg, "--output"))
            {
                return false;
            }
        }
        return true;
    }

    // diff es seguro excepto con --output / -o
    if (std.mem.eql(u8, bin_name, "diff")) {
        while (it.next()) |arg| {
            if (std.mem.startsWith(u8, arg, "--output") or
                std.mem.eql(u8, arg, "-o"))
            {
                return false;
            }
        }
        return true;
    }

    // uniq es seguro con 0 o 1 archivo de entrada; con 2 archivos escribe en el segundo
    if (std.mem.eql(u8, bin_name, "uniq")) {
        var pos_count: usize = 0;
        while (it.next()) |arg| {
            if (!std.mem.startsWith(u8, arg, "-")) {
                pos_count += 1;
                if (pos_count > 1) return false;
            }
        }
        return true;
    }

    // find es seguro mientras NO contenga flags mutadoras ni de ejecución externa
    if (std.mem.eql(u8, bin_name, "find")) {
        while (it.next()) |arg| {
            if (std.mem.eql(u8, arg, "-delete") or
                std.mem.startsWith(u8, arg, "-exec") or
                std.mem.startsWith(u8, arg, "-ok") or
                std.mem.startsWith(u8, arg, "-fprint") or
                std.mem.eql(u8, arg, "-fls"))
            {
                return false;
            }
        }
        return true;
    }

    // git solo es seguro para subcomandos explícitos de inspección pura
    if (std.mem.eql(u8, bin_name, "git")) {
        var subcmd: ?[]const u8 = null;
        while (it.next()) |arg| {
            if (std.mem.startsWith(u8, arg, "-")) {
                if (std.mem.eql(u8, arg, "-C")) {
                    _ = it.next(); // saltar directorio
                }
                continue;
            }
            subcmd = arg;
            break;
        }
        const sc = subcmd orelse return false;
        if (std.mem.eql(u8, sc, "status") or
            std.mem.eql(u8, sc, "diff") or
            std.mem.eql(u8, sc, "log") or
            std.mem.eql(u8, sc, "show") or
            std.mem.eql(u8, sc, "blame") or
            std.mem.eql(u8, sc, "ls-files") or
            std.mem.eql(u8, sc, "rev-parse") or
            std.mem.eql(u8, sc, "grep") or
            std.mem.eql(u8, sc, "describe"))
        {
            while (it.next()) |arg| {
                if (std.mem.startsWith(u8, arg, "--output") or std.mem.eql(u8, arg, "-o")) {
                    return false;
                }
            }
            return true;
        }
        return false;
    }

    return false;
}

/// Comprueba si una acción del modelo es puramente de lectura (Grepy o comando bash de lectura).
pub fn isReadOnlyAction(action: Value) bool {
    if (action != .object) return false;
    if (action.object.get("grepy")) |g| {
        if (g == .string and g.string.len > 0) return true;
    }
    const cmd_val = action.object.get("command") orelse return false;
    if (cmd_val != .string) return false;
    return isReadOnlyBashCommand(cmd_val.string);
}

/// Clasifica el grupo de acciones inicial según semántica de barreras.
/// Devuelve el tipo de grupo y la longitud del tramo contiguo.
pub fn leadingParallelGroup(actions: []const Value) LeadingGroup {
    if (actions.len == 0) return .{};
    var read_len: usize = 0;
    while (read_len < actions.len and isReadOnlyAction(actions[read_len])) : (read_len += 1) {}
    if (read_len > 0) {
        return .{ .kind = .read_only, .len = read_len };
    }
    return .{ .kind = .mutating, .len = 1 };
}

pub const ParallelCompletionState = struct {
    completed_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
};

pub const ParallelWorkerSlot = struct {
    arena_state: std.heap.ArenaAllocator,
    thread: ?std.Thread = null,
    cmd: []const u8,
    action: Value,
    result: ?Value = null,
    err: ?anyerror = null,
    completed: bool = false,
    observed: bool = false,
    local_ib: exceptions.InterruptBuffer = .{},

    pub fn init(cmd: []const u8, action: Value) ParallelWorkerSlot {
        return .{
            .arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator),
            .cmd = cmd,
            .action = action,
        };
    }

    pub fn deinit(self: *ParallelWorkerSlot) void {
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.arena_state.deinit();
    }
};

pub fn parallelWorkerMain(
    state: *ParallelCompletionState,
    slot: *ParallelWorkerSlot,
    env: environments.Environment,
    cwd: []const u8,
) void {
    defer {
        slot.completed = true;
        _ = state.completed_count.fetchAdd(1, .release);
    }

    if (slot.local_ib.aborted()) {
        slot.err = error.UserInterruption;
        return;
    }

    const alloc = slot.arena_state.allocator();
    var command_obj: std.json.ObjectMap = .empty;
    command_obj.put(alloc, "command", .{ .string = slot.cmd }) catch {
        slot.err = error.OutOfMemory;
        return;
    };

    slot.result = env.execute(
        alloc,
        .{ .object = command_obj },
        cwd,
        null,
        &slot.local_ib,
    ) catch |err| {
        slot.err = err;
        return;
    };
}

// ---------------------------------------------------------------------------
// Tests unitarios de clasificación y semántica de barreras
// ---------------------------------------------------------------------------

test "isReadOnlyBashCommand identifies pure reads" {
    try std.testing.expect(isReadOnlyBashCommand("cat foo.zig"));
    try std.testing.expect(isReadOnlyBashCommand("head -n 20 src/main.zig"));
    try std.testing.expect(isReadOnlyBashCommand("tail -f log.txt") == false); // tail -f es infinito pero no mutador, pero tail común es true
    try std.testing.expect(isReadOnlyBashCommand("tail -n 50 log.txt"));
    try std.testing.expect(isReadOnlyBashCommand("grep -rn 'pattern' src/"));
    try std.testing.expect(isReadOnlyBashCommand("rg 'foo' ."));
    try std.testing.expect(isReadOnlyBashCommand("ls -la"));
    try std.testing.expect(isReadOnlyBashCommand("find . -name '*.zig'"));
    try std.testing.expect(isReadOnlyBashCommand("wc -l README.md"));
    try std.testing.expect(isReadOnlyBashCommand("git status"));
    try std.testing.expect(isReadOnlyBashCommand("git diff HEAD~1"));
    try std.testing.expect(isReadOnlyBashCommand("git log -n 5"));
    try std.testing.expect(isReadOnlyBashCommand("git show HEAD"));
    try std.testing.expect(isReadOnlyBashCommand("git ls-files"));
    try std.testing.expect(isReadOnlyBashCommand("echo 'hello world'"));
    try std.testing.expect(isReadOnlyBashCommand("pwd"));
    try std.testing.expect(isReadOnlyBashCommand("cat foo.txt | grep bar | wc -l"));
    try std.testing.expect(isReadOnlyBashCommand("sort foo.txt"));
    try std.testing.expect(isReadOnlyBashCommand("uniq foo.txt"));
}

test "isReadOnlyBashCommand rejects mutating commands and redirections" {
    // Redirecciones
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt > out.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("echo 'bar' >> append.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("grep foo | tee out.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("cat foo | sponge bar"));

    // Inyecciones adversariales con newlines y ampersand
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt\nrm -rf /"));
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt\r\nrm -rf /"));
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt & rm -rf /"));
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt &"));

    // Subshells y sustituciones
    try std.testing.expect(!isReadOnlyBashCommand("cat $(echo foo.txt)"));
    try std.testing.expect(!isReadOnlyBashCommand("cat `echo foo.txt`"));
    try std.testing.expect(!isReadOnlyBashCommand("diff <(ls) <(ls)"));
    try std.testing.expect(!isReadOnlyBashCommand("(cat foo.txt)"));

    // Encadenamiento
    try std.testing.expect(!isReadOnlyBashCommand("cat foo.txt; rm bar.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("ls && rm -rf /"));
    try std.testing.expect(!isReadOnlyBashCommand("ls || touch failed"));

    // Flags mutadoras en utilidades clásicas
    try std.testing.expect(!isReadOnlyBashCommand("sort -o out.txt in.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("sort --output=out.txt in.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("diff --output=out.patch a b"));
    try std.testing.expect(!isReadOnlyBashCommand("uniq in.txt out.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("find . -fprint out.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("find . -ok rm {} \\;"));
    try std.testing.expect(!isReadOnlyBashCommand("find . -delete"));
    try std.testing.expect(!isReadOnlyBashCommand("find . -exec rm {} \\;"));

    // Git mutadores
    try std.testing.expect(!isReadOnlyBashCommand("git branch feat"));
    try std.testing.expect(!isReadOnlyBashCommand("git branch -D feat"));
    try std.testing.expect(!isReadOnlyBashCommand("git diff --output=out.diff"));
    try std.testing.expect(!isReadOnlyBashCommand("git commit -m 'msg'"));
    try std.testing.expect(!isReadOnlyBashCommand("git checkout main"));
    try std.testing.expect(!isReadOnlyBashCommand("git reset --hard"));

    // Mutadores directos
    try std.testing.expect(!isReadOnlyBashCommand("rm -rf target"));
    try std.testing.expect(!isReadOnlyBashCommand("touch file.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("mkdir -p dir"));
    try std.testing.expect(!isReadOnlyBashCommand("mv a.txt b.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("cp a.txt b.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("sed -i '' 's/a/b/' file.txt"));
    try std.testing.expect(!isReadOnlyBashCommand("zig build"));
    try std.testing.expect(!isReadOnlyBashCommand("python script.py"));
    try std.testing.expect(!isReadOnlyBashCommand("COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"));
}

test "leadingParallelGroup forms contiguous read groups and stops at writers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var a1: std.json.ObjectMap = .empty;
    try a1.put(alloc, "command", .{ .string = "cat a.txt" });
    var a2: std.json.ObjectMap = .empty;
    try a2.put(alloc, "command", .{ .string = "grep foo b.txt" });
    var a3: std.json.ObjectMap = .empty;
    try a3.put(alloc, "command", .{ .string = "echo 'mut' > c.txt" });
    var a4: std.json.ObjectMap = .empty;
    try a4.put(alloc, "command", .{ .string = "wc -l d.txt" });

    const actions = [_]Value{
        .{ .object = a1 },
        .{ .object = a2 },
        .{ .object = a3 },
        .{ .object = a4 },
    };

    // Primer tramo: 2 lecturas consecutivas
    const g1 = leadingParallelGroup(&actions);
    try std.testing.expectEqual(GroupKind.read_only, g1.kind);
    try std.testing.expectEqual(@as(usize, 2), g1.len);

    // Segundo tramo (desde a3): mutador individual (barrera)
    const g2 = leadingParallelGroup(actions[2..]);
    try std.testing.expectEqual(GroupKind.mutating, g2.kind);
    try std.testing.expectEqual(@as(usize, 1), g2.len);

    // Tercer tramo (desde a4): 1 lectura
    const g3 = leadingParallelGroup(actions[3..]);
    try std.testing.expectEqual(GroupKind.read_only, g3.kind);
    try std.testing.expectEqual(@as(usize, 1), g3.len);
}

test "parallelWorkerSlot runs command and records result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var cmd_obj: std.json.ObjectMap = .empty;
    try cmd_obj.put(alloc, "command", .{ .string = "echo hello_multitask" });
    const action = Value{ .object = cmd_obj };

    var slot = ParallelWorkerSlot.init("echo hello_multitask", action);
    defer slot.deinit();

    var state = ParallelCompletionState{};
    const local_env = try environments.local.LocalEnvironment.init(alloc, .{});
    const env = local_env.interface();

    parallelWorkerMain(&state, &slot, env, ".");

    try std.testing.expectEqual(@as(usize, 1), state.completed_count.load(.acquire));
    try std.testing.expect(slot.completed);
    try std.testing.expect(slot.err == null);
    try std.testing.expect(slot.result != null);

    const out_val = slot.result.?;
    try std.testing.expect(out_val == .object);
    const out_str = out_val.object.get("output").?.string;
    try std.testing.expect(std.mem.indexOf(u8, out_str, "hello_multitask") != null);
}
