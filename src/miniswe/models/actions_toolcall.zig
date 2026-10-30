//! Clon de minisweagent/models/utils/actions_toolcall.py.
const std = @import("std");
const grepy_mod = @import("../grepy.zig");
const Value = std.json.Value;
const template = @import("../template.zig");
const multimodal = @import("openai_multimodal.zig");
const fsutil = @import("../fsutil.zig");
const actions_text = @import("actions_text.zig");
const ParseResult = actions_text.ParseResult;

pub fn bashTool(alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
    var command: std.json.ObjectMap = .empty;
    try command.put(alloc, "type", .{ .string = "string" });
    try command.put(alloc, "description", .{ .string = "The bash command to execute" });
    var properties: std.json.ObjectMap = .empty;
    try properties.put(alloc, "command", .{ .object = command });
    var required = std.json.Array.init(alloc);
    try required.append(.{ .string = "command" });
    var parameters: std.json.ObjectMap = .empty;
    try parameters.put(alloc, "type", .{ .string = "object" });
    try parameters.put(alloc, "properties", .{ .object = properties });
    try parameters.put(alloc, "required", .{ .array = required });
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    try function.put(alloc, "description", .{ .string = "Execute a bash command" });
    try function.put(alloc, "parameters", .{ .object = parameters });
    var tool: std.json.ObjectMap = .empty;
    try tool.put(alloc, "type", .{ .string = "function" });
    try tool.put(alloc, "function", .{ .object = function });
    return .{ .object = tool };
}

/// bash con `description` opcional: la TUI la pinta como título del paso
/// ("⏺ Read the project memory index"). bashTool queda intacto (contrato de
/// paridad con mini-swe-agent); este lo manda solo quien lo pide.
pub fn bashToolDescribed(alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
    var tool = try bashTool(alloc);
    const function = tool.object.getPtr("function").?;
    const properties = function.object.getPtr("parameters").?.object.getPtr("properties").?;
    var description: std.json.ObjectMap = .empty;
    try description.put(alloc, "type", .{ .string = "string" });
    try description.put(alloc, "description", .{ .string = "Short title of what this command does, shown to the user (3-8 words, active voice), e.g. \"Read the project memory index\" or \"Run the unit tests\"" });
    try properties.object.put(alloc, "description", .{ .object = description });
    return tool;
}

/// Esquema de Grepy: el unico buscador. `mode` es obligatorio de hecho (lo
/// valida el parser): el modelo declara que trae — la cadena exacta o la idea.
/// La descripcion es lo unico de Grepy que llega en todo request (el bloque
/// del YAML depende del config del usuario): ahi va CUANDO mirar el radio y
/// que hace cada op, o el modelo nunca sale de exact.
pub fn grepyTool(alloc: std.mem.Allocator) !Value {
    const props: []const struct { k: []const u8, v: []const u8 } = &.{
        .{ .k = "query", .v = "\"type\":\"string\",\"description\":\"Regex or string for exact, filename substring for filename, plain-language question for concept, symbol name for graph (file path for affected).\"" },
        .{ .k = "mode", .v = "\"type\":\"string\",\"enum\":[\"exact\",\"filename\",\"concept\",\"graph\",\"auto\"],\"description\":\"What you bring: exact (text or regex inside files), filename (part of a path/name), concept (an idea, no name), graph (a symbol: its code or relations), auto (unsure).\"" },
        .{ .k = "graph_op", .v = "\"type\":\"string\",\"enum\":[\"callers\",\"callees\",\"impact\",\"explore\",\"node\",\"affected\"],\"description\":\"For graph (default impact). impact: everything affected if the symbol changes; callers/callees: direct calls; node: its source and call trail without reading the file; affected: test files for a changed file; explore: broad, large dump. When codegraph is available, the harness appends impact evidence after signature edits; if it is absent, run graph yourself or inspect callers.\"" },
        .{ .k = "path", .v = "\"type\":\"string\"" },
        .{ .k = "include", .v = "\"type\":\"string\",\"description\":\"One positive glob filter, e.g. *.zig\"" },
        .{ .k = "ignore_case", .v = "\"type\":\"boolean\"" },
        .{ .k = "word", .v = "\"type\":\"boolean\"" },
        .{ .k = "fixed", .v = "\"type\":\"boolean\",\"description\":\"Literal, not regex\"" },
        .{ .k = "context", .v = "\"type\":\"number\"" },
        .{ .k = "file_type", .v = "\"type\":\"string\"" },
        .{ .k = "count", .v = "\"type\":\"boolean\"" },
        .{ .k = "files", .v = "\"type\":\"boolean\"" },
        .{ .k = "only_match", .v = "\"type\":\"boolean\"" },
        .{ .k = "limit", .v = "\"type\":\"number\"" },
    };
    var properties: std.json.ObjectMap = .empty;
    for (props) |prop| {
        const parsed = try std.json.parseFromSliceLeaky(Value, alloc, try std.fmt.allocPrint(alloc, "{{{s}}}", .{prop.v}), .{});
        try properties.put(alloc, prop.k, parsed);
    }
    var required = std.json.Array.init(alloc);
    try required.append(.{ .string = "query" });
    var parameters: std.json.ObjectMap = .empty;
    try parameters.put(alloc, "type", .{ .string = "object" });
    try parameters.put(alloc, "properties", .{ .object = properties });
    try parameters.put(alloc, "required", .{ .array = required });
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "Grepy" });
    // Medido contra glm-5.3-flash: "exact (you know the name)" mandaba a
    // exact cada función conocida; decir qué ahorra cada op (node lee una
    // función con su traza en UNA llamada) llevó graph de 4/10 a 7/10.
    try function.put(alloc, "description", .{ .string = "Search and map the code. The ONLY way to search files or code: never run rg, grep, ag, find -name or codegraph in bash. " ++
        "Pick the mode by what you bring: exact (a string or regex), concept (an idea, no name), graph (a symbol: its code or its relations).\n" ++
        "graph reads the code graph, not the text, so one short call answers what takes exact several:\n" ++
        "- node: a function's source plus who calls it and what it calls. Use it to find and read a function you know by name.\n" ++
        "- impact: everything that breaks if the symbol changes. Before changing a function, run graph impact on it to see what breaks.\n" ++
        "- callers / callees: follow a call chain.\n" ++
        "- affected: the test files that cover a changed file.\n" ++
        "Use exact for strings, messages, config keys and non-code text. When you change a function's signature, the harness also runs graph impact on it and appends the result to that command's output." });
    try function.put(alloc, "parameters", .{ .object = parameters });
    var tool: std.json.ObjectMap = .empty;
    try tool.put(alloc, "type", .{ .string = "function" });
    try tool.put(alloc, "function", .{ .object = function });
    return .{ .object = tool };
}
pub const ParseOptions = struct {
    /// Con Grepy activo: bash no puede buscar en archivos (grep, rg, ...).
    forbid_bash_search: bool = false,
};

pub const ArgsParse = union(enum) {
    ok: Value,
    err: struct {
        name: []const u8,
        line: u64,
        column: u64,
        offset: u64,
    },
};

/// Parsea los arguments del tool call conservando la posición exacta en la
/// que el scanner se detuvo. El texto original viaja en la respuesta del
/// proveedor y un modelo que corta el JSON merece saber dónde lo cortó.
pub fn parseArgs(alloc: std.mem.Allocator, args_str: []const u8) anyerror!ArgsParse {
    var scanner = std.json.Scanner.initCompleteInput(alloc, args_str);
    defer scanner.deinit();
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);
    const parsed = std.json.parseFromTokenSourceLeaky(Value, alloc, &scanner, .{}) catch |e| {
        if (e == error.OutOfMemory) return e;
        return .{ .err = .{
            .name = @errorName(e),
            .line = diagnostics.getLine(),
            .column = diagnostics.getColumn(),
            .offset = diagnostics.getByteOffset(),
        } };
    };
    return .{ .ok = parsed };
}

pub fn argsErrorText(alloc: std.mem.Allocator, parse_error: anytype) ![]const u8 {
    const reason: []const u8 = if (std.mem.eql(u8, parse_error.name, "UnexpectedEndOfInput"))
        "unexpected end of input (unterminated string or missing closing brace)"
    else if (std.mem.eql(u8, parse_error.name, "SyntaxError"))
        "invalid JSON syntax (inside a JSON string only the escapes for quote, backslash, slash, b, f, n, r, t and uXXXX are valid)"
    else
        parse_error.name;
    return std.fmt.allocPrint(alloc, "Error parsing tool call arguments: {s} at line {d} column {d} (char {d}). ", .{
        reason, parse_error.line, parse_error.column, parse_error.offset,
    });
}

pub fn parseToolcallActions(
    alloc: std.mem.Allocator,
    tool_calls: []const Value,
    format_error_template: []const u8,
    template_kwargs: ?Value,
) !ParseResult {
    return parseToolcallActionsWith(alloc, tool_calls, format_error_template, template_kwargs, .{});
}

pub fn parseToolcallActionsWith(
    alloc: std.mem.Allocator,
    tool_calls: []const Value,
    format_error_template: []const u8,
    template_kwargs: ?Value,
    opts: ParseOptions,
) !ParseResult {
    if (tool_calls.len == 0) {
        return formatError(alloc, format_error_template, template_kwargs, "No tool calls found in the response. Every response MUST include at least one tool call.", false);
    }
    var actions: std.ArrayList(Value) = .empty;
    for (tool_calls) |tc| {
        var error_msg: std.ArrayList(u8) = .empty;
        const name = strOf(funcField(tc, "name"));
        const args_str = strOf(funcField(tc, "arguments"));
        var args: ?Value = null;
        switch (try parseArgs(alloc, args_str)) {
            .ok => |v| args = v,
            .err => |e| try error_msg.appendSlice(alloc, try argsErrorText(alloc, e)),
        }
        const is_grepy = std.mem.eql(u8, name, "Grepy");
        var grepy_command: ?[]const u8 = null;
        var grepy_label: ?[]const u8 = null;
        if (is_grepy) {
            if (grepyArgsFrom(args)) |ga| {
                grepy_command = grepy_mod.buildCommand(alloc, ga) catch null;
                grepy_label = grepy_mod.displayLabel(alloc, ga) catch null;
            } else |_| {}
            if (grepy_command == null) {
                try error_msg.appendSlice(alloc, "Invalid Grepy arguments: 'query' is required and 'mode' must be exact, filename, concept, graph or auto. ");
            }
        } else if (!std.mem.eql(u8, name, "bash")) {
            try error_msg.appendSlice(alloc, try std.fmt.allocPrint(alloc, "Unknown tool '{s}'.", .{name}));
        }
        if (!is_grepy) {
            const command = if (args) |v| (if (v == .object) v.object.get("command") else null) else null;
            if (command == null) {
                try error_msg.appendSlice(alloc, "Missing 'command' argument in bash tool call.");
            } else if (command.? != .string) {
                try error_msg.appendSlice(alloc, "The 'command' argument in bash tool call must be a string.");
            } else if (opts.forbid_bash_search) {
                const bash_cmd = strOf(command);
                if (grepy_mod.bashSearchViolation(bash_cmd)) |bin| {
                    try error_msg.appendSlice(alloc, try std.fmt.allocPrint(alloc, "Searching files with '{s}' in bash is disabled: call the Grepy tool instead (exact for text or regex, filename for paths/names, graph node/impact for a known symbol, concept for ideas). Piping another command's output into grep is still fine.", .{bin}));
                }
            }
        }
        if (error_msg.items.len > 0) {
            const msg = std.mem.trim(u8, error_msg.items, " \t\n\r");
            return formatError(alloc, format_error_template, template_kwargs, msg, true);
        }
        var o: std.json.ObjectMap = .empty;
        if (grepy_command) |cmd| {
            try o.put(alloc, "command", .{ .string = cmd });
            // El TUI pinta "Grepy <etiqueta>" en vez del comando traducido.
            if (grepy_label) |lbl| try o.put(alloc, "grepy", .{ .string = lbl });
        } else {
            try o.put(alloc, "command", args.?.object.get("command").?);
            // Título del paso para la TUI (bashToolDescribed); opcional.
            if (args.?.object.get("description")) |d| {
                if (d == .string and std.mem.trim(u8, d.string, " \t\r\n").len > 0) try o.put(alloc, "description", d);
            }
        }
        try o.put(alloc, "tool_call_id", .{ .string = try alloc.dupe(u8, strOf(tc.object.get("id"))) });
        try actions.append(alloc, .{ .object = o });
    }
    return .{ .actions = actions.items };
}

fn formatError(
    alloc: std.mem.Allocator,
    format_error_template: []const u8,
    template_kwargs: ?Value,
    error_text: []const u8,
    has_tool_calls: bool,
) !ParseResult {
    var vars: std.json.ObjectMap = .empty;
    if (template_kwargs) |kw| {
        if (kw == .object) {
            var it = kw.object.iterator();
            while (it.next()) |e| try vars.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
    }
    try vars.put(alloc, "error", .{ .string = try alloc.dupe(u8, error_text) });
    try vars.put(alloc, "actions", .{ .array = std.json.Array.init(alloc) });
    try vars.put(alloc, "has_tool_calls", .{ .bool = has_tool_calls });
    const rendered = try template.render(alloc, format_error_template, .{ .object = vars });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "interrupt_type", .{ .string = "FormatError" });
    if (template_kwargs) |kw| {
        if (kw == .object) {
            if (kw.object.get("finish_reason")) |fr| try extra.put(alloc, "finish_reason", fr);
        }
    }
    // La TUI distingue dos FormatError MUY distintos: "el modelo respondió
    // texto sin ninguna tool call" (respuesta conversacional: cerrar el turno)
    // y "la tool call vino malformada" (reintentar). Sin este flag, una simple
    // pregunta gastaba varias llamadas realimentando el template.
    try extra.put(alloc, "has_tool_calls", .{ .bool = has_tool_calls });
    var fe: std.json.ObjectMap = .empty;
    try fe.put(alloc, "role", .{ .string = "user" });
    try fe.put(alloc, "content", .{ .string = rendered });
    try fe.put(alloc, "extra", .{ .object = extra });
    return .{ .format_error = .{ .object = fe } };
}

fn boolField(o: std.json.ObjectMap, key: []const u8) bool {
    const v = o.get(key) orelse return false;
    return v == .bool and v.bool;
}

fn numField(o: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = o.get(key) orelse return null;
    if (v != .integer or v.integer < 0) return null;
    return std.math.cast(u32, v.integer) orelse std.math.maxInt(u32);
}

/// Lee y valida los argumentos del tool call Grepy. Cualquier argumento
/// invalido es FormatError: nunca se inventa un comando a medias.
fn grepyArgsFrom(args: ?Value) !grepy_mod.Args {
    const v = args orelse return error.InvalidArgs;
    if (v != .object) return error.InvalidArgs;
    const o = v.object;
    var a: grepy_mod.Args = .{ .query = strOf(o.get("query")) };
    if (a.query.len == 0) return error.InvalidArgs;
    if (o.get("mode")) |m| {
        if (m == .string) {
            const ms = strOf(m);
            if (ms.len > 0 and !std.mem.eql(u8, ms, "null")) {
                a.mode = grepy_mod.parseMode(ms) orelse return error.InvalidMode;
            } else {
                a.mode = .auto;
            }
        } else if (m == .null) {
            a.mode = .auto;
        } else return error.InvalidMode;
    }
    if (o.get("graph_op")) |g| {
        a.graph_op = grepy_mod.parseGraphOp(strOf(g));
    }
    if (o.get("path")) |pv| {
        if (strOf(pv).len > 0) a.path = strOf(pv);
    }
    if (o.get("include")) |iv| {
        if (strOf(iv).len > 0) a.include = strOf(iv);
    }
    if (o.get("file_type")) |fv| {
        if (strOf(fv).len > 0) a.file_type = strOf(fv);
    }
    a.ignore_case = boolField(o, "ignore_case");
    a.word = boolField(o, "word");
    a.fixed = boolField(o, "fixed");
    a.count = boolField(o, "count");
    a.files = boolField(o, "files");
    a.only_match = boolField(o, "only_match");
    a.context = numField(o, "context");
    a.limit = numField(o, "limit");
    if (a.mode == .unknown) return error.InvalidMode;
    return a;
}
fn funcField(tc: Value, key: []const u8) ?Value {
    if (tc != .object) return null;
    const f = tc.object.get("function") orelse return null;
    if (f != .object) return null;
    return f.object.get(key);
}

fn strOf(v: ?Value) []const u8 {
    if (v) |x| {
        if (x == .string) return x.string;
    }
    return "";
}

pub fn formatToolcallObservationMessages(
    alloc: std.mem.Allocator,
    actions: []const Value,
    outputs: []const Value,
    observation_template: []const u8,
    template_vars: ?Value,
    multimodal_regex: []const u8,
) ![]Value {
    var results: std.ArrayList(Value) = .empty;
    for (actions, 0..) |action, i| {
        var not_executed: std.json.ObjectMap = .empty;
        try not_executed.put(alloc, "output", .{ .string = "" });
        try not_executed.put(alloc, "returncode", .{ .integer = -1 });
        try not_executed.put(alloc, "exception_info", .{ .string = "action was not executed" });
        const output: Value = if (i < outputs.len) outputs[i] else .{ .object = not_executed };
        var vars: std.json.ObjectMap = .empty;
        if (template_vars) |tv| {
            if (tv == .object) {
                var it = tv.object.iterator();
                while (it.next()) |e| try vars.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
        }
        try vars.put(alloc, "output", output);
        const content = try template.render(alloc, observation_template, .{ .object = vars });
        var extra: std.json.ObjectMap = .empty;
        try extra.put(alloc, "raw_output", rawOutput(output));
        try extra.put(alloc, "returncode", actions_text.get(output, "returncode") orelse .{ .null = {} });
        try extra.put(alloc, "timestamp", .{ .float = fsutil.nowF64() });
        try extra.put(alloc, "exception_info", actions_text.get(output, "exception_info") orelse .{ .null = {} });
        if (actions_text.get(output, "extra")) |ox| {
            if (ox == .object) {
                var it = ox.object.iterator();
                while (it.next()) |e| try extra.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
        }
        var msg: std.json.ObjectMap = .empty;
        try msg.put(alloc, "content", .{ .string = content });
        try msg.put(alloc, "extra", .{ .object = extra });
        if (action == .object and action.object.get("tool_call_id") != null) {
            try msg.put(alloc, "tool_call_id", action.object.get("tool_call_id").?);
            try msg.put(alloc, "role", .{ .string = "tool" });
        } else {
            try msg.put(alloc, "role", .{ .string = "user" });
        }
        var msg_v = Value{ .object = msg };
        if (multimodal_regex.len > 0) {
            msg_v = try multimodal.expandMultimodalContent(alloc, msg_v, multimodal_regex);
        }
        try results.append(alloc, msg_v);
    }
    return results.items;
}

fn rawOutput(output: Value) Value {
    if (output == .object) {
        if (output.object.get("output")) |o| {
            if (o == .string) return o;
        }
    }
    return .{ .string = "" };
}
