//! Guard destructivo: qué comandos piden aprobación antes de correr (rm -r,
//! git reset --hard / push --force / clean -f, find -delete, sudo, dd, curl|sh…).
//! Lo usan el camino de un comando (confirmación) y el clasificador de
//! multitask: un comando que el guard marca nunca entra en un grupo
//! paralelo, así que siempre pasa por la confirmación.
const std = @import("std");

const max_recursion_depth: u8 = 6;

const ShellWord = struct {
    text: []const u8,
    quoted: bool = false,
    starts_segment: bool = false,
};

const PendingHeredoc = struct {
    delim: []const u8,
    strip_tabs: bool,
    quoted: bool,
    in_shell: bool,
};

fn isWordBreak(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\r', '\n', ';', '|', '&', '(', ')', '<', '>' => true,
        else => false,
    };
}

fn isShellInterpWord(word: []const u8) bool {
    const base = commandBasename(word);
    const shells = [_][]const u8{ "sh", "bash", "zsh", "dash", "ksh", "ash", "mksh" };
    for (shells) |s| if (std.mem.eql(u8, base, s)) return true;
    return false;
}

/// Busca el `)` que cierra un `$(...)` empezando tras `$(`. Respeta comillas y
/// escapes básicos; devuelve `null` si queda abierto.
fn scanCommandSubstitution(cmd: []const u8, after_open: usize) ?usize {
    var i = after_open;
    var depth: usize = 1;
    while (i < cmd.len) {
        const c = cmd[i];
        if (c == '\\' and i + 1 < cmd.len) {
            i += 2;
            continue;
        }
        if (c == '\'') {
            i += 1;
            while (i < cmd.len and cmd[i] != '\'') : (i += 1) {}
            if (i >= cmd.len) return null;
            i += 1;
            continue;
        }
        if (c == '"') {
            i += 1;
            while (i < cmd.len and cmd[i] != '"') {
                if (cmd[i] == '\\' and i + 1 < cmd.len) {
                    i += 2;
                    continue;
                }
                if (cmd[i] == '$' and i + 1 < cmd.len and cmd[i + 1] == '(') {
                    const inner_close = scanCommandSubstitution(cmd, i + 2) orelse return null;
                    i = inner_close + 1;
                    continue;
                }
                i += 1;
            }
            if (i >= cmd.len) return null;
            i += 1;
            continue;
        }
        if (c == '(') {
            depth += 1;
            i += 1;
            continue;
        }
        if (c == ')') {
            depth -= 1;
            if (depth == 0) return i;
            i += 1;
            continue;
        }
        i += 1;
    }
    return null;
}

/// Busca el `` ` `` de cierre empezando tras `` ` `` y decodifica escapes simples.
fn scanBacktick(alloc: std.mem.Allocator, cmd: []const u8, after_open: usize) ?struct { inner: []const u8, close: usize } {
    var inner: std.ArrayList(u8) = .empty;
    var i = after_open;
    while (i < cmd.len) {
        const c = cmd[i];
        if (c == '\\' and i + 1 < cmd.len) {
            const next = cmd[i + 1];
            if (next == '`' or next == '$' or next == '\\' or next == '"') {
                inner.append(alloc, next) catch return null;
                i += 2;
                continue;
            }
        }
        if (c == '`') {
            return .{ .inner = inner.items, .close = i };
        }
        inner.append(alloc, c) catch return null;
        i += 1;
    }
    return null;
}

fn scanSubstitutionsInText(alloc: std.mem.Allocator, text: []const u8, depth: u8) ?bool {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\\' and i + 1 < text.len) {
            i += 2;
            continue;
        }
        if (c == '$' and i + 1 < text.len and text[i + 1] == '(') {
            const close = scanCommandSubstitution(text, i + 2) orelse return null;
            if (isDestructiveCommandDepth(text[i + 2 .. close], depth + 1)) return true;
            i = close + 1;
            continue;
        }
        if (c == '`') {
            const bt = scanBacktick(alloc, text, i + 1) orelse return null;
            if (isDestructiveCommandDepth(bt.inner, depth + 1)) return true;
            i = bt.close + 1;
            continue;
        }
        i += 1;
    }
    return false;
}

/// Tokenizador conservador para clasificar un comando sin ejecutarlo.
/// Los contenidos con comillas se conservan (un `"rm"` sigue siendo rm), pero
/// la posición en el segmento evita que el argumento de `echo "rm -rf"` se
/// tome por un comando. Devuelve `null` ante sintaxis no cerrada/OOM para que
/// el caller falle cerrado (`return true`).
fn shellWords(
    alloc: std.mem.Allocator,
    cmd: []const u8,
    depth: u8,
    sub_destructive: *bool,
) ?[]const ShellWord {
    var words: std.ArrayList(ShellWord) = .empty;
    var pending_heredocs: std.ArrayList(PendingHeredoc) = .empty;
    var pending_segment = true;
    var word_buf: std.ArrayList(u8) = .empty;
    var in_word = false;
    var word_quoted = false;
    var segment_has_shell = false;
    var i: usize = 0;

    while (i < cmd.len) {
        const byte = cmd[i];
        if (byte == '#') {
            if (!in_word and word_buf.items.len == 0) {
                while (i < cmd.len and cmd[i] != '\n') : (i += 1) {}
                continue;
            }
            word_buf.append(alloc, byte) catch return null;
            i += 1;
            continue;
        }
        if (byte == '\'' or byte == '"') {
            const quote = byte;
            i += 1;
            in_word = true;
            word_quoted = true;
            while (i < cmd.len and cmd[i] != quote) {
                if (quote == '"' and cmd[i] == '\\' and i + 1 < cmd.len) {
                    const next = cmd[i + 1];
                    if (next == '\n') {
                        i += 2;
                        continue;
                    }
                    word_buf.append(alloc, next) catch return null;
                    i += 2;
                    continue;
                }
                if (quote == '"' and cmd[i] == '$' and i + 1 < cmd.len and cmd[i + 1] == '(') {
                    const close = scanCommandSubstitution(cmd, i + 2) orelse return null;
                    if (isDestructiveCommandDepth(cmd[i + 2 .. close], depth + 1)) {
                        sub_destructive.* = true;
                    }
                    word_buf.appendSlice(alloc, cmd[i .. close + 1]) catch return null;
                    i = close + 1;
                    continue;
                }
                if (quote == '"' and cmd[i] == '`') {
                    const bt = scanBacktick(alloc, cmd, i + 1) orelse return null;
                    if (isDestructiveCommandDepth(bt.inner, depth + 1)) {
                        sub_destructive.* = true;
                    }
                    word_buf.appendSlice(alloc, cmd[i .. bt.close + 1]) catch return null;
                    i = bt.close + 1;
                    continue;
                }
                word_buf.append(alloc, cmd[i]) catch return null;
                i += 1;
            }
            if (i == cmd.len) return null;
            i += 1;
            continue;
        }
        if (byte == '\\' and i + 1 < cmd.len) {
            if (cmd[i + 1] == '\n') {
                i += 2;
                continue;
            }
            in_word = true;
            word_buf.append(alloc, cmd[i + 1]) catch return null;
            i += 2;
            continue;
        }
        if (byte == '$' and i + 1 < cmd.len and cmd[i + 1] == '(') {
            const close = scanCommandSubstitution(cmd, i + 2) orelse return null;
            if (isDestructiveCommandDepth(cmd[i + 2 .. close], depth + 1)) {
                sub_destructive.* = true;
            }
            in_word = true;
            word_buf.appendSlice(alloc, cmd[i .. close + 1]) catch return null;
            i = close + 1;
            continue;
        }
        if (byte == '`') {
            const bt = scanBacktick(alloc, cmd, i + 1) orelse return null;
            if (isDestructiveCommandDepth(bt.inner, depth + 1)) {
                sub_destructive.* = true;
            }
            in_word = true;
            word_buf.appendSlice(alloc, cmd[i .. bt.close + 1]) catch return null;
            i = bt.close + 1;
            continue;
        }
        // Here-string `<<<`: consumir los 3 '<' juntos para no re-entrar en `<<`.
        if (byte == '<' and i + 2 < cmd.len and cmd[i + 1] == '<' and cmd[i + 2] == '<') {
            if (in_word or word_buf.items.len > 0) {
                const text = word_buf.toOwnedSlice(alloc) catch return null;
                if (isShellInterpWord(text)) segment_has_shell = true;
                words.append(alloc, .{
                    .text = text,
                    .quoted = word_quoted,
                    .starts_segment = pending_segment,
                }) catch return null;
                in_word = false;
                word_quoted = false;
                pending_segment = false;
            }
            i += 3;
            continue;
        }
        // Heredoc (`<<` / `<<-`).
        if (byte == '<' and i + 1 < cmd.len and cmd[i + 1] == '<') {
            if (in_word or word_buf.items.len > 0) {
                const text = word_buf.toOwnedSlice(alloc) catch return null;
                if (isShellInterpWord(text)) segment_has_shell = true;
                words.append(alloc, .{
                    .text = text,
                    .quoted = word_quoted,
                    .starts_segment = pending_segment,
                }) catch return null;
                in_word = false;
                word_quoted = false;
                pending_segment = false;
            }
            i += 2;
            var strip_tabs = false;
            if (i < cmd.len and cmd[i] == '-') {
                strip_tabs = true;
                i += 1;
            }
            while (i < cmd.len and (cmd[i] == ' ' or cmd[i] == '\t')) : (i += 1) {}
            var delim: std.ArrayList(u8) = .empty;
            var delim_quoted = false;
            while (i < cmd.len and !isWordBreak(cmd[i])) {
                if (cmd[i] == '\'' or cmd[i] == '"') {
                    const q = cmd[i];
                    delim_quoted = true;
                    i += 1;
                    while (i < cmd.len and cmd[i] != q) : (i += 1) {
                        delim.append(alloc, cmd[i]) catch return null;
                    }
                    if (i >= cmd.len) return null;
                    i += 1;
                    continue;
                }
                if (cmd[i] == '\\' and i + 1 < cmd.len) {
                    delim_quoted = true;
                    delim.append(alloc, cmd[i + 1]) catch return null;
                    i += 2;
                    continue;
                }
                delim.append(alloc, cmd[i]) catch return null;
                i += 1;
            }
            if (delim.items.len == 0) return null;
            pending_heredocs.append(alloc, .{
                .delim = delim.items,
                .strip_tabs = strip_tabs,
                .quoted = delim_quoted,
                .in_shell = segment_has_shell,
            }) catch return null;
            continue;
        }
        if (isWordBreak(byte)) {
            if (in_word or word_buf.items.len > 0) {
                const text = word_buf.toOwnedSlice(alloc) catch return null;
                if (isShellInterpWord(text)) segment_has_shell = true;
                words.append(alloc, .{
                    .text = text,
                    .quoted = word_quoted,
                    .starts_segment = pending_segment,
                }) catch return null;
                in_word = false;
                word_quoted = false;
                pending_segment = false;
            }
            if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '<' and byte != '>') {
                pending_segment = true;
                segment_has_shell = false;
            }
            i += 1;
            if (byte == '\n' and pending_heredocs.items.len > 0) {
                for (pending_heredocs.items) |h| {
                    const body_start = i;
                    var closed = false;
                    while (i <= cmd.len) {
                        const line_start = i;
                        while (i < cmd.len and cmd[i] != '\n') : (i += 1) {}
                        const raw_line = std.mem.trimEnd(u8, cmd[line_start..i], "\r");
                        const cmp_line = if (h.strip_tabs) std.mem.trimStart(u8, raw_line, "\t") else raw_line;
                        if (std.mem.eql(u8, cmp_line, h.delim)) {
                            const body = cmd[body_start..line_start];
                            if (h.in_shell) {
                                if (isDestructiveCommandDepth(body, depth + 1)) sub_destructive.* = true;
                            } else if (!h.quoted) {
                                const hit = scanSubstitutionsInText(alloc, body, depth) orelse return null;
                                if (hit) sub_destructive.* = true;
                            }
                            if (i < cmd.len and cmd[i] == '\n') i += 1;
                            closed = true;
                            break;
                        }
                        if (i >= cmd.len) break;
                        i += 1;
                    }
                    if (!closed) return null;
                }
                pending_heredocs.clearRetainingCapacity();
                pending_segment = true;
                segment_has_shell = false;
            }
            continue;
        }
        in_word = true;
        word_buf.append(alloc, byte) catch return null;
        i += 1;
    }
    if (pending_heredocs.items.len > 0) return null;
    if (in_word or word_buf.items.len > 0) {
        const text = word_buf.toOwnedSlice(alloc) catch return null;
        words.append(alloc, .{
            .text = text,
            .quoted = word_quoted,
            .starts_segment = pending_segment,
        }) catch return null;
    }
    return words.items;
}

fn commandBasename(word: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, word, '/')) |at| word[at + 1 ..] else word;
}

fn hasSubstitutionSyntax(word: []const u8) bool {
    return std.mem.indexOf(u8, word, "$(") != null or std.mem.indexOfScalar(u8, word, '`') != null;
}

fn isRecursiveRmFlag(arg: []const u8) bool {
    if (std.mem.eql(u8, arg, "--recursive")) return true;
    if (arg.len < 2 or arg[0] != '-' or arg[1] == '-') return false;
    for (arg[1..]) |c| {
        if (c == 'r' or c == 'R') return true;
    }
    return false;
}

fn isGitForceFlag(arg: []const u8) bool {
    if (std.mem.eql(u8, arg, "--force") or
        std.mem.eql(u8, arg, "--force-with-lease") or
        std.mem.startsWith(u8, arg, "--force-with-lease=") or
        std.mem.eql(u8, arg, "--force-if-includes")) return true;
    if (arg.len >= 2 and arg[0] == '-' and arg[1] != '-') {
        return std.mem.indexOfScalar(u8, arg[1..], 'f') != null;
    }
    return false;
}

fn shellInterpreter(word: []const u8) bool {
    const names = [_][]const u8{ "sh", "bash", "zsh", "dash", "ksh", "python", "python2", "python3", "node", "bun", "deno", "ruby", "perl" };
    for (names) |name| if (std.mem.eql(u8, word, name)) return true;
    return false;
}

fn isExecDashCFlag(arg: []const u8) bool {
    if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--eval")) return true;
    if (arg.len >= 2 and arg[0] == '-' and arg[1] != '-') {
        return std.mem.indexOfScalar(u8, arg[1..], 'c') != null or std.mem.indexOfScalar(u8, arg[1..], 'e') != null;
    }
    return false;
}

fn hasGlobChars(arg: []const u8) bool {
    return std.mem.indexOfAny(u8, arg, "*?[") != null;
}

fn containsDestructiveScript(words: []const ShellWord, depth: u8) bool {
    const needles = [_][]const u8{
        "rm -r",
        "rm -f",
        "git reset --hard",
        "git push --force",
        "git checkout --",
        "git checkout -f",
        "git restore ",
        "git clean -f",
        "git branch -D",
        "git stash clear",
        "git stash drop",
        "shutil.rmtree",
        "os.remove(",
        "os.unlink(",
        ".unlink(",
        "rmSync(",
        "rmdirSync(",
        "unlinkSync(",
        "FileUtils.rm_rf",
    };
    for (words) |word| {
        const text = word.text;
        for (needles) |needle| if (std.mem.indexOf(u8, text, needle) != null) return true;
        if (isDestructiveCommandDepth(text, depth + 1)) return true;
    }
    return false;
}

fn unwrapPrefixCommand(words: []const ShellWord, start_idx: usize, depth: u8, split_destructive: *bool) usize {
    var idx = start_idx;
    while (idx < words.len) {
        while (idx < words.len and std.mem.indexOfScalar(u8, words[idx].text, '=') != null and !std.mem.startsWith(u8, words[idx].text, "-")) : (idx += 1) {}
        if (idx >= words.len) return idx;
        const bin = commandBasename(words[idx].text);
        if (std.mem.eql(u8, bin, "env")) {
            idx += 1;
            while (idx < words.len) {
                const a = words[idx].text;
                if (std.mem.eql(u8, a, "--")) {
                    idx += 1;
                    break;
                }
                if (std.mem.eql(u8, a, "-S") or std.mem.eql(u8, a, "--split-string")) {
                    if (idx + 1 < words.len and isDestructiveCommandDepth(words[idx + 1].text, depth + 1)) {
                        split_destructive.* = true;
                    }
                    idx += 2;
                    continue;
                }
                if (std.mem.startsWith(u8, a, "--split-string=")) {
                    if (isDestructiveCommandDepth(a["--split-string=".len..], depth + 1)) {
                        split_destructive.* = true;
                    }
                    idx += 1;
                    continue;
                }
                if (std.mem.startsWith(u8, a, "-S") and a.len > 2) {
                    if (isDestructiveCommandDepth(a[2..], depth + 1)) {
                        split_destructive.* = true;
                    }
                    idx += 1;
                    continue;
                }
                if (std.mem.eql(u8, a, "-u") or std.mem.eql(u8, a, "--unset") or
                    std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--chdir"))
                {
                    idx += 2;
                    continue;
                }
                if ((a.len > 1 and a[0] == '-') or std.mem.indexOfScalar(u8, a, '=') != null) {
                    idx += 1;
                    continue;
                }
                break;
            }
            continue;
        }
        if (std.mem.eql(u8, bin, "command")) {
            var j = idx + 1;
            var lookup_only = false;
            while (j < words.len) : (j += 1) {
                const a = words[j].text;
                if (std.mem.eql(u8, a, "--")) {
                    j += 1;
                    break;
                }
                if (a.len > 1 and a[0] == '-' and a[1] != '-') {
                    if (std.mem.indexOfAny(u8, a[1..], "vV") != null) lookup_only = true;
                    continue;
                }
                break;
            }
            if (lookup_only) return words.len;
            idx = j;
            continue;
        }
        if (std.mem.eql(u8, bin, "nohup") or std.mem.eql(u8, bin, "time")) {
            idx += 1;
            while (idx < words.len and (std.mem.eql(u8, words[idx].text, "--") or (words[idx].text.len > 1 and words[idx].text[0] == '-'))) : (idx += 1) {}
            continue;
        }
        if (std.mem.eql(u8, bin, "exec")) {
            idx += 1;
            while (idx < words.len) {
                const a = words[idx].text;
                if (std.mem.eql(u8, a, "--")) {
                    idx += 1;
                    break;
                }
                if (std.mem.eql(u8, a, "-a")) {
                    idx += 2;
                    continue;
                }
                if (a.len > 1 and a[0] == '-') {
                    idx += 1;
                    continue;
                }
                break;
            }
            continue;
        }
        if (std.mem.eql(u8, bin, "nice")) {
            idx += 1;
            while (idx < words.len) {
                const a = words[idx].text;
                if (std.mem.eql(u8, a, "--")) {
                    idx += 1;
                    break;
                }
                if (std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "--adjustment")) {
                    idx += 2;
                    continue;
                }
                if (a.len > 1 and a[0] == '-') {
                    idx += 1;
                    continue;
                }
                break;
            }
            continue;
        }
        if (std.mem.eql(u8, bin, "timeout")) {
            idx += 1;
            while (idx < words.len) {
                const a = words[idx].text;
                if (std.mem.eql(u8, a, "--")) {
                    idx += 1;
                    break;
                }
                if (std.mem.eql(u8, a, "-k") or std.mem.eql(u8, a, "-s") or
                    std.mem.eql(u8, a, "--kill-after") or std.mem.eql(u8, a, "--signal"))
                {
                    idx += 2;
                    continue;
                }
                if (a.len > 1 and a[0] == '-') {
                    idx += 1;
                    continue;
                }
                break;
            }
            // Salta la duración (primer posicional de timeout).
            if (idx < words.len) idx += 1;
            continue;
        }
        if (std.mem.eql(u8, bin, "xargs")) {
            idx += 1;
            while (idx < words.len) {
                const a = words[idx].text;
                if (std.mem.eql(u8, a, "--")) {
                    idx += 1;
                    break;
                }
                if (std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "-P") or std.mem.eql(u8, a, "-L") or
                    std.mem.eql(u8, a, "-l") or std.mem.eql(u8, a, "-I") or std.mem.eql(u8, a, "-J") or
                    std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "-E") or std.mem.eql(u8, a, "-e") or
                    std.mem.eql(u8, a, "-s") or std.mem.eql(u8, a, "-a") or std.mem.eql(u8, a, "-R") or
                    std.mem.eql(u8, a, "--max-args") or std.mem.eql(u8, a, "--max-procs") or
                    std.mem.eql(u8, a, "--replace") or std.mem.eql(u8, a, "--delimiter"))
                {
                    idx += 2;
                    continue;
                }
                if (a.len > 1 and a[0] == '-') {
                    idx += 1;
                    continue;
                }
                break;
            }
            continue;
        }
        break;
    }
    return idx;
}

fn checkSegmentWords(words: []const ShellWord, depth: u8, download_source: *bool, interpreter_seen: *bool) bool {
    if (words.len == 0) return false;
    var split_destructive = false;
    const first = unwrapPrefixCommand(words, 0, depth, &split_destructive);
    if (split_destructive) return true;
    if (first >= words.len) return false;
    const raw_cmd = words[first].text;
    if (hasSubstitutionSyntax(raw_cmd)) return true;
    const command = commandBasename(raw_cmd);
    const args = words[first + 1 ..];

    if (std.mem.eql(u8, command, "sudo") or
        std.mem.eql(u8, command, "doas") or
        std.mem.eql(u8, command, "eval") or
        std.mem.eql(u8, command, "dd") or
        std.mem.eql(u8, command, "shred") or
        std.mem.startsWith(u8, command, "mkfs")) return true;
    if (std.mem.eql(u8, command, "rm")) {
        var after_dd = false;
        for (args) |arg| {
            if (!after_dd and std.mem.eql(u8, arg.text, "--")) {
                after_dd = true;
                continue;
            }
            if (!after_dd and isRecursiveRmFlag(arg.text)) return true;
            if ((after_dd or arg.text.len == 0 or arg.text[0] != '-') and hasGlobChars(arg.text)) return true;
        }
    }
    if (std.mem.eql(u8, command, "git")) {
        var gi: usize = 0;
        while (gi < args.len) : (gi += 1) {
            const a = args[gi].text;
            if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "-c") or
                std.mem.eql(u8, a, "--git-dir") or std.mem.eql(u8, a, "--work-tree") or
                std.mem.eql(u8, a, "--namespace") or std.mem.eql(u8, a, "--super-prefix") or
                std.mem.eql(u8, a, "--exec-path") or std.mem.eql(u8, a, "--config-env"))
            {
                gi += 1;
                continue;
            }
            if (a.len > 1 and a[0] == '-') continue;
            break;
        }
        if (gi < args.len) {
            const subcommand = commandBasename(args[gi].text);
            const subargs = args[gi + 1 ..];
            if (std.mem.eql(u8, subcommand, "reset")) {
                for (subargs) |arg| if (std.mem.eql(u8, arg.text, "--hard")) return true;
            } else if (std.mem.eql(u8, subcommand, "push")) {
                for (subargs) |arg| if (isGitForceFlag(arg.text)) return true;
            } else if (std.mem.eql(u8, subcommand, "clean")) {
                for (subargs) |arg| if (isGitForceFlag(arg.text)) return true;
            } else if (std.mem.eql(u8, subcommand, "checkout")) {
                for (subargs, 0..) |arg, si| {
                    if (isGitForceFlag(arg.text)) return true;
                    if (std.mem.eql(u8, arg.text, "--") and si + 1 < subargs.len) return true;
                }
            } else if (std.mem.eql(u8, subcommand, "restore")) {
                var staged = false;
                var worktree = false;
                var has_target = false;
                for (subargs) |arg| {
                    if (std.mem.eql(u8, arg.text, "--staged")) {
                        staged = true;
                    } else if (std.mem.eql(u8, arg.text, "--worktree")) {
                        worktree = true;
                    } else if (arg.text.len >= 2 and arg.text[0] == '-' and arg.text[1] != '-') {
                        if (std.mem.indexOfScalar(u8, arg.text[1..], 'S') != null) staged = true;
                        if (std.mem.indexOfScalar(u8, arg.text[1..], 'W') != null) worktree = true;
                    } else if (!std.mem.eql(u8, arg.text, "--") and (arg.text.len == 0 or arg.text[0] != '-')) {
                        has_target = true;
                    }
                }
                if (has_target and (!staged or worktree)) return true;
            } else if (std.mem.eql(u8, subcommand, "branch")) {
                var force_del = false;
                var has_del = false;
                var has_force = false;
                for (subargs) |arg| {
                    if (std.mem.eql(u8, arg.text, "-D")) force_del = true;
                    if (std.mem.eql(u8, arg.text, "-d") or std.mem.eql(u8, arg.text, "--delete")) has_del = true;
                    if (isGitForceFlag(arg.text)) has_force = true;
                }
                if (force_del or (has_del and has_force)) return true;
            } else if (std.mem.eql(u8, subcommand, "stash")) {
                if (subargs.len > 0 and (std.mem.eql(u8, subargs[0].text, "drop") or std.mem.eql(u8, subargs[0].text, "clear"))) {
                    return true;
                }
            }
        }
    }
    if (std.mem.eql(u8, command, "find")) {
        var fi: usize = 0;
        while (fi < args.len) : (fi += 1) {
            const a = args[fi].text;
            if (std.mem.eql(u8, a, "-delete")) return true;
            if (std.mem.eql(u8, a, "-exec") or std.mem.eql(u8, a, "-execdir") or
                std.mem.eql(u8, a, "-ok") or std.mem.eql(u8, a, "-okdir"))
            {
                const exec_start = fi + 1;
                var exec_end = exec_start;
                while (exec_end < args.len and
                    !std.mem.eql(u8, args[exec_end].text, ";") and
                    !std.mem.eql(u8, args[exec_end].text, "+")) : (exec_end += 1)
                {}
                var dummy_dl = false;
                var dummy_interp = false;
                if (checkSegmentWords(args[exec_start..exec_end], depth + 1, &dummy_dl, &dummy_interp)) return true;
                fi = exec_end;
            }
        }
    }
    if (std.mem.eql(u8, command, "curl") or std.mem.eql(u8, command, "wget")) {
        download_source.* = true;
    }
    if (shellInterpreter(command)) {
        interpreter_seen.* = true;
        for (args, 0..) |arg, index| {
            if (isExecDashCFlag(arg.text) and containsDestructiveScript(args[index + 1 ..], depth)) return true;
        }
    }
    return false;
}

pub fn isDestructiveCommand(cmd: []const u8) bool {
    return isDestructiveCommandDepth(cmd, 0);
}

fn isDestructiveCommandDepth(cmd: []const u8, depth: u8) bool {
    const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (depth >= max_recursion_depth) return true;

    var stack_buf: [8192]u8 = undefined;
    var fb = std.heap.BufferFirstAllocator.init(&stack_buf, std.heap.smp_allocator);
    var arena = std.heap.ArenaAllocator.init(fb.allocator());
    defer arena.deinit();

    var sub_destructive = false;
    const words = shellWords(arena.allocator(), cmd, depth, &sub_destructive) orelse return true;
    if (sub_destructive) return true;
    if (words.len == 0) return false;

    var download_source = false;
    var interpreter_seen = false;
    var i: usize = 0;
    while (i < words.len) {
        if (!words[i].starts_segment) {
            i += 1;
            continue;
        }
        var end = i + 1;
        while (end < words.len and !words[end].starts_segment) : (end += 1) {}
        if (checkSegmentWords(words[i..end], depth, &download_source, &interpreter_seen)) return true;
        i = end;
    }
    return download_source and interpreter_seen;
}

test "command_guard: cierra bypasses de comentarios, flags, wrappers, sustituciones y fallos de parseo" {
    const t = std.testing;
    try t.expect(isDestructiveCommand("# limpia\nrm -rf /tmp/x"));
    try t.expect(isDestructiveCommand("rm -rfv /tmp/x"));
    try t.expect(isDestructiveCommand("rm -rv /tmp/x"));
    try t.expect(isDestructiveCommand("git clean -fdx"));
    try t.expect(isDestructiveCommand("git -C repo reset --hard"));
    try t.expect(isDestructiveCommand("git -c user.name=x push --force"));
    try t.expect(isDestructiveCommand("env rm -rf /tmp/x"));
    try t.expect(isDestructiveCommand("command rm -rf /tmp/x"));
    try t.expect(isDestructiveCommand("timeout 10 rm -rf /tmp/x"));
    try t.expect(isDestructiveCommand("find . -name '*.tmp' -exec rm -rf {} +"));
    try t.expect(isDestructiveCommand("bash -lc 'rm -rf /tmp/x'"));
    try t.expect(isDestructiveCommand("sh -c 'rm  -R /tmp/x'"));
    try t.expect(isDestructiveCommand("echo \"$(rm -rf /tmp/x)\""));
    try t.expect(isDestructiveCommand("echo `rm -rf /tmp/x`"));
    try t.expect(isDestructiveCommand("bash <<EOF\nrm -rf /tmp/x\nEOF"));
    try t.expect(isDestructiveCommand("echo \"unclosed"));

    // Comandos benignos siguen permitidos.
    try t.expect(!isDestructiveCommand("echo 'rm -rf /'"));
    try t.expect(!isDestructiveCommand("echo \"$(date)\""));
    try t.expect(!isDestructiveCommand("find . -name '*.zig' | xargs wc -l"));
    try t.expect(!isDestructiveCommand("cat <<'EOF'\ndon't panic\nEOF"));
    try t.expect(!isDestructiveCommand("command -v rm"));
    try t.expect(!isDestructiveCommand("git clean -n"));
}

test "command_guard: cubre git checkout/restore/branch -D/stash, rm con globs e intérpretes node/python" {
    const t = std.testing;
    try t.expect(isDestructiveCommand("git checkout -- ."));
    try t.expect(isDestructiveCommand("git checkout HEAD -- src/main.zig"));
    try t.expect(isDestructiveCommand("git checkout -f main"));
    try t.expect(isDestructiveCommand("git restore ."));
    try t.expect(isDestructiveCommand("git restore -SW src/app.zig"));
    try t.expect(isDestructiveCommand("git branch -D feature/old"));
    try t.expect(isDestructiveCommand("git stash clear"));
    try t.expect(isDestructiveCommand("git stash drop stash@{0}"));
    try t.expect(isDestructiveCommand("rm src/*.zig"));
    try t.expect(isDestructiveCommand("python3 -c 'import shutil; shutil.rmtree(\"src\")'"));
    try t.expect(isDestructiveCommand("node -e 'fs.rmSync(\"src\", {recursive: true})'"));

    // Operaciones seguras que NO deben pedir confirmación.
    try t.expect(!isDestructiveCommand("git checkout main"));
    try t.expect(!isDestructiveCommand("git checkout -b feature/nueva"));
    try t.expect(!isDestructiveCommand("git restore --staged src/app.zig"));
    try t.expect(!isDestructiveCommand("git restore -S src/app.zig"));
    try t.expect(!isDestructiveCommand("git branch -d feature/merged"));
    try t.expect(!isDestructiveCommand("git stash list"));
    try t.expect(!isDestructiveCommand("node -e 'console.log(1 + 1)'"));
    try t.expect(!isDestructiveCommand("python3 -c 'print(42)'"));
}
