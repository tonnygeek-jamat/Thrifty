//! CONTRATO unit:build-e2e-inputs — la caché de un e2e cambia con el binario.
const std = @import("std");
const helpers = @import("test_helpers");
const testing = std.testing;

test "los runs e2e dependen del contenido de todos los binarios instalados" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try helpers.readFileAlloc(a, "build.zig");

    const e2e_at = std.mem.indexOf(u8, source, ".e2e => {") orelse return error.NoE2eBranch;
    const branch_end = std.mem.indexOfPos(u8, source, e2e_at, "test_step.dependOn") orelse return error.NoBranchEnd;
    const branch = source[e2e_at..branch_end];
    try testing.expect(std.mem.indexOf(u8, branch, "run.step.dependOn(step)") != null);
    try testing.expect(std.mem.indexOf(u8, branch, "for (artifacts) |exe| run.addFileInput(exe.getEmittedBin())") != null);
}

test "el binario diario instala en ReleaseSafe y con destino propio" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try helpers.readFileAlloc(a, "build.zig");

    try testing.expect(std.mem.indexOf(u8, source, "b.step(\"install:thrifty\"") != null);
    try testing.expect(std.mem.indexOf(u8, source, ".optimize = .ReleaseSafe") != null);
    try testing.expect(std.mem.indexOf(u8, source, ".dest_dir = .{ .override = .{ .custom = \"thrifty/bin\" } }") != null);
}
