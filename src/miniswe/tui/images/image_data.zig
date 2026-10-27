//! Porte TALLADO desde fx: src/core/images/image_data.zig (archivo fx
//! completo: 617 líneas). PLAN_CARCASA C2.
//!
//! El tallado de images/image_attachments.zig consume de aquí sólo
//! `detectMediaTypeFromBytes` (fx:137-144), su `ImageFormat` (fx:146) y
//! `detectFormat` (fx:148-154), que detectan el formato por magic bytes.
//! Se conservan VERBATIM esas declaraciones. Se talla el resto de fx
//! (dimensiones, re-encoding, serialización de imágenes): es maquinaria de
//! captura del arnés fx que el cascarón no lleva.

const std = @import("std");

pub fn detectMediaTypeFromBytes(bytes: []const u8) ?[]const u8 {
    return switch (detectFormat(bytes) orelse return null) {
        .png => "image/png",
        .jpeg => "image/jpeg",
        .gif => "image/gif",
        .webp => "image/webp",
    };
}

const ImageFormat = enum { png, jpeg, gif, webp };

fn detectFormat(bytes: []const u8) ?ImageFormat {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return .png;
    if (bytes.len >= 3 and bytes[0] == 0xff and bytes[1] == 0xd8 and bytes[2] == 0xff) return .jpeg;
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return .gif;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    return null;
}
