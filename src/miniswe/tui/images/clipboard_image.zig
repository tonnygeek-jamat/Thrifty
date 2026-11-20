//! Captura de imágenes para el composer: portapapeles (macOS) y archivos del
//! disco. Es la ruta de INGESTIÓN que faltaba: el andamiaje de adjuntos de fx
//! (placeholders `[Image #N]`, badges, snapshots) ya existía dormido en
//! `image_attachments.zig` porque nadie producía `ImageAttachment`s.
//!
//! macOS: `osascript` lee el portapapeles como PNG; si trae TIFF (Preview,
//! algunas apps) se convierte con `sips`; si trae la URL de un archivo
//! (Finder) se lee ese archivo; si trae texto que es una ruta de imagen
//! también se acepta. Ninguna dependencia externa: `osascript` y `sips` son
//! parte del sistema.

const std = @import("std");
const builtin = @import("builtin");
const procrun = @import("../../procrun.zig");
const fsutil = @import("../../fsutil.zig");
const image_data = @import("image_data.zig");
const image_attachments = @import("image_attachments.zig");

/// Tope por imagen (fx `max_image_bytes`).
pub const max_bytes: usize = 20 * 1024 * 1024;

/// Lado máximo (px) antes de enviar la imagen al modelo. Los proveedores
/// facturan la imagen por ÁREA/tiles, no por bytes: bajar de resolución es la
/// palanca real de ahorro. 1568 px es el punto dulce de los modelos con visión
/// (por encima, la imagen se re-escala en el servidor y solo se paga).
pub const default_max_edge_px: u32 = 1568;

pub const CaptureError = error{
    ClipboardUnavailable,
    NoImageInClipboard,
    ImageTooLarge,
    ImageUnreadable,
    UnsupportedImage,
    OutOfMemory,
};

pub const Captured = struct {
    bytes: []u8,
    media_type: []const u8,
    /// Ruta de origen (archivo del portapapeles o `/image <ruta>`); vacía si
    /// la imagen solo existía en el portapapeles.
    path: []u8,

    pub fn deinit(self: *Captured, alloc: std.mem.Allocator) void {
        if (self.bytes.len > 0) alloc.free(self.bytes);
        if (self.path.len > 0) alloc.free(self.path);
        self.* = undefined;
    }
};

/// Texto de usuario para cada fallo de `/paste`. Puro y sin tocar el
/// portapapeles: el contrato puede ejercer todos los errores.
pub fn clipboardErrorNotice(err: anyerror) []const u8 {
    return switch (err) {
        error.ClipboardUnavailable => "portapapeles no soportado en esta plataforma: usa /image <ruta>",
        error.NoImageInClipboard => "no hay una imagen en el portapapeles: cópiala o usa /image <ruta>",
        error.ImageTooLarge => image_attachments.image_too_large_notice,
        error.UnsupportedImage => "formato no soportado (png, jpeg, gif, webp)",
        else => image_attachments.image_preparation_failed_notice,
    };
}

fn inheritedEnvp(alloc: std.mem.Allocator) ?[]?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        list.append(alloc, entry) catch {
            list.deinit(alloc);
            return null;
        };
    }
    list.append(alloc, null) catch {
        list.deinit(alloc);
        return null;
    };
    return list.toOwnedSlice(alloc) catch {
        list.deinit(alloc);
        return null;
    };
}

fn runSessionInherited(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    timeout_s: u32,
) procrun.RunError!procrun.SessionResult {
    const env = inheritedEnvp(alloc);
    defer if (env) |e| alloc.free(e);
    const slice: []const ?[*:0]const u8 = if (env) |e| e else &[_]?[*:0]const u8{null};
    return procrun.runSession(alloc, argv, "", slice, timeout_s, false);
}

fn privateTempDir(alloc: std.mem.Allocator) CaptureError![]u8 {
    const uid = std.c.getuid();
    const base_raw: []const u8 = if (std.c.getenv("TMPDIR")) |v| std.mem.span(v) else "/tmp";
    const base_trimmed = std.mem.trimEnd(u8, base_raw, "/");
    const base = if (base_trimmed.len > 0 and std.mem.indexOfAny(u8, base_trimmed, "\"\\\n\r\x00") == null)
        base_trimmed
    else
        "/tmp";
    const dir = std.fmt.allocPrint(alloc, "{s}/thrifty-paste-{d}", .{ base, uid }) catch return error.OutOfMemory;
    errdefer alloc.free(dir);
    const dir_z = alloc.dupeSentinel(u8, dir, 0) catch return error.OutOfMemory;
    defer alloc.free(dir_z);
    _ = std.c.mkdir(dir_z.ptr, 0o700);
    const fd = std.c.open(dir_z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
    if (fd < 0) return error.ClipboardUnavailable;
    defer _ = std.c.close(fd);
    var st: std.c.Stat = undefined;
    if (std.c.fstat(fd, &st) != 0) return error.ClipboardUnavailable;
    if (st.uid != uid) return error.ClipboardUnavailable;
    _ = std.c.fchmod(fd, 0o700);
    return dir;
}

fn captureCommandOutputAsImage(alloc: std.mem.Allocator, argv: []const []const u8) CaptureError!?Captured {
    const result = runSessionInherited(alloc, argv, 10) catch return null;
    if (result.returncode != 0 or result.timed_out) {
        if (result.output.len > 0) alloc.free(result.output);
        return null;
    }
    errdefer if (result.output.len > 0) alloc.free(result.output);
    const media_type = image_data.detectMediaTypeFromBytes(result.output) orelse {
        return .{ .bytes = result.output, .media_type = "", .path = try alloc.dupe(u8, "") };
    };
    if (result.output.len > max_bytes) {
        alloc.free(result.output);
        return error.ImageTooLarge;
    }
    return Captured{
        .bytes = result.output,
        .media_type = media_type,
        .path = try alloc.dupe(u8, ""),
    };
}

fn isConvertibleFormat(path: []const u8) bool {
    const exts = [_][]const u8{ ".heic", ".HEIC", ".heif", ".HEIF", ".tiff", ".TIFF", ".tif", ".TIF", ".bmp", ".BMP" };
    for (exts) |ext| {
        if (std.mem.endsWith(u8, path, ext)) return true;
    }
    return false;
}

/// Lee un archivo del disco validando que sea una imagen soportada.
pub fn loadImageFile(alloc: std.mem.Allocator, path: []const u8) CaptureError!Captured {
    const bytes = fsutil.readFileAlloc(alloc, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileTooBig => return error.ImageTooLarge,
        else => return error.ImageUnreadable,
    };
    if (bytes.len > max_bytes) {
        alloc.free(bytes);
        return error.ImageTooLarge;
    }
    var resolved_bytes = bytes;
    var resolved_media_type: ?[]const u8 = image_data.detectMediaTypeFromBytes(bytes);
    if (resolved_media_type == null and isConvertibleFormat(path)) {
        if (privateTempDir(alloc)) |temp_dir| {
            defer alloc.free(temp_dir);
            var rand_bytes: [8]u8 = undefined;
            fsutil.randomBytes(&rand_bytes);
            const temp_png = std.fmt.allocPrint(alloc, "{s}/thrifty-conv-{x}.png", .{ temp_dir, &rand_bytes }) catch null;
            if (temp_png) |tmp| {
                defer alloc.free(tmp);
                defer fsutil.deleteFile(alloc, tmp) catch {};
                if (convertToPng(alloc, path, tmp)) {
                    if (fsutil.readFileAlloc(alloc, tmp)) |converted| {
                        if (converted.len > 0 and converted.len <= max_bytes) {
                            alloc.free(resolved_bytes);
                            resolved_bytes = converted;
                            resolved_media_type = image_data.detectMediaTypeFromBytes(converted);
                        } else {
                            alloc.free(converted);
                        }
                    } else |_| {}
                }
            }
        } else |_| {}
    }
    const media_type = resolved_media_type orelse {
        alloc.free(resolved_bytes);
        return error.UnsupportedImage;
    };
    var captured: Captured = .{
        .bytes = resolved_bytes,
        .media_type = media_type,
        .path = alloc.dupe(u8, path) catch {
            alloc.free(resolved_bytes);
            return error.OutOfMemory;
        },
    };
    downscaleForModel(alloc, &captured, default_max_edge_px);
    return captured;
}

fn convertToPng(alloc: std.mem.Allocator, source: []const u8, destination: []const u8) bool {
    if (builtin.os.tag == .macos) {
        const res = runSessionInherited(
            alloc,
            &[_][]const u8{ "/usr/bin/sips", "-s", "format", "png", source, "--out", destination },
            30,
        ) catch return false;
        defer if (res.output.len > 0) alloc.free(res.output);
        return res.returncode == 0;
    }
    if (builtin.os.tag == .linux) {
        const candidates = [_][]const []const u8{
            &.{ "/usr/bin/heif-convert", source, destination },
            &.{ "/usr/bin/magick", source, destination },
            &.{ "/usr/bin/convert", source, destination },
            &.{ "/usr/bin/ffmpeg", "-y", "-i", source, destination },
        };
        for (candidates) |argv| {
            const res = runSessionInherited(alloc, argv, 30) catch continue;
            defer if (res.output.len > 0) alloc.free(res.output);
            if (res.returncode == 0 and fsutil.fileExists(alloc, destination)) return true;
        }
    }
    return false;
}

pub const Dimensions = struct { width: u32, height: u32 };

/// Parsea la salida de `sips -g pixelWidth -g pixelHeight`:
///
///     /ruta/img.png
///       pixelWidth: 2560
///       pixelHeight: 1440
pub fn parseSipsDimensions(text: []const u8) ?Dimensions {
    const width = parseSipsValue(text, "pixelWidth:");
    const height = parseSipsValue(text, "pixelHeight:");
    if (width == null or height == null) return null;
    if (width.? == 0 or height.? == 0) return null;
    return .{ .width = width.?, .height = height.? };
}

fn parseSipsValue(text: []const u8, key: []const u8) ?u32 {
    const at = std.mem.indexOf(u8, text, key) orelse return null;
    var index = at + key.len;
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) index += 1;
    const start = index;
    while (index < text.len and text[index] >= '0' and text[index] <= '9') index += 1;
    if (index == start) return null;
    return std.fmt.parseInt(u32, text[start..index], 10) catch null;
}

fn extensionFor(media_type: []const u8) []const u8 {
    if (std.mem.eql(u8, media_type, "image/jpeg")) return "jpg";
    if (std.mem.eql(u8, media_type, "image/gif")) return "gif";
    if (std.mem.eql(u8, media_type, "image/webp")) return "webp";
    return "png";
}

fn probeDimensions(alloc: std.mem.Allocator, source_path: []const u8) ?Dimensions {
    if (builtin.os.tag == .macos) {
        const probe = runSessionInherited(
            alloc,
            &[_][]const u8{ "/usr/bin/sips", "-g", "pixelWidth", "-g", "pixelHeight", source_path },
            15,
        ) catch return null;
        defer if (probe.output.len > 0) alloc.free(probe.output);
        if (probe.returncode != 0) return null;
        return parseSipsDimensions(probe.output);
    }
    if (builtin.os.tag == .linux) {
        const probes = [_][]const []const u8{
            &.{ "/usr/bin/magick", "identify", "-format", "pixelWidth: %w\npixelHeight: %h\n", source_path },
            &.{ "/usr/bin/identify", "-format", "pixelWidth: %w\npixelHeight: %h\n", source_path },
        };
        for (probes) |argv| {
            const probe = runSessionInherited(alloc, argv, 15) catch continue;
            defer if (probe.output.len > 0) alloc.free(probe.output);
            if (probe.returncode != 0) continue;
            if (parseSipsDimensions(probe.output)) |dims| return dims;
        }
    }
    return null;
}

/// Reduce la imagen a `max_edge` px de lado mayor usando `sips` (nativo de
/// macOS) cuando excede ese tamaño. Nunca toca el archivo original del
/// usuario: trabaja sobre una copia temporal. Si algo falla, deja la imagen
/// como estaba.
fn downscaleForModel(alloc: std.mem.Allocator, captured: *Captured, max_edge: u32) void {
    if (captured.bytes.len == 0 or max_edge == 0) return;

    const temp_dir = privateTempDir(alloc) catch return;
    defer alloc.free(temp_dir);

    var rand_bytes: [8]u8 = undefined;
    fsutil.randomBytes(&rand_bytes);
    const ext = extensionFor(captured.media_type);
    const source_path = std.fmt.allocPrint(alloc, "{s}/thrifty-img-{x}.{s}", .{ temp_dir, &rand_bytes, ext }) catch return;
    defer alloc.free(source_path);
    defer fsutil.deleteFile(alloc, source_path) catch {};
    fsutil.writeFile(alloc, source_path, captured.bytes) catch return;

    const dimensions = probeDimensions(alloc, source_path) orelse return;
    if (@max(dimensions.width, dimensions.height) <= max_edge) return;

    const scaled_path = std.fmt.allocPrint(alloc, "{s}/thrifty-img-small-{x}.{s}", .{ temp_dir, &rand_bytes, ext }) catch return;
    defer alloc.free(scaled_path);
    defer fsutil.deleteFile(alloc, scaled_path) catch {};
    const edge_arg = std.fmt.allocPrint(alloc, "{d}", .{max_edge}) catch return;
    defer alloc.free(edge_arg);
    const scaled_result = runSessionInherited(
        alloc,
        if (builtin.os.tag == .macos)
            &[_][]const u8{ "/usr/bin/sips", "-Z", edge_arg, source_path, "--out", scaled_path }
        else
            &[_][]const u8{ "/usr/bin/magick", source_path, "-auto-orient", "-resize", edge_arg, scaled_path },
        30,
    ) catch return;
    if (scaled_result.output.len > 0) alloc.free(scaled_result.output);

    const scaled = fsutil.readFileAlloc(alloc, scaled_path) catch return;
    if (scaled.len == 0 or scaled.len > max_bytes) {
        alloc.free(scaled);
        return;
    }
    const scaled_type = image_data.detectMediaTypeFromBytes(scaled) orelse {
        alloc.free(scaled);
        return;
    };
    alloc.free(captured.bytes);
    captured.bytes = scaled;
    captured.media_type = scaled_type;
}

/// Captura la imagen del portapapeles (macOS). Devuelve `NoImageInClipboard`
/// cuando el portapapeles tiene texto, archivos no-imagen o nada.
pub fn captureFromClipboard(alloc: std.mem.Allocator) CaptureError!Captured {
    if (builtin.os.tag == .linux) {
        const commands = [_][]const []const u8{
            &.{ "/usr/bin/wl-paste", "--type", "image/png" },
            &.{ "/usr/bin/xclip", "-selection", "clipboard", "-t", "image/png", "-o" },
        };
        for (commands) |argv| {
            const maybe = try captureCommandOutputAsImage(alloc, argv);
            const candidate = maybe orelse continue;
            if (candidate.media_type.len > 0) return candidate;
            // xclip/wl-paste devuelven texto cuando no hay imagen: puede ser
            // la ruta de un archivo copiado en el gestor de archivos.
            const text = std.mem.trim(u8, candidate.bytes, " \t\r\n'\"");
            defer alloc.free(candidate.bytes);
            defer alloc.free(candidate.path);
            if (text.len > 0 and std.mem.indexOfScalar(u8, text, '\n') == null) {
                if (loadImageFile(alloc, text)) |from_file| {
                    return from_file;
                } else |_| {}
            }
        }
        return error.NoImageInClipboard;
    }
    if (builtin.os.tag != .macos) return error.ClipboardUnavailable;

    const temp_dir = try privateTempDir(alloc);
    defer alloc.free(temp_dir);

    var rand_bytes: [8]u8 = undefined;
    // Mismo generador que usa procrun para sus temporales.
    fsutil.randomBytes(&rand_bytes);
    const png_path = std.fmt.allocPrint(alloc, "{s}/thrifty-paste-{x}.png", .{ temp_dir, &rand_bytes }) catch
        return error.OutOfMemory;
    defer alloc.free(png_path);
    const tiff_path = std.fmt.allocPrint(alloc, "{s}/thrifty-paste-{x}.tiff", .{ temp_dir, &rand_bytes }) catch
        return error.OutOfMemory;
    defer alloc.free(tiff_path);
    const script_path = std.fmt.allocPrint(alloc, "{s}/thrifty-paste-{x}.applescript", .{ temp_dir, &rand_bytes }) catch
        return error.OutOfMemory;
    defer alloc.free(script_path);
    // Los temporales se borran siempre, salga bien o mal.
    defer fsutil.deleteFile(alloc, png_path) catch {};
    defer fsutil.deleteFile(alloc, tiff_path) catch {};
    defer fsutil.deleteFile(alloc, script_path) catch {};

    const script = std.fmt.allocPrint(alloc,
        \\try
        \\  set d to the clipboard as «class PNGf»
        \\  set f to open for access (POSIX file "{s}") with write permission
        \\  set eof f to 0
        \\  write d to f
        \\  close access f
        \\  return "png"
        \\end try
        \\try
        \\  set d to the clipboard as «class TIFF»
        \\  set f to open for access (POSIX file "{s}") with write permission
        \\  set eof f to 0
        \\  write d to f
        \\  close access f
        \\  return "tiff"
        \\end try
        \\try
        \\  set d to the clipboard as «class furl»
        \\  return "furl:" & (POSIX path of d)
        \\end try
        \\try
        \\  return "text:" & (the clipboard as text)
        \\end try
        \\return "none"
        \\
    , .{ png_path, tiff_path }) catch return error.OutOfMemory;
    defer alloc.free(script);
    fsutil.writeFile(alloc, script_path, script) catch return error.ClipboardUnavailable;

    const result = runSessionInherited(
        alloc,
        &[_][]const u8{ "/usr/bin/osascript", script_path },
        10,
    ) catch return error.ClipboardUnavailable;
    defer if (result.output.len > 0) alloc.free(result.output);
    const answer = std.mem.trim(u8, result.output, " \t\r\n");

    if (std.mem.eql(u8, answer, "png")) return loadImageFile(alloc, png_path);
    if (std.mem.eql(u8, answer, "tiff")) {
        const converted = runSessionInherited(
            alloc,
            &[_][]const u8{ "/usr/bin/sips", "-s", "format", "png", tiff_path, "--out", png_path },
            15,
        ) catch return error.ClipboardUnavailable;
        defer if (converted.output.len > 0) alloc.free(converted.output);
        if (converted.returncode != 0) return error.NoImageInClipboard;
        return loadImageFile(alloc, png_path);
    }
    if (std.mem.startsWith(u8, answer, "furl:")) {
        return loadImageFile(alloc, answer["furl:".len..]);
    }
    if (std.mem.startsWith(u8, answer, "text:")) {
        // Texto copiado: sirve si es la ruta de una imagen del disco.
        const text = std.mem.trim(u8, answer["text:".len..], " \t\r\n'\"");
        if (text.len == 0 or std.mem.indexOfScalar(u8, text, '\n') != null) return error.NoImageInClipboard;
        return loadImageFile(alloc, text) catch return error.NoImageInClipboard;
    }
    return error.NoImageInClipboard;
}

test "loadImageFile rechaza archivos que no son imágenes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/not-an-image.txt", .{tmp.sub_path[0..]});
    try fsutil.writeFile(alloc, path, "esto no es una imagen");
    defer fsutil.deleteFile(alloc, path) catch {};

    try std.testing.expectError(error.UnsupportedImage, loadImageFile(alloc, path));
    try std.testing.expectError(
        error.ImageUnreadable,
        loadImageFile(alloc, try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/missing.png", .{tmp.sub_path[0..]})),
    );
}

test "loadImageFile lee un PNG y detecta su media type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/image.png", .{tmp.sub_path[0..]});
    const png_magic = "\x89PNG\r\n\x1a\n";
    try fsutil.writeFile(alloc, path, png_magic ++ "resto");
    defer fsutil.deleteFile(alloc, path) catch {};

    var captured = try loadImageFile(alloc, path);
    defer captured.deinit(alloc);
    try std.testing.expectEqualStrings("image/png", captured.media_type);
    try std.testing.expectEqualStrings(path, captured.path);
    try std.testing.expect(captured.bytes.len > png_magic.len);
}

test "parseSipsDimensions lee la salida real de sips" {
    const text =
        \\/private/tmp/thrifty-img-1a2b.png
        \\  pixelWidth: 2560
        \\  pixelHeight: 1440
        \\
    ;
    const dims = parseSipsDimensions(text) orelse return error.TestExpectedDimensions;
    try std.testing.expectEqual(@as(u32, 2560), dims.width);
    try std.testing.expectEqual(@as(u32, 1440), dims.height);
    try std.testing.expect(parseSipsDimensions("no es una salida de sips") == null);
}
