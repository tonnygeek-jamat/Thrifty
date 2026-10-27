//! Binario mini-extra (run/utilities/mini_extra.py): punto central de subcomandos.
const std = @import("std");
const miniswe = @import("miniswe");
const cli = miniswe.run.cli;
const inspector = miniswe.run.inspector;
const run_config = miniswe.run.config;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn hasHelp(args: []const []const u8) bool {
    for (args) |s| {
        if (eql(s, "-h") or eql(s, "--help")) return true;
    }
    return false;
}

const DOCSTRING =
    "This is the central entry point for all extra commands from mini-swe-agent.\n" ++
    "\n" ++
    "Available sub-commands:\n" ++
    "\n" ++
    "  config: Manage the global config file\n" ++
    "  inspect or i or inspector: Run inspector (browse trajectories)\n" ++
    "  swebench: Evaluate on SWE-bench (batch mode)\n" ++
    "  swebench-single: Evaluate on SWE-bench (single instance)\n" ++
    "  programbench: Run on ProgramBench (batch mode)\n";

const CONFIG_HELP =
    "Usage: mini-extra config [OPTIONS] COMMAND [ARGS]...\n" ++
    "\n" ++
    "  Manage the global config file.\n" ++
    "\n" ++
    "Commands:\n" ++
    "  setup   Setup the global config file\n" ++
    "  set     Set a key in the global config file\n" ++
    "  unset   Unset a key in the global config file\n" ++
    "  edit    Edit the global config file with your editor\n";

const INSPECTOR_HELP =
    "Usage: mini-extra inspect [OPTIONS] PATH\n" ++
    "\n" ++
    "  Run inspector (browse trajectories)\n" ++
    "\n" ++
    "Options:\n" ++
    "  --reasoning  Include reasoning steps\n" ++
    "  --steps INTEGER  Number of steps to show\n" ++
    "  --mode TEXT  Display mode\n";

const WEBENCH_HELP =
    "Usage: mini-extra swebench [OPTIONS]\n" ++
    "\n" ++
    "  Evaluate on SWE-bench (batch mode)\n" ++
    "\n" ++
    "Options:\n" ++
    "  --subset TEXT\n" ++
    "  --split TEXT\n" ++
    "  --slice TEXT\n" ++
    "  --filter TEXT\n" ++
    "  --shuffle BOOLEAN\n" ++
    "  -w, --workers INTEGER\n" ++
    "  -m, --model-name TEXT\n" ++
    "  -c, --config TEXT (repeatable)\n" ++
    "  -o, --output-path TEXT\n";

const PROGRAMBENCH_HELP =
    "Usage: mini-extra programbench [OPTIONS]\n" ++
    "\n" ++
    "  Run on ProgramBench (batch mode)\n" ++
    "\n" ++
    "Options:\n" ++
    "  --slice TEXT\n" ++
    "  --filter TEXT\n" ++
    "  --shuffle BOOLEAN\n" ++
    "  -w, --workers INTEGER\n" ++
    "  -m, --model-name TEXT\n" ++
    "  -c, --config TEXT (repeatable)\n" ++
    "  -o, --output-path TEXT\n";

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    return run(a, init) catch {
        std.debug.print("Error: mini-extra failed\n", .{});
        return 1;
    };
}

fn run(a: std.mem.Allocator, init: std.process.Init.Minimal) !u8 {
    const io = try cli.CliIo.init(a);
    var env = try cli.processEnvMap(a);
    const argv = try cli.collectArgs(a, init.args);
    const args = argv[1..];

    const gcf = try miniswe.globalConfigFile(a, &env);
    if (std.fs.path.dirname(gcf)) |gd| miniswe.fsutil.makeDirPath(a, gd) catch {};
    if (!miniswe.silentStartup(&env)) {
        io.print("This is mini-swe-agent version {s}.\n", .{miniswe.version});
        io.print("Check the v2 migration guide at {s}\n", .{miniswe.MIGRATION_URL});
        io.print("Loading global config from '{s}'\n", .{gcf});
    }
    try miniswe.loadGlobalDotenv(a, gcf, &env, false);

    if (args.len == 0 or (args.len == 1 and (eql(args[0], "-h") or eql(args[0], "--help")))) {
        io.write(DOCSTRING);
        return 0;
    }
    const sub = args[0];
    const rest = args[1..];
    if (eql(sub, "config")) return configCmd(a, io, &env, rest);
    if (eql(sub, "inspect") or eql(sub, "i") or eql(sub, "inspector")) return inspectCmd(a, io, rest);
    if (eql(sub, "swebench")) return benchSwebench(a, io, &env, rest);
    if (eql(sub, "swebench-single")) return benchSingle(a, io, &env, rest);
    if (eql(sub, "programbench")) return benchProgrambench(a, io, &env, rest);
    io.write(DOCSTRING);
    return 0;
}

const BenchFlags = struct {
    help: bool = false,
    subset: []const u8 = "lite",
    split: []const u8 = "dev",
    slice_spec: []const u8 = "",
    filter_spec: []const u8 = "",
    shuffle: bool = false,
    output: []const u8 = "",
    workers: u32 = 1,
    model: ?[]const u8 = null,
    model_class: ?[]const u8 = null,
    redo_existing: bool = false,
    specs: std.ArrayList([]const u8) = .empty,
    environment_class: ?[]const u8 = null,
    instance_spec: []const u8 = "",
    instances_file: []const u8 = "",
};

fn parseBenchFlags(a: std.mem.Allocator, args: []const []const u8) !BenchFlags {
    var f: BenchFlags = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const s2 = args[i];
        if (std.mem.eql(u8, s2, "-h") or std.mem.eql(u8, s2, "--help")) {
            f.help = true;
        } else if (std.mem.eql(u8, s2, "--subset") and i + 1 < args.len) {
            i += 1;
            f.subset = args[i];
        } else if (std.mem.eql(u8, s2, "--split") and i + 1 < args.len) {
            i += 1;
            f.split = args[i];
        } else if (std.mem.eql(u8, s2, "--slice") and i + 1 < args.len) {
            i += 1;
            f.slice_spec = args[i];
        } else if (std.mem.eql(u8, s2, "--filter") and i + 1 < args.len) {
            i += 1;
            f.filter_spec = args[i];
        } else if (std.mem.eql(u8, s2, "--shuffle")) {
            f.shuffle = true;
        } else if ((std.mem.eql(u8, s2, "-o") or std.mem.eql(u8, s2, "--output") or std.mem.eql(u8, s2, "--output-path")) and i + 1 < args.len) {
            i += 1;
            f.output = args[i];
        } else if ((std.mem.eql(u8, s2, "-w") or std.mem.eql(u8, s2, "--workers")) and i + 1 < args.len) {
            i += 1;
            f.workers = std.fmt.parseInt(u32, args[i], 10) catch 1;
        } else if ((std.mem.eql(u8, s2, "-m") or std.mem.eql(u8, s2, "--model") or std.mem.eql(u8, s2, "--model-name")) and i + 1 < args.len) {
            i += 1;
            f.model = args[i];
        } else if (std.mem.eql(u8, s2, "--model-class") and i + 1 < args.len) {
            i += 1;
            f.model_class = args[i];
        } else if (std.mem.eql(u8, s2, "--redo-existing")) {
            f.redo_existing = true;
        } else if ((std.mem.eql(u8, s2, "-c") or std.mem.eql(u8, s2, "--config")) and i + 1 < args.len) {
            i += 1;
            try f.specs.append(a, args[i]);
        } else if (std.mem.eql(u8, s2, "--environment-class") and i + 1 < args.len) {
            i += 1;
            f.environment_class = args[i];
        } else if ((std.mem.eql(u8, s2, "-i") or std.mem.eql(u8, s2, "--instance")) and i + 1 < args.len) {
            i += 1;
            f.instance_spec = args[i];
        } else if (std.mem.eql(u8, s2, "--instances-file") and i + 1 < args.len) {
            i += 1;
            f.instances_file = args[i];
        }
    }
    return f;
}

const MainPrinter = struct {
    io: *cli.CliIo,
    fn print(ctx: *anyopaque, bytes: []const u8) void {
        const self: *MainPrinter = @ptrCast(@alignCast(ctx));
        self.io.write(bytes);
    }
};

fn benchSwebench(a: std.mem.Allocator, io: *cli.CliIo, env: *miniswe.EnvMap, args: []const []const u8) !u8 {
    const f = try parseBenchFlags(a, args);
    if (f.help) {
        io.write(WEBENCH_HELP);
        return 0;
    }
    var default_specs = [_][]const u8{"benchmarks/swebench"};
    var specs: []const []const u8 = f.specs.items;
    if (specs.len == 0) specs = &default_specs;
    var printer = MainPrinter{ .io = io };
    return miniswe.run.swebench.mainFlow(a, .{
        .subset = f.subset,
        .split = f.split,
        .slice_spec = f.slice_spec,
        .filter_spec = f.filter_spec,
        .shuffle = f.shuffle,
        .output_dir = f.output,
        .workers = f.workers,
        .model = f.model,
        .model_class = f.model_class,
        .redo_existing = f.redo_existing,
        .config_specs = specs,
        .environment_class = f.environment_class,
    }, env, .{ .ctx = &printer, .print = MainPrinter.print });
}

fn benchSingle(a: std.mem.Allocator, io: *cli.CliIo, env: *miniswe.EnvMap, args: []const []const u8) !u8 {
    const f = try parseBenchFlags(a, args);
    if (f.help) {
        io.write(miniswe.run.swebench_single.helpText());
        return 0;
    }
    var default_specs = [_][]const u8{"benchmarks/swebench"};
    var specs: []const []const u8 = f.specs.items;
    if (specs.len == 0) specs = &default_specs;
    const dataset_name = miniswe.run.swebench.datasetFor(f.subset);
    io.print("Loading dataset from {s}, split {s}...\n", .{ dataset_name, f.split });
    const instances = miniswe.dataset.loadInstances(a, dataset_name, f.split) catch |e| {
        std.debug.print("Error loading dataset: {s}\n", .{@errorName(e)});
        return 1;
    };
    const out = if (f.output.len > 0) f.output else try miniswe.run.swebench_single.defaultOutputPath(a, env);
    const result = try miniswe.run.swebench_single.runSingleWithInstances(a, .{
        .instances = instances,
        .instance_spec = if (f.instance_spec.len > 0) f.instance_spec else "0",
        .output_path = out,
        .config_specs = specs,
        .environment_class = if (f.environment_class) |ec| ec else "",
        .env_map = env,
    });
    io.print("Instance: {s}\n", .{result.instance_id});
    io.print("Saved trajectory to '{s}'\n", .{out});
    return 0;
}

fn benchProgrambench(a: std.mem.Allocator, io: *cli.CliIo, env: *miniswe.EnvMap, args: []const []const u8) !u8 {
    const f = try parseBenchFlags(a, args);
    if (f.help) {
        io.write(PROGRAMBENCH_HELP);
        return 0;
    }
    var default_specs_pb = [_][]const u8{"benchmarks/programbench"};
    var specs: []const []const u8 = f.specs.items;
    if (specs.len == 0) specs = &default_specs_pb;
    var printer = MainPrinter{ .io = io };
    return miniswe.run.programbench.mainFlow(a, .{
        .instances_file = f.instances_file,
        .slice_spec = f.slice_spec,
        .filter_spec = f.filter_spec,
        .shuffle = f.shuffle,
        .output_dir = f.output,
        .workers = f.workers,
        .model = f.model,
        .model_class = f.model_class,
        .redo_existing = f.redo_existing,
        .config_specs = specs,
        .environment_class = f.environment_class,
    }, env, .{ .ctx = &printer, .print = MainPrinter.print });
}

fn configCmd(a: std.mem.Allocator, io: *cli.CliIo, env: *miniswe.EnvMap, args: []const []const u8) !u8 {
    const gcf = try miniswe.globalConfigFile(a, env);
    if (args.len == 0 or hasHelp(args)) {
        io.write(CONFIG_HELP);
        return 0;
    }
    const cmd = args[0];
    const rest = args[1..];
    const cfg_io = run_config.IO{
        .ctx = io,
        .readLine = cli.cliReadLine,
        .write = cli.cliWrite,
    };
    if (eql(cmd, "setup")) {
        try run_config.setup(a, cfg_io, gcf, env);
        try miniswe.loadGlobalDotenv(a, gcf, env, false);
        return 0;
    }
    if (eql(cmd, "set")) {
        var key: []const u8 = "";
        var val: []const u8 = "";
        if (rest.len > 0) {
            key = rest[0];
        } else {
            io.write("Enter the key to set: ");
            key = io.readLine() orelse "";
        }
        if (rest.len > 1) {
            val = rest[1];
        } else {
            io.print("Enter the value for {s}: ", .{key});
            val = io.readLine() orelse "";
        }
        if (key.len == 0) return 1;
        try run_config.setKey(a, gcf, key, val);
        try miniswe.loadGlobalDotenv(a, gcf, env, false);
        return 0;
    }
    if (eql(cmd, "unset")) {
        var key: []const u8 = "";
        if (rest.len > 0) {
            key = rest[0];
        } else {
            io.write("Enter the key to unset: ");
            key = io.readLine() orelse "";
        }
        if (key.len == 0) return 1;
        try run_config.unsetKey(a, gcf, key);
        try miniswe.loadGlobalDotenv(a, gcf, env, false);
        return 0;
    }
    if (eql(cmd, "edit")) {
        const editor_argv = try run_config.editCommand(a, env, gcf);
        const code = cli.spawnWait(a, editor_argv, env) catch {
            std.debug.print("Error: could not launch editor\n", .{});
            return 1;
        };
        return code;
    }
    io.write(CONFIG_HELP);
    return 0;
}

fn inspectCmd(a: std.mem.Allocator, io: *cli.CliIo, args: []const []const u8) !u8 {
    if (hasHelp(args)) {
        io.write(INSPECTOR_HELP);
        return 0;
    }
    var path: ?[]const u8 = null;
    for (args) |s| {
        if (std.mem.startsWith(u8, s, "-")) continue;
        path = s;
        break;
    }
    const p = path orelse {
        std.debug.print("Error: Missing argument 'PATH'.\n", .{});
        return 2;
    };
    const files = inspector.discoverTrajectoryFiles(a, p) catch |e| {
        switch (e) {
            error.NoTrajectoryFiles => io.write(try inspector.noTrajectoryFilesText(a, p)),
            else => io.write(try inspector.pathDoesNotExistText(a, p)),
        }
        io.write("\n");
        return 1;
    };
    if (files.len == 0) {
        io.write(try inspector.noTrajectoryFilesText(a, p));
        io.write("\n");
        return 1;
    }
    // pager interactivo (stdin piped o tty): n/p/0/$/t/T/r/q
    const show_reasoning = blk: {
        for (args) |arg| {
            if (std.mem.eql(u8, arg, "--reasoning")) break :blk true;
        }
        break :blk false;
    };
    const session = try inspector.Session.init(a, files, .{
        .ctx = io,
        .readLine = cli.cliReadLine,
        .write = cli.cliWrite,
    }, show_reasoning);
    try session.run();
    return 0;
}
