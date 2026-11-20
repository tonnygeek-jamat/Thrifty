//! CONTRATO unit:local-env — clon exacto de minisweagent/environments/local.py:
//! ejecución de comandos bash vía shell (/bin/sh -c), env fusionado (host | config),
//! cwd (arg > config > getcwd), timeout con kill del grupo de proceso y captura
//! de salida parcial, y detección de COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;
const local = miniswe.environments.local;

fn cmd(alloc: std.mem.Allocator, command: []const u8) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", std.json.Value{ .string = command });
    return .{ .object = o };
}

test "execute: echo con rc 0, stdout exacto y exception_info vacía" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try local.LocalEnvironment.init(a, .{});
    const out = try env.execute(a, try cmd(a, "echo hello"), "", null, &exceptions.InterruptBuffer{});
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"output":"hello\n","returncode":0,"exception_info":""}
    ), out);
}

test "execute: el comando corre en un shell (&&, variables)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try local.LocalEnvironment.init(a, .{});
    const out = try env.execute(a, try cmd(a, "echo a && echo b"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expectEqualStrings("a\nb\n", helpers.str(out.object.get("output").?));
    // variables de entorno del host visibles (HOME siempre está en macOS/linux)
    const out2 = try env.execute(a, try cmd(a, "echo ${HOME:+set}"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expectEqualStrings("set\n", helpers.str(out2.object.get("output").?));
}

test "execute: stderr se fusiona con stdout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try local.LocalEnvironment.init(a, .{});
    const out = try env.execute(a, try cmd(a, "echo err-msg 1>&2"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expectEqual(@as(i64, 0), helpers.i64v(out.object.get("returncode").?));
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(out.object.get("output").?), "err-msg") != null);
}

test "execute: código de salida distinto de cero se reporta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try local.LocalEnvironment.init(a, .{});
    const out = try env.execute(a, try cmd(a, "exit 3"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expectEqual(@as(i64, 3), helpers.i64v(out.object.get("returncode").?));
    try std.testing.expectEqualStrings("", helpers.str(out.object.get("exception_info").?));
}

test "execute: config.env pisa al entorno del host" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try local.LocalEnvironment.init(a, .{
        .env = try helpers.parseJson(a, "{\"MSWEA_TEST_VAR\":\"de_config\"}"),
    });
    const out = try env.execute(a, try cmd(a, "echo $MSWEA_TEST_VAR"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expectEqualStrings("de_config\n", helpers.str(out.object.get("output").?));
}

test "execute: cwd por argumento y por config; default = getcwd" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    const env = try local.LocalEnvironment.init(a, .{});
    const out = try env.execute(a, try cmd(a, "pwd"), rel, null, &exceptions.InterruptBuffer{});
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trim(u8, helpers.str(out.object.get("output").?), "\n"), rel));

    const env2 = try local.LocalEnvironment.init(a, .{ .cwd = rel });
    const out2 = try env2.execute(a, try cmd(a, "pwd"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trim(u8, helpers.str(out2.object.get("output").?), "\n"), rel));

    const out3 = try env.execute(a, try cmd(a, "pwd"), "", null, &exceptions.InterruptBuffer{});
    try std.testing.expect(helpers.str(out3.object.get("output").?).len > 0);
}

test "execute: timeout mata el proceso y reporta TimeoutExpired" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try local.LocalEnvironment.init(a, .{ .timeout = 1 });
    var ib = exceptions.InterruptBuffer{};
    const out = try env.execute(a, try cmd(a, "sleep 5"), "", null, &ib);
    try std.testing.expectEqual(@as(i64, -1), helpers.i64v(out.object.get("returncode").?));
    const exc = helpers.str(out.object.get("exception_info").?);
    try std.testing.expect(std.mem.indexOf(u8, exc, "An error occurred while executing the command:") != null);
    try std.testing.expect(std.mem.indexOf(u8, exc, "timed out") != null);
    const extra = out.object.get("extra").?;
    try std.testing.expectEqualStrings("TimeoutExpired", helpers.str(extra.object.get("exception_type").?));
}

test "execute: timeout captura salida parcial" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try local.LocalEnvironment.init(a, .{ .timeout = 1 });
    var ib = exceptions.InterruptBuffer{};
    const out = try env.execute(a, try cmd(a, "echo $((111*9)); sleep 10"), "", null, &ib);
    try std.testing.expectEqual(@as(i64, -1), helpers.i64v(out.object.get("returncode").?));
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(out.object.get("output").?), "999") != null);
}

test "execute: timeout mata a los hijos del shell (kill del grupo, start_new_session)" {
    // espejo de test_local.py::test_local_environment_timeout_kills_child_process:
    // cada comando corre en sesión nueva (local.py:84) y al expirar el timeout
    // se mata el GRUPO completo (local.py:89 os.killpg SIGKILL), sin huérfanos.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const pid_file = try std.fmt.allocPrint(a, "{s}/child.pid", .{tmp_abs});

    const env = try local.LocalEnvironment.init(a, .{ .timeout = 1 });
    var ib = exceptions.InterruptBuffer{};
    const command = try std.fmt.allocPrint(a, "sleep 30 & echo $! > {s}; sleep 30", .{pid_file});
    const out = try env.execute(a, try cmd(a, command), "", null, &ib);
    try std.testing.expectEqual(@as(i64, -1), helpers.i64v(out.object.get("returncode").?));

    // el pid del hijo quedó escrito ANTES del timeout
    var child_pid: i32 = 0;
    var found = false;
    var tries: usize = 0;
    while (tries < 50 and !found) : (tries += 1) {
        if (helpers.fileExists(a, pid_file)) {
            const txt = std.mem.trim(u8, try helpers.readFileAlloc(a, pid_file), " \n\r\t");
            if (txt.len > 0) {
                child_pid = try std.fmt.parseInt(i32, txt, 10);
                found = true;
            }
        }
        {
            var t = std.Io.Threaded.init(a, .{});
            std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(100), .awake) catch {};
        }
    }
    try std.testing.expect(found);

    // el hijo debe estar MUERTO cuando execute devuelve: kill(pid, 0) falla
    var exited = false;
    tries = 0;
    while (tries < 50 and !exited) : (tries += 1) {
        if (std.posix.kill(child_pid, @fromBackingInt(@intCast(0)))) |_| {
            {
                var t = std.Io.Threaded.init(a, .{});
                std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(100), .awake) catch {};
            }
        } else |_| {
            exited = true;
        }
    }
    if (!exited) {
        // no dejar huérfanos si el clon incumple el contrato
        std.posix.kill(child_pid, std.posix.SIG.KILL) catch {};
    }
    try std.testing.expect(exited);
}

test "checkFinished: marcador completo + rc 0 -> Submitted con el resto como submission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ib = exceptions.InterruptBuffer{};
    const output = try helpers.parseJson(a,
        \\{"output":"COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\nTask completed successfully\n","returncode":0,"exception_info":""}
    );
    try std.testing.expect(try local.LocalEnvironment.checkFinished(a, output, &ib));
    const interrupt = ib.take().?;
    try std.testing.expect(interrupt.err == error.Submitted);
    try helpers.expectJsonEq(try exceptions.submittedMessage(a, "Task completed successfully\n"), interrupt.messages[0]);
}

test "checkFinished: lstrip del output; el marcador debe ser la primera línea" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ib = exceptions.InterruptBuffer{};
    const output = try helpers.parseJson(a,
        \\{"output":"\n   COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\nTask\n","returncode":0,"exception_info":""}
    );
    try std.testing.expect(try local.LocalEnvironment.checkFinished(a, output, &ib));
    try std.testing.expectEqualStrings("Task\n", helpers.str(ib.take().?.messages[0].object.get("extra").?.object.get("submission").?));

    var ib2 = exceptions.InterruptBuffer{};
    const output2 = try helpers.parseJson(a,
        \\{"output":"echo hi\nCOMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\n","returncode":0,"exception_info":""}
    );
    try std.testing.expect(!try local.LocalEnvironment.checkFinished(a, output2, &ib2));
}

test "checkFinished: rc != 0 con marcador NO envía Submitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ib = exceptions.InterruptBuffer{};
    const output = try helpers.parseJson(a,
        \\{"output":"COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\nalgo\n","returncode":1,"exception_info":""}
    );
    try std.testing.expect(!try local.LocalEnvironment.checkFinished(a, output, &ib));
}

test "checkFinished: output vacío no envía Submitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ib = exceptions.InterruptBuffer{};
    const output = try helpers.parseJson(a, "{\"output\":\"\",\"returncode\":0,\"exception_info\":\"\"}");
    try std.testing.expect(!try local.LocalEnvironment.checkFinished(a, output, &ib));
}

test "getTemplateVars: config dump + uname (system/node/release/version/machine) + os.environ" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try local.LocalEnvironment.init(a, .{ .timeout = 7 });
    const vars = try env.getTemplateVars(a);
    try std.testing.expectEqual(@as(i64, 7), helpers.i64v(vars.object.get("timeout").?));
    try std.testing.expect(vars.object.get("cwd") != null);
    try std.testing.expect(vars.object.get("env") != null);
    for ([_][]const u8{ "system", "node", "release", "version", "machine" }) |k| {
        const v = vars.object.get(k) orelse return error.MissingUnameKey;
        try std.testing.expect(helpers.str(v).len > 0);
    }
    // os.environ fusionado (HOME está en el entorno del proceso)
    try std.testing.expect(vars.object.get("HOME") != null);
}

test "la herencia del host no expone credenciales del usuario" {
    const env = @import("miniswe").environments.local;
    try std.testing.expect(env.isSensitiveHostEnvKey("GITHUB_TOKEN"));
    try std.testing.expect(env.isSensitiveHostEnvKey("OPENAI_API_KEY"));
    try std.testing.expect(env.isSensitiveHostEnvKey("AWS_ACCESS_KEY_ID"));
    try std.testing.expect(env.isSensitiveHostEnvKey("AWS_SESSION_TOKEN"));
    try std.testing.expect(env.isSensitiveHostEnvKey("KIMI_API_KEY"));
    try std.testing.expect(!env.isSensitiveHostEnvKey("PATH"));
    try std.testing.expect(!env.isSensitiveHostEnvKey("HOME"));
    try std.testing.expect(!env.isSensitiveHostEnvKey("SSH_AUTH_SOCK"));
}

test "serialize: environment_type completo estilo Python y config dump" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try local.LocalEnvironment.init(a, .{});
    const s = try env.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.environments.local.LocalEnvironment",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("environment_type").?),
    );
    const ec = s.object.get("info").?.object.get("config").?.object.get("environment").?;
    try std.testing.expectEqualStrings("", helpers.str(ec.object.get("cwd").?));
    try std.testing.expectEqual(@as(i64, 30), helpers.i64v(ec.object.get("timeout").?));
    try helpers.expectJsonEq(try helpers.parseJson(a, "{}"), ec.object.get("env").?);
}

test "procrun: LiveProgress mide salida, subproceso activo y copyFirstLivePath prefiere foreground" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const procrun = miniswe.procrun;

    var bg_abort = std.atomic.Value(bool).init(false);
    const Bg = struct {
        abort: *const std.atomic.Value(bool),
        fn run(flag: *const std.atomic.Value(bool)) void {
            var empty = [_]?[*:0]const u8{null};
            var ba = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer ba.deinit();
            _ = procrun.runSessionAbortableOpts(ba.allocator(), &.{ "/bin/sh", "-c", "sleep 2" }, "", &empty, 5, true, .{
                .abort = flag,
                .role = .background,
            }) catch {};
        }
    };
    const bg_th = try std.Thread.spawn(.{}, Bg.run, .{&bg_abort});
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    defer {
        bg_abort.store(true, .release);
        bg_th.join();
    }

    var wait_bg: usize = 0;
    while (procrun.liveGroupCount() == 0 and wait_bg < 100) : (wait_bg += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    var bg_path_buf: [96]u8 = undefined;
    const bg_path = try a.dupe(u8, procrun.copyFirstLivePath(&bg_path_buf).?);

    var lp = procrun.LiveProgress{};
    var fg_abort = std.atomic.Value(bool).init(false);
    const Fg = struct {
        progress: *procrun.LiveProgress,
        abort: *const std.atomic.Value(bool),
        fn run(self: @This()) void {
            var empty = [_]?[*:0]const u8{null};
            var fa = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer fa.deinit();
            _ = procrun.runSessionAbortableOpts(
                fa.allocator(),
                &.{ "/bin/sh", "-c", "printf 'linea-uno\\n' && python3 -c 'import time; time.sleep(0.8)'" },
                "",
                &empty,
                5,
                true,
                .{ .abort = self.abort, .progress = self.progress, .role = .foreground },
            ) catch {};
        }
    };
    const fg_th = try std.Thread.spawn(.{}, Fg.run, .{Fg{ .progress = &lp, .abort = &fg_abort }});
    var fg_joined = false;
    defer if (!fg_joined) {
        fg_abort.store(true, .release);
        fg_th.join();
    };

    var observed = lp.snapshot();
    var fg_selected: []const u8 = "";
    var polls: usize = 0;
    while (polls < 60) : (polls += 1) {
        observed = lp.snapshot();
        var sel_buf: [96]u8 = undefined;
        if (procrun.copyFirstLivePath(&sel_buf)) |sel| {
            if (!std.mem.eql(u8, sel, bg_path)) {
                fg_selected = try a.dupe(u8, sel);
                if (observed.output_bytes >= 10 and observed.childName().len > 0) break;
            }
        }
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(25), .awake) catch {};
    }

    try std.testing.expect(observed.active);
    try std.testing.expect(observed.pid > 0);
    try std.testing.expect(observed.output_bytes >= 10);
    try std.testing.expect(fg_selected.len > 0);
    try std.testing.expectEqualStrings(observed.outPath(), fg_selected);
    try std.testing.expect(!std.mem.eql(u8, fg_selected, bg_path));
    try std.testing.expect(observed.childName().len > 0);

    fg_th.join();
    fg_joined = true;
    try std.testing.expect(!lp.snapshot().active);
    bg_abort.store(true, .release);
}
