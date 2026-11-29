//! Presentación detallada de herramientas de Thrifty (va más allá de fx).
//!
//! fx pinta cada comando como "● Ran <cmd>" en gris y deja la salida y los
//! diffs detrás de ctrl+o. Aquí cada paso se lee de un vistazo:
//!
//!   ⏺ Read the project memory index        título blanco, viñeta por estado
//!     ⎿  $ cat MEMORY.md                    comando resaltado (sh)
//!        primera línea de la salida         vista previa atenuada
//!        … +41 lines (ctrl+o to view)
//!
//!   ⏺ Update(src/app.zig)                  un bloque por archivo que cambió
//!     ⎿  Added 3 lines, removed 1 line
//!        140    contexto
//!        141 -  antes                        franja roja tenue
//!        141 +  después                      franja verde tenue
//!
//! La viñeta grande (⏺) es trabajo terminado; el trabajo en curso vive en la
//! fila de actividad con la viñeta chica (•). Funciones puras: reciben la
//! paleta y el ancho, devuelven bytes listos para el transcript.
const std = @import("std");
const diff = @import("diff.zig");
const todo_mod = @import("../shared/todo_types.zig");
const display_width = @import("../shared/display_width.zig");
const text_utils = @import("../shared/text_utils.zig");
const code_highlight = @import("../agent/presentation/code_highlight.zig");
const languages = @import("../agent/presentation/code_highlight_languages.zig");

const Allocator = std.mem.Allocator;
const DiffLine = diff.DiffLine;

pub const done_glyph = "⏺";
const child_prefix = "  ⎿  ";
/// Columnas de `child_prefix`: las filas siguientes del bloque se alinean ahí.
const child_indent = "     ";
const child_cols: usize = 5;

/// Filas de salida a la vista: el éxito enseña el principio; un fallo, el
/// final (ahí suelen estar el error y el resumen).
pub const preview_rows_ok: usize = 3;
pub const preview_rows_failed: usize = 5;
/// Filas de diff por archivo antes de doblar a ctrl+o.
pub const diff_rows_max: usize = 16;
/// Primeras filas de un archivo nuevo.
pub const write_rows_max: usize = 8;
pub const diff_context: usize = 3;

pub const Outcome = enum { ok, failed, timed_out, interrupted };
pub const Kind = enum { command, search };

pub const Palette = struct {
    title: []const u8 = "",
    dim: []const u8 = "",
    faint: []const u8 = "",
    ok: []const u8 = "",
    search: []const u8 = "",
    failed: []const u8 = "",
    interrupted: []const u8 = "",
    added_bg: []const u8 = "",
    removed_bg: []const u8 = "",
    added_fg: []const u8 = "",
    removed_fg: []const u8 = "",
    bold: []const u8 = "",
    reset: []const u8 = "",
    /// Resaltado de sintaxis del comando y de las líneas cambiadas.
    highlight: bool = false,
    light: bool = false,

    /// Sin estilos: los contratos comparan la forma del texto.
    pub const plain: Palette = .{};

    /// Paleta de la TUI: texto principal casi blanco, secundario en gris,
    /// color solo donde distingue algo (estado, búsqueda, diff).
    pub fn forTheme(light: bool, truecolor: bool) Palette {
        const reset = "\x1b[0m";
        const bold = "\x1b[1m";
        if (light) return if (truecolor) .{
            .title = "\x1b[38;5;233m",
            .dim = "\x1b[38;5;242m",
            .faint = "\x1b[38;5;246m",
            .ok = "\x1b[38;2;26;140;80m",
            .search = "\x1b[38;2;36;110;210m",
            .failed = "\x1b[38;2;200;45;55m",
            .interrupted = "\x1b[38;2;176;118;12m",
            .added_bg = "\x1b[48;2;218;244;224m\x1b[38;5;233m",
            .removed_bg = "\x1b[48;2;252;226;226m\x1b[38;5;233m",
            .added_fg = "\x1b[38;2;26;140;80m",
            .removed_fg = "\x1b[38;2;200;45;55m",
            .bold = bold,
            .reset = reset,
            .highlight = true,
            .light = true,
        } else .{
            .title = "\x1b[38;5;233m",
            .dim = "\x1b[38;5;242m",
            .faint = "\x1b[38;5;246m",
            .ok = "\x1b[38;5;28m",
            .search = "\x1b[38;5;26m",
            .failed = "\x1b[38;5;160m",
            .interrupted = "\x1b[38;5;136m",
            .added_bg = "\x1b[48;5;194m\x1b[38;5;233m",
            .removed_bg = "\x1b[48;5;224m\x1b[38;5;233m",
            .added_fg = "\x1b[38;5;28m",
            .removed_fg = "\x1b[38;5;160m",
            .bold = bold,
            .reset = reset,
            .highlight = true,
            .light = true,
        };
        return if (truecolor) .{
            .title = "\x1b[38;5;255m",
            .dim = "\x1b[38;5;246m",
            .faint = "\x1b[38;5;241m",
            .ok = "\x1b[38;2;78;201;132m",
            .search = "\x1b[38;2;110;168;255m",
            .failed = "\x1b[38;2;242;92;98m",
            .interrupted = "\x1b[38;2;232;184;84m",
            .added_bg = "\x1b[48;2;24;56;36m\x1b[38;5;255m",
            .removed_bg = "\x1b[48;2;68;28;32m\x1b[38;5;255m",
            .added_fg = "\x1b[38;2;78;201;132m",
            .removed_fg = "\x1b[38;2;242;92;98m",
            .bold = bold,
            .reset = reset,
            .highlight = true,
        } else .{
            .title = "\x1b[38;5;255m",
            .dim = "\x1b[38;5;246m",
            .faint = "\x1b[38;5;241m",
            .ok = "\x1b[38;5;78m",
            .search = "\x1b[38;5;75m",
            .failed = "\x1b[38;5;203m",
            .interrupted = "\x1b[38;5;179m",
            .added_bg = "\x1b[48;5;22m\x1b[38;5;255m",
            .removed_bg = "\x1b[48;5;52m\x1b[38;5;255m",
            .added_fg = "\x1b[38;5;78m",
            .removed_fg = "\x1b[38;5;203m",
            .bold = bold,
            .reset = reset,
            .highlight = true,
        };
    }
};

// ---------- comandos ----------

pub const CommandRow = struct {
    kind: Kind = .command,
    /// Qué hace (la descripción del modelo o `fallbackTitle`).
    title: []const u8,
    /// Detalle tenue tras el título, p. ej. "(concept 'x')" de Grepy.
    detail: []const u8 = "",
    /// Se pinta como "$ <comando>"; null para las búsquedas de Grepy.
    command: ?[]const u8 = null,
    output: []const u8 = "",
    outcome: Outcome = .ok,
    exit_code: i64 = 0,
};

pub fn renderCommand(alloc: Allocator, row: CommandRow, cols: u16, pal: Palette) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const width = usableWidth(cols);
    const bullet = switch (row.outcome) {
        .ok => if (row.kind == .search) pal.search else pal.ok,
        .failed, .timed_out => pal.failed,
        .interrupted => pal.interrupted,
    };
    try appendHeader(alloc, &out, bullet, row.title, "", row.detail, width, pal);

    var first = true;
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(alloc);

    if (row.command) |command| {
        const trimmed = std.mem.trim(u8, command, " \t\r\n");
        const first_line = if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl| trimmed[0..nl] else trimmed;
        const more_lines = std.mem.count(u8, trimmed, "\n");
        scratch.clearRetainingCapacity();
        try scratch.appendSlice(alloc, pal.dim);
        try scratch.appendSlice(alloc, "$ ");
        try appendCode(alloc, &scratch, first_line, "sh", pal.dim, pal);
        if (more_lines > 0) {
            try scratch.appendSlice(alloc, pal.faint);
            try appendFmt(alloc, &scratch, " (+{d} {s})", .{ more_lines, plural(more_lines, "line", "lines") });
        }
        try appendChild(alloc, &out, &first, scratch.items, width, pal);
    }

    const lines = try outputLines(alloc, row.output);
    defer freeLines(alloc, lines);
    const tail = row.outcome != .ok;
    const limit: usize = if (tail) preview_rows_failed else preview_rows_ok;
    const shown = @min(lines.len, limit);
    const hidden = lines.len - shown;
    if (tail and hidden > 0) try appendHiddenHint(alloc, &out, &first, hidden, " above", width, pal);
    const start: usize = if (tail) lines.len - shown else 0;
    for (lines[start .. start + shown]) |line| {
        scratch.clearRetainingCapacity();
        try scratch.appendSlice(alloc, pal.dim);
        try scratch.appendSlice(alloc, line);
        try appendChild(alloc, &out, &first, scratch.items, width, pal);
    }
    if (!tail and hidden > 0) try appendHiddenHint(alloc, &out, &first, hidden, "", width, pal);

    scratch.clearRetainingCapacity();
    switch (row.outcome) {
        .ok => if (lines.len == 0 and row.command == null) {
            try scratch.appendSlice(alloc, pal.dim);
            try scratch.appendSlice(alloc, if (row.kind == .search) "No matches" else "(no output)");
        },
        .failed => {
            try scratch.appendSlice(alloc, pal.failed);
            try appendFmt(alloc, &scratch, "Exited {d}", .{row.exit_code});
        },
        .timed_out => {
            try scratch.appendSlice(alloc, pal.failed);
            try scratch.appendSlice(alloc, "Timed out");
        },
        .interrupted => {
            try scratch.appendSlice(alloc, pal.interrupted);
            try scratch.appendSlice(alloc, "Interrupted");
            try scratch.appendSlice(alloc, pal.faint);
            try scratch.appendSlice(alloc, " · esc");
        },
    }
    if (scratch.items.len > 0) try appendChild(alloc, &out, &first, scratch.items, width, pal);
    return out.toOwnedSlice(alloc);
}

pub const todo_rows_max: usize = 6;

pub fn renderTodoList(alloc: Allocator, items: []const todo_mod.Item, cols: u16, pal: Palette) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const width = usableWidth(cols);

    var first = true;
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(alloc);

    if (items.len == 0) {
        try out.appendSlice(alloc, pal.dim);
        try out.appendSlice(alloc, done_glyph);
        try out.appendSlice(alloc, pal.reset);
        try out.append(alloc, ' ');
        scratch.clearRetainingCapacity();
        try scratch.appendSlice(alloc, pal.title);
        try scratch.appendSlice(alloc, "Tasks");
        try scratch.appendSlice(alloc, pal.dim);
        try scratch.appendSlice(alloc, " (cleared)");
        try appendClipped(alloc, &out, scratch.items, width -| 2, pal);
        try out.appendSlice(alloc, pal.reset);
        try out.append(alloc, '\n');

        scratch.clearRetainingCapacity();
        try scratch.appendSlice(alloc, pal.dim);
        try scratch.appendSlice(alloc, "Task list cleared");
        try appendChild(alloc, &out, &first, scratch.items, width, pal);
        return out.toOwnedSlice(alloc);
    }

    const summary = todo_mod.summarize(items);
    const bullet = if (summary.done == summary.total) pal.ok else pal.search;

    try out.appendSlice(alloc, bullet);
    try out.appendSlice(alloc, done_glyph);
    try out.appendSlice(alloc, pal.reset);
    try out.append(alloc, ' ');

    scratch.clearRetainingCapacity();
    try scratch.appendSlice(alloc, pal.title);
    try scratch.appendSlice(alloc, "Tasks");
    try scratch.appendSlice(alloc, pal.dim);
    if (summary.active_content) |active| {
        if (summary.active_extra > 0) {
            try appendFmt(alloc, &scratch, " ({d}/{d} completed · ", .{ summary.done, summary.total });
            try appendSanitizedLine(alloc, &scratch, active);
            try appendFmt(alloc, &scratch, " +{d})", .{summary.active_extra});
        } else {
            try appendFmt(alloc, &scratch, " ({d}/{d} completed · ", .{ summary.done, summary.total });
            try appendSanitizedLine(alloc, &scratch, active);
            try scratch.append(alloc, ')');
        }
    } else {
        try appendFmt(alloc, &scratch, " ({d}/{d} completed)", .{ summary.done, summary.total });
    }
    try appendClipped(alloc, &out, scratch.items, width -| 2, pal);
    try out.appendSlice(alloc, pal.reset);
    try out.append(alloc, '\n');

    var start: usize = 0;
    var end: usize = items.len;
    if (items.len > todo_rows_max) {
        var focus: ?usize = null;
        for (items, 0..) |it, idx| {
            if (it.status == .in_progress) {
                focus = idx;
                break;
            }
        }
        if (focus == null) {
            var idx = items.len;
            while (idx > 0) {
                idx -= 1;
                if (items[idx].status == .completed) {
                    focus = idx;
                    break;
                }
            }
        }
        const anchor = focus orelse 0;
        const before_budget = (todo_rows_max - 1) / 2;
        start = @min(anchor -| before_budget, items.len - todo_rows_max);
        end = start + todo_rows_max;
    }

    if (start > 0) {
        scratch.clearRetainingCapacity();
        try scratch.appendSlice(alloc, pal.faint);
        try appendFmt(alloc, &scratch, "… +{d} {s} above (ctrl+o to view)", .{ start, plural(start, "task", "tasks") });
        try appendChild(alloc, &out, &first, scratch.items, width, pal);
    }

    for (items[start..end]) |item| {
        scratch.clearRetainingCapacity();
        switch (item.status) {
            .completed => {
                try scratch.appendSlice(alloc, pal.ok);
                try scratch.appendSlice(alloc, "✓");
                try scratch.appendSlice(alloc, pal.reset);
                try scratch.append(alloc, ' ');
                try scratch.appendSlice(alloc, pal.dim);
            },
            .in_progress => {
                try scratch.appendSlice(alloc, pal.search);
                try scratch.appendSlice(alloc, "●");
                try scratch.appendSlice(alloc, pal.reset);
                try scratch.append(alloc, ' ');
                try scratch.appendSlice(alloc, pal.title);
            },
            .pending => {
                try scratch.appendSlice(alloc, pal.faint);
                try scratch.appendSlice(alloc, "○");
                try scratch.appendSlice(alloc, pal.reset);
                try scratch.append(alloc, ' ');
                try scratch.appendSlice(alloc, pal.dim);
            },
        }
        try appendSanitizedLine(alloc, &scratch, item.content);
        try appendChild(alloc, &out, &first, scratch.items, width, pal);
    }

    if (end < items.len) {
        const remaining = items.len - end;
        scratch.clearRetainingCapacity();
        try scratch.appendSlice(alloc, pal.faint);
        try appendFmt(alloc, &scratch, "… +{d} more {s} (ctrl+o to view)", .{ remaining, plural(remaining, "task", "tasks") });
        try appendChild(alloc, &out, &first, scratch.items, width, pal);
    }

    return out.toOwnedSlice(alloc);
}

/// Título de respaldo cuando el modelo no describió el comando: el verbo de
/// lo que el comando hace a primera vista, sin adivinar más allá.
pub fn fallbackTitle(alloc: Allocator, command: []const u8) ![]u8 {
    var words: std.ArrayList([]const u8) = .empty;
    defer words.deinit(alloc);
    const segment = mainSegment(command);
    var it = std.mem.tokenizeAny(u8, segment, " \t\r\n");
    while (it.next()) |word| {
        // Asignaciones de entorno delante del programa (FOO=1 cmd).
        if (words.items.len == 0 and std.mem.indexOfScalar(u8, word, '=') != null) continue;
        try words.append(alloc, word);
        if (words.items.len >= 8) break;
    }
    if (words.items.len == 0) return alloc.dupe(u8, "Run command");
    const program = std.fs.path.basename(words.items[0]);
    const args = words.items[1..];
    const target = lastOperand(args);
    const eql = std.mem.eql;

    if (isOneOf(program, &.{ "cat", "head", "tail", "less", "more", "bat", "nl", "wc" })) {
        return if (target) |t| std.fmt.allocPrint(alloc, "Read {s}", .{std.fs.path.basename(t)}) else alloc.dupe(u8, "Read file");
    }
    if (eql(u8, program, "sed")) {
        const in_place = for (args) |a| {
            if (std.mem.startsWith(u8, a, "-i")) break true;
        } else false;
        const verb = if (in_place) "Edit" else "Read";
        return if (target) |t| std.fmt.allocPrint(alloc, "{s} {s}", .{ verb, std.fs.path.basename(t) }) else alloc.dupe(u8, verb);
    }
    if (isOneOf(program, &.{ "ls", "tree", "eza", "exa" })) {
        return std.fmt.allocPrint(alloc, "List {s}", .{target orelse "files"});
    }
    if (isOneOf(program, &.{ "find", "fd" })) return alloc.dupe(u8, "Find files");
    if (eql(u8, program, "git") and args.len > 0) return std.fmt.allocPrint(alloc, "Git {s}", .{args[0]});
    if (isOneOf(program, &.{ "mkdir", "rm", "mv", "cp", "touch", "chmod" })) {
        const verb = if (eql(u8, program, "mkdir"))
            "Create directory"
        else if (eql(u8, program, "rm"))
            "Remove"
        else if (eql(u8, program, "mv"))
            "Move"
        else if (eql(u8, program, "cp"))
            "Copy"
        else if (eql(u8, program, "touch"))
            "Touch"
        else
            "Change mode of";
        return if (target) |t| std.fmt.allocPrint(alloc, "{s} {s}", .{ verb, t }) else alloc.dupe(u8, verb);
    }
    if (isOneOf(program, &.{ "python", "python3", "node", "bun", "deno", "ruby", "perl" })) {
        if (target) |t| if (std.mem.indexOfScalar(u8, t, '.') != null) return std.fmt.allocPrint(alloc, "Run {s}", .{std.fs.path.basename(t)});
        return std.fmt.allocPrint(alloc, "Run a {s} script", .{program});
    }
    if (isOneOf(program, &.{ "zig", "cargo", "go", "npm", "pnpm", "yarn", "make", "pytest", "uv", "swift" })) {
        if (args.len > 0 and args[0].len > 0 and args[0][0] != '-') {
            return std.fmt.allocPrint(alloc, "Run {s} {s}", .{ program, args[0] });
        }
        return std.fmt.allocPrint(alloc, "Run {s}", .{program});
    }
    if (isOneOf(program, &.{ "curl", "wget" })) return alloc.dupe(u8, "Fetch URL");
    if (isOneOf(program, &.{ "echo", "printf" })) return alloc.dupe(u8, "Print text");
    return std.fmt.allocPrint(alloc, "Run {s}", .{program});
}

/// El tramo que manda: se saltan los "cd X &&" del principio.
fn mainSegment(command: []const u8) []const u8 {
    var rest = std.mem.trim(u8, command, " \t\r\n");
    while (std.mem.startsWith(u8, rest, "cd ")) {
        const cut = std.mem.indexOfAny(u8, rest, "&;") orelse break;
        var next = cut;
        while (next < rest.len and (rest[next] == '&' or rest[next] == ';' or rest[next] == ' ')) next += 1;
        rest = rest[next..];
    }
    const end = std.mem.indexOfAny(u8, rest, "|;&\n") orelse rest.len;
    return rest[0..end];
}

fn lastOperand(args: []const []const u8) ?[]const u8 {
    var i = args.len;
    while (i > 0) {
        i -= 1;
        const a = args[i];
        if (a.len == 0 or a[0] == '-' or a[0] == '>' or a[0] == '<' or a[0] == '\'' or a[0] == '"') continue;
        return a;
    }
    return null;
}

fn isOneOf(word: []const u8, set: []const []const u8) bool {
    for (set) |s| if (std.mem.eql(u8, word, s)) return true;
    return false;
}

// ---------- archivos que cambiaron ----------

pub const FileChange = struct {
    /// Ruta para mostrar (relativa al cwd cuando cae dentro).
    path: []const u8,
    /// null = el archivo no existía (Write).
    before: ?[]const u8,
    /// null = el archivo ya no existe (Delete).
    after: ?[]const u8,

    pub fn verb(self: FileChange) []const u8 {
        if (self.before == null) return "Write";
        if (self.after == null) return "Delete";
        return "Update";
    }
};

pub const Stats = struct { added: usize = 0, removed: usize = 0 };

pub fn renderFileChange(alloc: Allocator, change: FileChange, cols: u16, pal: Palette) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const width = usableWidth(cols);

    const lines = try lineDiff(alloc, change.before orelse "", change.after orelse "");
    defer alloc.free(lines);
    const stats = countStats(lines);

    var detail: std.ArrayList(u8) = .empty;
    defer detail.deinit(alloc);
    try appendFmt(alloc, &detail, "({s})", .{change.path});
    try appendHeader(alloc, &out, pal.ok, change.verb(), pal.bold, detail.items, width, pal);

    var first = true;
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(alloc);
    try scratch.appendSlice(alloc, pal.dim);
    if (change.before == null) {
        try appendCount(alloc, &scratch, "Wrote ", stats.added, pal);
    } else if (change.after == null) {
        try appendCount(alloc, &scratch, "Removed ", stats.removed, pal);
    } else if (stats.added == 0 and stats.removed == 0) {
        const b = change.before orelse "";
        const a_text = change.after orelse "";
        const b_crlf = std.mem.indexOf(u8, b, "\r\n") != null;
        const a_crlf = std.mem.indexOf(u8, a_text, "\r\n") != null;
        if (b_crlf and !a_crlf) {
            try scratch.appendSlice(alloc, "Line endings changed (CRLF \u{2192} LF)");
        } else if (!b_crlf and a_crlf) {
            try scratch.appendSlice(alloc, "Line endings changed (LF \u{2192} CRLF)");
        } else {
            try scratch.appendSlice(alloc, "Only whitespace at the end of the file changed");
        }
    } else {
        if (stats.added > 0) try appendCount(alloc, &scratch, "Added ", stats.added, pal);
        if (stats.removed > 0) {
            try scratch.appendSlice(alloc, if (stats.added > 0) ", removed " else "Removed ");
            try appendCount(alloc, &scratch, "", stats.removed, pal);
        }
    }
    try appendChild(alloc, &out, &first, scratch.items, width, pal);
    if (change.after == null) return out.toOwnedSlice(alloc);

    const lang = languageOf(change.path);
    var max_num: u32 = 1;
    for (lines) |line| max_num = @max(max_num, line.new_num orelse line.old_num orelse 1);
    const gutter = decimalDigits(max_num);

    if (change.before == null) {
        // Archivo nuevo: sus primeras filas, como adiciones.
        const shown = @min(lines.len, write_rows_max);
        for (lines[0..shown]) |line| try appendDiffRow(alloc, &out, line, gutter, lang, width, pal);
        if (lines.len > shown) try appendHiddenHint(alloc, &out, &first, lines.len - shown, "", width, pal);
        return out.toOwnedSlice(alloc);
    }

    const rows = try visibleRows(alloc, lines, diff_context);
    defer alloc.free(rows);
    const shown = @min(rows.len, diff_rows_max);
    for (rows[0..shown]) |r| switch (r) {
        .gap => {
            try out.appendSlice(alloc, child_indent);
            try out.appendSlice(alloc, pal.faint);
            try out.appendNTimes(alloc, ' ', gutter);
            try out.appendSlice(alloc, " ⋯");
            try out.appendSlice(alloc, pal.reset);
            try out.append(alloc, '\n');
        },
        .line => |index| try appendDiffRow(alloc, &out, lines[index], gutter, lang, width, pal),
    };
    if (rows.len > shown) {
        var remaining: usize = 0;
        for (rows[shown..]) |r| if (r == .line) {
            remaining += 1;
        };
        try appendHiddenHint(alloc, &out, &first, remaining, "", width, pal);
    }
    return out.toOwnedSlice(alloc);
}

/// Diff completo en texto plano para el visor ctrl+o.
pub fn renderFileChangePlain(alloc: Allocator, change: FileChange) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const lines = try lineDiff(alloc, change.before orelse "", change.after orelse "");
    defer alloc.free(lines);
    var max_num: u32 = 1;
    for (lines) |line| max_num = @max(max_num, line.new_num orelse line.old_num orelse 1);
    const gutter = decimalDigits(max_num);
    const rows = try visibleRows(alloc, lines, diff_context);
    defer alloc.free(rows);
    for (rows) |r| switch (r) {
        .gap => {
            try out.appendNTimes(alloc, ' ', gutter);
            try out.appendSlice(alloc, " ⋯\n");
        },
        .line => |index| {
            const line = lines[index];
            try appendNumber(alloc, &out, line.new_num orelse line.old_num, gutter);
            try out.appendSlice(alloc, switch (line.op) {
                .equal => "   ",
                .add => " + ",
                .remove => " - ",
            });
            try appendSanitizedLine(alloc, &out, line.text);
            try out.append(alloc, '\n');
        },
    };
    return out.toOwnedSlice(alloc);
}

pub fn countStats(lines: []const DiffLine) Stats {
    var stats: Stats = .{};
    for (lines) |line| switch (line.op) {
        .equal => {},
        .add => stats.added += 1,
        .remove => stats.removed += 1,
    };
    return stats;
}

/// Diff por líneas (Myers O((N+M)D) acotado en diff.zig). Los `text`
/// apuntan a `before`/`after`; el llamador libera el slice.
pub fn lineDiff(alloc: Allocator, before: []const u8, after: []const u8) ![]DiffLine {
    var old_lines: std.ArrayList([]const u8) = .empty;
    defer old_lines.deinit(alloc);
    var new_lines: std.ArrayList([]const u8) = .empty;
    defer new_lines.deinit(alloc);
    try splitLines(alloc, &old_lines, before);
    try splitLines(alloc, &new_lines, after);
    return diff.diffLineSlices(alloc, old_lines.items, new_lines.items);
}

fn splitLines(alloc: Allocator, lines: *std.ArrayList([]const u8), text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte == '\n') {
            try lines.append(alloc, std.mem.trimEnd(u8, text[start..index], "\r"));
            start = index + 1;
        }
    }
    if (start < text.len) try lines.append(alloc, std.mem.trimEnd(u8, text[start..], "\r"));
}

const RowRef = union(enum) { line: usize, gap };

/// Filas a la vista: cada cambio con `context` líneas iguales alrededor y un
/// separador entre tramos que no se tocan.
fn visibleRows(alloc: Allocator, lines: []const DiffLine, context: usize) ![]RowRef {
    var rows: std.ArrayList(RowRef) = .empty;
    errdefer rows.deinit(alloc);
    var last_kept: ?usize = null;
    for (lines, 0..) |_, index| {
        const lo = index -| context;
        const hi = @min(lines.len, index + context + 1);
        const near_change = for (lines[lo..hi]) |l| {
            if (l.op != .equal) break true;
        } else false;
        if (!near_change) continue;
        if (last_kept) |k| {
            if (index > k + 1) try rows.append(alloc, .gap);
        }
        try rows.append(alloc, .{ .line = index });
        last_kept = index;
    }
    return rows.toOwnedSlice(alloc);
}

fn appendDiffRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    line: DiffLine,
    gutter: usize,
    lang: ?[]const u8,
    width: usize,
    pal: Palette,
) !void {
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    const text = try expandTabs(alloc, line.text);
    defer alloc.free(text);
    switch (line.op) {
        .equal => {
            try row.appendSlice(alloc, pal.faint);
            try appendNumber(alloc, &row, line.new_num, gutter);
            try row.appendSlice(alloc, "   ");
            try row.appendSlice(alloc, pal.dim);
            try row.appendSlice(alloc, text);
        },
        .add, .remove => {
            const band = if (line.op == .add) pal.added_bg else pal.removed_bg;
            const sign_style = if (line.op == .add) pal.added_fg else pal.removed_fg;
            try row.appendSlice(alloc, band);
            try row.appendSlice(alloc, sign_style);
            try appendNumber(alloc, &row, line.new_num orelse line.old_num, gutter);
            try row.appendSlice(alloc, if (line.op == .add) " + " else " - ");
            try row.appendSlice(alloc, band);
            if (lang) |l| {
                try appendCode(alloc, &row, text, l, band, pal);
            } else try row.appendSlice(alloc, text);
            // La franja llena la fila: el cambio se ve como bloque, no como
            // texto suelto.
            const visible = display_width.visibleWidthIgnoringAnsi(row.items);
            const target = width -| child_cols;
            if (visible < target and band.len > 0) {
                try row.appendSlice(alloc, band);
                try row.appendNTimes(alloc, ' ', target - visible);
            }
        },
    }
    try out.appendSlice(alloc, child_indent);
    try appendClipped(alloc, out, row.items, width -| child_cols, pal);
    try out.appendSlice(alloc, pal.reset);
    try out.append(alloc, '\n');
}

fn appendCount(alloc: Allocator, out: *std.ArrayList(u8), lead: []const u8, count: usize, pal: Palette) !void {
    try out.appendSlice(alloc, lead);
    try out.appendSlice(alloc, pal.title);
    try appendFmt(alloc, out, "{d}", .{count});
    try out.appendSlice(alloc, pal.dim);
    try appendFmt(alloc, out, " {s}", .{plural(count, "line", "lines")});
}

fn languageOf(path: []const u8) ?[]const u8 {
    const base = std.fs.path.basename(path);
    if (std.ascii.eqlIgnoreCase(base, "makefile")) return "make";
    if (std.ascii.eqlIgnoreCase(base, "dockerfile")) return "dockerfile";
    const ext = std.fs.path.extension(base);
    if (ext.len < 2) return null;
    const label = ext[1..];
    return if (languages.resolve(label) != null) label else null;
}

// ---------- piezas comunes ----------

fn usableWidth(cols: u16) usize {
    return @max(@as(usize, cols), 24);
}

/// "⏺ <título><detalle>": la viñeta lleva el color del estado; el título, el
/// blanco del texto principal; el detalle, gris.
fn appendHeader(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    bullet_style: []const u8,
    title: []const u8,
    title_extra_style: []const u8,
    detail: []const u8,
    width: usize,
    pal: Palette,
) !void {
    try out.appendSlice(alloc, bullet_style);
    try out.appendSlice(alloc, done_glyph);
    try out.appendSlice(alloc, pal.reset);
    try out.append(alloc, ' ');
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try row.appendSlice(alloc, pal.title);
    try row.appendSlice(alloc, title_extra_style);
    try appendSanitizedLine(alloc, &row, title);
    if (detail.len > 0) {
        try row.appendSlice(alloc, pal.reset);
        try row.appendSlice(alloc, pal.title);
        try appendSanitizedLine(alloc, &row, detail);
    }
    try appendClipped(alloc, out, row.items, width -| 2, pal);
    try out.appendSlice(alloc, pal.reset);
    try out.append(alloc, '\n');
}

fn appendChild(alloc: Allocator, out: *std.ArrayList(u8), first: *bool, styled: []const u8, width: usize, pal: Palette) !void {
    if (first.*) {
        try out.appendSlice(alloc, pal.faint);
        try out.appendSlice(alloc, child_prefix);
        try out.appendSlice(alloc, pal.reset);
        first.* = false;
    } else {
        try out.appendSlice(alloc, child_indent);
    }
    try appendClipped(alloc, out, styled, width -| child_cols, pal);
    try out.appendSlice(alloc, pal.reset);
    try out.append(alloc, '\n');
}

fn appendHiddenHint(alloc: Allocator, out: *std.ArrayList(u8), first: *bool, hidden: usize, where: []const u8, width: usize, pal: Palette) !void {
    var hint: std.ArrayList(u8) = .empty;
    defer hint.deinit(alloc);
    try hint.appendSlice(alloc, pal.faint);
    try appendFmt(alloc, &hint, "… +{d} {s}{s} (ctrl+o to view)", .{ hidden, plural(hidden, "line", "lines"), where });
    try appendChild(alloc, out, first, hint.items, width, pal);
}

/// Recorta texto con estilos a `width` columnas visibles, con "…" al final.
fn appendClipped(alloc: Allocator, out: *std.ArrayList(u8), styled: []const u8, width: usize, pal: Palette) !void {
    if (width == 0) return;
    if (display_width.visibleWidthIgnoringAnsi(styled) <= width) {
        try out.appendSlice(alloc, styled);
        return;
    }
    const prefix = display_width.prefixByWidthIgnoringAnsi(styled, width - 1);
    try out.appendSlice(alloc, prefix);
    if (display_width.hasOpenOsc8(prefix)) {
        try out.appendSlice(alloc, "\x1b]8;;\x1b\\");
    }
    try out.appendSlice(alloc, pal.faint);
    try out.appendSlice(alloc, "…");
}

fn appendCode(alloc: Allocator, out: *std.ArrayList(u8), source: []const u8, lang: []const u8, base: []const u8, pal: Palette) !void {
    const clean = try sanitizeLine(alloc, source);
    defer alloc.free(clean);
    if (pal.highlight) {
        if (languages.resolve(lang)) |profile| {
            const variant: code_highlight.Theme = if (pal.light) .light else .dark;
            const styled = try code_highlight.highlight(alloc, clean, profile, variant, if (base.len > 0) base else null);
            defer alloc.free(styled);
            try out.appendSlice(alloc, styled);
            return;
        }
    }
    try out.appendSlice(alloc, clean);
}

fn appendSanitizedLine(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const clean = try sanitizeLine(alloc, text);
    defer alloc.free(clean);
    try out.appendSlice(alloc, clean);
}

/// Una fila segura para el terminal: sin escapes ajenos ni controles, con los
/// tabs expandidos y, si hubo retornos de carro (barras de progreso), solo lo
/// que quedó a la vista tras el último.
pub fn sanitizeLine(alloc: Allocator, text: []const u8) ![]u8 {
    var visible = text;
    if (std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, visible, "\r"), '\r')) |cr| visible = visible[cr + 1 ..];
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(alloc);
    var i: usize = 0;
    while (i < visible.len) {
        const b = visible[i];
        if (b == 0x1b) {
            i = @max(display_width.ansiSequenceEnd(visible, i), i + 1);
            continue;
        }
        if (b == '\t') {
            try clean.appendSlice(alloc, "    ");
            i += 1;
            continue;
        }
        if (b < 0x20 or b == 0x7f) {
            i += 1;
            continue;
        }
        try clean.append(alloc, b);
        i += 1;
    }
    const safe = try text_utils.encodeTerminalSafe(alloc, clean.items, clean.items.len *| 12 + 16);
    return safe.bytes;
}

fn expandTabs(alloc: Allocator, text: []const u8) ![]u8 {
    return sanitizeLine(alloc, text);
}

/// Líneas de salida listas para la vista previa: saneadas y sin las filas en
/// blanco de los bordes.
fn outputLines(alloc: Allocator, output: []const u8) ![][]u8 {
    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |l| alloc.free(l);
        lines.deinit(alloc);
    }
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, output, "\n"), '\n');
    while (it.next()) |raw| {
        try lines.append(alloc, try sanitizeLine(alloc, raw));
    }
    while (lines.items.len > 0 and std.mem.trim(u8, lines.items[0], " ").len == 0) alloc.free(lines.orderedRemove(0));
    while (lines.items.len > 0 and std.mem.trim(u8, lines.items[lines.items.len - 1], " ").len == 0) alloc.free(lines.pop().?);
    return lines.toOwnedSlice(alloc);
}

fn freeLines(alloc: Allocator, lines: [][]u8) void {
    for (lines) |l| alloc.free(l);
    alloc.free(lines);
}

fn appendNumber(alloc: Allocator, out: *std.ArrayList(u8), value: ?u32, width: usize) !void {
    var buf: [12]u8 = undefined;
    const digits = if (value) |v| std.fmt.bufPrint(&buf, "{d}", .{v}) catch "" else "";
    try out.appendNTimes(alloc, ' ', width -| digits.len);
    try out.appendSlice(alloc, digits);
}

fn decimalDigits(value: u32) usize {
    var remaining = value;
    var digits: usize = 1;
    while (remaining >= 10) : (digits += 1) remaining /= 10;
    return digits;
}

fn plural(count: usize, one: []const u8, many: []const u8) []const u8 {
    return if (count == 1) one else many;
}

fn appendFmt(alloc: Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(alloc, fmt, args);
    defer alloc.free(text);
    try out.appendSlice(alloc, text);
}
