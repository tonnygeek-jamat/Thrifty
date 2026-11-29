//! Respuesta en streaming (SSE de chat-completions) → el MISMO JSON de
//! `chat.completion` que manda un request normal. El resto del motor
//! (acciones, costo, uso, reintentos) no se entera de que hubo streaming.
//!
//! Se alimenta por pedazos (`feed`) tal como llegan del socket: cada delta de
//! razonamiento sale en vivo por el hook (vista previa del «Thinking») y
//! `finish` arma la respuesta completa: contenido, reasoning, tool calls
//! reensambladas por índice, finish_reason y el uso del último chunk.
const std = @import("std");
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const template = @import("../template.zig");

/// Recibe cada delta de razonamiento en cuanto se decodifica.
pub const ReasoningHook = struct {
    ctx: *anyopaque,
    push: *const fn (ctx: *anyopaque, text: []const u8) void,
    push_content: ?*const fn (ctx: *anyopaque, text: []const u8) void = null,
};

/// ¿El cuerpo es un stream SSE? Un JSON empieza con `{` o `[`; un stream,
/// con un campo (`data:`, `event:`, `id:`, `retry:`) o un comentario (`:`).
pub fn looksLikeSse(body: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, body, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (trimmed[0] == ':') return true;
    for ([_][]const u8{ "data:", "event:", "id:", "retry:" }) |field| {
        if (std.mem.startsWith(u8, trimmed, field)) return true;
    }
    return false;
}

const ToolAcc = struct {
    index: i64,
    id: std.ArrayList(u8) = .empty,
    kind: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,
    extra_content: ?Value = null,
    thought_signature: ?[]const u8 = null,
};

const ChoiceAcc = struct {
    index: i64,
    role: []const u8 = "assistant",
    content: std.ArrayList(u8) = .empty,
    has_content: bool = false,
    reasoning_content: std.ArrayList(u8) = .empty,
    has_reasoning_content: bool = false,
    reasoning: std.ArrayList(u8) = .empty,
    has_reasoning: bool = false,
    extra_content: ?Value = null,
    thought_signature: ?[]const u8 = null,
    annotations: std.ArrayList(Value) = .empty,
    grounding_metadata: ?Value = null,
    tools: std.ArrayList(ToolAcc) = .empty,
    finish_reason: ?[]const u8 = null,
};

pub const ThoughtSplit = struct {
    thought: ?[]const u8,
    content: []const u8,
};

/// Separa un bloque `<thought>...</thought>` o `<think>...</think>` al inicio
/// del texto visible cuando el gateway no lo separó en `reasoning_content`.
pub fn splitLeadingThoughtTag(text: []const u8) ThoughtSplit {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    const pairs = [_]struct { open: []const u8, close: []const u8 }{
        .{ .open = "<thought>", .close = "</thought>" },
        .{ .open = "<think>", .close = "</think>" },
    };
    for (pairs) |pair| {
        if (!std.mem.startsWith(u8, trimmed, pair.open)) continue;
        const after_open = trimmed[pair.open.len..];
        const close_idx = std.mem.indexOf(u8, after_open, pair.close) orelse continue;
        const thought = std.mem.trim(u8, after_open[0..close_idx], " \t\r\n");
        const rest = std.mem.trimStart(u8, after_open[close_idx + pair.close.len ..], " \t\r\n");
        return .{
            .thought = if (thought.len > 0) thought else null,
            .content = rest,
        };
    }
    return .{ .thought = null, .content = text };
}

fn mergeJsonValue(alloc: std.mem.Allocator, existing: ?Value, incoming: Value) std.mem.Allocator.Error!Value {
    if (incoming == .null) return existing orelse .null;
    if (existing) |cur| {
        if (cur == .object and incoming == .object) {
            var merged: ObjectMap = .empty;
            var cur_it = cur.object.iterator();
            while (cur_it.next()) |e| try merged.put(alloc, e.key_ptr.*, e.value_ptr.*);
            var inc_it = incoming.object.iterator();
            while (inc_it.next()) |e| {
                const merged_child = try mergeJsonValue(alloc, merged.get(e.key_ptr.*), e.value_ptr.*);
                try merged.put(alloc, e.key_ptr.*, merged_child);
            }
            return .{ .object = merged };
        }
    }
    return incoming;
}

pub const Assembler = struct {
    alloc: std.mem.Allocator,
    hook: ?ReasoningHook,
    /// Línea a medias entre dos `feed`.
    line: std.ArrayList(u8) = .empty,
    /// `data:` del evento en curso que todavía no forma un JSON completo.
    pending: std.ArrayList(u8) = .empty,
    top: ObjectMap = .empty,
    choices: std.ArrayList(ChoiceAcc) = .empty,
    usage: ?Value = null,
    /// `usage` dentro de `choices[]` (Moonshot/Kimi): respaldo cuando el
    /// stream no trae `usage` arriba (PLAN_PARIDAD_CACHE_DSH T8).
    choice_usage: ?Value = null,
    top_grounding: ?Value = null,
    error_body: ?Value = null,

    pub fn init(alloc: std.mem.Allocator, hook: ?ReasoningHook) Assembler {
        return .{ .alloc = alloc, .hook = hook };
    }

    pub fn feed(self: *Assembler, bytes: []const u8) !void {
        var rest = bytes;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            try self.line.appendSlice(self.alloc, rest[0..nl]);
            rest = rest[nl + 1 ..];
            const raw = std.mem.trimEnd(u8, self.line.items, "\r");
            try self.onLine(raw);
            self.line.clearRetainingCapacity();
        }
        try self.line.appendSlice(self.alloc, rest);
    }

    fn onLine(self: *Assembler, line: []const u8) !void {
        if (line.len == 0) {
            // Fin del evento: lo que no llegó a ser JSON se descarta.
            self.pending.clearRetainingCapacity();
            return;
        }
        if (!std.mem.startsWith(u8, line, "data:")) return;
        var payload = line["data:".len..];
        if (payload.len > 0 and payload[0] == ' ') payload = payload[1..];
        if (self.pending.items.len > 0) try self.pending.append(self.alloc, '\n');
        try self.pending.appendSlice(self.alloc, payload);
        const data = std.mem.trim(u8, self.pending.items, " \t");
        if (std.mem.eql(u8, data, "[DONE]")) {
            self.pending.clearRetainingCapacity();
            return;
        }
        // Un `data:` por evento es lo habitual; si el JSON viene partido en
        // varias líneas, se espera a la siguiente.
        // alloc_always: `pending` se reusa en el próximo evento y los strings
        // del delta no pueden apuntar dentro de él.
        const parsed = std.json.parseFromSliceLeaky(Value, self.alloc, data, .{ .allocate = .alloc_always }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return;
        };
        self.pending.clearRetainingCapacity();
        try self.onEvent(parsed);
    }

    fn onEvent(self: *Assembler, ev: Value) !void {
        if (ev != .object) return;
        if (ev.object.get("error")) |err| {
            if (err != .null) {
                self.error_body = ev;
                return;
            }
        }
        for ([_][]const u8{ "id", "created", "model", "system_fingerprint" }) |key| {
            if (self.top.get(key) != null) continue;
            const v = ev.object.get(key) orelse continue;
            if (v == .null) continue;
            try self.top.put(self.alloc, key, v);
        }
        if (ev.object.get("usage")) |u| {
            if (u == .object) self.usage = u;
        }
        if (ev.object.get("grounding_metadata") orelse ev.object.get("groundingMetadata")) |gm| {
            if (gm != .null) self.top_grounding = try mergeJsonValue(self.alloc, self.top_grounding, gm);
        }
        const choices = ev.object.get("choices") orelse return;
        if (choices != .array) return;
        for (choices.array.items) |choice| {
            if (choice != .object) continue;
            const acc = try self.choiceAt(intOr(choice.object.get("index"), 0));
            if (choice.object.get("usage")) |u| {
                if (u == .object) self.choice_usage = u;
            }
            if (choice.object.get("finish_reason")) |fr| {
                if (fr == .string) acc.finish_reason = fr.string;
            }
            if (choice.object.get("grounding_metadata") orelse choice.object.get("groundingMetadata")) |gm| {
                if (gm != .null) acc.grounding_metadata = try mergeJsonValue(self.alloc, acc.grounding_metadata, gm);
            }
            const delta = choice.object.get("delta") orelse continue;
            if (delta != .object) continue;
            if (delta.object.get("role")) |r| {
                if (r == .string and r.string.len > 0) acc.role = r.string;
            }
            if (strOf(delta.object.get("content"))) |s| {
                acc.has_content = true;
                try acc.content.appendSlice(self.alloc, s);
                self.publishContent(acc, s);
            }
            const rc_delta = strOf(delta.object.get("reasoning_content"));
            const r_delta = strOf(delta.object.get("reasoning"));
            if (rc_delta) |s| {
                acc.has_reasoning_content = true;
                try acc.reasoning_content.appendSlice(self.alloc, s);
                self.publish(s);
            }
            if (r_delta) |s| {
                acc.has_reasoning = true;
                try acc.reasoning.appendSlice(self.alloc, s);
                if (rc_delta == null or rc_delta.?.len == 0) self.publish(s);
            }
            if (delta.object.get("extra_content")) |ec| {
                if (ec != .null) acc.extra_content = try mergeJsonValue(self.alloc, acc.extra_content, ec);
            }
            if (strOf(delta.object.get("thought_signature"))) |ts| {
                if (ts.len > 0) acc.thought_signature = ts;
            }
            if (delta.object.get("annotations")) |ann| {
                if (ann == .array) {
                    for (ann.array.items) |item| try acc.annotations.append(self.alloc, item);
                }
            }
            if (delta.object.get("grounding_metadata") orelse delta.object.get("groundingMetadata")) |gm| {
                if (gm != .null) acc.grounding_metadata = try mergeJsonValue(self.alloc, acc.grounding_metadata, gm);
            }
            if (delta.object.get("tool_calls")) |tcs| {
                if (tcs == .array) {
                    for (tcs.array.items) |tc| try self.onToolDelta(acc, tc);
                }
            }
        }
    }

    fn publish(self: *Assembler, text: []const u8) void {
        if (text.len == 0) return;
        if (self.hook) |h| h.push(h.ctx, text);
    }

    fn publishContent(self: *Assembler, acc: *const ChoiceAcc, text: []const u8) void {
        if (text.len == 0) return;
        const h = self.hook orelse return;
        const push_fn = h.push_content orelse return;
        const trimmed = std.mem.trimStart(u8, acc.content.items, " \t\r\n");
        if (std.mem.startsWith(u8, trimmed, "<thought>") and std.mem.indexOf(u8, trimmed, "</thought>") == null) {
            return;
        }
        push_fn(h.ctx, text);
    }

    fn onToolDelta(self: *Assembler, acc: *ChoiceAcc, tc: Value) !void {
        if (tc != .object) return;
        const o = tc.object;
        const id = strOf(o.get("id"));
        const tool = blk: {
            if (o.get("index")) |iv| {
                if (iv == .integer) break :blk try toolAt(self.alloc, acc, iv.integer);
            }
            // Sin índice: un id nuevo no vacío abre una llamada; si no, sigue la última.
            if ((id != null and id.?.len > 0) or acc.tools.items.len == 0) {
                break :blk try toolAt(self.alloc, acc, @intCast(acc.tools.items.len));
            }
            break :blk &acc.tools.items[acc.tools.items.len - 1];
        };
        if (id) |s| {
            if (tool.id.items.len == 0) try tool.id.appendSlice(self.alloc, s);
        }
        if (strOf(o.get("type"))) |s| {
            if (tool.kind.items.len == 0) try tool.kind.appendSlice(self.alloc, s);
        }
        if (o.get("extra_content")) |ec| {
            if (ec != .null) tool.extra_content = try mergeJsonValue(self.alloc, tool.extra_content, ec);
        }
        if (strOf(o.get("thought_signature"))) |ts| {
            if (ts.len > 0) tool.thought_signature = ts;
        }
        const func = o.get("function") orelse return;
        if (func != .object) return;
        if (strOf(func.object.get("name"))) |s| {
            // Hay proveedores que repiten el nombre entero en cada chunk.
            if (!std.mem.eql(u8, tool.name.items, s)) try tool.name.appendSlice(self.alloc, s);
        }
        if (strOf(func.object.get("arguments"))) |s| try tool.arguments.appendSlice(self.alloc, s);
    }

    fn choiceAt(self: *Assembler, index: i64) !*ChoiceAcc {
        for (self.choices.items) |*c| {
            if (c.index == index) return c;
        }
        try self.choices.append(self.alloc, .{ .index = index });
        return &self.choices.items[self.choices.items.len - 1];
    }

    /// La respuesta completa, con la forma de un `chat.completion` normal.
    /// Un evento `error` en el stream gana: se devuelve el cuerpo de error,
    /// igual que si el proveedor lo hubiera mandado sin streaming.
    pub fn finish(self: *Assembler) !Value {
        if (self.line.items.len > 0) {
            const raw = std.mem.trimEnd(u8, self.line.items, "\r");
            try self.onLine(raw);
            self.line.clearRetainingCapacity();
        }
        if (self.error_body) |e| return e;
        const a = self.alloc;
        var out: ObjectMap = .empty;
        if (self.top.get("id")) |v| try out.put(a, "id", v);
        try out.put(a, "object", .{ .string = "chat.completion" });
        if (self.top.get("created")) |v| try out.put(a, "created", v);
        if (self.top.get("model")) |v| try out.put(a, "model", v);
        if (self.top.get("system_fingerprint")) |v| try out.put(a, "system_fingerprint", v);
        std.mem.sort(ChoiceAcc, self.choices.items, {}, struct {
            fn lt(_: void, x: ChoiceAcc, y: ChoiceAcc) bool {
                return x.index < y.index;
            }
        }.lt);
        var choices = std.json.Array.init(a);
        for (self.choices.items) |*c| {
            var msg: ObjectMap = .empty;
            try msg.put(a, "role", .{ .string = c.role });
            var visible_content: []const u8 = c.content.items;
            var stripped_thought: ?[]const u8 = null;
            if (!c.has_reasoning_content and !c.has_reasoning and c.has_content) {
                const split = splitLeadingThoughtTag(c.content.items);
                stripped_thought = split.thought;
                visible_content = split.content;
            }
            try msg.put(a, "content", if (c.has_content) Value{ .string = visible_content } else .null);
            if (c.has_reasoning_content) {
                try msg.put(a, "reasoning_content", .{ .string = c.reasoning_content.items });
            } else if (stripped_thought) |t| {
                try msg.put(a, "reasoning_content", .{ .string = t });
            }
            if (c.has_reasoning) try msg.put(a, "reasoning", .{ .string = c.reasoning.items });
            if (c.extra_content) |ec| try msg.put(a, "extra_content", ec);
            if (c.thought_signature) |ts| try msg.put(a, "thought_signature", .{ .string = ts });
            if (c.annotations.items.len > 0) {
                var anns = std.json.Array.init(a);
                for (c.annotations.items) |item| try anns.append(item);
                try msg.put(a, "annotations", .{ .array = anns });
            }
            if (c.tools.items.len > 0) {
                std.mem.sort(ToolAcc, c.tools.items, {}, struct {
                    fn lt(_: void, x: ToolAcc, y: ToolAcc) bool {
                        return x.index < y.index;
                    }
                }.lt);
                var calls = std.json.Array.init(a);
                for (c.tools.items) |t| {
                    var func: ObjectMap = .empty;
                    try func.put(a, "name", .{ .string = t.name.items });
                    try func.put(a, "arguments", .{ .string = t.arguments.items });
                    var call: ObjectMap = .empty;
                    try call.put(a, "id", .{ .string = t.id.items });
                    try call.put(a, "type", .{ .string = if (t.kind.items.len > 0) t.kind.items else "function" });
                    try call.put(a, "function", .{ .object = func });
                    if (t.extra_content) |ec| try call.put(a, "extra_content", ec);
                    if (t.thought_signature) |ts| try call.put(a, "thought_signature", .{ .string = ts });
                    try calls.append(.{ .object = call });
                }
                try msg.put(a, "tool_calls", .{ .array = calls });
            }
            var choice: ObjectMap = .empty;
            try choice.put(a, "index", .{ .integer = c.index });
            try choice.put(a, "message", .{ .object = msg });
            try choice.put(a, "finish_reason", if (c.finish_reason) |f| Value{ .string = f } else .null);
            if (c.grounding_metadata) |gm| try choice.put(a, "grounding_metadata", gm);
            try choices.append(.{ .object = choice });
        }
        try out.put(a, "choices", .{ .array = choices });
        if (self.top_grounding) |gm| try out.put(a, "grounding_metadata", gm);
        if (self.usage orelse self.choice_usage) |u| try out.put(a, "usage", u);
        return .{ .object = out };
    }
};

fn toolAt(alloc: std.mem.Allocator, acc: *ChoiceAcc, index: i64) !*ToolAcc {
    for (acc.tools.items) |*t| {
        if (t.index == index) return t;
    }
    try acc.tools.append(alloc, .{ .index = index });
    return &acc.tools.items[acc.tools.items.len - 1];
}

fn strOf(v: ?Value) ?[]const u8 {
    const value = v orelse return null;
    return if (value == .string) value.string else null;
}

fn intOr(v: ?Value, default: i64) i64 {
    const value = v orelse return default;
    return if (value == .integer) value.integer else default;
}

/// Cuerpo SSE completo → JSON serializado de `chat.completion`.
pub fn assembleBody(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var asm_ = Assembler.init(alloc, null);
    try asm_.feed(raw);
    return template.tojson(alloc, try asm_.finish());
}
