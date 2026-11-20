//! Binario mini (run/mini.py de upstream): CLI con typer -> parseo manual.
const std = @import("std");
const miniswe = @import("miniswe");
const Value = std.json.Value;
const cli = miniswe.run.cli;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Parsed = struct {
    model: ?[]const u8 = null,
    model_class: ?[]const u8 = null,
    agent_class: ?[]const u8 = null,
    environment_class: ?[]const u8 = null,
    task: ?[]const u8 = null,
    yolo: bool = false,
    cost_limit: ?f64 = null,
    config_specs: std.ArrayList([]const u8) = .empty,
    output: ?[]const u8 = null,
    exit_immediately: bool = false,
    help: bool = false,
    version: bool = false,
    usage_error: ?[]const u8 = null,
};

fn isLongFlagWithEq(s: []const u8, name: []const u8) ?[]const u8 {
    if (s.len > name.len + 1 and s[name.len] == '=' and std.mem.startsWith(u8, s, name)) {
        return s[name.len + 1 ..];
    }
    return null;
}

fn parseBoolFlagValue(raw: []const u8) ?bool {
    if (raw.len == 0 or std.ascii.eqlIgnoreCase(raw, "true") or eql(raw, "1") or std.ascii.eqlIgnoreCase(raw, "yes")) return true;
    if (std.ascii.eqlIgnoreCase(raw, "false") or eql(raw, "0") or std.ascii.eqlIgnoreCase(raw, "no")) return false;
    return null;
}

fn parseArgs(a: std.mem.Allocator, args: []const []const u8) !Parsed {
    var p: Parsed = .{};
    var after_double_dash = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const s = args[i];
        if (!after_double_dash and eql(s, "--")) {
            after_double_dash = true;
            continue;
        }
        if (after_double_dash) {
            p.usage_error = s;
            return p;
        }
        var val: ?[]const u8 = null;
        var name: []const u8 = s;
        if (std.mem.startsWith(u8, s, "--")) {
            if (std.mem.indexOfScalar(u8, s, '=')) |eq| {
                name = s[0..eq];
                val = s[eq + 1 ..];
            }
        }
        const needsValue = struct {
            fn f(n: []const u8) bool {
                const with = [_][]const u8{ "-m", "--model", "--model-class", "--agent-class", "--environment-class", "-t", "--task", "-l", "--cost-limit", "-c", "--config", "-o", "--output" };
                for (with) |w| if (eql(n, w)) return true;
                return false;
            }
        }.f;
        if (needsValue(name) and val == null) {
            if (i + 1 >= args.len) {
                p.usage_error = "Option requires an argument";
                return p;
            }
            i += 1;
            val = args[i];
        }
        if (val == null) val = ""; // booleanos
        if (eql(name, "-m") or eql(name, "--model")) {
            p.model = val;
        } else if (eql(name, "--model-class")) {
            p.model_class = val;
        } else if (eql(name, "--agent-class")) {
            p.agent_class = val;
        } else if (eql(name, "--environment-class")) {
            p.environment_class = val;
        } else if (eql(name, "-t") or eql(name, "--task")) {
            p.task = val;
        } else if (eql(name, "-y") or eql(name, "--yolo")) {
            p.yolo = parseBoolFlagValue(val.?) orelse {
                p.usage_error = s;
                return p;
            };
        } else if (eql(name, "--no-yolo")) {
            p.yolo = false;
        } else if (eql(name, "-l") or eql(name, "--cost-limit")) {
            p.cost_limit = std.fmt.parseFloat(f64, val.?) catch {
                p.usage_error = "Invalid value for cost limit";
                return p;
            };
        } else if (eql(name, "-c") or eql(name, "--config")) {
            try p.config_specs.append(a, val.?);
        } else if (eql(name, "-o") or eql(name, "--output")) {
            p.output = val;
        } else if (eql(name, "--exit-immediately")) {
            p.exit_immediately = parseBoolFlagValue(val.?) orelse {
                p.usage_error = s;
                return p;
            };
        } else if (eql(name, "-h") or eql(name, "--help")) {
            p.help = true;
        } else if (eql(name, "--version")) {
            p.version = true;
        } else {
            p.usage_error = name;
            return p;
        }
    }
    return p;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    return run(a, init) catch |e| {
        std.debug.print("Error: {s}\n", .{@errorName(e)});
        return 1;
    };
}

fn run(a: std.mem.Allocator, init: std.process.Init.Minimal) !u8 {
    const io = try cli.CliIo.init(a);
    var env = try cli.processEnvMap(a);
    const argv = try cli.collectArgs(a, init.args);

    // banner de arranque (import de minisweagent) + dotenv global
    const gcf = try miniswe.globalConfigFile(a, &env);
    if (std.fs.path.dirname(gcf)) |gd| miniswe.fsutil.makeDirPath(a, gd) catch {};
    if (!miniswe.silentStartup(&env)) {
        io.print("This is mini-swe-agent version {s}.\n", .{miniswe.version});
        io.print("Check the v2 migration guide at {s}\n", .{miniswe.MIGRATION_URL});
        io.print("Loading global config from '{s}'\n", .{gcf});
    }
    try miniswe.loadGlobalDotenv(a, gcf, &env, false);

    const p = try parseArgs(a, argv[1..]);
    if (p.help) {
        io.write(miniswe.run.mini.helpText());
        return 0;
    }
    if (p.version) {
        io.print("mini, version {s}\n", .{miniswe.version});
        return 0;
    }
    if (p.usage_error) |ue| {
        std.debug.print("Error: No such option: {s}\n", .{ue});
        std.debug.print("Try 'mini --help' for help.\n", .{});
        return 2;
    }

    // configure_if_first_time
    const cfg_io = miniswe.run.config.IO{
        .ctx = io,
        .readLine = cli.cliReadLine,
        .write = cli.cliWrite,
    };
    if (try miniswe.run.config.configureIfFirstTime(a, cfg_io, &env)) {
        try miniswe.loadGlobalDotenv(a, gcf, &env, true);
    }

    // specs: -c repetidos o default (MSWEA_MINI_CONFIG_PATH / mini.yaml)
    const specs: []const []const u8 = if (p.config_specs.items.len > 0)
        p.config_specs.items
    else
        try miniswe.run.mini.defaultConfigSpecs(a, &env);

    io.write("Building agent config from specs: [");
    for (specs, 0..) |s, idx| {
        if (idx > 0) io.write(", ");
        io.print("'{s}'", .{s});
    }
    io.write("]\n");

    const config = try miniswe.run.mini.buildConfig(a, .{
        .config_specs = specs,
        .model_name = p.model,
        .model_class = p.model_class,
        .agent_class = p.agent_class,
        .environment_class = p.environment_class,
        .task = p.task,
        .yolo = p.yolo,
        .cost_limit = p.cost_limit,
        .output = p.output,
        .exit_immediately = p.exit_immediately,
    }, &env);

    // tarea: del config o prompt multilinea
    var task: []const u8 = "";
    var have_task = false;
    if (config == .object) {
        if (config.object.get("run")) |rv| {
            if (rv == .object) {
                if (rv.object.get("task")) |tv| {
                    if (tv == .string and !miniswe.serialize.isUnset(tv)) {
                        task = tv.string;
                        have_task = true;
                    }
                }
            }
        }
    }
    if (!have_task) {
        io.write("What do you want to do?\n");
        task = io.readRemaining();
        io.write("Got that, thanks!\n");
    }

    const empty_obj = Value{ .object = std.json.ObjectMap.empty };
    const model_cfg = if (config == .object) config.object.get("model") orelse empty_obj else empty_obj;
    const env_cfg = if (config == .object) config.object.get("environment") orelse empty_obj else empty_obj;
    const agent_cfg = if (config == .object) config.object.get("agent") orelse empty_obj else empty_obj;

    var model_cfg_v = model_cfg;
    if (model_cfg_v != .object) model_cfg_v = empty_obj;
    const model = miniswe.models.getModel(a, null, &model_cfg_v, &env, .{}) catch |err| {
        if (err == error.NoDefaultModel) {
            std.debug.print("{s}\n", .{miniswe.models.NO_DEFAULT_MODEL_MSG});
            return 1;
        }
        return err;
    };
    const environment = try miniswe.environments.getEnvironment(a, env_cfg, "local", &env, null);
    const iio = miniswe.agents.interactive.IO{
        .ctx = io,
        .readLine = cli.cliReadLine,
        .write = cli.cliWrite,
        .interactive = std.c.isatty(std.posix.STDIN_FILENO) != 0,
    };
    const agent = try miniswe.agents.getAgent(a, model, environment, agent_cfg, "interactive", iio);
    _ = agent.run(a, task) catch |err| {
        std.debug.print("Error: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (agent_cfg == .object) {
        if (agent_cfg.object.get("output_path")) |ov| {
            if (ov == .string and ov.string.len > 0) {
                io.print("Saved trajectory to '{s}'\n", .{ov.string});
            }
        }
    }
    return 0;
}
