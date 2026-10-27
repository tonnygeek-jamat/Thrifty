//! Menú de skills: tipos y funciones PURAS de filtrado que el footer
//! consume. TALLADO desde fx: src/core/skills/skill_runtime.zig (6071
//! líneas). PLAN_CARCASA C3: el arnés de skills de fx (discovery en FS,
//! refresco de catálogo, ejecución) NO entra por mandato; se conservan
//! VERBATIM las piezas puras del menú (operan sobre []const Skill) más un
//! Runtime de sólo campos (items/menu) con la forma que render_input lee.
//! El menú lista las skills que el arnés anfitrión pase (cero hasta que
//! Thrifty alimente las suyas, C6+).

const std = @import("std");
const Allocator = std.mem.Allocator;
const skill_contract = @import("../skills/skill_contract.zig");
const list_window = @import("../shared/list_window.zig");

pub const SkillSource = skill_contract.SkillSource;

pub const SkillDiagnostic = skill_contract.SkillDiagnostic;

/// Owns the validated candidate directory and metadata file handles.
pub const Runtime = struct {
    dir: []u8 = &.{},
    items: []Skill = &.{},
    diagnostics: []SkillDiagnostic = &.{},
    menu: SkillMenu = .{},
    menu_index: SkillMenuIndex = .{},
    menu_index_ready: bool = false,
    catalog_mutex: std.Io.Mutex = .init,
    active_catalog: ?*CatalogGeneration = null,
    retired_catalog: ?*CatalogGeneration = null,
    pending_catalog: ?PendingCatalog = null,
    next_refresh_generation: u64 = 0,
    fresh_through_generation: u64 = 0,
    failed_refresh_generation: ?u64 = null,
    pending_refresh_action: ?PendingRefreshAction = null,
    refresh_task: ?*CatalogRefreshTask = null,
    refresh_pending: ?PendingRefresh = null,

    pub fn deinit(self: *Runtime, alloc: Allocator) void {
        if (self.refresh_task) |task| task.deinit();
        self.refresh_task = null;
        if (self.pending_catalog) |*pending| pending.deinit(alloc);
        self.pending_catalog = null;
        if (self.pending_refresh_action) |*action| action.deinit(alloc);
        self.pending_refresh_action = null;
        if (self.refresh_pending) |*pending| pending.deinit();
        self.refresh_pending = null;
        self.freeLoaded(alloc);
        if (self.retired_catalog) |catalog| catalog.release();
        self.retired_catalog = null;
        self.menu.close();
        self.menu_index.deinit(alloc);
    }

    pub fn prepareMenuIndex(self: *Runtime, alloc: Allocator) Allocator.Error!void {
        try self.menu_index.rebuild(
            alloc,
            self.items,
            self.menu.source_filter,
            self.menu.query(),
        );
        self.menu_index_ready = true;
    }

    fn rebuildPreparedMenuIndex(self: *Runtime) void {
        if (self.menu_index.actual_indices.capacity < self.items.len) {
            self.menu_index.actual_indices.clearRetainingCapacity();
            self.menu_index_ready = false;
            return;
        }
        self.menu_index.rebuildAssumeCapacity(
            self.items,
            self.menu.source_filter,
            self.menu.query(),
        );
        self.menu_index_ready = true;
    }

    pub fn menuItemCount(self: Runtime) usize {
        if (self.menu_index_ready) return self.menu_index.count();
        return self.menu.filteredItemCount(self.items);
    }

    pub fn openMenu(self: *Runtime) void {
        self.menu.beginOpen(.command, null, "");
        self.rebuildPreparedMenuIndex();
        self.menu.clampCount(self.menuItemCount());
    }

    pub fn openMenuWithQuery(self: *Runtime, origin: SkillMenuOrigin, target: ?SkillMenuTarget, query: []const u8) void {
        self.menu.beginOpen(origin, target, query);
        self.rebuildPreparedMenuIndex();
        self.menu.clampCount(self.menuItemCount());
    }

    pub fn openMenuFocusedByName(self: *Runtime, name: []const u8) bool {
        var matched_index: ?usize = null;
        for (self.items, 0..) |skill, actual_index| {
            if (!std.mem.eql(u8, skill.name, name)) continue;
            if (matched_index != null) return false;
            matched_index = actual_index;
        }
        const actual_index = matched_index orelse return false;
        const skill = self.items[actual_index];
        const filter = skillMenuFilterForSource(skill.source);
        self.menu.beginOpenFocused(filter, 0);
        self.rebuildPreparedMenuIndex();
        const display_index = if (self.menu_index_ready)
            std.mem.findScalar(
                u32,
                self.menu_index.actual_indices.items,
                @intCast(actual_index),
            )
        else
            skillMenuDisplayIndexForActual(self.items, filter, actual_index);
        self.menu.selected_index = display_index orelse return false;
        self.menu.clampCount(self.menuItemCount());
        return true;
    }

    pub fn closeMenu(self: *Runtime) void {
        self.menu.close();
    }

    pub fn moveMenuSelection(self: *Runtime, delta: i32) bool {
        return self.menu.moveVisibleRowsCount(
            self.menuItemCount(),
            delta,
            skill_menu_max_visible_rows,
        );
    }

    pub fn moveMenuSelectionVisibleRows(self: *Runtime, delta: i32, visible_rows: u16) bool {
        return self.menu.moveVisibleRowsCount(self.menuItemCount(), delta, visible_rows);
    }

    pub fn moveMenuSourceFilter(self: *Runtime, delta: i32) bool {
        if (!self.menu.advanceSourceFilter(delta)) return false;
        self.rebuildPreparedMenuIndex();
        self.menu.clampCount(self.menuItemCount());
        return true;
    }

    pub fn setMenuQuery(
        self: *Runtime,
        _: Allocator,
        query: []const u8,
    ) void {
        self.menu.setQuery(query);
        self.rebuildPreparedMenuIndex();
        const item_count = self.menuItemCount();
        if (item_count == 0) {
            self.menu.selected_index = 0;
            self.menu.window_start = 0;
            return;
        }
        if (self.menu.selected_index >= item_count) {
            self.menu.selected_index = item_count - 1;
        }
        self.menu.window_start = list_window.updateEdgeStart(
            self.menu.window_start,
            item_count,
            self.menu.selected_index,
            skill_menu_max_visible_rows,
        );
    }

    pub fn selectedMenuSkill(self: Runtime) ?Skill {
        if (!self.menu.active) return null;
        const item_count = self.menuItemCount();
        if (item_count == 0) return null;
        if (self.menu_index_ready) {
            const skill = self.menu_index.skillAt(
                self.items,
                self.menu.selected_index % item_count,
            ) orelse return null;
            return skill.*;
        }
        return skillMenuSkillAtQuery(self.items, self.menu.source_filter, self.menu.query(), self.menu.selected_index % item_count);
    }

    pub fn menuVisible(self: Runtime) bool {
        if (!self.menu.active) return false;
        if (!self.menu.origin.isMention()) return true;
        return skillMenuFilterQueryCount(self.items, .all, self.menu.query()) > 0;
    }
};

pub const Skill = skill_contract.Skill;

pub const SkillMenuSourceFilter = enum {
    all,
    tx,
    workspace,
    opencode,
    codex,
    claude,
    agents,
    claw,
};

pub const skill_menu_source_filters = [_]SkillMenuSourceFilter{
    .all,
    .tx,
    .workspace,
    .claude,
    .codex,
    .agents,
    .opencode,
    .claw,
};

const SkillMenuView = struct {
    skills: []const Skill,
    filter: SkillMenuSourceFilter,
    query: []const u8,
    match_rank: usize = 0,
    source_rank: usize = 0,
    next_actual_index: usize = 0,
    next_display_index: usize = 0,

    fn init(skills: []const Skill, filter: SkillMenuSourceFilter, query: []const u8) SkillMenuView {
        return .{
            .skills = skills,
            .filter = filter,
            .query = query,
        };
    }

    fn next(self: *SkillMenuView) ?SkillMenuViewEntry {
        while (self.match_rank < skill_match_rank_count) {
            while (self.next_actual_index < self.skills.len) {
                const actual_index = self.next_actual_index;
                self.next_actual_index += 1;

                const skill = self.skills[actual_index];
                if (skillMatchRank(skill, self.query) != self.match_rank) continue;
                if (skillGroupRank(skill.source) != self.source_rank) continue;
                if (!skillSourceMatchesFilter(skill.source, self.filter)) continue;

                const display_index = self.next_display_index;
                self.next_display_index += 1;
                return .{
                    .display_index = display_index,
                    .actual_index = actual_index,
                };
            }

            self.source_rank += 1;
            if (self.source_rank == skill_group_count) {
                self.source_rank = 0;
                self.match_rank += 1;
            }
            self.next_actual_index = 0;
        }

        return null;
    }
};

const SkillMenuViewEntry = struct {
    display_index: usize,
    actual_index: usize,
};

pub fn skillSourceShortLabel(source: SkillSource) []const u8 {
    return switch (source) {
        .workspace_fx => "workspace .tx",
        .workspace_shared => "workspace skills/",
        .workspace_opencode => "workspace .opencode",
        .workspace_codex => "workspace .codex",
        .workspace_claude => "workspace .claude",
        .workspace_agents => "workspace .agents",
        .workspace_claw => "workspace .claw",
        .global_fx => "global .tx",
        .global_opencode => "global opencode",
        .global_codex => "global .codex",
        .global_claude => "global .claude",
        .global_agents => "global .agents",
        .global_claw => "global .claw",
    };
}

pub fn skillMenuFilterLabel(filter: SkillMenuSourceFilter) []const u8 {
    return switch (filter) {
        .all => "All",
        .tx => "tx",
        .workspace => "Workspace",
        .opencode => "OpenCode",
        .codex => "Codex",
        .claude => "Claude",
        .agents => "Agents",
        .claw => "Claw",
    };
}

pub fn skillMenuFilterQueryCount(skills: []const Skill, filter: SkillMenuSourceFilter, query: []const u8) usize {
    var count: usize = 0;
    var it = SkillMenuView.init(skills, filter, query);
    while (it.next()) |_| {
        count += 1;
    }
    return count;
}

pub fn skillMenuActualIndexAtQuery(skills: []const Skill, filter: SkillMenuSourceFilter, query: []const u8, display_index: usize) ?usize {
    var it = SkillMenuView.init(skills, filter, query);
    while (it.next()) |entry| {
        if (entry.display_index == display_index) return entry.actual_index;
    }
    return null;
}

pub fn skillMenuSkillAtQuery(skills: []const Skill, filter: SkillMenuSourceFilter, query: []const u8, display_index: usize) ?Skill {
    const actual_index = skillMenuActualIndexAtQuery(skills, filter, query, display_index) orelse return null;
    return skills[actual_index];
}

pub fn fillSkillMenuRangeAtQuery(
    skills: []const Skill,
    filter: SkillMenuSourceFilter,
    query: []const u8,
    first_display_index: usize,
    out: []*const Skill,
) usize {
    var written: usize = 0;
    var it = SkillMenuView.init(skills, filter, query);
    while (it.next()) |entry| {
        if (entry.display_index < first_display_index) continue;
        if (written == out.len) break;
        out[written] = &skills[entry.actual_index];
        written += 1;
    }
    return written;
}

fn skillMatchRank(skill: Skill, query: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, query, " \t\r\n/");
    if (trimmed.len == 0) return 0;
    if (std.ascii.startsWithIgnoreCase(skill.name, trimmed)) return 0;
    if (asciiContainsIgnoreCase(skill.name, trimmed)) return 1;
    if (asciiContainsIgnoreCase(skill.description, trimmed) or
        asciiContainsIgnoreCase(skillSourceShortLabel(skill.source), trimmed) or
        asciiContainsIgnoreCase(skill.path, trimmed))
    {
        return 2;
    }
    return null;
}

const skill_match_rank_count: usize = 3;

pub fn skillSourceMatchesFilter(source: SkillSource, filter: SkillMenuSourceFilter) bool {
    return filter == .all or skillMenuFilterForSource(source) == filter;
}

pub fn skillMenuFilterForSource(source: SkillSource) SkillMenuSourceFilter {
    return switch (source) {
        .global_fx => .tx,
        .workspace_fx => .tx,
        .workspace_shared => .workspace,
        .workspace_opencode, .global_opencode => .opencode,
        .workspace_codex, .global_codex => .codex,
        .workspace_claude, .global_claude => .claude,
        .workspace_agents, .global_agents => .agents,
        .workspace_claw, .global_claw => .claw,
    };
}

pub fn skillGroupRank(source: SkillSource) usize {
    return switch (source) {
        .global_fx => 0,
        .workspace_fx => 1,
        .workspace_shared => 1,
        .workspace_opencode,
        .workspace_codex,
        .workspace_claude,
        .workspace_agents,
        .workspace_claw,
        .global_opencode,
        .global_codex,
        .global_claude,
        .global_agents,
        .global_claw,
        => 2,
    };
}

const skill_group_count: usize = 3;

fn skillMenuSourceFilterIndex(filter: SkillMenuSourceFilter) usize {
    for (skill_menu_source_filters, 0..) |candidate, index| {
        if (candidate == filter) return index;
    }
    return 0;
}

pub const skill_menu_max_visible_rows: u16 = 4;

fn asciiContainsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        var i: usize = 0;
        while (i < needle.len) : (i += 1) {
            if (std.ascii.toLower(haystack[start + i]) != std.ascii.toLower(needle[i])) break;
        }
        if (i == needle.len) return true;
    }
    return false;
}

pub const SkillMenu = struct {
    active: bool = false,
    source_filter: SkillMenuSourceFilter = .all,
    selected_index: usize = 0,
    window_start: usize = 0,
    origin: SkillMenuOrigin = .command,
    target: ?SkillMenuTarget = null,
    query_buf: [256]u8 = undefined,
    query_len: usize = 0,

    pub fn open(self: *SkillMenu, items: []const Skill) void {
        self.openWithQuery(items, .command, null, "");
    }

    pub fn openWithQuery(self: *SkillMenu, items: []const Skill, origin: SkillMenuOrigin, target: ?SkillMenuTarget, query_text: []const u8) void {
        self.beginOpen(origin, target, query_text);
        self.clamp(items);
    }

    fn beginOpen(self: *SkillMenu, origin: SkillMenuOrigin, target: ?SkillMenuTarget, query_text: []const u8) void {
        self.active = true;
        self.source_filter = .all;
        self.origin = origin;
        self.target = target;
        self.setQuery(query_text);
    }

    pub fn openFocused(self: *SkillMenu, items: []const Skill, filter: SkillMenuSourceFilter, index: usize) void {
        self.beginOpenFocused(filter, index);
        self.clamp(items);
    }

    fn beginOpenFocused(self: *SkillMenu, filter: SkillMenuSourceFilter, index: usize) void {
        self.active = true;
        self.source_filter = filter;
        self.origin = .command;
        self.target = null;
        self.setQuery("");
        self.selected_index = index;
        self.window_start = 0;
    }

    pub fn close(self: *SkillMenu) void {
        self.* = .{};
    }

    pub fn query(self: *const SkillMenu) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    pub fn setQuery(self: *SkillMenu, query_text: []const u8) void {
        const len = @min(query_text.len, self.query_buf.len);
        if (len > 0) @memmove(self.query_buf[0..len], query_text[0..len]);
        self.query_len = len;
    }

    pub fn move(self: *SkillMenu, items: []const Skill, delta: i32) bool {
        return self.moveVisibleRows(items, delta, skill_menu_max_visible_rows);
    }

    pub fn moveVisibleRows(self: *SkillMenu, items: []const Skill, delta: i32, visible_rows: u16) bool {
        return self.moveVisibleRowsCount(self.filteredItemCount(items), delta, visible_rows);
    }

    fn moveVisibleRowsCount(self: *SkillMenu, item_count: usize, delta: i32, visible_rows: u16) bool {
        if (!self.active or item_count == 0) return false;
        const max_rows: u16 = @max(visible_rows, 1);
        // Clamp at both ends instead of wrapping: at the top the selection
        // stays on the first skill, at the bottom on the last.
        const current: i32 = @intCast(self.selected_index % item_count);
        var next = current + delta;
        if (next < 0) next = 0;
        if (next >= @as(i32, @intCast(item_count))) next = @as(i32, @intCast(item_count)) - 1;
        self.selected_index = @intCast(next);
        self.window_start = list_window.updateEdgeStart(
            self.window_start,
            item_count,
            self.selected_index,
            max_rows,
        );
        return true;
    }

    pub fn moveSourceFilter(self: *SkillMenu, items: []const Skill, delta: i32) bool {
        if (!self.advanceSourceFilter(delta)) return false;
        self.clamp(items);
        return true;
    }

    fn advanceSourceFilter(self: *SkillMenu, delta: i32) bool {
        if (!self.active) return false;
        const count = skill_menu_source_filters.len;
        const current = skillMenuSourceFilterIndex(self.source_filter);
        var next = @as(i32, @intCast(current)) + delta;
        if (next < 0) next = @as(i32, @intCast(count)) - 1;
        if (next >= @as(i32, @intCast(count))) next = 0;
        self.source_filter = skill_menu_source_filters[@intCast(next)];
        self.selected_index = 0;
        self.window_start = 0;
        return true;
    }

    pub fn clamp(self: *SkillMenu, items: []const Skill) void {
        self.clampCount(self.filteredItemCount(items));
    }

    fn clampCount(self: *SkillMenu, item_count: usize) void {
        if (item_count == 0) {
            self.selected_index = 0;
            self.window_start = 0;
            return;
        }
        if (self.selected_index >= item_count) self.selected_index = item_count - 1;
        self.window_start = list_window.updateEdgeStart(
            self.window_start,
            item_count,
            self.selected_index,
            skill_menu_max_visible_rows,
        );
    }

    pub fn filteredItemCount(self: SkillMenu, items: []const Skill) usize {
        return skillMenuFilterQueryCount(items, self.source_filter, self.query());
    }
};

pub const SkillMenuOrigin = enum {
    command,
    dollar,
    slash,
    paste,

    pub fn isMention(self: SkillMenuOrigin) bool {
        return switch (self) {
            .dollar, .paste => true,
            .command, .slash => false,
        };
    }
};

test "skill menu origins classify mention surfaces exhaustively" {
    try std.testing.expect(SkillMenuOrigin.dollar.isMention());
    try std.testing.expect(SkillMenuOrigin.paste.isMention());
    try std.testing.expect(!SkillMenuOrigin.command.isMention());
    try std.testing.expect(!SkillMenuOrigin.slash.isMention());
}

pub const SkillMenuTarget = struct {
    start: usize = 0,
    end: usize = 0,
};

/// Owns one materialized menu query. Rebuilding mutates only this private
/// buffer; consumers borrow it until the next rebuild or deinit.
pub const SkillMenuIndex = struct {
    actual_indices: std.ArrayList(u32) = .empty,

    pub fn deinit(self: *SkillMenuIndex, alloc: Allocator) void {
        self.actual_indices.deinit(alloc);
        self.* = .{};
    }

    pub fn rebuild(
        self: *SkillMenuIndex,
        alloc: Allocator,
        skills: []const Skill,
        filter: SkillMenuSourceFilter,
        query: []const u8,
    ) Allocator.Error!void {
        try self.actual_indices.ensureTotalCapacity(alloc, skills.len);
        self.rebuildAssumeCapacity(skills, filter, query);
    }

    fn rebuildAssumeCapacity(
        self: *SkillMenuIndex,
        skills: []const Skill,
        filter: SkillMenuSourceFilter,
        query: []const u8,
    ) void {
        std.debug.assert(self.actual_indices.capacity >= skills.len);
        std.debug.assert(skills.len <= std.math.maxInt(u32));
        self.actual_indices.clearRetainingCapacity();

        var view = SkillMenuView.init(skills, filter, query);
        while (view.next()) |entry| {
            self.actual_indices.appendAssumeCapacity(@intCast(entry.actual_index));
        }
    }

    pub fn count(self: *const SkillMenuIndex) usize {
        return self.actual_indices.items.len;
    }

    pub fn skillAt(
        self: *const SkillMenuIndex,
        skills: []const Skill,
        display_index: usize,
    ) ?*const Skill {
        if (display_index >= self.actual_indices.items.len) return null;
        const actual_index: usize = self.actual_indices.items[display_index];
        if (actual_index >= skills.len) return null;
        return &skills[actual_index];
    }
};

const CatalogGeneration = struct {
    alloc: Allocator,
    references: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
    generation: u64,
    catalog: LoadedCatalog,

    fn create(
        alloc: Allocator,
        generation: u64,
        catalog: LoadedCatalog,
    ) Allocator.Error!*CatalogGeneration {
        const value = try alloc.create(CatalogGeneration);
        value.* = .{
            .alloc = alloc,
            .generation = generation,
            .catalog = catalog,
        };
        return value;
    }

    fn retain(self: *CatalogGeneration) void {
        _ = self.references.fetchAdd(1, .seq_cst);
    }

    fn release(self: *CatalogGeneration) void {
        if (self.references.fetchSub(1, .seq_cst) != 1) return;
        const alloc = self.alloc;
        self.catalog.deinit(alloc);
        alloc.destroy(self);
    }

    fn referenceCount(self: *const CatalogGeneration) usize {
        return self.references.load(.seq_cst);
    }
};

const PendingCatalog = struct {
    generation: u64,
    catalog: LoadedCatalog,

    fn deinit(self: *PendingCatalog, alloc: Allocator) void {
        self.catalog.deinit(alloc);
        self.* = undefined;
    }
};

const PendingRefreshAction = struct {
    generation: u64,
    action: RefreshAction,

    fn deinit(self: *PendingRefreshAction, alloc: Allocator) void {
        self.action.deinit(alloc);
        self.* = undefined;
    }
};

const CatalogRefreshTask = struct {
    generation: u64 = 0,
};

const PendingRefresh = struct {
    generation: u64 = 0,
};

pub fn skillMenuDisplayIndexForActual(skills: []const Skill, filter: SkillMenuSourceFilter, wanted_actual_index: usize) ?usize {
    return skillMenuDisplayIndexForActualQuery(skills, filter, "", wanted_actual_index);
}

const LoadedCatalog = struct {
    generation: u64 = 0,
};

pub const RefreshAction = union(enum) {
    list,
    show: []u8,
    notice: []u8,
    /// Reports discovery issues once the launch catalog lands.
    startup_notice,

    pub fn deinit(self: *RefreshAction, alloc: Allocator) void {
        switch (self.*) {
            .list, .startup_notice => {},
            .show => |value| alloc.free(value),
            .notice => |value| alloc.free(value),
        }
        self.* = undefined;
    }
};

const CatalogLease = struct {
    generation: u64 = 0,
};

pub fn freeSkills(alloc: Allocator, skills: []Skill) void {
    for (skills) |skill| freeSkill(alloc, skill);
    if (skills.len == 0) return;
    alloc.free(skills);
}

fn refreshKnownCatalog() void {}

pub fn skillMenuDisplayIndexForActualQuery(skills: []const Skill, filter: SkillMenuSourceFilter, query: []const u8, wanted_actual_index: usize) ?usize {
    var it = SkillMenuView.init(skills, filter, query);
    while (it.next()) |entry| {
        if (entry.actual_index == wanted_actual_index) return entry.display_index;
    }
    return null;
}

const RootFingerprint = struct {
    path: []u8,
    exists: bool,
    inode: std.Io.File.INode = 0,
    mtime: std.Io.Timestamp = .zero,
    candidate_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 =
        @splat(0),

    fn deinit(self: *RootFingerprint, alloc: Allocator) void {
        alloc.free(self.path);
        self.* = undefined;
    }
};

pub fn freeSkill(alloc: Allocator, skill: Skill) void {
    alloc.free(skill.name);
    alloc.free(skill.description);
    alloc.free(skill.path);
    if (skill.read_authority) |read_authority| alloc.free(read_authority);
}

fn freeRootFingerprints(alloc: Allocator, roots: []RootFingerprint) void {
    for (roots) |*root| root.deinit(alloc);
    if (roots.len > 0) alloc.free(roots);
}

const KnownCatalogRefresh = struct {
    generation: u64 = 0,
};

fn freeSkillDiagnostics() void {}

fn loadVisibleSkills() void {}
