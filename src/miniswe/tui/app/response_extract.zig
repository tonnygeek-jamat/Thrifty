//! Extracción estructurada de respuestas del modelo: razonamiento, finish_reason,
//! cierres conversacionales sin tool calls e imágenes base64 restauradas.
const std = @import("std");
const types = @import("../shared/types.zig");

/// Respuesta conversacional: el modelo contestó texto y NO emitió ninguna
/// tool call. El arnés lo reporta como FormatError (su protocolo exige una
/// tool call por respuesta), pero para la TUI es la respuesta final: no se
/// realimenta el template ni se gasta otra llamada. Una tool call malformada
/// llega con `has_tool_calls = true` y sigue el camino de reintento.
/// `reasoning_content` del mensaje que devolvió el proveedor, guardado en
/// `extra.response` del FormatError.
pub fn responseReasoningOf(msg: std.json.Value) ?std.json.Value {
    if (msg != .object) return null;
    const extra = msg.object.get("extra") orelse return null;
    if (extra != .object) return null;
    if (extra.object.get("response")) |response| {
        if (response == .object) {
            if (response.object.get("choices")) |choices| {
                if (choices == .array and choices.array.items.len > 0) {
                    const first = choices.array.items[0];
                    if (first == .object) {
                        if (first.object.get("message")) |message| {
                            if (message == .object) {
                                if (message.object.get("reasoning_content") orelse message.object.get("reasoning")) |rc| {
                                    if (rc == .string and rc.string.len > 0) return rc;
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    if (extra.object.get("reasoning_content") orelse extra.object.get("reasoning")) |rc| {
        if (rc == .string and rc.string.len > 0) return rc;
    }
    return null;
}

pub fn responseChoiceMessageOf(msg: std.json.Value) ?std.json.Value {
    if (msg != .object) return null;
    const extra = msg.object.get("extra") orelse return null;
    if (extra != .object) return null;
    const response = extra.object.get("response") orelse return null;
    if (response != .object) return null;
    const choices = response.object.get("choices") orelse return null;
    if (choices != .array or choices.array.items.len == 0) return null;
    const first = choices.array.items[0];
    if (first != .object) return null;
    const message = first.object.get("message") orelse return null;
    return if (message == .object) message else null;
}

pub fn extractFinishReason(msg: std.json.Value) ?[]const u8 {
    if (msg != .object) return null;
    const extra = msg.object.get("extra") orelse return null;
    if (extra != .object) return null;
    const fr = extra.object.get("finish_reason") orelse return null;
    return if (fr == .string and fr.string.len > 0) fr.string else null;
}

pub fn isGeminiSafetyFinishReason(reason: []const u8) bool {
    for ([_][]const u8{
        "SAFETY",
        "RECITATION",
        "PROHIBITED_CONTENT",
        "BLOCKLIST",
        "SPII",
        "IMAGE_SAFETY",
        "content_filter",
    }) |tag| {
        if (std.ascii.eqlIgnoreCase(reason, tag)) return true;
    }
    return false;
}

/// `{id, model, created, usage}` de la respuesta: lo que el diagnóstico de
/// cache necesita sin guardar dos veces el texto de la respuesta.
pub fn responseSummaryOf(alloc: std.mem.Allocator, extra: std.json.Value) !?std.json.Value {
    if (extra != .object) return null;
    const response = extra.object.get("response") orelse return null;
    if (response != .object) return null;
    var out: std.json.ObjectMap = .empty;
    for ([_][]const u8{ "id", "model", "created", "usage" }) |key| {
        if (response.object.get(key)) |v| try out.put(alloc, key, v);
    }
    if (out.count() == 0) return null;
    return .{ .object = out };
}

pub fn conversationalAnswerOf(msg: std.json.Value) ?[]const u8 {
    if (msg != .object) return null;
    const extra = msg.object.get("extra") orelse return null;
    if (extra != .object) return null;
    const flag = extra.object.get("has_tool_calls") orelse return null;
    if (flag != .bool or flag.bool) return null;
    // Un final conversacional exige una terminación explícita y sana. Los
    // gateways truncados omiten `finish_reason`; `length` es texto cortado; y
    // `tool_calls` es un preámbulo de una llamada que no llegó a formarse.
    const fr = extra.object.get("finish_reason") orelse return null;
    if (fr != .string or !std.ascii.eqlIgnoreCase(fr.string, "stop")) return null;
    const raw = extra.object.get("raw_content") orelse return null;
    if (raw != .string) return null;
    const trimmed = std.mem.trim(u8, raw.string, " \t\r\n");
    if (trimmed.len == 0) return null;
    return raw.string;
}

fn isDisallowedSummaryFinishReason(reason: []const u8) bool {
    if (isGeminiSafetyFinishReason(reason)) return true;
    for ([_][]const u8{ "length", "max_tokens", "max_output_tokens", "tool_calls", "function_call", "incomplete", "failed", "cancelled" }) |bad| {
        if (std.ascii.eqlIgnoreCase(reason, bad)) return true;
    }
    return false;
}

/// Extrae el texto del resumen devuelto por cualquier backend de modelo
/// (`LitellmModel`, `ProviderModel`, `LitellmResponseModel`, `LitellmTextbasedModel`
/// o modelos deterministas) siempre que la respuesta no contenga tool calls ni
/// haya sido cortada por límite/filtro.
pub fn summaryAnswerOf(alloc: std.mem.Allocator, msg: std.json.Value) !?[]u8 {
    if (conversationalAnswerOf(msg)) |ans| return try alloc.dupe(u8, ans);
    if (msg != .object) return null;

    if (msg.object.get("extra")) |extra| {
        if (extra == .object) {
            if (extra.object.get("has_tool_calls")) |flag| {
                if (flag == .bool and flag.bool) return null;
            }
            if (extra.object.get("n_actions")) |n_act| {
                if (n_act == .integer and n_act.integer > 0) return null;
            }
            if (extra.object.get("finish_reason")) |fr| {
                if (fr == .string and fr.string.len > 0 and isDisallowedSummaryFinishReason(fr.string)) {
                    return null;
                }
            }
            if (extra.object.get("raw_content")) |raw| {
                if (raw == .string and std.mem.trim(u8, raw.string, " \t\r\n").len > 0) {
                    return try alloc.dupe(u8, raw.string);
                }
            }
            if (extra.object.get("model_response")) |mr| {
                if (mr == .string and std.mem.trim(u8, mr.string, " \t\r\n").len > 0) {
                    return try alloc.dupe(u8, mr.string);
                }
            }
            if (extra.object.get("response")) |resp| {
                if (resp == .object) {
                    // Chat Completions (`ProviderModel` / gateways con `end_turn` o sin `finish_reason`).
                    if (resp.object.get("choices")) |choices| {
                        if (choices == .array and choices.array.items.len > 0) {
                            const first = choices.array.items[0];
                            if (first == .object) {
                                if (first.object.get("finish_reason")) |cfr| {
                                    if (cfr == .string and cfr.string.len > 0 and isDisallowedSummaryFinishReason(cfr.string)) {
                                        return null;
                                    }
                                }
                                if (first.object.get("message")) |m| {
                                    if (m == .object) {
                                        if (m.object.get("tool_calls")) |tc| {
                                            if (tc == .array and tc.array.items.len > 0) return null;
                                        }
                                        if (m.object.get("content")) |c| {
                                            switch (c) {
                                                .string => |s| if (std.mem.trim(u8, s, " \t\r\n").len > 0) return try alloc.dupe(u8, s),
                                                .array => |arr| {
                                                    var out: std.ArrayList(u8) = .empty;
                                                    errdefer out.deinit(alloc);
                                                    for (arr.items) |part| {
                                                        if (part != .object) continue;
                                                        const t = part.object.get("text") orelse continue;
                                                        if (t != .string or t.string.len == 0) continue;
                                                        if (out.items.len > 0) try out.append(alloc, '\n');
                                                        try out.appendSlice(alloc, t.string);
                                                    }
                                                    if (std.mem.trim(u8, out.items, " \t\r\n").len > 0) {
                                                        return try out.toOwnedSlice(alloc);
                                                    }
                                                    out.deinit(alloc);
                                                },
                                                else => {},
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    // OpenAI Responses API (`LitellmResponseModel` / `ProviderModel` response_api).
                    if (resp.object.get("output")) |output| {
                        if (output == .array) {
                            if (resp.object.get("status")) |st| {
                                if (st == .string and isDisallowedSummaryFinishReason(st.string)) return null;
                            }
                            var out: std.ArrayList(u8) = .empty;
                            errdefer out.deinit(alloc);
                            for (output.array.items) |item| {
                                if (item != .object) continue;
                                const kind = item.object.get("type") orelse continue;
                                if (kind != .string) continue;
                                if (std.mem.eql(u8, kind.string, "function_call")) {
                                    out.deinit(alloc);
                                    return null;
                                }
                                if (!std.mem.eql(u8, kind.string, "message")) continue;
                                const content = item.object.get("content") orelse continue;
                                if (content != .array) continue;
                                for (content.array.items) |part| {
                                    if (part != .object) continue;
                                    const t = part.object.get("text") orelse continue;
                                    if (t != .string or t.string.len == 0) continue;
                                    if (out.items.len > 0) try out.append(alloc, '\n');
                                    try out.appendSlice(alloc, t.string);
                                }
                            }
                            if (std.mem.trim(u8, out.items, " \t\r\n").len > 0) {
                                return try out.toOwnedSlice(alloc);
                            }
                            out.deinit(alloc);
                        }
                    }
                }
            }
        }
    }
    return null;
}

/// ¿El contenido (array de parts) incluye alguna imagen?
pub fn contentHasImagePart(content: std.json.Value) bool {
    if (content != .array) return false;
    for (content.array.items) |part| {
        if (part != .object) continue;
        const kind = part.object.get("type") orelse continue;
        if (kind == .string and std.mem.eql(u8, kind.string, "image_url")) return true;
    }
    return false;
}

/// Reconstruye los adjuntos visuales desde las data URLs guardadas en el
/// mensaje. No reenvían la imagen (la vista de query ya poda las viejas), pero
/// la tarjeta restaurada vuelve a mostrar sus badges y continúa `[Image #N]`.
pub fn restoredImagesFromContent(alloc: std.mem.Allocator, content: std.json.Value) ![]types.ImageAttachment {
    if (content != .array) return &.{};
    var out: std.ArrayList(types.ImageAttachment) = .empty;
    errdefer out.deinit(alloc);
    for (content.array.items) |part| {
        if (part != .object) continue;
        const kind = part.object.get("type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "image_url")) continue;
        const image_url = part.object.get("image_url") orelse continue;
        if (image_url != .object) continue;
        const url_value = image_url.object.get("url") orelse continue;
        if (url_value != .string) continue;
        const url = url_value.string;
        const marker = ";base64,";
        const at = std.mem.indexOf(u8, url, marker) orelse continue;
        var media_type = url[0..at];
        if (std.mem.startsWith(u8, media_type, "data:")) media_type = media_type["data:".len..];
        const encoded = url[at + marker.len ..];
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch continue;
        const bytes = try alloc.alloc(u8, decoded_len);
        std.base64.standard.Decoder.decode(bytes, encoded) catch {
            alloc.free(bytes);
            continue;
        };
        try out.append(alloc, .{
            .id = 0,
            .path = try alloc.dupe(u8, ""),
            .media_type = try alloc.dupe(u8, media_type),
            .inline_data = bytes,
        });
    }
    return out.toOwnedSlice(alloc);
}

test "response_extract: detecta safety finish_reason y respuestas conversacionales" {
    try std.testing.expect(isGeminiSafetyFinishReason("SAFETY"));
    try std.testing.expect(isGeminiSafetyFinishReason("content_filter"));
    try std.testing.expect(!isGeminiSafetyFinishReason("stop"));
}
