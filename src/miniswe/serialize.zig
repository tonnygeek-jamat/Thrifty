//! Clon de minisweagent/utils/serialize.py: recursive_merge + UNSET.
const std = @import("std");
const Value = std.json.Value;

/// Marcador interno del centinela UNSET (nunca se expone fuera de un merge).
const unset_marker: []const u8 = "\x00__miniswe_unset__";

/// Equivalente de serialize.UNSET.
pub fn unset() Value {
    return .{ .number_string = unset_marker };
}

pub fn isUnset(v: Value) bool {
    return v == .number_string and std.mem.eql(u8, v.number_string, unset_marker);
}

fn mergeIntoObject(alloc: std.mem.Allocator, dst: *std.json.ObjectMap, src: std.json.ObjectMap) std.mem.Allocator.Error!void {
    var it = src.iterator();
    while (it.next()) |e| {
        const v = e.value_ptr.*;
        if (isUnset(v)) continue;
        const key = e.key_ptr.*;
        if (v == .object) {
            if (dst.getPtr(key)) |existing| {
                if (existing.* == .object) {
                    try mergeIntoObject(alloc, &existing.object, v.object);
                    continue;
                }
            }
            var child: std.json.ObjectMap = .empty;
            try mergeIntoObject(alloc, &child, v.object);
            try dst.put(alloc, try alloc.dupe(u8, key), .{ .object = child });
        } else {
            try dst.put(alloc, try alloc.dupe(u8, key), try deepCopy(alloc, v));
        }
    }
}

/// recursive_merge de Python: fusiona dicts de izquierda a derecha; los dicts
/// se fusionan recursivamente, cualquier otra cosa pisa; None se salta y los
/// valores UNSET se descartan (la clave no se añade ni se borra).
pub fn recursiveMerge(alloc: std.mem.Allocator, dicts: []const ?Value) std.mem.Allocator.Error!Value {
    var out: std.json.ObjectMap = .empty;
    for (dicts) |maybe| {
        const d = maybe orelse continue;
        if (d != .object) continue;
        try mergeIntoObject(alloc, &out, d.object);
    }
    return .{ .object = out };
}

/// Copia profunda de un Value (los inputs de recursiveMerge nunca se mutan).
pub fn deepCopy(alloc: std.mem.Allocator, v: Value) std.mem.Allocator.Error!Value {
    return switch (v) {
        .string => |s| .{ .string = try alloc.dupe(u8, s) },
        .number_string => |s| .{ .number_string = try alloc.dupe(u8, s) },
        .array => |arr| blk: {
            var out = std.json.Array.init(alloc);
            try out.ensureTotalCapacity(arr.items.len);
            for (arr.items) |item| try out.append(try deepCopy(alloc, item));
            break :blk .{ .array = out };
        },
        .object => |obj| blk: {
            var out: std.json.ObjectMap = .empty;
            var it = obj.iterator();
            while (it.next()) |e| try out.put(alloc, try alloc.dupe(u8, e.key_ptr.*), try deepCopy(alloc, e.value_ptr.*));
            break :blk .{ .object = out };
        },
        else => v,
    };
}
