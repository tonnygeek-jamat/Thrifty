//! CONTRATO unit:agent-interactive — clon exacto de minisweagent/agents/interactive.py
//! (modos human/confirm/yolo, comandos /u /c /y /m /h, whitelist de acciones,
//! confirmación de ejecución y de salida, nuevos límites en LimitsExceeded,
//! manejo de Ctrl-C). IO scripteada e inyectable.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;
const test_models = miniswe.models.test_models;
const local = miniswe.environments.local;
const interactive = miniswe.agents.interactive;

/// IO scripteada: entradas fijas + captura de lo escrito.
const ScriptIO = struct {
    alloc: std.mem.Allocator,
    inputs: []const []const u8,
    idx: usize = 0,
    written: std.ArrayList(u8) = .empty,
    interactive: bool = true,

    fn readLine(ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?[]const u8 {
        const self: *ScriptIO = @ptrCast(@alignCast(ctx));
        if (self.idx >= self.inputs.len) return null;
        defer self.idx += 1;
        return try alloc.dupe(u8, self.inputs[self.idx]);
    }

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *ScriptIO = @ptrCast(@alignCast(ctx));
        self.written.appendSlice(self.alloc, bytes) catch {};
    }

    fn io(self: *ScriptIO) interactive.IO {
        return .{ .ctx = self, .readLine = readLine, .write = write, .interactive = self.interactive };
    }
};

fn oneAction(alloc: std.mem.Allocator, command: []const u8) !std.json.Value {
    var arr = std.json.Array.init(alloc);
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", .{ .string = command });
    try arr.append(.{ .object = o });
    return .{ .array = arr };
}

fn textModel(alloc: std.mem.Allocator, spec: []const [2][]const u8) !*test_models.DeterministicModel {
    var outs = std.json.Array.init(alloc);
    for (spec) |pair| {
        try outs.append(try test_models.makeOutput(alloc, pair[0], try oneAction(alloc, pair[1]), 1.0));
    }
    return test_models.DeterministicModel.init(alloc, .{ .outputs = outs.items });
}

fn raiseOutput(alloc: std.mem.Allocator, err_name: []const u8) !std.json.Value {
    var spec: std.json.ObjectMap = .empty;
    try spec.put(alloc, "error", .{ .string = err_name });
    var raise_action: std.json.ObjectMap = .empty;
    try raise_action.put(alloc, "raise", .{ .object = spec });
    var acts = std.json.Array.init(alloc);
    try acts.append(.{ .object = raise_action });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = acts });
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "role", .{ .string = "assistant" });
    try o.put(alloc, "content", .{ .string = err_name });
    try o.put(alloc, "extra", .{ .object = extra });
    return .{ .object = o };
}

fn makeAgent(alloc: std.mem.Allocator, model: anytype, cfg: interactive.InteractiveConfig, io: *ScriptIO) !*interactive.InteractiveAgent {
    const env = try local.LocalEnvironment.init(alloc, .{});
    return interactive.InteractiveAgent.init(alloc, model.interface(), env.interface(), cfg, io.io());
}

fn baseCfg() interactive.InteractiveConfig {
    return .{ .system_template = "SYS", .instance_template = "Task: {{task}}", .cost_limit = 10.0 };
}

const SUBMIT = "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'done'";

// ---------- config y modos ----------

test "MODE_COMMANDS: /u human, /c confirm, /y yolo (bidireccional)" {
    try std.testing.expectEqual(interactive.Mode.human, interactive.modeCommandFor("/u").?);
    try std.testing.expectEqual(interactive.Mode.confirm, interactive.modeCommandFor("/c").?);
    try std.testing.expectEqual(interactive.Mode.yolo, interactive.modeCommandFor("/y").?);
    try std.testing.expect(interactive.modeCommandFor("/x") == null);
    try std.testing.expect(interactive.modeCommandFor("texto") == null);
    try std.testing.expectEqualStrings("/u", interactive.commandForMode(.human));
    try std.testing.expectEqualStrings("/c", interactive.commandForMode(.confirm));
    try std.testing.expectEqualStrings("/y", interactive.commandForMode(.yolo));
}

test "InteractiveConfig defaults + fromValue + dump (10 claves)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dflt = interactive.InteractiveConfig{};
    try std.testing.expectEqual(interactive.Mode.confirm, dflt.mode);
    try std.testing.expectEqual(@as(usize, 0), dflt.whitelist_actions.len);
    try std.testing.expect(dflt.confirm_exit);

    const v = try helpers.parseJson(a,
        \\{"mode":"yolo","whitelist_actions":["^ls","^git status"],"confirm_exit":false,
        \\ "system_template":"S","cost_limit":1.5}
    );
    const cfg = try interactive.InteractiveConfig.fromValue(a, v);
    try std.testing.expectEqual(interactive.Mode.yolo, cfg.mode);
    try std.testing.expectEqual(@as(usize, 2), cfg.whitelist_actions.len);
    try std.testing.expectEqualStrings("^ls", cfg.whitelist_actions[0]);
    try std.testing.expect(!cfg.confirm_exit);
    try std.testing.expectEqual(@as(f64, 1.5), cfg.cost_limit);

    const dump = try cfg.dump(a);
    try std.testing.expectEqualStrings("yolo", helpers.str(dump.object.get("mode").?));
    try std.testing.expectEqualStrings("S", helpers.str(dump.object.get("system_template").?));
    try std.testing.expect(!helpers.boolv(dump.object.get("confirm_exit").?));
    try std.testing.expectEqual(@as(i64, 3), helpers.i64v(dump.object.get("max_consecutive_format_errors").?));
}

test "shouldAskConfirmation: yolo/human nunca; confirm salvo whitelist (regex anclado)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});

    var io_yolo = ScriptIO{ .alloc = a, .inputs = &.{} };
    const yolo = try makeAgent(a, model, blk: {
        var c = baseCfg();
        c.mode = .yolo;
        break :blk c;
    }, &io_yolo);
    try std.testing.expect(!try yolo.shouldAskConfirmation("rm -rf /"));

    var io_human = ScriptIO{ .alloc = a, .inputs = &.{} };
    const human = try makeAgent(a, model, blk: {
        var c = baseCfg();
        c.mode = .human;
        break :blk c;
    }, &io_human);
    try std.testing.expect(!try human.shouldAskConfirmation("rm -rf /"));

    const wl = &[_][]const u8{"^ls"};
    var io_confirm = ScriptIO{ .alloc = a, .inputs = &.{} };
    const confirm = try makeAgent(a, model, blk: {
        var c = baseCfg();
        c.whitelist_actions = wl;
        break :blk c;
    }, &io_confirm);
    try std.testing.expect(try confirm.shouldAskConfirmation("rm -rf /"));
    try std.testing.expect(!try confirm.shouldAskConfirmation("ls -la"));
    try std.testing.expect(try confirm.shouldAskConfirmation("git status")); // no matchea ^ls -> pide confirmacion (como Python)
}

// ---------- promptAndHandleSlashCommands ----------

test "/h imprime la ayuda y repregunta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{ "/h", "continuar" } };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    const out = try agent.promptAndHandleSlashCommands(a, "> ");
    try std.testing.expectEqualStrings("continuar", out);
    const w = io.written.items;
    try std.testing.expect(std.mem.indexOf(u8, w, "Current mode: confirm") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "/y to switch to yolo mode") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "/c to switch to confirmation mode") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "/u to switch to human mode") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "/m to enter multiline comment") != null);
}

test "comando de modo cambia el modo y devuelve el comando" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{"/y"} };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    const out = try agent.promptAndHandleSlashCommands(a, "> ");
    try std.testing.expectEqualStrings("/y", out);
    try std.testing.expectEqual(interactive.Mode.yolo, agent.config.mode);
    try std.testing.expect(std.mem.indexOf(u8, io.written.items, "Switched to yolo mode.") != null);
}

test "comando de modo cuando ya estás en ese modo: 'Already in ...' y repregunta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{ "/c", "seguir" } };
    const agent = try makeAgent(a, model, baseCfg(), &io); // ya está en confirm
    const out = try agent.promptAndHandleSlashCommands(a, "> ");
    try std.testing.expectEqualStrings("seguir", out);
    try std.testing.expect(std.mem.indexOf(u8, io.written.items, "Already in confirm mode.") != null);
}

test "entrada normal se devuelve tal cual" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{"revisa los logs"} };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    try std.testing.expectEqualStrings("revisa los logs", try agent.promptAndHandleSlashCommands(a, "> "));
}

// ---------- confirmación de ejecución ----------

test "askConfirmationOrInterrupt: Enter o /y confirman" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io1 = ScriptIO{ .alloc = a, .inputs = &.{""} };
    const agent1 = try makeAgent(a, model, baseCfg(), &io1);
    try agent1.askConfirmationOrInterrupt(a, &.{"echo dangerous"});
    var io2 = ScriptIO{ .alloc = a, .inputs = &.{"/y"} };
    const agent2 = try makeAgent(a, model, baseCfg(), &io2);
    try agent2.askConfirmationOrInterrupt(a, &.{"echo dangerous"});
    try std.testing.expect(std.mem.indexOf(u8, io1.written.items, "Execute 1 action(s)?") != null);
}

test "askConfirmationOrInterrupt: /u rechaza y cambia a human (UserRejection)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{"/u"} };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    const r = agent.askConfirmationOrInterrupt(a, &.{"echo dangerous"});
    try std.testing.expectError(error.UserInterruption, r);
    try std.testing.expectEqual(interactive.Mode.human, agent.config.mode);
    const interrupt = agent.ib.take().?;
    const msg = interrupt.messages[0];
    try std.testing.expectEqualStrings(
        "Commands not executed. Switching to human mode",
        helpers.str(msg.object.get("content").?),
    );
    try std.testing.expectEqualStrings(
        "UserRejection",
        helpers.str(msg.object.get("extra").?.object.get("interrupt_type").?),
    );
}

test "askConfirmationOrInterrupt: comentario rechaza con el mensaje del usuario" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{"mejor no"} };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    const r = agent.askConfirmationOrInterrupt(a, &.{"echo dangerous"});
    try std.testing.expectError(error.UserInterruption, r);
    const msg = agent.ib.take().?.messages[0];
    try std.testing.expectEqualStrings(
        "Commands not executed. The user rejected your commands with the following message: mejor no",
        helpers.str(msg.object.get("content").?),
    );
    try std.testing.expectEqualStrings("UserRejection", helpers.str(msg.object.get("extra").?.object.get("interrupt_type").?));
}

// ---------- confirmación de salida ----------

test "checkForNewTaskOrSubmit: Enter re-lanza Submitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{""} };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    try std.testing.expectError(error.Submitted, agent.checkForNewTaskOrSubmit(a));
}

test "checkForNewTaskOrSubmit: /u cambia a human" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{"/u"} };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    const r = agent.checkForNewTaskOrSubmit(a);
    try std.testing.expectError(error.UserInterruption, r);
    try std.testing.expectEqual(interactive.Mode.human, agent.config.mode);
    const msg = agent.ib.take().?.messages[0];
    try std.testing.expectEqualStrings("Switched to human mode.", helpers.str(msg.object.get("content").?));
}

test "checkForNewTaskOrSubmit: nueva tarea (UserNewTask)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{"arregla también los tests"} };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    const r = agent.checkForNewTaskOrSubmit(a);
    try std.testing.expectError(error.UserInterruption, r);
    const msg = agent.ib.take().?.messages[0];
    try std.testing.expectEqualStrings(
        "The user added a new task: arregla también los tests",
        helpers.str(msg.object.get("content").?),
    );
    try std.testing.expectEqualStrings("UserNewTask", helpers.str(msg.object.get("extra").?.object.get("interrupt_type").?));
}

// ---------- query human ----------

test "query en modo human ejecuta el comando del usuario como mensaje" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{"ls -la"} };
    const agent = try makeAgent(a, model, blk: {
        var c = baseCfg();
        c.mode = .human;
        break :blk c;
    }, &io);
    const msg = try agent.query(a);
    try std.testing.expectEqualStrings("user", helpers.str(msg.object.get("role").?));
    try std.testing.expectEqualStrings(
        "User command: \n```bash\nls -la\n```",
        helpers.str(msg.object.get("content").?),
    );
    const acts = msg.object.get("extra").?.object.get("actions").?;
    try std.testing.expectEqualStrings("ls -la", helpers.str(acts.array.items[0].object.get("command").?));
}

// ---------- LimitsExceeded ----------

test "LimitsExceeded sin terminal: se propaga limpio (exit LimitsExceeded)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{ .{ "1", "echo uno" }, .{ "2", "echo dos" } });
    var io = ScriptIO{ .alloc = a, .inputs = &.{}, .interactive = false };
    var cfg = baseCfg();
    cfg.mode = .yolo;
    cfg.step_limit = 1;
    const agent = try makeAgent(a, model, cfg, &io);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("LimitsExceeded", helpers.str(info.object.get("exit_status").?));
}

test "LimitsExceeded con terminal: pide nuevos límites y continúa" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{ .{ "1", "echo uno" }, .{ "2", SUBMIT } });
    var io = ScriptIO{ .alloc = a, .inputs = &.{ "5", "2.5" } };
    var cfg = baseCfg();
    cfg.mode = .yolo;
    cfg.step_limit = 1;
    const agent = try makeAgent(a, model, cfg, &io);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("done\n", helpers.str(info.object.get("submission").?));
    // los límites nuevos se aplicaron
    try std.testing.expectEqual(@as(i64, 5), agent.config.step_limit);
    try std.testing.expectEqual(@as(f64, 2.5), agent.config.cost_limit);
    const w = io.written.items;
    try std.testing.expect(std.mem.indexOf(u8, w, "Limits exceeded.") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "New step limit:") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "New cost limit:") != null);
}

// ---------- Ctrl-C ----------

test "step con KeyboardInterrupt: comentario del usuario" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outs = std.json.Array.init(a);
    try outs.append(try raiseOutput(a, "KeyboardInterrupt"));
    try outs.append(try test_models.makeOutput(a, "fin", try oneAction(a, SUBMIT), 1.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    var io = ScriptIO{ .alloc = a, .inputs = &.{"revisa el log de errores"} };
    var cfg = baseCfg();
    cfg.mode = .yolo;
    const agent = try makeAgent(a, model, cfg, &io);
    const info = try agent.run(a, "task", null);
    // el agente continúa tras la interrupción y termina con Submitted
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    var found = false;
    for (agent.messages.items) |m| {
        const c = m.object.get("content") orelse continue;
        if (c == .string and std.mem.eql(u8, c.string, "Interrupted by user: revisa el log de errores")) {
            found = true;
            try std.testing.expectEqualStrings(
                "UserInterruption",
                helpers.str(m.object.get("extra").?.object.get("interrupt_type").?),
            );
        }
    }
    try std.testing.expect(found);
}

test "step con KeyboardInterrupt y entrada vacía: 'Temporary interruption caught.'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outs = std.json.Array.init(a);
    try outs.append(try raiseOutput(a, "KeyboardInterrupt"));
    try outs.append(try test_models.makeOutput(a, "fin", try oneAction(a, SUBMIT), 1.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    var io = ScriptIO{ .alloc = a, .inputs = &.{""} };
    var cfg = baseCfg();
    cfg.mode = .yolo;
    const agent = try makeAgent(a, model, cfg, &io);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    var found = false;
    for (agent.messages.items) |m| {
        const c = m.object.get("content") orelse continue;
        if (c == .string and std.mem.eql(u8, c.string, "Interrupted by user: Temporary interruption caught.")) found = true;
    }
    try std.testing.expect(found);
}

// ---------- execute_actions con confirmación ----------

test "rechazo en confirm deja observaciones 'action was not executed'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tcs = try helpers.parseJson(a,
        \\[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{\"command\": \"echo hi\"}"}}]
    );
    const acts = try helpers.parseJson(a, "[{\"command\":\"echo hi\",\"tool_call_id\":\"c1\"}]");
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeToolcallOutput(a, "hola", tcs, acts));
    const model = try test_models.DeterministicToolcallModel.init(a, .{ .outputs = outs.items });
    var io = ScriptIO{ .alloc = a, .inputs = &.{"ni hablar"} };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    const r = agent.step(a);
    try std.testing.expectError(error.UserInterruption, r);
    // la observación parcial (padding) se agregó igualmente
    var found = false;
    for (agent.messages.items) |m| {
        const extra = m.object.get("extra") orelse continue;
        if (extra.object.get("exception_info")) |ei| {
            if (std.mem.eql(u8, helpers.str(ei), "action was not executed")) found = true;
        }
    }
    try std.testing.expect(found);
}

// ---------- misc ----------

test "addMessages imprime encabezados (assistant con paso y costo)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{} };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    try agent.addMessages(a, &[_]std.json.Value{
        try helpers.parseJson(a, "{\"role\":\"assistant\",\"content\":\"hago cosas\",\"extra\":{\"actions\":[]}}"),
        try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"observación\"}"),
    });
    const w = io.written.items;
    try std.testing.expect(std.mem.indexOf(u8, w, "mini-swe-agent (step") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "$0.00") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "User:") != null);
}

test "stdinIsInteractive refleja la IO" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    var io_on = ScriptIO{ .alloc = a, .inputs = &.{} };
    const agent_on = try makeAgent(a, model, baseCfg(), &io_on);
    try std.testing.expect(agent_on.stdinIsInteractive());
    var io_off = ScriptIO{ .alloc = a, .inputs = &.{}, .interactive = false };
    const agent_off = try makeAgent(a, model, baseCfg(), &io_off);
    try std.testing.expect(!agent_off.stdinIsInteractive());
}

test "AGENT_TYPE_NAME y serialize agent_type exactos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "minisweagent.agents.interactive.InteractiveAgent",
        interactive.AGENT_TYPE_NAME,
    );
    const model = try textModel(a, &.{.{ "t", SUBMIT }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{""} };
    var cfg = baseCfg();
    cfg.mode = .yolo;
    const agent = try makeAgent(a, model, cfg, &io);
    _ = try agent.run(a, "task", null);
    const s = try agent.serialize(a, &.{});
    try std.testing.expectEqualStrings(
        "minisweagent.agents.interactive.InteractiveAgent",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("agent_type").?),
    );
    // el dump del config interactivo incluye mode
    const ac = s.object.get("info").?.object.get("config").?.object.get("agent").?;
    try std.testing.expectEqualStrings("yolo", helpers.str(ac.object.get("mode").?));
}

// ---------- flujos completos por run() (espejo de tests/agents/test_interactive.py) ----------

test "run completo en confirm: Enter confirma la acción y Enter finaliza (Submitted)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "fin", SUBMIT }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{ "", "" } }; // confirmar, luego sin nueva tarea
    const agent = try makeAgent(a, model, baseCfg(), &io); // mode confirm por default
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("done\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqual(@as(u64, 1), agent.n_calls);
}

test "rechazo en confirm -> UserRejection -> el LM reintenta y recupera" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{ .{ "intento", "echo 'first attempt'" }, .{ "fin", "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'recovered'" } });
    var io = ScriptIO{ .alloc = a, .inputs = &.{ "User rejected this action", "", "" } };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("recovered\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqual(@as(u64, 2), agent.n_calls);
    // exactamente un mensaje de rechazo con el comentario del usuario
    var rejections: usize = 0;
    for (agent.messages.items) |m| {
        const c = m.object.get("content") orelse continue;
        if (c == .string and std.mem.indexOf(u8, c.string, "User rejected this action") != null) {
            rejections += 1;
            try std.testing.expectEqualStrings(
                "UserRejection",
                helpers.str(m.object.get("extra").?.object.get("interrupt_type").?),
            );
        }
    }
    try std.testing.expectEqual(@as(usize, 1), rejections);
}

test "confirm_exit=false: submit directo sin prompt de salida" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "fin", SUBMIT }});
    var io = ScriptIO{ .alloc = a, .inputs = &.{} }; // cero entradas: nada debe leerse
    var cfg = baseCfg();
    cfg.mode = .yolo;
    cfg.confirm_exit = false;
    const agent = try makeAgent(a, model, cfg, &io);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(usize, 0), io.idx);
}

test "TimeExceeded nunca pide nuevos límites (ni siquiera con terminal)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{ .{ "lento", "sleep 2" }, .{ "nunca", "echo 'unreachable'" } });
    var io = ScriptIO{ .alloc = a, .inputs = &.{}, .interactive = true };
    var cfg = baseCfg();
    cfg.mode = .yolo;
    cfg.wall_time_limit_seconds = 1;
    const agent = try makeAgent(a, model, cfg, &io);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("TimeExceeded", helpers.str(info.object.get("exit_status").?));
    // un límite de pared no se puede levantar: no se leyó ninguna entrada
    try std.testing.expectEqual(@as(usize, 0), io.idx);
}

test "modo human: ciclo completo ejecuta comandos del usuario sin llamar al LM" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const outs = std.json.Array.init(a); // modelo VACÍO: el LM nunca debe llamarse
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    var io = ScriptIO{ .alloc = a, .inputs = &.{ "echo hola", SUBMIT, "" } };
    var cfg = baseCfg();
    cfg.mode = .human;
    const agent = try makeAgent(a, model, cfg, &io);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("done\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqual(@as(u64, 0), agent.n_calls); // pineado por upstream
    try std.testing.expectEqual(interactive.Mode.human, agent.config.mode);
    // la observación del comando del usuario aparece en la conversación
    var saw_output = false;
    for (agent.messages.items) |m| {
        const c = m.object.get("content") orelse continue;
        if (c == .string and std.mem.indexOf(u8, c.string, "hola") != null and
            std.mem.indexOf(u8, c.string, "User command:") == null)
        {
            saw_output = true;
        }
    }
    try std.testing.expect(saw_output);
}

test "nueva tarea en el prompt de salida: el ciclo continúa con el segundo submit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{ .{ "uno", SUBMIT }, .{ "dos", "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'second done'" } });
    var io = ScriptIO{ .alloc = a, .inputs = &.{ "Crea un archivo", "", "" } };
    var cfg = baseCfg();
    cfg.mode = .yolo;
    const agent = try makeAgent(a, model, cfg, &io);
    const info = try agent.run(a, "initial task", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("second done\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqual(@as(u64, 2), agent.n_calls);
    var new_task_msgs: usize = 0;
    for (agent.messages.items) |m| {
        const c = m.object.get("content") orelse continue;
        if (c == .string and std.mem.eql(u8, c.string, "The user added a new task: Crea un archivo")) {
            new_task_msgs += 1;
            try std.testing.expectEqualStrings(
                "UserNewTask",
                helpers.str(m.object.get("extra").?.object.get("interrupt_type").?),
            );
        }
    }
    try std.testing.expectEqual(@as(usize, 1), new_task_msgs);
}

test "/m multiline: lee líneas hasta EOF y las une con \\n" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo x" }});
    // "/m" activa modo multiline; las líneas siguientes (hasta EOF/null) son el contenido
    var io = ScriptIO{ .alloc = a, .inputs = &.{ "/m", "revisa el", "log de errores" } };
    const agent = try makeAgent(a, model, baseCfg(), &io);
    const out = try agent.promptAndHandleSlashCommands(a, "> ");
    try std.testing.expectEqualStrings("revisa el\nlog de errores", out);
}

// ---------- historial de prompts (prompt_user.py FileHistory) ----------

test "historial: archivo interactive_history.txt en el dir global, compartido, con append" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    // prompt_user.py:7: FileHistory(global_config_dir / "interactive_history.txt"),
    // compartido entre la sesión normal y la multiline
    try std.testing.expectEqualStrings("interactive_history.txt", interactive.HISTORY_FILENAME);
    const hist = try interactive.historyPath(a, tmp_abs);
    try std.testing.expect(std.mem.endsWith(u8, hist, "/interactive_history.txt"));

    // cada input aceptado se agrega como línea al archivo
    try interactive.historyAppendLine(a, hist, "primera tarea");
    try interactive.historyAppendLine(a, hist, "segunda tarea");
    const content = try helpers.readFileAlloc(a, hist);
    try std.testing.expectEqualStrings("primera tarea\nsegunda tarea\n", content);
}
