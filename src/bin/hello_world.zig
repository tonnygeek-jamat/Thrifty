//! Binario mini-hello-world (run/hello_world.py).
const std = @import("std");
const miniswe = @import("miniswe");
const cli = miniswe.run.cli;
const litellm = miniswe.models.litellm;
const hello_world = miniswe.run.hello_world;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const HELP =
    "Usage: mini-hello-world [OPTIONS]\n" ++
    "\n" ++
    "  This is the simplest possible example of how to use mini-SWE-agent with python bindings.\n" ++
    "  For a more complete example, see mini\n" ++
    "\n" ++
    "Options:\n" ++
    "  -t, --task TEXT  Task/problem statement\n" ++
    "  -m, --model TEXT  Model name (defaults to MSWEA_MODEL_NAME env var)\n" ++
    "  --version\n";

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    return run(a, init) catch {
        std.debug.print("Error: hello world run failed\n", .{});
        return 1;
    };
}

fn run(a: std.mem.Allocator, init: std.process.Init.Minimal) !u8 {
    const io = try cli.CliIo.init(a);
    var env = try cli.processEnvMap(a);
    const argv = try cli.collectArgs(a, init.args);

    const gcf = try miniswe.globalConfigFile(a, &env);
    if (std.fs.path.dirname(gcf)) |gd| miniswe.fsutil.makeDirPath(a, gd) catch {};
    if (!miniswe.silentStartup(&env)) {
        io.print("This is mini-swe-agent version {s}.\n", .{miniswe.version});
        io.print("Check the v2 migration guide at {s}\n", .{miniswe.MIGRATION_URL});
        io.print("Loading global config from '{s}'\n", .{gcf});
    }
    try miniswe.loadGlobalDotenv(a, gcf, &env, false);

    var task: ?[]const u8 = null;
    var model_name: ?[]const u8 = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const s = argv[i];
        if (eql(s, "-h") or eql(s, "--help")) {
            io.write(HELP);
            return 0;
        }
        if (eql(s, "--version")) {
            io.print("mini-hello-world, version {s}\n", .{miniswe.version});
            return 0;
        }
        const needs_val = eql(s, "-t") or eql(s, "--task") or eql(s, "-m") or eql(s, "--model");
        if (needs_val) {
            if (i + 1 >= argv.len) {
                std.debug.print("Error: Option requires an argument: {s}\n", .{s});
                return 2;
            }
            i += 1;
            if (eql(s, "-t") or eql(s, "--task")) {
                task = argv[i];
            } else {
                model_name = argv[i];
            }
            continue;
        }
        std.debug.print("Error: No such option: {s}\n", .{s});
        return 2;
    }

    const t = task orelse blk: {
        io.print("{s}: ", .{hello_world.TASK_PROMPT_TEXT});
        break :blk io.readLine() orelse "";
    };
    const m = model_name orelse hello_world.resolveModelName(&env) orelse blk: {
        io.print("{s}: ", .{hello_world.MODEL_PROMPT_TEXT});
        break :blk io.readLine() orelse "";
    };
    if (t.len == 0 or m.len == 0) {
        std.debug.print("Error: task and model are required\n", .{});
        return 1;
    }
    _ = hello_world.helloWorld(a, t, m, &env, litellm.defaultRuntime()) catch |err| {
        std.debug.print("Error: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}
