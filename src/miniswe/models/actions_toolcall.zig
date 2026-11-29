//! Clon de minisweagent/models/utils/actions_toolcall.py.
const std = @import("std");
const grepy_mod = @import("../grepy.zig");
const todo_mod = @import("../todo.zig");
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

/// Herramienta built-in `web_search` para modelos servidos vía CLIProxyAPI
/// (p.ej. Gemini 3+ traducido a `googleSearch: {}`).
pub fn webSearchTool(alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
    var tool: std.json.ObjectMap = .empty;
    try tool.put(alloc, "type", .{ .string = "web_search" });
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
pub fn editFileTool(alloc: std.mem.Allocator) !Value {
    const props: []const struct { k: []const u8, v: []const u8 } = &.{
        .{ .k = "path", .v = "\"type\":\"string\",\"description\":\"File path (relative to the working directory or absolute).\"" },
        .{ .k = "old_string", .v = "\"type\":\"string\",\"description\":\"Exact text to replace (must match uniquely unless replace_all is true). Pass empty string \\\"\\\" ONLY to create a new file.\"" },
        .{ .k = "new_string", .v = "\"type\":\"string\",\"description\":\"Replacement text (or full file contents when creating a new file).\"" },
        .{ .k = "replace_all", .v = "\"type\":\"boolean\",\"description\":\"Replace every occurrence of old_string in the file (default false).\"" },
        .{ .k = "description", .v = "\"type\":\"string\",\"description\":\"Short title of this edit shown to the user (3-8 words, active voice).\"" },
    };
    var properties: std.json.ObjectMap = .empty;
    for (props) |prop| {
        const parsed = try std.json.parseFromSliceLeaky(Value, alloc, try std.fmt.allocPrint(alloc, "{{{s}}}", .{prop.v}), .{});
        try properties.put(alloc, prop.k, parsed);
    }
    var required = std.json.Array.init(alloc);
    try required.append(.{ .string = "path" });
    try required.append(.{ .string = "old_string" });
    try required.append(.{ .string = "new_string" });
    var parameters: std.json.ObjectMap = .empty;
    try parameters.put(alloc, "type", .{ .string = "object" });
    try parameters.put(alloc, "properties", .{ .object = properties });
    try parameters.put(alloc, "required", .{ .array = required });
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "edit_file" });
    try function.put(alloc, "description", .{ .string = "Edit a file by exact string replacement or create a new file (old_string = \"\"). Prefer edit_file over sed/python in bash: no shell escaping, atomic diff/revert, and automatic syntax & graph impact checks." });
    try function.put(alloc, "parameters", .{ .object = parameters });
    var tool: std.json.ObjectMap = .empty;
    try tool.put(alloc, "type", .{ .string = "function" });
    try tool.put(alloc, "function", .{ .object = function });
    return .{ .object = tool };
}

pub const todo_write_description =
    "Record and update a task checklist to plan multi-step work and show live progress in the terminal; " ++
    "skip it for greetings, quick answers, or trivial single-step tasks. " ++
    "Add one concise imperative item per concrete step before you start and mark the active step `in_progress` " ++
    "(mark several `in_progress` only when running steps in parallel). " ++
    "Send the COMPLETE task list on every call (replaces any previous list) and mark each item `completed` as soon as it finishes.";

pub fn todoWriteTool(alloc: std.mem.Allocator) !Value {
    const item_schema = try std.json.parseFromSliceLeaky(
        Value,
        alloc,
        \\{"type":"object","additionalProperties":false,"required":["content","status"],"properties":{
        \\  "content":{"type":"string","description":"What this step is — a short imperative line shown in the checklist UI."},
        \\  "status":{"type":"string","enum":["pending","in_progress","completed"],"description":"pending (not started) | in_progress (working now) | completed (done)."}
        \\}}
    ,
        .{},
    );
    var todos_prop: std.json.ObjectMap = .empty;
    try todos_prop.put(alloc, "type", .{ .string = "array" });
    try todos_prop.put(alloc, "description", .{ .string = "The COMPLETE task list, replacing any previous list." });
    try todos_prop.put(alloc, "items", item_schema);

    var properties: std.json.ObjectMap = .empty;
    try properties.put(alloc, "todos", .{ .object = todos_prop });

    var required = std.json.Array.init(alloc);
    try required.append(.{ .string = "todos" });

    var parameters: std.json.ObjectMap = .empty;
    try parameters.put(alloc, "type", .{ .string = "object" });
    try parameters.put(alloc, "additionalProperties", .{ .bool = false });
    try parameters.put(alloc, "properties", .{ .object = properties });
    try parameters.put(alloc, "required", .{ .array = required });

    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "todo_write" });
    try function.put(alloc, "description", .{ .string = todo_write_description });
    try function.put(alloc, "parameters", .{ .object = parameters });

    var tool: std.json.ObjectMap = .empty;
    try tool.put(alloc, "type", .{ .string = "function" });
    try tool.put(alloc, "function", .{ .object = function });
    return .{ .object = tool };
}

pub fn grepyTool(alloc: std.mem.Allocator) !Value {
    // v6d + la frase completa de multiline ("V6R", PLAN_GREPY_INDEXACION
    // §9.4): medido con el request real contra
    // glm-5.3-flash (+18 pp en la primera llamada, p = 4e-6) y DeepSeek
    // (+22 pp). `mode` obligatorio en el schema (el parser sigue aceptando
    // que falte); `explore` fuera del enum (el parser lo sigue aceptando).
    const props: []const struct { k: []const u8, v: []const u8 } = &.{
        .{ .k = "query", .v = "\"type\":\"string\",\"description\":\"Regex or string for exact, filename substring for filename, plain-language question for concept, symbol name for graph (Type::method for a method; file path for affected).\"" },
        .{ .k = "mode", .v = "\"type\":\"string\",\"enum\":[\"exact\",\"filename\",\"concept\",\"graph\",\"auto\"],\"description\":\"exact | filename | concept | graph (see the tool description). auto only if unsure: one word or a regex goes to exact, any phrase to concept.\"" },
        .{ .k = "graph_op", .v = "\"type\":\"string\",\"enum\":[\"callers\",\"callees\",\"impact\",\"node\",\"affected\"],\"description\":\"For graph (default impact): node, impact, callers, callees, affected (see the tool description).\"" },
        // #46 (auditoría 2026-11-03): toda ruta se interpreta desde el cwd de
        // la sesión (exact y filename corren ahí; concept y graph la
        // resuelven contra la raíz); antes decía «from the project root».
        .{ .k = "path", .v = "\"type\":\"string\",\"description\":\"Optional scope, relative to the current directory: a file or directory (exact, filename), a directory (concept), or the file that defines the symbol (graph, when several share its name; not for affected).\"" },
        .{ .k = "include", .v = "\"type\":\"string\",\"description\":\"One positive glob filter, e.g. *.zig\"" },
        .{ .k = "ignore_case", .v = "\"type\":\"boolean\"" },
        .{ .k = "word", .v = "\"type\":\"boolean\"" },
        .{ .k = "fixed", .v = "\"type\":\"boolean\",\"description\":\"Literal, not regex\"" },
        .{ .k = "multiline", .v = "\"type\":\"boolean\",\"description\":\"exact only: the regex may span lines.\"" },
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
    try required.append(.{ .string = "mode" });
    var parameters: std.json.ObjectMap = .empty;
    try parameters.put(alloc, "type", .{ .string = "object" });
    try parameters.put(alloc, "properties", .{ .object = properties });
    try parameters.put(alloc, "required", .{ .array = required });
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "Grepy" });
    try function.put(alloc, "description", .{ .string = grepy_description });
    try function.put(alloc, "parameters", .{ .object = parameters });
    var tool: std.json.ObjectMap = .empty;
    try tool.put(alloc, "type", .{ .string = "function" });
    try tool.put(alloc, "function", .{ .object = function });
    return .{ .object = tool };
}

/// Descripción vigente de Grepy (v8a, 2026-11-06; antes V6R). Es lo único
/// de Grepy que llega en todo request: el orden de decisión pone graph
/// primero para símbolos con nombre, y las reglas 2 y 3 se parten por la
/// pregunta que el modelo sí puede contestar: ¿sabes el texto exacto? Si
/// no sabe el nombre (adivinaría grafías), concept. Medido con GLM
/// (first_call + next_call, 6 muestras): familia concept 0,72 → 0,84
/// (p = 0,021), graph/literal/control dentro de |z| ≤ 1, +40 tokens.
/// `Grepy.md` la copia literal (un test compara las dos).
pub const grepy_description = "Search and map the code: the ONLY way to search files or code (never rg, grep, ag or find -name in bash). Always set mode. Decide in this order:\n" ++
    "1. The user names a function, method, class or type by its identifier (as written in code): graph. One call returns its code and relations; don't look for a definition with exact or filename. graph_op:\n" ++
    "   - node: read or explain it (source, callers, callees).\n" ++
    "   - impact: what breaks; also before renaming, deleting or changing its signature or return type (add node if you need the code too).\n" ++
    "   - callers: who calls it. callees: what it calls, to follow a flow.\n" ++
    "   - affected: test files that cover a changed file (query = its path).\n" ++
    "   Methods as Type::method or Type.method; if several symbols share the name, path = the file that defines yours. 0 callers for an exported or pub symbol: confirm with exact (macros, trait objects, interfaces and auto-imports are invisible to graph).\n" ++
    "2. You know the exact text (an error or UI message as the whole phrase, a config/env key, an identifier you have seen, a regex, every occurrence): exact; fixed: true for text with ( ) . [ ] ?. Code a formatter may wrap over several lines: multiline: true and \\s* between tokens. Put the whole condition in the regex (e.g. foo\\(\\s*[^,()]+,\\s*\" for calls whose 2nd argument is a string) so the matches are the answer: exact output is cut to about 9,000 characters of whole lines plus a per-file count of the rest. With multiline: true each match prints as one line (path:line: the matched text) and context is ignored.\n" ++
    "3. You do NOT know the name or its spelling (you would guess variants like payDebt|debtPayment, or the user described a behaviour in words): concept, one call, by meaning; then graph or exact with the names it reveals. Query in English, in the code's words, whatever the user's language.\n" ++
    "4. Part of a file or directory name: filename.\n" ++
    "History (when or why something changed): git log -S / -L in bash.\n" ++
    "Before reading a file over ~200 lines with sed or cat, get its map: mode graph, query = the file path, no graph_op (its symbols with their line numbers, about 5% of the file); then read only the lines you need.\n" ++
    "After a signature edit the harness appends graph impact to that command's output.";
pub const ParseOptions = struct {
    /// Con Grepy activo: bash no puede buscar en archivos (grep, rg, ...).
    forbid_bash_search: bool = false,
    /// Cómo construir los comandos Grepy (motor de concept, raíz, shaping).
    /// null = los comandos históricos.
    grepy: ?grepy_mod.BuildOptions = null,
    /// Un call vetado se convierte en acción `rejected` y el resto de la
    /// respuesta corre. Solo quien sabe atender `rejected` (la TUI) lo pide:
    /// el agente batch ejecutaría el comando vetado.
    partial_veto: bool = false,
    /// Raíz del proyecto: con ella el veto deja pasar lo que Grepy no puede
    /// buscar (`git grep <rev>`, logs fuera del proyecto). "" = sin
    /// exenciones.
    project_root: []const u8 = "",
    /// Habilita la herramienta nativa `edit_file`.
    allow_edit_file: bool = false,
    /// Habilita la herramienta nativa `todo_write`.
    allow_todo_write: bool = false,
};

/// Texto del veto: lo mismo que pide la descripción (graph node para un
/// símbolo con nombre, exact para texto).
pub const veto_format = "Searching files with '{s}' in bash is disabled: call the Grepy tool instead (exact for text or regex, filename for paths/names, graph node/impact for a known symbol, concept for ideas). Piping another command's output into grep is still fine.";

/// Lo que recibe un call vetado cuando el resto de la respuesta sí corre.
pub const veto_partial_suffix = " This call was not run; the other calls in your response ran.";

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
    // Vetos de bash: si la respuesta trae algún call válido, los válidos
    // corren y el vetado recibe el texto del veto como observación (antes se
    // tiraba la respuesta entera: 34 respuestas y 99k tokens en las sesiones
    // reales). Si todos están vetados, FormatError como siempre.
    var rejected: usize = 0;
    var first_veto: ?[]const u8 = null;
    for (tool_calls) |tc| {
        var error_msg: std.ArrayList(u8) = .empty;
        var veto_msg: ?[]const u8 = null;
        const name = strOf(funcField(tc, "name"));
        const args_str = strOf(funcField(tc, "arguments"));
        var args: ?Value = null;
        switch (try parseArgs(alloc, args_str)) {
            .ok => |v| args = v,
            .err => |e| try error_msg.appendSlice(alloc, try argsErrorText(alloc, e)),
        }
        const is_grepy = std.mem.eql(u8, name, "Grepy");
        const is_edit_file = opts.allow_edit_file and std.mem.eql(u8, name, "edit_file");
        const is_todo_write = opts.allow_todo_write and std.mem.eql(u8, name, "todo_write");
        var grepy_command: ?[]const u8 = null;
        var grepy_label: ?[]const u8 = null;
        var grepy_meta: ?Value = null;
        var edit_file_meta: ?Value = null;
        var edit_file_cmd: ?[]const u8 = null;
        var todo_write_meta: ?Value = null;
        var todo_write_cmd: ?[]const u8 = null;
        if (is_grepy) {
            if (grepyArgsFrom(alloc, args)) |parsed_args| {
                const build_opts = opts.grepy orelse grepy_mod.BuildOptions{};
                grepy_command = grepy_mod.buildCommandWith(alloc, parsed_args.args, build_opts) catch null;
                grepy_label = grepy_mod.displayLabel(alloc, parsed_args.args) catch null;
                if (grepy_command != null) grepy_meta = try grepyMeta(alloc, parsed_args, build_opts);
            } else |_| {}
            if (grepy_command == null) {
                try error_msg.appendSlice(alloc, "Invalid Grepy arguments: 'query' is required and 'mode' must be exact, filename, concept, graph or auto. ");
            }
        } else if (is_edit_file) {
            if (args != null and args.? == .object) {
                const ao = args.?.object;
                const p_v = ao.get("path");
                const old_v = ao.get("old_string");
                const new_v = ao.get("new_string");
                if (p_v == null or p_v.? != .string or std.mem.trim(u8, p_v.?.string, " \t\r\n").len == 0 or std.mem.indexOfScalar(u8, p_v.?.string, 0) != null) {
                    try error_msg.appendSlice(alloc, "Invalid edit_file arguments: 'path' must be a non-empty string. ");
                } else if (old_v == null or old_v.? != .string) {
                    try error_msg.appendSlice(alloc, "Invalid edit_file arguments: 'old_string' must be a string (use \"\" to create a new file). ");
                } else if (new_v == null or new_v.? != .string) {
                    try error_msg.appendSlice(alloc, "Invalid edit_file arguments: 'new_string' must be a string. ");
                } else {
                    var em: std.json.ObjectMap = .empty;
                    try em.put(alloc, "path", p_v.?);
                    try em.put(alloc, "old_string", old_v.?);
                    try em.put(alloc, "new_string", new_v.?);
                    try em.put(alloc, "replace_all", .{ .bool = boolField(ao, "replace_all") });
                    edit_file_meta = .{ .object = em };
                    edit_file_cmd = try std.fmt.allocPrint(alloc, "edit_file {s}", .{p_v.?.string});
                }
            } else {
                try error_msg.appendSlice(alloc, "Invalid edit_file arguments: expected JSON object with path, old_string and new_string. ");
            }
        } else if (is_todo_write) {
            if (error_msg.items.len == 0) {
                switch (try todo_mod.parseArgs(alloc, args)) {
                    .ok => |items| {
                        defer todo_mod.freeItems(alloc, items);
                        todo_write_meta = try todo_mod.toJsonValue(alloc, items);
                        todo_write_cmd = try todo_mod.formatCommandLabel(alloc, items);
                    },
                    .err => |msg| {
                        try error_msg.appendSlice(alloc, msg);
                        try error_msg.append(alloc, ' ');
                    },
                }
            }
        } else if (!std.mem.eql(u8, name, "bash")) {
            try error_msg.appendSlice(alloc, try std.fmt.allocPrint(alloc, "Unknown tool '{s}'.", .{name}));
        }
        if (!is_grepy and !is_edit_file and !is_todo_write) {
            const command = if (args) |v| (if (v == .object) v.object.get("command") else null) else null;
            if (command == null) {
                try error_msg.appendSlice(alloc, "Missing 'command' argument in bash tool call.");
            } else if (command.? != .string) {
                try error_msg.appendSlice(alloc, "The 'command' argument in bash tool call must be a string.");
            } else if (opts.forbid_bash_search) {
                const bash_cmd = strOf(command);
                const violation = if (opts.project_root.len > 0)
                    try grepy_mod.bashSearchViolationIn(alloc, bash_cmd, opts.project_root)
                else
                    grepy_mod.bashSearchViolation(bash_cmd);
                if (violation) |bin| veto_msg = try std.fmt.allocPrint(alloc, veto_format, .{bin});
            }
        }
        if (veto_msg != null and !opts.partial_veto) {
            try error_msg.appendSlice(alloc, veto_msg.?);
            veto_msg = null;
        }
        if (error_msg.items.len > 0) {
            if (veto_msg) |vm| try error_msg.appendSlice(alloc, vm);
            const msg = std.mem.trim(u8, error_msg.items, " \t\n\r");
            return formatError(alloc, format_error_template, template_kwargs, msg, true);
        }
        var o: std.json.ObjectMap = .empty;
        if (veto_msg) |vm| {
            rejected += 1;
            if (first_veto == null) first_veto = vm;
            try o.put(alloc, "command", args.?.object.get("command").?);
            try o.put(alloc, "rejected", .{ .string = try std.fmt.allocPrint(alloc, "{s}{s}", .{ vm, veto_partial_suffix }) });
            try o.put(alloc, "tool_call_id", .{ .string = try alloc.dupe(u8, strOf(tc.object.get("id"))) });
            try actions.append(alloc, .{ .object = o });
            continue;
        }
        if (grepy_command) |cmd| {
            try o.put(alloc, "command", .{ .string = cmd });
            // El TUI pinta "Grepy <etiqueta>" en vez del comando traducido.
            if (grepy_label) |lbl| try o.put(alloc, "grepy", .{ .string = lbl });
            // Lo que el post-proceso del arnés necesita (forma de la salida,
            // cross-check del grafo, notas): metadato, no llega al modelo.
            if (grepy_meta) |meta| try o.put(alloc, "grepy_meta", meta);
        } else if (edit_file_cmd) |ecmd| {
            try o.put(alloc, "command", .{ .string = ecmd });
            try o.put(alloc, "edit_file", edit_file_meta.?);
            if (args.?.object.get("description")) |d| {
                if (d == .string and std.mem.trim(u8, d.string, " \t\r\n").len > 0) try o.put(alloc, "description", d);
            }
        } else if (todo_write_cmd) |tcmd| {
            try o.put(alloc, "command", .{ .string = tcmd });
            try o.put(alloc, "todo_write", todo_write_meta.?);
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
    if (rejected > 0 and rejected == actions.items.len) {
        return formatError(alloc, format_error_template, template_kwargs, first_veto.?, true);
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
    // Algunos modelos mandan "true" como texto.
    if (v == .string) return std.mem.eql(u8, v.string, "true");
    return v == .bool and v.bool;
}

fn numField(o: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = o.get(key) orelse return null;
    // `5.0` y "5" también son 5.
    if (v == .float) {
        if (v.float < 0 or v.float != @floor(v.float) or v.float > 4e9) return null;
        return @intFromFloat(v.float);
    }
    if (v == .string) return std.fmt.parseInt(u32, std.mem.trim(u8, v.string, " "), 10) catch null;
    if (v != .integer or v.integer < 0) return null;
    return std.math.cast(u32, v.integer) orelse std.math.maxInt(u32);
}

pub const GrepyParsed = struct {
    args: grepy_mod.Args,
    /// Aviso para el modelo (p. ej. entidades HTML decodificadas en el query).
    note: ?[]const u8 = null,
};

/// Lee y valida los argumentos del tool call Grepy. Cualquier argumento
/// invalido es FormatError: nunca se inventa un comando a medias.
fn grepyArgsFrom(alloc: std.mem.Allocator, args: ?Value) !GrepyParsed {
    const v = args orelse return error.InvalidArgs;
    if (v != .object) return error.InvalidArgs;
    const o = v.object;
    var a: grepy_mod.Args = .{ .query = strOf(o.get("query")) };
    if (a.query.len == 0) return error.InvalidArgs;
    // Un NUL corta el comando al pasarlo a la shell.
    if (std.mem.indexOfScalar(u8, a.query, 0) != null) return error.InvalidArgs;
    var note: ?[]const u8 = null;
    // GLM manda a veces `&lt;Toaster` en vez de `<Toaster`.
    if (try grepy_mod.decodeEntities(alloc, a.query)) |decoded| {
        if (std.mem.indexOfScalar(u8, decoded, 0) != null) return error.InvalidArgs;
        note = try std.fmt.allocPrint(alloc, "[Grepy: decoded HTML entities in the query; searched for: {s}]", .{decoded});
        a.query = decoded;
    }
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
    a.multiline = boolField(o, "multiline");
    a.count = boolField(o, "count");
    a.files = boolField(o, "files");
    a.only_match = boolField(o, "only_match");
    a.context = numField(o, "context");
    a.limit = numField(o, "limit");
    if (a.mode == .unknown) return error.InvalidMode;
    return .{ .args = a, .note = note };
}

/// Metadato del post-proceso Grepy (grepy_shape): modo y motor resueltos y
/// lo que cambia la forma de la salida.
fn grepyMeta(alloc: std.mem.Allocator, parsed: GrepyParsed, opts: grepy_mod.BuildOptions) !Value {
    const a = parsed.args;
    const mode = grepy_mod.resolveMode(a);
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "mode", .{ .string = @tagName(mode) });
    const file_map = grepy_mod.isFileMap(a);
    const engine: []const u8 = switch (mode) {
        .exact, .filename => "rg",
        .concept => @tagName(opts.concept),
        .graph => if (file_map) @tagName(grepy_mod.fileMapEngineFor(a, opts)) else @tagName(grepy_mod.graphEngineFor(a, opts)),
        .auto, .unknown => "",
    };
    try m.put(alloc, "engine", .{ .string = engine });
    // `map`: graph node con una ruta (el mapa del archivo, grepy_read).
    if (mode == .graph) try m.put(alloc, "op", .{ .string = if (file_map) "map" else @tagName(a.graph_op orelse grepy_mod.default_graph_op) });
    try m.put(alloc, "query", .{ .string = a.query });
    if (a.path) |p| try m.put(alloc, "path", .{ .string = p });
    if (a.file_type) |t| try m.put(alloc, "file_type", .{ .string = t });
    if (a.include) |g| try m.put(alloc, "include", .{ .string = g });
    if (a.limit) |n| if (n > 0) try m.put(alloc, "limit", .{ .integer = n });
    try m.put(alloc, "shaped", .{ .bool = opts.shaped });
    if (a.multiline) try m.put(alloc, "multiline", .{ .bool = true });
    if (a.fixed) try m.put(alloc, "fixed", .{ .bool = true });
    if (a.ignore_case) try m.put(alloc, "ignore_case", .{ .bool = true });
    if (a.count or a.files) try m.put(alloc, "listing", .{ .bool = true });
    if (a.only_match) try m.put(alloc, "only_match", .{ .bool = true });
    if (parsed.note) |n| try m.put(alloc, "note", .{ .string = n });
    return .{ .object = m };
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
