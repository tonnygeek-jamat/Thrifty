//! Cliente del datasets-server de HuggingFace (equivalente funcional de
//! datasets.load_dataset para los runners de benchmarks).
const std = @import("std");
const Value = std.json.Value;
const httpclient = @import("httpclient.zig");

pub const ROWS_PAGE: usize = 100;

/// Codifica un valor de query-param de forma conservadora.
pub fn encodeQuery(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.', '/', '~' => try out.append(alloc, c),
            else => {
                try out.append(alloc, '%');
                const hex = "0123456789ABCDEF";
                try out.append(alloc, hex[c >> 4]);
                try out.append(alloc, hex[c & 15]);
            },
        }
    }
    return out.items;
}

fn isRetryableStatus(status: u16) bool {
    return status == 429 or (status >= 500 and status <= 599);
}

fn fetchJson(alloc: std.mem.Allocator, url: []const u8) !Value {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var attempt: u32 = 0;
    while (true) {
        attempt += 1;
        const res = httpclient.get(alloc, url, .{
            .content_type = "application/json",
            .timeout_seconds = 30,
            .idle_timeout_seconds = 30,
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (attempt >= 3) return err;
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@as(i64, attempt) * 200), .awake) catch {};
            continue;
        };
        if (res.status == 200) {
            return std.json.parseFromSliceLeaky(Value, alloc, res.body, .{}) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.DatasetBadJson,
            };
        }
        if (isRetryableStatus(res.status) and attempt < 3) {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@as(i64, attempt) * 200), .awake) catch {};
            continue;
        }
        return error.DatasetHttpError;
    }
}

pub const DEFAULT_BASE = "https://datasets-server.huggingface.co";

/// Nombre de config que contiene el split pedido (prefiere "default").
pub fn findConfig(alloc: std.mem.Allocator, dataset: []const u8, split: []const u8) ![]const u8 {
    return findConfigFrom(alloc, DEFAULT_BASE, dataset, split);
}

/// Variante con base URL explicita (tests contra servidor falso).
pub fn findConfigFrom(alloc: std.mem.Allocator, base_url: []const u8, dataset: []const u8, split: []const u8) ![]const u8 {
    const enc = try encodeQuery(alloc, dataset);
    const url = try std.fmt.allocPrint(alloc, "{s}/splits?dataset={s}", .{ base_url, enc });
    const v = try fetchJson(alloc, url);
    if (v != .object) return error.DatasetBadJson;
    const splits = v.object.get("splits") orelse return error.DatasetBadJson;
    if (splits != .array) return error.DatasetBadJson;
    var fallback: ?[]const u8 = null;
    for (splits.array.items) |e| {
        if (e != .object) continue;
        const cfg = e.object.get("config") orelse continue;
        const sp = e.object.get("split") orelse continue;
        if (cfg != .string or sp != .string) continue;
        if (!std.mem.eql(u8, sp.string, split)) continue;
        if (std.mem.eql(u8, cfg.string, "default")) return cfg.string;
        if (fallback == null) fallback = cfg.string;
    }
    return fallback orelse error.DatasetSplitNotFound;
}

/// Carga TODAS las filas del split como lista de objetos (los "row" de cada página).
pub fn loadInstances(alloc: std.mem.Allocator, dataset: []const u8, split: []const u8) ![]Value {
    return loadInstancesFrom(alloc, DEFAULT_BASE, dataset, split);
}

/// Variante con base URL explicita (tests contra servidor falso).
pub fn loadInstancesFrom(alloc: std.mem.Allocator, base_url: []const u8, dataset: []const u8, split: []const u8) ![]Value {
    const cfg = try findConfigFrom(alloc, base_url, dataset, split);
    const enc_ds = try encodeQuery(alloc, dataset);
    const enc_cfg = try encodeQuery(alloc, cfg);
    const enc_split = try encodeQuery(alloc, split);
    var out: std.ArrayList(Value) = .empty;
    var offset: usize = 0;
    while (true) {
        const url = try std.fmt.allocPrint(
            alloc,
            "{s}/rows?dataset={s}&config={s}&split={s}&offset={d}&length={d}",
            .{ base_url, enc_ds, enc_cfg, enc_split, offset, ROWS_PAGE },
        );
        const v = try fetchJson(alloc, url);
        if (v != .object) return error.DatasetBadJson;
        const rows = v.object.get("rows") orelse return error.DatasetBadJson;
        if (rows != .array) return error.DatasetBadJson;
        if (rows.array.items.len == 0) break;
        for (rows.array.items) |r| {
            if (r == .object) {
                if (r.object.get("row")) |row| try out.append(alloc, row);
            }
        }
        offset += rows.array.items.len;
        if (rows.array.items.len < ROWS_PAGE) break;
    }
    return out.items;
}
