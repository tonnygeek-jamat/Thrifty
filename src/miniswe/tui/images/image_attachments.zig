//! Adjuntos de imagen del composer: placeholders [Image #N], badges OSC 8,
//! clonado verificado de snapshots y descarte. TALLADO desde
//! fx/src/core/images/image_attachments.zig (archivo fx completo: 4519
//! líneas). PLAN_CARCASA C2.
//!
//! Se conserva VERBATIM el subconjunto que el cascarón consume — el composer
//! (kill_ring, composer_replacement, composer_history, registered_entities),
//! el footer (writeImageBadgeClipped) y el transcript (C5:
//! expandPlaceholdersWith* para ui/assistant/user_message_card.zig):
//!   - constantes y tipos: fx:16-28, fx:298-316 (CaptureBudget)
//!   - findById + projectOffsetThroughPlaceholderRewrite: fx:30-84
//!   - directorio/snapshot verificado (sync/delete, open*NoFollow,
//!     VerifiedSnapshot, loadVerifiedSnapshot): fx:1047-1254
//!   - cloneVerifiedImageAttachment: fx:1269-1383
//!   - discardImageAttachment(Slice) + badges + allocateImageId: fx:1401-1432,
//!     fx:1461-1506
//!   - findImageIndexById (fx:1568-1573; visual_layout lo usa) +
//!     placeholders (span/match/format) + expansión con badges:
//!     fx:1508-1539, fx:1633-1787
//!   - alias detectMediaTypeFromBytes: fx:2005
//!   - tests in-file (proyección, badges, placeholders, expansión, sync):
//!     fx:86-113, fx:2135-2260, fx:2379-2516, fx:2965-2980 (+ helper
//!     testSnapshotDir fx:2830-2836)
//! Se talla el resto de fx (loadImageAttachment*, captura con presupuesto,
//! admisión, vision files, AttachmentDimensionCache, withhold/note de
//! requests, writeImageFilePartJson*, clipboard, extracción inline de paths
//! y sus tests): es maquinaria de captura/serialización del arnés fx que el
//! cascarón no lleva; sin ruta de ingestión, los image_tokens del composer
//! permanecen vacíos y estas rutas duermen.
//!
//! Imports tallados (fx:1-14): se quitan file_picker_path,
//! file_mutation_contract, png_downscale y pathing (sólo alimentaban código
//! tallado); testing_allocator no se usa en el subconjunto (builtin sí: projectOffsetThroughPlaceholderRewrite).

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const display_width = @import("../shared/display_width.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const image_data = @import("image_data.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const detectMediaTypeFromBytes = @import("image_data.zig").detectMediaTypeFromBytes;

pub const max_image_bytes: usize = 20 * 1024 * 1024;
/// The most images, and image bytes together, one libtx prompt holds: the
/// limits `sdk/tx-sdk.js` takes a prompt within (`maxPromptImages` and
/// `maxPromptImagesBytes`), which the core holds a prompt to as well.
pub const max_libtx_prompt_images: usize = 8;
pub const max_libtx_prompt_images_bytes: usize = 6 * 1024 * 1024;
const max_encoded_image_bytes: usize = 5 * 1024 * 1024;
pub const image_too_large_notice = "image exceeds the 20 MiB limit";
pub const image_preparation_failed_notice = "Unable to prepare this image for upload. Use a smaller image.";
pub const model_image_capability_unavailable_notice = "Unable to verify image support for this model, so the image was not sent. Try again later, choose another model, or remove the image.";
const Sha256 = std.crypto.hash.sha2.Sha256;
const snapshot_digest_hex_len = Sha256.digest_length * 2;
const transfer_buffer_bytes = 64 * 1024;

pub fn findById(
    attachments: []const types.ImageAttachment,
    id: usize,
) ?types.ImageAttachment {
    for (attachments) |attachment| {
        if (attachment.id == id) return attachment;
    }
    return null;
}

pub fn projectOffsetThroughPlaceholderRewrite(
    source_tokens: []const entity_spans.ImageTokenSpan,
    target_tokens: []const entity_spans.ImageTokenSpan,
    source_len: usize,
    raw_offset: usize,
) ?usize {
    if (source_tokens.len != target_tokens.len or raw_offset > source_len) return null;

    var source_cursor: usize = 0;
    var target_cursor: usize = 0;
    for (source_tokens, target_tokens) |source, target| {
        if (!source.span.isValid(source_len) or
            source.span.raw_start < source_cursor or
            target.span.raw_start < target_cursor or
            target.span.raw_start >= target.span.raw_end)
        {
            return null;
        }
        if (raw_offset <= source.span.raw_start) {
            return std.math.add(
                usize,
                target_cursor,
                raw_offset - source_cursor,
            ) catch null;
        }
        if (raw_offset < source.span.raw_end) return null;

        target_cursor = std.math.add(
            usize,
            target_cursor,
            source.span.raw_start - source_cursor,
        ) catch return null;
        target_cursor = std.math.add(
            usize,
            target_cursor,
            target.span.raw_end - target.span.raw_start,
        ) catch return null;
        source_cursor = source.span.raw_end;
    }
    return std.math.add(
        usize,
        target_cursor,
        raw_offset - source_cursor,
    ) catch null;
}

test "image placeholder rewrite projects boundaries and rejects interiors" {
    const source = [_]entity_spans.ImageTokenSpan{.{
        .id = 8,
        .span = .{ .raw_start = 3, .raw_end = 13 },
    }};
    const target = [_]entity_spans.ImageTokenSpan{.{
        .id = 100,
        .span = .{ .raw_start = 3, .raw_end = 15 },
    }};

    try std.testing.expectEqual(
        @as(?usize, 3),
        projectOffsetThroughPlaceholderRewrite(&source, &target, 20, 3),
    );
    try std.testing.expect(
        projectOffsetThroughPlaceholderRewrite(&source, &target, 20, 8) == null,
    );
    try std.testing.expectEqual(
        @as(?usize, 15),
        projectOffsetThroughPlaceholderRewrite(&source, &target, 20, 13),
    );
    try std.testing.expectEqual(
        @as(?usize, 22),
        projectOffsetThroughPlaceholderRewrite(&source, &target, 20, 20),
    );
}

/// The source covers consumed path syntax, not its outside punctuation. Both
pub const CaptureBudget = struct {
    cancel_flag: ?*std.atomic.Value(bool) = null,
    deadline: ?std.Io.Clock.Timestamp = null,
    test_hook: if (builtin.is_test) ?TestBudgetHook else void = if (builtin.is_test) null else {},

    pub fn check(self: CaptureBudget) !void {
        if (comptime builtin.is_test) {
            if (self.test_hook) |hook| try hook.check(hook.ctx);
        }
        if (self.cancel_flag) |flag| {
            if (flag.load(.seq_cst)) return error.Cancelled;
        }
        if (self.deadline) |deadline| {
            const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
            if (now.raw.nanoseconds >= deadline.raw.nanoseconds) return error.TimedOut;
        }
    }
};

const TestBudgetHook = struct {
    ctx: *anyopaque,
    check: *const fn (*anyopaque) anyerror!void,
};

fn syncSnapshotDirectory(snapshot_dir: std.Io.Dir) !void {
    io_mod.syncVerifiedDir(snapshot_dir) catch |err| switch (err) {
        error.OperationUnsupported => {},
        else => return err,
    };
}

fn deleteSnapshotFile(dir: std.Io.Dir, name: []const u8, reason: []const u8) void {
    dir.deleteFile(io_mod.getIo(), name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => debug_trace.logf(
            "images",
            "event=snapshot_cleanup_failed reason={s} err={s}",
            .{ reason, @errorName(err) },
        ),
    };
}

fn deleteSnapshotPath(path: []const u8, reason: []const u8) void {
    const parent_path = std.Io.Dir.path.dirname(path) orelse {
        debug_trace.logf(
            "images",
            "event=snapshot_cleanup_failed reason={s} err=ImageSnapshotPathUnsafe",
            .{reason},
        );
        return;
    };
    const name = std.Io.Dir.path.basename(path);
    var parent = openDirectoryNoFollow(parent_path) catch |err| {
        debug_trace.logf(
            "images",
            "event=snapshot_cleanup_failed reason={s} err={s}",
            .{ reason, @errorName(err) },
        );
        return;
    };
    defer parent.close(io_mod.getIo());
    deleteSnapshotFile(parent, name, reason);
}

pub const VerifiedSnapshot = struct {
    bytes: []u8,
    media_type: []const u8,

    pub fn deinit(self: *VerifiedSnapshot, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
        self.* = undefined;
    }
};

fn unsafeSnapshotPathError(err: anyerror) anyerror {
    return switch (err) {
        error.SymLinkLoop, error.NotDir, error.IsDir => error.ImageSnapshotPathUnsafe,
        else => err,
    };
}

fn validateSnapshotPathComponent(component: []const u8) !void {
    if (component.len == 0 or
        std.mem.eql(u8, component, ".") or
        std.mem.eql(u8, component, "..") or
        std.mem.findAny(u8, component, "/\\") != null)
    {
        return error.ImageSnapshotPathUnsafe;
    }
}

fn openDirectoryNoFollow(path: []const u8) !std.Io.Dir {
    if (!std.Io.Dir.path.isAbsolute(path)) return error.ImageSnapshotPathUnsafe;

    var components = std.Io.Dir.path.componentIterator(path);
    const root = components.root() orelse return error.ImageSnapshotPathUnsafe;
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), root, .{
        .follow_symlinks = false,
    }) catch |err| return unsafeSnapshotPathError(err);
    errdefer dir.close(io_mod.getIo());

    while (components.next()) |component| {
        try validateSnapshotPathComponent(component.name);
        const next = dir.openDir(io_mod.getIo(), component.name, .{
            .follow_symlinks = false,
        }) catch |err| return unsafeSnapshotPathError(err);
        dir.close(io_mod.getIo());
        dir = next;
    }
    return dir;
}

/// Iteration is requested so the handle is a real descriptor. Linux returns an `O_PATH`
/// descriptor otherwise, which serves `openat` and `renameat` but rejects the `fsync`
/// this directory needs after the snapshot rename.
const snapshot_dir_open_options: std.Io.Dir.OpenOptions = .{
    .iterate = true,
    .follow_symlinks = false,
};

fn openOrCreateSnapshotDirectoryNoFollow(path: []const u8) !std.Io.Dir {
    if (!std.Io.Dir.path.isAbsolute(path)) return error.ImageSnapshotPathUnsafe;
    const parent_path = std.Io.Dir.path.dirname(path) orelse return error.ImageSnapshotPathUnsafe;
    const name = std.Io.Dir.path.basename(path);
    try validateSnapshotPathComponent(name);

    var parent = try openDirectoryNoFollow(parent_path);
    defer parent.close(io_mod.getIo());
    return parent.openDir(
        io_mod.getIo(),
        name,
        snapshot_dir_open_options,
    ) catch |err| switch (err) {
        error.FileNotFound => blk: {
            parent.createDir(
                io_mod.getIo(),
                name,
                std.Io.File.Permissions.fromMode(0o700),
            ) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => {},
                else => return unsafeSnapshotPathError(create_err),
            };
            break :blk parent.openDir(
                io_mod.getIo(),
                name,
                snapshot_dir_open_options,
            ) catch |open_err| return unsafeSnapshotPathError(open_err);
        },
        else => return unsafeSnapshotPathError(err),
    };
}

fn openSnapshotFileNoFollow(path: []const u8) !std.Io.File {
    if (!std.Io.Dir.path.isAbsolute(path)) return error.ImageSnapshotPathUnsafe;
    const parent_path = std.Io.Dir.path.dirname(path) orelse return error.ImageSnapshotPathUnsafe;
    const name = std.Io.Dir.path.basename(path);
    try validateSnapshotPathComponent(name);

    var parent = try openDirectoryNoFollow(parent_path);
    defer parent.close(io_mod.getIo());
    return parent.openFile(io_mod.getIo(), name, .{
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| return unsafeSnapshotPathError(err);
}

pub fn loadVerifiedSnapshot(
    alloc: std.mem.Allocator,
    attachment: types.ImageAttachment,
    budget: CaptureBudget,
) !VerifiedSnapshot {
    if (attachment.inline_data) |inline_bytes| {
        const expected_inline = attachment.snapshot_sha256 orelse return error.MissingImageSnapshot;
        if (expected_inline.len != snapshot_digest_hex_len) return error.InvalidImageSnapshotDigest;
        try budget.check();
        if (inline_bytes.len > max_image_bytes) return error.ImageTooLarge;
        var actual: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(inline_bytes, &actual, .{});
        const actual_hex = std.fmt.bytesToHex(actual, .lower);
        if (!std.mem.eql(u8, actual_hex[0..], expected_inline)) return error.ImageSnapshotCorrupt;
        const detected = detectMediaTypeFromBytes(inline_bytes) orelse
            return error.UnsupportedImageType;
        if (!std.mem.eql(u8, detected, attachment.media_type)) return error.ImageSnapshotMediaTypeMismatch;
        return .{
            .bytes = try alloc.dupe(u8, inline_bytes),
            .media_type = detected,
        };
    }
    const path = attachment.snapshot_path orelse return error.MissingImageSnapshot;
    const expected = attachment.snapshot_sha256 orelse return error.MissingImageSnapshot;
    if (expected.len != snapshot_digest_hex_len) return error.InvalidImageSnapshotDigest;
    try budget.check();

    var file = try openSnapshotFileNoFollow(path);
    defer file.close(io_mod.getIo());
    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file or stat.nlink != 1) return error.NotRegularFile;
    const size = std.math.cast(usize, stat.size) orelse return error.ImageTooLarge;
    if (size > max_image_bytes) return error.ImageTooLarge;

    var hasher = Sha256.init(.{});
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);
    try bytes.ensureTotalCapacity(alloc, size);
    var read_buf: [8192]u8 = undefined;
    var reader = file.readerStreaming(io_mod.getIo(), &read_buf);
    var transfer_buf: [transfer_buffer_bytes]u8 = undefined;
    while (true) {
        try budget.check();
        const n = try reader.interface.readSliceShort(&transfer_buf);
        if (n == 0) break;
        if (n > max_image_bytes - bytes.items.len) return error.ImageTooLarge;
        try bytes.appendSlice(alloc, transfer_buf[0..n]);
        hasher.update(transfer_buf[0..n]);
    }
    var actual: [Sha256.digest_length]u8 = undefined;
    hasher.final(&actual);
    const actual_hex = std.fmt.bytesToHex(actual, .lower);
    if (!std.mem.eql(u8, actual_hex[0..], expected)) return error.ImageSnapshotCorrupt;

    const detected = detectMediaTypeFromBytes(bytes.items) orelse
        return error.UnsupportedImageType;
    if (!std.mem.eql(u8, detected, attachment.media_type)) return error.ImageSnapshotMediaTypeMismatch;
    return .{
        .bytes = try bytes.toOwnedSlice(alloc),
        .media_type = detected,
    };
}

/// Keeps a captured snapshot's verified bytes on the attachment itself, as
/// an in-memory capture does, so durable serializers save them with the
/// Returns a new attachment with independently owned snapshot bytes for `new_id`.
/// The source snapshot remains owned by the caller. An image whose bytes are
/// inline is those bytes (D84), so its clone carries them inline and writes
/// no file: a v2 session then saves it as a blob as it does any prompt
/// image, where a copy in the process's temporary folder would be gone once
/// tx exits (D79).
pub fn cloneVerifiedImageAttachment(
    alloc: std.mem.Allocator,
    attachment: types.ImageAttachment,
    new_id: usize,
) !types.ImageAttachment {
    if (new_id == 0) return error.InvalidImageId;
    if (attachment.inline_data != null) {
        const digest = attachment.snapshot_sha256 orelse return error.MissingImageSnapshot;
        var verified = try loadVerifiedSnapshot(alloc, attachment, .{});
        errdefer verified.deinit(alloc);
        const path = try alloc.dupe(u8, attachment.path);
        errdefer alloc.free(path);
        const media_type = try alloc.dupe(u8, verified.media_type);
        errdefer alloc.free(media_type);
        return .{
            .id = new_id,
            .path = path,
            .media_type = media_type,
            .snapshot_sha256 = try alloc.dupe(u8, digest),
            .inline_data = verified.bytes,
        };
    }
    const source_snapshot_path = attachment.snapshot_path orelse
        return error.MissingImageSnapshot;
    const snapshot_dir = std.Io.Dir.path.dirname(source_snapshot_path) orelse
        return error.ImageSnapshotPathUnsafe;
    return copyVerifiedImageAttachmentToDir(
        alloc,
        attachment,
        new_id,
        snapshot_dir,
    );
}

fn copyVerifiedImageAttachmentToDir(
    alloc: std.mem.Allocator,
    attachment: types.ImageAttachment,
    new_id: usize,
    snapshot_dir: []const u8,
) !types.ImageAttachment {
    if (new_id == 0) return error.InvalidImageId;
    const source_digest = attachment.snapshot_sha256 orelse
        return error.MissingImageSnapshot;
    var verified = try loadVerifiedSnapshot(alloc, attachment, .{});
    defer verified.deinit(alloc);

    const path = try alloc.dupe(u8, attachment.path);
    errdefer alloc.free(path);
    const media_type = try alloc.dupe(u8, verified.media_type);
    errdefer alloc.free(media_type);
    const digest = try alloc.dupe(u8, source_digest);
    errdefer alloc.free(digest);

    const final_name = try alloc.print(
        "image-{d}-{s}.bin",
        .{ new_id, source_digest[0..16] },
    );
    defer alloc.free(final_name);
    const final_path = try std.Io.Dir.path.join(alloc, &.{ snapshot_dir, final_name });
    errdefer alloc.free(final_path);

    const temp_name = try alloc.print(
        "image-{d}.clone.{d}",
        .{ new_id, io_mod.nanoTimestamp() },
    );
    defer alloc.free(temp_name);

    var snapshot_dir_handle = try openOrCreateSnapshotDirectoryNoFollow(snapshot_dir);
    defer snapshot_dir_handle.close(io_mod.getIo());
    var cleanup_temp = true;
    defer if (cleanup_temp) {
        deleteSnapshotFile(snapshot_dir_handle, temp_name, "clone_snapshot_temp");
    };

    var destination = try snapshot_dir_handle.createFile(
        io_mod.getIo(),
        temp_name,
        .{
            .truncate = false,
            .exclusive = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
            .resolve_beneath = true,
        },
    );
    defer destination.close(io_mod.getIo());
    try destination.writeStreamingAll(io_mod.getIo(), verified.bytes);
    try destination.sync(io_mod.getIo());
    try snapshot_dir_handle.rename(
        temp_name,
        snapshot_dir_handle,
        final_name,
        io_mod.getIo(),
    );
    cleanup_temp = false;
    var cleanup_final = true;
    errdefer if (cleanup_final) {
        deleteSnapshotFile(snapshot_dir_handle, final_name, "clone_snapshot_final");
    };
    try syncSnapshotDirectory(snapshot_dir_handle);

    cleanup_final = false;
    return .{
        .id = new_id,
        .path = path,
        .media_type = media_type,
        .snapshot_path = final_path,
        .snapshot_sha256 = digest,
    };
}

pub fn discardImageSnapshot(alloc: std.mem.Allocator, attachment: *types.ImageAttachment) void {
    if (attachment.snapshot_path) |path| {
        deleteSnapshotPath(path, "discard_snapshot");
        alloc.free(path);
        attachment.snapshot_path = null;
    }
    if (attachment.snapshot_sha256) |digest| {
        alloc.free(digest);
        attachment.snapshot_sha256 = null;
    }
}

pub fn discardImageSnapshots(alloc: std.mem.Allocator, attachments: []types.ImageAttachment) void {
    for (attachments, 0..) |*attachment, index| {
        if (attachment.snapshot_path) |path| {
            var duplicate = false;
            for (attachments[0..index]) |previous| {
                if (previous.snapshot_path) |previous_path| {
                    if (std.mem.eql(u8, path, previous_path)) {
                        duplicate = true;
                        break;
                    }
                }
            }
            if (!duplicate) deleteSnapshotPath(path, "discard_snapshot_slice");
        }
        if (attachment.snapshot_path) |owned| alloc.free(owned);
        if (attachment.snapshot_sha256) |owned| alloc.free(owned);
        attachment.snapshot_path = null;
        attachment.snapshot_sha256 = null;
    }
}

pub fn discardImageAttachment(alloc: std.mem.Allocator, attachment: types.ImageAttachment) void {
    var owned = attachment;
    discardImageSnapshot(alloc, &owned);
    types.freeImageAttachment(alloc, owned);
}

pub fn discardImageAttachmentSlice(alloc: std.mem.Allocator, attachments: []types.ImageAttachment) void {
    discardImageSnapshots(alloc, attachments);
    types.freeImageAttachmentSlice(alloc, attachments);
}

pub fn writeImageBadge(writer: *std.Io.Writer, image_id: usize, abs_path: []const u8) !void {
    try writer.writeAll("\x1b]8;;file://");
    try writePercentEncodedPath(writer, abs_path);
    try writer.print("\x1b\\[Image {d}]\x1b]8;;\x1b\\", .{image_id});
}

pub fn writeImageBadgeClipped(writer: *std.Io.Writer, image_id: usize, abs_path: []const u8, max_cells: usize) !void {
    if (max_cells == 0) return;

    var label_buf: [64]u8 = undefined;
    const label = try std.mem.print(&label_buf, "[Image {d}]", .{image_id});
    const clipped_label = display_width.prefixByWidth(label, max_cells);

    try writer.writeAll("\x1b]8;;file://");
    try writePercentEncodedPath(writer, abs_path);
    try writer.writeAll("\x1b\\");
    try writer.writeAll(clipped_label);
    try writer.writeAll("\x1b]8;;\x1b\\");
}

pub fn imageBadgeVisibleWidth(image_id: usize) usize {
    var digits: usize = 1;
    var n = image_id;
    while (n >= 10) {
        digits += 1;
        n /= 10;
    }
    return "[Image ".len + digits + "]".len;
}

pub fn allocateImageId(counter: *usize) usize {
    const id = counter.*;
    counter.* += 1;
    return id;
}

pub const ImagePlaceholderSpan = struct { start: usize, end: usize, id: usize };

const ImagePlaceholderMatch = struct { id: usize, length: usize };

const image_placeholder_prefix = "[Image #";

pub fn writeImagePlaceholder(writer: *std.Io.Writer, id: usize) std.Io.Writer.Error!void {
    return writer.print("{s}{d}]", .{ image_placeholder_prefix, id });
}

pub fn formatImagePlaceholder(buf: []u8, id: usize) error{NoSpaceLeft}![]const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    writeImagePlaceholder(&writer, id) catch return error.NoSpaceLeft;
    return writer.buffered();
}

pub fn matchImagePlaceholder(text: []const u8, start: usize) ?ImagePlaceholderMatch {
    if (start > text.len or text.len - start < image_placeholder_prefix.len) return null;
    if (!std.mem.eql(u8, text[start .. start + image_placeholder_prefix.len], image_placeholder_prefix)) return null;

    var i = start + image_placeholder_prefix.len;
    var id: usize = 0;
    var digits: usize = 0;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {
        id = std.math.mul(usize, id, 10) catch return null;
        id = std.math.add(usize, id, text[i] - '0') catch return null;
        digits += 1;
    }
    if (digits == 0) return null;
    if (i >= text.len or text[i] != ']') return null;
    return .{ .id = id, .length = i + 1 - start };
}

/// Returns the placeholder span at `cursor` — either enclosing the cursor or
/// with its closing `]` at `cursor - 1`. Used by backspace to delete the whole
/// `[Image #N]` token atomically.
pub fn findEnclosingImagePlaceholder(text: []const u8, cursor: usize) ?ImagePlaceholderSpan {
    var scan = cursor;
    while (scan > 0) {
        scan -= 1;
        if (text[scan] != '[') continue;
        const match = matchImagePlaceholder(text, scan) orelse continue;
        const end = scan + match.length;
        if (cursor > end) return null;
        return .{ .start = scan, .end = end, .id = match.id };
    }
    return null;
}

/// Returns the placeholder span starting at `byte_offset`, or null if no
/// placeholder begins there. Used by cursor-right to skip the whole token.
pub fn imagePlaceholderSpanStartingAt(text: []const u8, byte_offset: usize) ?ImagePlaceholderSpan {
    if (byte_offset >= text.len or text[byte_offset] != '[') return null;
    const match = matchImagePlaceholder(text, byte_offset) orelse return null;
    return .{ .start = byte_offset, .end = byte_offset + match.length, .id = match.id };
}

/// Returns the placeholder span ending exactly at `byte_offset`, or null if no
/// placeholder ends there. Used by cursor-left to skip the whole token.
pub fn imagePlaceholderSpanEndingAt(text: []const u8, byte_offset: usize) ?ImagePlaceholderSpan {
    if (byte_offset == 0 or byte_offset > text.len) return null;
    if (text[byte_offset - 1] != ']') return null;
    var scan = byte_offset;
    while (scan > 0) {
        scan -= 1;
        if (text[scan] != '[') continue;
        const match = matchImagePlaceholder(text, scan) orelse continue;
        if (scan + match.length == byte_offset) {
            return .{ .start = scan, .end = byte_offset, .id = match.id };
        }
        return null;
    }
    return null;
}

pub const ExpandWithBadgesResult = struct { cursor_out: ?usize, expanded_any: bool };

/// Replaces known image placeholders with path-free badges keyed by attachment ID.
/// Unknown placeholders pass through; `cursor_out` maps `cursor_in` to output bytes.
pub fn expandPlaceholdersWithBadges(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
    images: []const types.ImageAttachment,
    cursor_in: ?usize,
) !ExpandWithBadgesResult {
    return expandPlaceholdersWithBadgeMode(
        alloc,
        writer,
        text,
        images,
        cursor_in,
        false,
    );
}

pub fn expandPlaceholdersWithLinkedBadges(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
    images: []const types.ImageAttachment,
    cursor_in: ?usize,
) !ExpandWithBadgesResult {
    return expandPlaceholdersWithBadgeMode(
        alloc,
        writer,
        text,
        images,
        cursor_in,
        true,
    );
}

fn expandPlaceholdersWithBadgeMode(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
    images: []const types.ImageAttachment,
    cursor_in: ?usize,
    linked: bool,
) !ExpandWithBadgesResult {
    var cursor_out: ?usize = null;
    var written: usize = 0;
    var expanded_any = false;
    var i: usize = 0;
    while (i < text.len) {
        if (cursor_in) |c| {
            if (cursor_out == null and i >= c) cursor_out = written;
        }
        if (text[i] == '[') {
            if (matchImagePlaceholder(text, i)) |match| {
                if (findImageById(images, match.id)) |img| {
                    expanded_any = true;
                    var badge_buf: std.Io.Writer.Allocating = .init(alloc);
                    defer badge_buf.deinit();
                    if (linked) {
                        try writeImageBadge(&badge_buf.writer, img.id, img.path);
                    } else {
                        try badge_buf.writer.print("[Image {d}]", .{img.id});
                    }
                    const badge_bytes = badge_buf.written();
                    try writer.writeAll(badge_bytes);
                    written += badge_bytes.len;
                } else {
                    try writer.writeAll(text[i .. i + match.length]);
                    written += match.length;
                }
                i += match.length;
                continue;
            }
        }
        try writer.writeByte(text[i]);
        written += 1;
        i += 1;
    }
    if (cursor_in) |c| {
        if (cursor_out == null and c >= text.len) cursor_out = written;
    }
    return .{ .cursor_out = cursor_out, .expanded_any = expanded_any };
}

fn findImageById(images: []const types.ImageAttachment, id: usize) ?types.ImageAttachment {
    for (images) |img| {
        if (img.id == id) return img;
    }
    return null;
}

fn writePercentEncodedPath(writer: *std.Io.Writer, path: []const u8) !void {
    for (path) |byte| {
        if (isUriPathSafe(byte)) {
            try writer.writeByte(byte);
        } else {
            try writer.print("%{X:0>2}", .{byte});
        }
    }
}

fn isUriPathSafe(byte: u8) bool {
    return (byte >= 'A' and byte <= 'Z') or
        (byte >= 'a' and byte <= 'z') or
        (byte >= '0' and byte <= '9') or
        byte == '-' or
        byte == '.' or
        byte == '_' or
        byte == '~' or
        byte == '/';
}

fn testSnapshotDir(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    return std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
}

// ---------------------------------------------------------------------------
// Tests in-file del subconjunto conservado (fx:2135-2260, fx:2379-2516,
// fx:2965-2980).
// ---------------------------------------------------------------------------

test "writeImageBadge emits OSC 8 hyperlink wrapping the badge" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeImageBadge(&out.writer, 2, "/tmp/pic.png");

    try std.testing.expectEqualStrings(
        "\x1b]8;;file:///tmp/pic.png\x1b\\[Image 2]\x1b]8;;\x1b\\",
        out.written(),
    );
}

test "writeImageBadge percent-encodes spaces in path" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeImageBadge(&out.writer, 1, "/Users/me/CleanShot 2026.png");

    try std.testing.expectEqualStrings(
        "\x1b]8;;file:///Users/me/CleanShot%202026.png\x1b\\[Image 1]\x1b]8;;\x1b\\",
        out.written(),
    );
}

test "writeImageBadge percent-encodes URI-reserved characters" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeImageBadge(&out.writer, 1, "/tmp/a#b?c%d.png");

    try std.testing.expectEqualStrings(
        "\x1b]8;;file:///tmp/a%23b%3Fc%25d.png\x1b\\[Image 1]\x1b]8;;\x1b\\",
        out.written(),
    );
}

test "imageBadgeVisibleWidth uses the rendered visual ordinal" {
    try std.testing.expectEqual(@as(usize, "[Image 1]".len), imageBadgeVisibleWidth(1));
    try std.testing.expectEqual(@as(usize, "[Image 10]".len), imageBadgeVisibleWidth(10));
    try std.testing.expectEqual(@as(usize, "[Image 100]".len), imageBadgeVisibleWidth(100));
}

test "writeImageBadgeClipped emits balanced OSC 8 for clipped visible labels" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeImageBadgeClipped(&out.writer, 10, "/tmp/a.png", 8);

    try std.testing.expect(std.mem.find(u8, out.written(), "\x1b]8;;file:///tmp/a.png\x1b\\") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "[Image 1") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "\x1b]8;;\x1b\\"));
}

test "writeImageBadgeClipped emits nothing for zero cell budget" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeImageBadgeClipped(&out.writer, 1, "/tmp/a.png", 0);

    try std.testing.expectEqualStrings("", out.written());
}

test "writeImageBadgeClipped one cell budget closes the hyperlink" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeImageBadgeClipped(&out.writer, 1, "/tmp/a.png", 1);

    try std.testing.expect(std.mem.find(u8, out.written(), "\x1b]8;;file:///tmp/a.png\x1b\\[") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "\x1b]8;;\x1b\\"));
}

test "writeImageBadgeClipped percent-encodes paths" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeImageBadgeClipped(&out.writer, 1, "/tmp/a b#c.png", 4);

    try std.testing.expect(std.mem.find(u8, out.written(), "file:///tmp/a%20b%23c.png") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "\x1b]8;;\x1b\\"));
}

test "formatImagePlaceholder emits canonical placeholder text" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("[Image #1]", try formatImagePlaceholder(&buf, 1));
    try std.testing.expectEqualStrings("[Image #42]", try formatImagePlaceholder(&buf, 42));
    var too_small: [1]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, formatImagePlaceholder(&too_small, 1));

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeImagePlaceholder(&out.writer, 42);
    try std.testing.expectEqualStrings("[Image #42]", out.written());
}

test "matchImagePlaceholder accepts well-formed and rejects malformed" {
    const m1 = matchImagePlaceholder("[Image #7]", 0).?;
    try std.testing.expectEqual(@as(usize, 7), m1.id);
    try std.testing.expectEqual(@as(usize, 10), m1.length);

    const m2 = matchImagePlaceholder("prefix [Image #3] suffix", 7).?;
    try std.testing.expectEqual(@as(usize, 3), m2.id);
    try std.testing.expectEqual(@as(usize, 10), m2.length);

    try std.testing.expect(matchImagePlaceholder("[Image #]", 0) == null);
    try std.testing.expect(matchImagePlaceholder("[Image 1]", 0) == null);
    try std.testing.expect(matchImagePlaceholder("[image #1]", 0) == null);
    try std.testing.expect(matchImagePlaceholder("[Image #1", 0) == null);
}

test "matchImagePlaceholder rejects out of range and overflowing ids without trapping" {
    try std.testing.expect(matchImagePlaceholder("[Image #1]", std.math.maxInt(usize)) == null);
    try std.testing.expect(matchImagePlaceholder("[Image #1]", "[Image #1]".len - 2) == null);
    try std.testing.expect(matchImagePlaceholder("[Image #999999999999999999999999999999999999999999999999999]", 0) == null);
    try std.testing.expect(matchImagePlaceholder("[Image #999999999999999999999999999999999999999999999999999] after", 0) == null);
}

test "matchImagePlaceholder rejects unrepresentable ids and accepts max usize" {
    const oversized = "[Image #999999999999999999999999999999999999999999]";
    try std.testing.expect(matchImagePlaceholder(oversized, 0) == null);

    var buf: [64]u8 = undefined;
    const maximum = try formatImagePlaceholder(&buf, std.math.maxInt(usize));
    try std.testing.expectEqual(std.math.maxInt(usize), matchImagePlaceholder(maximum, 0).?.id);
}

test "findEnclosingImagePlaceholder spans the token at and after the cursor" {
    const text = "a [Image #5] b";
    // cursor right after the closing ]
    const span_after = findEnclosingImagePlaceholder(text, 12).?;
    try std.testing.expectEqual(@as(usize, 2), span_after.start);
    try std.testing.expectEqual(@as(usize, 12), span_after.end);
    try std.testing.expectEqual(@as(usize, 5), span_after.id);

    // cursor inside the token
    const span_inside = findEnclosingImagePlaceholder(text, 8).?;
    try std.testing.expectEqual(@as(usize, 5), span_inside.id);

    // cursor far away
    try std.testing.expect(findEnclosingImagePlaceholder(text, 1) == null);
    try std.testing.expect(findEnclosingImagePlaceholder(text, 14) == null);
}

test "imagePlaceholderSpanStartingAt only matches at exact start" {
    const text = "x [Image #2] y";
    try std.testing.expect(imagePlaceholderSpanStartingAt(text, 2) != null);
    try std.testing.expect(imagePlaceholderSpanStartingAt(text, 3) == null);
    try std.testing.expect(imagePlaceholderSpanStartingAt(text, 0) == null);
}

test "imagePlaceholderSpanEndingAt only matches at exact end" {
    const text = "x [Image #2] y";
    try std.testing.expect(imagePlaceholderSpanEndingAt(text, 12) != null);
    try std.testing.expect(imagePlaceholderSpanEndingAt(text, 11) == null);
    try std.testing.expect(imagePlaceholderSpanEndingAt(text, 13) == null);
}

test "expandPlaceholdersWithBadges replaces tokens with path-free badges carrying their ids" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{
        .{ .id = 7, .path = @constCast("/tmp/seven.png"), .media_type = @constCast("image/png") },
        .{ .id = 3, .path = @constCast("/tmp/three.png"), .media_type = @constCast("image/png") },
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    _ = try expandPlaceholdersWithBadges(alloc, &out.writer, "hola [Image #7] mira [Image #3] fin", &images, null);

    try std.testing.expect(std.mem.find(u8, out.written(), "hola [Image 7]") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), " mira [Image 3]") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), " fin") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "file://") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "/tmp/seven.png") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "/tmp/three.png") == null);
}

test "expandPlaceholdersWithBadges labels a later-turn image with its own id" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{
        .{ .id = 2, .path = @constCast("/tmp/two.png"), .media_type = @constCast("image/png") },
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    _ = try expandPlaceholdersWithBadges(alloc, &out.writer, "[Image #2] second turn", &images, null);

    try std.testing.expectEqualStrings("[Image 2] second turn", out.written());
}

test "expandPlaceholdersWithLinkedBadges labels a later-turn image with its own id" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{
        .{ .id = 2, .path = @constCast("/tmp/two.png"), .media_type = @constCast("image/png") },
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    _ = try expandPlaceholdersWithLinkedBadges(alloc, &out.writer, "[Image #2] second turn", &images, null);

    try std.testing.expect(std.mem.find(u8, out.written(), "[Image 2]") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "[Image 1]") == null);
}

test "expandPlaceholdersWithBadges keeps ids stable regardless of appearance order" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/tmp/one.png"), .media_type = @constCast("image/png") },
        .{ .id = 2, .path = @constCast("/tmp/two.png"), .media_type = @constCast("image/png") },
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    _ = try expandPlaceholdersWithBadges(alloc, &out.writer, "[Image #2] before [Image #1]", &images, null);

    try std.testing.expectEqualStrings("[Image 2] before [Image 1]", out.written());
}

test "expandPlaceholdersWithBadges keeps unknown ids verbatim" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    _ = try expandPlaceholdersWithBadges(alloc, &out.writer, "before [Image #9] after", &.{}, null);
    try std.testing.expectEqualStrings("before [Image #9] after", out.written());
}

test "expandPlaceholdersWithBadges maps cursor through badge expansion" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/tmp/a.png"), .media_type = @constCast("image/png") },
    };

    // cursor at byte 0 maps to byte 0
    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const r = try expandPlaceholdersWithBadges(alloc, &out.writer, "[Image #1]X", &images, 0);
        try std.testing.expectEqual(@as(?usize, 0), r.cursor_out);
    }

    // cursor right after the placeholder lands right after the rendered badge
    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const r = try expandPlaceholdersWithBadges(alloc, &out.writer, "[Image #1]X", &images, 10);
        try std.testing.expect(r.cursor_out != null);
        try std.testing.expectEqual(out.written().len - 1, r.cursor_out.?);
    }

    // cursor at end maps to end of expanded text
    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const r = try expandPlaceholdersWithBadges(alloc, &out.writer, "[Image #1]X", &images, 11);
        try std.testing.expectEqual(@as(?usize, out.written().len), r.cursor_out);
    }
}

test "detect media type from supported magic bytes" {
    try std.testing.expectEqualStrings("image/png", detectMediaTypeFromBytes("\x89PNG\r\n\x1a\nrest").?);
    try std.testing.expectEqualStrings("image/jpeg", detectMediaTypeFromBytes("\xff\xd8\xffrest").?);
    try std.testing.expectEqualStrings("image/gif", detectMediaTypeFromBytes("GIF89arest").?);
    try std.testing.expectEqualStrings("image/webp", detectMediaTypeFromBytes("RIFFxxxxWEBPrest").?);
}

test "snapshot directory handle syncs after create and after reopen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const snapshot_dir = try testSnapshotDir(alloc, &tmp);
    defer alloc.free(snapshot_dir);

    var created = try openOrCreateSnapshotDirectoryNoFollow(snapshot_dir);
    defer created.close(std.testing.io);
    try syncSnapshotDirectory(created);

    var reopened = try openOrCreateSnapshotDirectoryNoFollow(snapshot_dir);
    defer reopened.close(std.testing.io);
    try syncSnapshotDirectory(reopened);
}

pub fn findImageIndexById(images: []const types.ImageAttachment, id: usize) ?usize {
    for (images, 0..) |image, index| {
        if (image.id == id) return index;
    }
    return null;
}

pub fn imageAttachmentsSortedById(images: []const types.ImageAttachment) bool {
    var previous: ?usize = null;
    for (images) |image| {
        if (previous) |id| {
            if (image.id <= id) return false;
        }
        previous = image.id;
    }
    return true;
}
