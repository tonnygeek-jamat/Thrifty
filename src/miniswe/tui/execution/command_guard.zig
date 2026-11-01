//! Guard destructivo: qué comandos piden aprobación antes de correr (rm -r,
//! git reset --hard / push --force / clean -f, find -delete, sudo, dd, curl|sh…).
//! Lo usan el camino de un comando (confirmación) y el clasificador de
//! multitask: un comando que el guard marca nunca entra en un grupo
//! paralelo, así que siempre pasa por la confirmación.
const std = @import("std");

const ShellWord = struct {
    text: [512]u8 = undefined,
    len: usize = 0,
    quoted: bool = false,
    starts_segment: bool = false,

    fn view(self: *const ShellWord) []const u8 {
        return self.text[0..self.len];
    }
};

fn appendShellChar(word: *ShellWord, byte: u8, quoted: bool) bool {
    if (word.len == word.text.len) return false;
    word.text[word.len] = byte;
    word.len += 1;
    word.quoted = word.quoted or quoted;
    return true;
}

/// Tokenizador conservador para clasificar un comando sin ejecutarlo.
/// Los contenidos con comillas se conservan (un `"rm"` sigue siendo rm), pero
/// la posición en el segmento evita que el argumento de `echo "rm -rf"` se
/// tome por un comando.
fn shellWords(cmd: []const u8, out: *[64]ShellWord) ?usize {
    var count: usize = 0;
    var pending_segment = true;
    var word = ShellWord{};
    var in_word = false;
    var i: usize = 0;

    while (i < cmd.len) {
        const byte = cmd[i];
        if (byte == '#') {
            if (!in_word and word.len == 0) break;
            if (!appendShellChar(&word, byte, false)) return null;
            i += 1;
            continue;
        }
        if (byte == '\'' or byte == '"') {
            const quote = byte;
            i += 1;
            in_word = true;
            while (i < cmd.len and cmd[i] != quote) : (i += 1) {
                if (cmd[i] == '\\' and quote == '"' and i + 1 < cmd.len) {
                    i += 1;
                }
                if (!appendShellChar(&word, cmd[i], true)) return null;
            }
            if (i == cmd.len) return null;
            i += 1;
            continue;
        }
        if (byte == '\\' and i + 1 < cmd.len) {
            in_word = true;
            if (!appendShellChar(&word, cmd[i + 1], false)) return null;
            i += 2;
            continue;
        }
        const operator = switch (byte) {
            ' ', '\t', '\r', '\n', ';', '|', '&', '(', ')', '<', '>' => true,
            else => false,
        };
        if (operator) {
            if (in_word or word.len > 0) {
                if (count == out.len) return null;
                word.starts_segment = pending_segment;
                out[count] = word;
                count += 1;
                word = .{};
                in_word = false;
                pending_segment = false;
            }
            if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '<' and byte != '>') {
                pending_segment = true;
            }
            i += 1;
            continue;
        }
        in_word = true;
        if (!appendShellChar(&word, byte, false)) return null;
        i += 1;
    }
    if (in_word or word.len > 0) {
        if (count == out.len) return null;
        word.starts_segment = pending_segment;
        out[count] = word;
        count += 1;
    }
    return count;
}

fn commandBasename(word: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, word, '/')) |at| word[at + 1 ..] else word;
}

fn isRecursiveRmFlag(arg: []const u8) bool {
    if (std.mem.eql(u8, arg, "--recursive")) return true;
    if (arg.len < 2 or arg[0] != '-') return false;
    var has_r = false;
    for (arg[1..]) |c| switch (c) {
        'r', 'R' => has_r = true,
        'f', '-' => {},
        else => return false,
    };
    return has_r;
}

fn isGitForceFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--force") or std.mem.eql(u8, arg, "--force-with-lease") or
        std.mem.eql(u8, arg, "-f");
}

fn shellInterpreter(word: []const u8) bool {
    const names = [_][]const u8{ "sh", "bash", "zsh", "python", "python3" };
    for (names) |name| if (std.mem.eql(u8, word, name)) return true;
    return false;
}

fn containsDestructiveScript(words: []const ShellWord) bool {
    const needles = [_][]const u8{ "rm -r", "rm -f", "git reset --hard", "git push --force" };
    for (words) |word| {
        const text = word.view();
        for (needles) |needle| if (std.mem.indexOf(u8, text, needle) != null) return true;
    }
    return false;
}

pub fn isDestructiveCommand(cmd: []const u8) bool {
    var words_buf: [64]ShellWord = undefined;
    const count = shellWords(cmd, &words_buf) orelse return false;
    const words = words_buf[0..count];
    if (count == 0) return false;

    var download_source = false;
    var interpreter_seen = false;
    var i: usize = 0;
    while (i < count) {
        if (!words[i].starts_segment) {
            i += 1;
            continue;
        }
        var end = i + 1;
        while (end < count and !words[end].starts_segment) : (end += 1) {}
        var first = i;
        while (first < end and std.mem.indexOfScalar(u8, words[first].view(), '=') != null) first += 1;
        if (first >= end) {
            i = end;
            continue;
        }
        const command = commandBasename(words[first].view());
        const args = words[first + 1 .. end];

        if (std.mem.eql(u8, command, "sudo") or
            std.mem.eql(u8, command, "eval") or
            std.mem.eql(u8, command, "dd") or
            std.mem.eql(u8, command, "shred") or
            std.mem.startsWith(u8, command, "mkfs")) return true;
        if (std.mem.eql(u8, command, "rm")) {
            for (args) |arg| if (isRecursiveRmFlag(arg.view())) return true;
        }
        if (std.mem.eql(u8, command, "git") and args.len > 0) {
            const subcommand = commandBasename(args[0].view());
            if (std.mem.eql(u8, subcommand, "reset")) {
                for (args[1..]) |arg| if (std.mem.eql(u8, arg.view(), "--hard")) return true;
            } else if (std.mem.eql(u8, subcommand, "push")) {
                for (args[1..]) |arg| if (isGitForceFlag(arg.view())) return true;
            } else if (std.mem.eql(u8, subcommand, "clean")) {
                var force = false;
                for (args[1..]) |arg| {
                    if (isGitForceFlag(arg.view())) force = true;
                }
                if (force) return true;
            }
        }
        if (std.mem.eql(u8, command, "find")) {
            for (args) |arg| if (std.mem.eql(u8, arg.view(), "-delete")) return true;
        }
        if (std.mem.eql(u8, command, "curl") or std.mem.eql(u8, command, "wget")) {
            download_source = true;
        }
        if (shellInterpreter(command)) {
            interpreter_seen = true;
            for (args, 0..) |arg, index| {
                if (std.mem.eql(u8, arg.view(), "-c") and containsDestructiveScript(args[index + 1 ..])) return true;
            }
        }
        i = end;
    }
    return download_source and interpreter_seen;
}
