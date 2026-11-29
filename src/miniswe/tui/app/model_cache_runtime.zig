//! Picker de modelos (Ctrl+P): tipos y funciones PURAS que el footer
//! consume. TALLADO desde fx: src/core/app/model_cache_runtime.zig (el
//! cache con hilos es arnés fx y no entra). PLAN_CARCASA C3/C6: todas las
//! piezas conservadas son puras y VERBATIM (operan sobre slices); el
//! catálogo lo alimenta el arnés de Thrifty (modelos con costo desde
//! msg.extra) cuando abra el picker. Runtime es un contenedor mínimo con la
//! forma que render_input lee (menu + init/deinit).

const std = @import("std");
const Allocator = std.mem.Allocator;
const model_provider = @import("../config/model_provider.zig");
const text_utils = @import("../shared/text_utils.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const list_window = @import("../shared/list_window.zig");
const credentials = @import("../auth/credentials.zig");

pub const ModelMenuLoadState = enum {
    loading,
    ready,
    failed,
};

pub const ModelProviderFilter = enum {
    all,
    anthropic,
    openai,
    xai,
    zai,
    others,
    /// Thrifty (edición sobre fx): Vertex AI pay per use (`vertex/…`). Al
    /// final para no mover los índices de las pestañas de fx.
    vertex,
};

pub const model_provider_filter_count = @typeInfo(ModelProviderFilter).@"enum".field_names.len;

pub const ModelMenuItem = struct {
    id: []u8,
    provider: []const u8,
    capabilities: model_capabilities.Capabilities,

    fn deinit(self: ModelMenuItem, alloc: Allocator) void {
        alloc.free(self.id);
    }
};

pub const ModelMenuCatalogState = struct {
    access_level: ?model_catalog.AccessLevel = null,
    source: ?credentials.Source = null,
    public_only_reason: ?credentials.CatalogPublicOnlyReason = null,
    private_models_hidden: bool = false,
    from_profile_settings: bool = false,
    failure: ?Failure = null,

    pub const Failure = struct {
        category: model_catalog.FailureCategory,
        retryable: bool,
    };
};

pub const ModelMenu = struct {
    active: bool = false,
    load_state: ModelMenuLoadState = .loading,
    catalog_state: ModelMenuCatalogState = .{},
    items: std.ArrayList(ModelMenuItem) = .empty,
    provider_index: usize = 0,
    selected_index: usize = 0,
    window_start: usize = 0,
    query_buf: [256]u8 = undefined,
    query_len: usize = 0,

    pub fn deinit(self: *ModelMenu, alloc: Allocator) void {
        self.clearSnapshot(alloc);
        self.* = .{};
    }

    pub fn query(self: *const ModelMenu) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    pub fn setQuery(self: *ModelMenu, query_text: []const u8) void {
        const len = @min(query_text.len, self.query_buf.len);
        if (len > 0) @memmove(self.query_buf[0..len], query_text[0..len]);
        self.query_len = len;
        self.selected_index = 0;
        self.window_start = 0;
    }

    pub fn providerFilter(self: *const ModelMenu) ModelProviderFilter {
        return @fromBackingInt(@intCast(@min(self.provider_index, model_provider_filter_count - 1)));
    }

    pub fn filteredItemCount(self: *const ModelMenu) usize {
        return modelMenuFilteredItemCount(self.items.items, self.providerFilter(), self.query());
    }

    pub fn itemAt(self: *const ModelMenu, display_index: usize) ?*const ModelMenuItem {
        return modelMenuItemAt(self.items.items, self.providerFilter(), self.query(), display_index);
    }

    pub fn moveVisibleItems(self: *ModelMenu, delta: i32, visible_items: u16) bool {
        const item_count = self.filteredItemCount();
        if (!self.active or self.load_state != .ready or item_count == 0) return false;

        const current: i32 = @intCast(self.selected_index % item_count);
        var next = current + delta;
        if (next < 0) next = @as(i32, @intCast(item_count)) - 1;
        if (next >= @as(i32, @intCast(item_count))) next = 0;
        self.selected_index = @intCast(next);
        self.window_start = list_window.updateEdgeStart(
            self.window_start,
            item_count,
            self.selected_index,
            @max(visible_items, 1),
        );
        return true;
    }

    pub fn moveProvider(self: *ModelMenu, delta: i32) bool {
        if (!self.active or self.load_state != .ready or delta == 0) return false;
        const filter_count = model_provider_filter_count;
        if (filter_count <= 1) return false;

        const current = @min(self.provider_index, filter_count - 1);
        const direction: i32 = if (delta < 0) -1 else 1;
        var next: i32 = @intCast(current);
        for (0..filter_count) |_| {
            next += direction;
            if (next < 0) next = @as(i32, @intCast(filter_count)) - 1;
            if (next >= @as(i32, @intCast(filter_count))) next = 0;
            const filter: ModelProviderFilter = @fromBackingInt(@intCast(next));
            if (!modelProviderFilterAvailable(self.items.items, filter)) continue;
            if (next == current) return false;
            self.provider_index = @intCast(next);
            self.selected_index = 0;
            self.window_start = 0;
            return true;
        }
        return false;
    }

    pub fn selectedModelAlloc(self: *const ModelMenu, alloc: Allocator) !?[]u8 {
        if (!self.active or self.load_state != .ready) return null;
        const item = self.itemAt(self.selected_index) orelse return null;
        return try alloc.dupe(u8, item.id);
    }

    fn clearSnapshot(self: *ModelMenu, alloc: Allocator) void {
        for (self.items.items) |item| item.deinit(alloc);
        self.items.deinit(alloc);
        self.items = .empty;
        self.provider_index = 0;
        self.selected_index = 0;
        self.window_start = 0;
    }
};

pub fn modelMenuFilteredItemCount(
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
) usize {
    var count: usize = 0;
    for (items) |item| {
        if (modelMenuItemMatches(item, provider_filter, query)) count += 1;
    }
    return count;
}

pub fn collectFilteredIndices(
    alloc: Allocator,
    out: *std.ArrayList(u32),
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
) Allocator.Error!void {
    out.clearRetainingCapacity();
    for (items, 0..) |item, i| {
        if (modelMenuItemMatches(item, provider_filter, query)) {
            try out.append(alloc, @intCast(i));
        }
    }
}

pub fn modelMenuItemAt(
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    display_index: usize,
) ?*const ModelMenuItem {
    var current: usize = 0;
    for (items) |*item| {
        if (!modelMenuItemMatches(item.*, provider_filter, query)) continue;
        if (current == display_index) return item;
        current += 1;
    }
    return null;
}

pub fn modelProviderFilterAvailable(items: []const ModelMenuItem, filter: ModelProviderFilter) bool {
    if (filter == .all) return true;
    var seen: [model_provider_filter_count]bool = @splat(false);
    for (items) |item| seen[@backingInt(providerFilter(item.provider))] = true;

    var specific_count: usize = 0;
    for (seen[1..]) |available| specific_count += @intFromBool(available);
    return specific_count > 1 and seen[@backingInt(filter)];
}

fn providerFilter(provider: []const u8) ModelProviderFilter {
    return if (std.ascii.eqlIgnoreCase(provider, "anthropic"))
        .anthropic
    else if (std.ascii.eqlIgnoreCase(provider, "openai"))
        .openai
    else if (std.ascii.eqlIgnoreCase(provider, "xai"))
        .xai
    else if (std.ascii.eqlIgnoreCase(provider, "zai"))
        .zai
    else if (std.ascii.eqlIgnoreCase(provider, "vertex"))
        .vertex
    else
        .others;
}

pub const Runtime = struct {
    alloc: ?Allocator = null,
    models_path: []const u8 = "",
    menu: ModelMenu = .{},

    pub fn init(alloc: Allocator, models_path: []const u8) Runtime {
        return .{ .alloc = alloc, .models_path = models_path };
    }

    pub fn deinit(self: *Runtime) void {
        if (self.alloc) |alloc| self.menu.deinit(alloc);
        self.* = .{};
    }
};

fn modelMenuItemMatches(
    item: ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
) bool {
    if (!providerMatchesFilter(item.provider, provider_filter)) return false;
    const query_text = std.mem.trim(u8, query, " \t\r\n");
    if (query_text.len == 0 or
        text_utils.containsIgnoreCase(item.id, query_text) or
        text_utils.containsIgnoreCase(item.provider, query_text)) return true;
    // Thrifty (edición sobre fx): el catálogo es largo y se filtra tecleando.
    // Cada palabra debe aparecer en el proveedor o el id, sin distinguir
    // mayúsculas ni separadores: "opus 5.5" encuentra claude-opus-5-5 y
    // "glm flash" encuentra zai/glm-5.3-flash.
    var words = std.mem.tokenizeAny(u8, query_text, " \t");
    while (words.next()) |word| {
        if (!wordMatches(item.id, word) and !wordMatches(item.provider, word)) return false;
    }
    return true;
}

/// `word` está en `text` ignorando mayúsculas y todo lo que no sea letra o
/// dígito (guiones, puntos, barras, espacios).
fn wordMatches(text: []const u8, word: []const u8) bool {
    var squeezed_word: [128]u8 = undefined;
    const needle = squeezeAlnum(&squeezed_word, word);
    if (needle.len == 0) return true;
    var squeezed_text: [256]u8 = undefined;
    const haystack = squeezeAlnum(&squeezed_text, text);
    return std.mem.find(u8, haystack, needle) != null;
}

fn squeezeAlnum(buf: []u8, text: []const u8) []const u8 {
    var len: usize = 0;
    for (text) |ch| {
        if (!std.ascii.isAlphanumeric(ch)) continue;
        if (len == buf.len) break;
        buf[len] = std.ascii.toLower(ch);
        len += 1;
    }
    return buf[0..len];
}

fn providerMatchesFilter(provider: []const u8, filter: ModelProviderFilter) bool {
    return filter == .all or providerFilter(provider) == filter;
}
