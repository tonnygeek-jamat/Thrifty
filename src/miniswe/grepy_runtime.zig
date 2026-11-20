//! Estado de Grepy en una sesión: qué motores están listos, qué archivos
//! cambiaron desde el último índice y qué refresca el indexador de fondo.
//!
//! Lo comparten tres hilos: el del query del modelo (el parser arma los
//! comandos con `buildOptions`), el de la TUI (marca lo sucio y anota las
//! observaciones) y el del indexador (cambia la disponibilidad). Por eso
//! todo es atómico o va bajo un spinlock de secciones mínimas.
//!
//! Sin runtime (`current == null`) Grepy construye los comandos históricos:
//! es el caso de los tests y del agente batch.
const std = @import("std");
const grepy = @import("grepy.zig");

const Allocator = std.mem.Allocator;

/// Runtime de la sesión en curso (lo fija `mini_tui` tras el gate de Grepy).
pub var current: ?*Runtime = null;

pub fn getCurrent() ?*Runtime {
    return @atomicLoad(?*Runtime, &current, .acquire);
}

pub fn setCurrent(rt: ?*Runtime) void {
    @atomicStore(?*Runtime, &current, rt, .release);
}

/// Archivos sucios que se recuerdan con nombre; el resto solo se cuenta.
pub const max_dirty_named: usize = 64;

pub const Engine = enum(u8) { semble = 1, codegraph = 2, cbm = 4, zg = 8 };

const SpinLock = struct {
    v: std.atomic.Value(bool) = .init(false),
    fn lock(s: *SpinLock) void {
        while (s.v.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    fn unlock(s: *SpinLock) void {
        s.v.store(false, .release);
    }
};

pub const Runtime = struct {
    /// Memoria propia (thread-safe): el runtime vive toda la sesión.
    alloc: Allocator,
    /// Raíz absoluta de los índices y el cwd relativo a ella.
    root: []const u8,
    cwd_rel: []const u8 = "",
    semble: grepy.SembleSetup = .{},
    cbm: grepy.CbmSetup = .{},
    /// concept quiere semble (instalado); si no, zg como siempre.
    concept_semble: bool = false,
    /// Hay un índice zg (respaldo mientras semble construye el suyo).
    zg_index: bool = false,
    graph_primary: grepy.GraphEngine = .codegraph,
    /// Extensión de código dominante del proyecto ("" si no hay): concept
    /// pone sus archivos primero (PLAN_CONCEPT 1.4).
    dominant_ext: []const u8 = "",

    /// Bits de `Engine` con índice usable.
    ready: std.atomic.Value(u8) = .init(0),
    /// Bits de `Engine` que el indexador está construyendo o refrescando.
    refreshing: std.atomic.Value(u8) = .init(0),
    /// Otra sesión (u otra herramienta) es la que escribe el índice.
    other_writer: std.atomic.Value(bool) = .init(false),
    /// Comandos de la sesión en curso: mientras haya uno, el indexador no
    /// arranca pasos nuevos (el radio post-edición necesita el índice de
    /// ANTES de la edición; un refresco en medio lo perdía).
    foreground: std.atomic.Value(u32) = .init(0),
    /// El modelo de semble ya está en cache (sin red: HF_HUB_OFFLINE=1).
    semble_offline: std.atomic.Value(bool) = .init(false),
    /// Generación de "sucio": cada marca la sube; el indexador recuerda la
    /// que refrescó.
    dirty_gen: std.atomic.Value(u32) = .init(0),

    lock: SpinLock = .{},
    dirty_named: std.ArrayList([]u8) = .empty,
    dirty_extra: usize = 0,

    pub fn init(alloc: Allocator, root: []const u8, cwd_rel: []const u8) !Runtime {
        return .{ .alloc = alloc, .root = try alloc.dupe(u8, root), .cwd_rel = try alloc.dupe(u8, cwd_rel) };
    }

    pub fn deinit(self: *Runtime) void {
        self.lock.lock();
        for (self.dirty_named.items) |p| self.alloc.free(p);
        self.dirty_named.deinit(self.alloc);
        self.lock.unlock();
        self.alloc.free(self.root);
        self.alloc.free(self.cwd_rel);
    }

    pub fn beginForeground(self: *Runtime) void {
        _ = self.foreground.fetchAdd(1, .acq_rel);
    }

    pub fn endForeground(self: *Runtime) void {
        _ = self.foreground.fetchSub(1, .acq_rel);
    }

    pub fn foregroundBusy(self: *const Runtime) bool {
        return self.foreground.load(.acquire) > 0;
    }

    pub fn graphPrimary(self: *const Runtime) grepy.GraphEngine {
        return @atomicLoad(grepy.GraphEngine, &self.graph_primary, .acquire);
    }

    pub fn setGraphPrimary(self: *Runtime, e: grepy.GraphEngine) void {
        @atomicStore(grepy.GraphEngine, &self.graph_primary, e, .release);
    }

    pub fn isReady(self: *const Runtime, e: Engine) bool {
        return self.ready.load(.acquire) & @backingInt(e) != 0;
    }

    pub fn setReady(self: *Runtime, e: Engine, on: bool) void {
        if (on) {
            _ = self.ready.fetchOr(@backingInt(e), .acq_rel);
        } else {
            _ = self.ready.fetchAnd(~@backingInt(e), .acq_rel);
        }
    }

    pub fn isRefreshing(self: *const Runtime, e: Engine) bool {
        return self.refreshing.load(.acquire) & @backingInt(e) != 0;
    }

    pub fn setRefreshing(self: *Runtime, e: Engine, on: bool) void {
        if (on) {
            _ = self.refreshing.fetchOr(@backingInt(e), .acq_rel);
        } else {
            _ = self.refreshing.fetchAnd(~@backingInt(e), .acq_rel);
        }
    }

    /// Opciones para construir el comando de una llamada, con lo que está
    /// listo AHORA.
    pub fn buildOptions(self: *const Runtime) grepy.BuildOptions {
        const semble_ok = self.concept_semble and self.isReady(.semble);
        var semble = self.semble;
        semble.offline = semble.offline or self.semble_offline.load(.acquire);
        const any_graph = self.isReady(.codegraph) or self.isReady(.cbm);
        // Construyendo aquí, o esperando a la sesión que tiene el lock.
        const building = (self.isRefreshing(.codegraph) and !self.isReady(.codegraph)) or
            (self.isRefreshing(.cbm) and !self.isReady(.cbm)) or
            (self.other_writer.load(.acquire) and !any_graph);
        return .{
            .root = self.root,
            .cwd_rel = self.cwd_rel,
            .shaped = true,
            .concept = if (semble_ok) .semble else .zg,
            .semble = semble,
            .graph_primary = self.graphPrimary(),
            .codegraph_ready = self.isReady(.codegraph),
            .cbm_ready = self.isReady(.cbm),
            .cbm = self.cbm,
            .concept_unavailable = self.conceptUnavailable(),
            .graph_building = building,
        };
    }

    /// El índice de concept se está construyendo en esta sesión (semble, o
    /// zg cuando zg hace concept): vale la pena esperarlo un poco.
    pub fn conceptBuilding(self: *const Runtime) bool {
        if (self.concept_semble and self.isRefreshing(.semble)) return true;
        return self.isRefreshing(.zg) and !self.isReady(.zg);
    }

    /// concept no tiene motor listo: ni semble (construyendo) ni un índice
    /// zg. La llamada va al respaldo de texto.
    pub fn conceptUnavailable(self: *const Runtime) bool {
        if (self.concept_semble and self.isReady(.semble)) return false;
        return !self.isReady(.zg);
    }

    /// Un comando cambió archivos (o el checkout): los índices quedan
    /// viejos para ellos hasta el próximo refresco.
    pub fn markDirty(self: *Runtime, paths: []const []const u8) void {
        self.lock.lock();
        defer self.lock.unlock();
        for (paths) |p| {
            const seen = for (self.dirty_named.items) |d| {
                if (std.mem.eql(u8, d, p)) break true;
            } else false;
            if (seen) continue;
            if (self.dirty_named.items.len < max_dirty_named) {
                const own = self.alloc.dupe(u8, p) catch {
                    self.dirty_extra += 1;
                    continue;
                };
                self.dirty_named.append(self.alloc, own) catch {
                    self.alloc.free(own);
                    self.dirty_extra += 1;
                };
            } else self.dirty_extra += 1;
        }
        _ = self.dirty_gen.fetchAdd(1, .acq_rel);
    }

    /// Cambios sin nombre (un `git pull`, un formatter sin rutas).
    pub fn markDirtyUnnamed(self: *Runtime, count: usize) void {
        self.lock.lock();
        // Al menos uno: "cambió algo, no sé cuánto" también es sucio.
        self.dirty_extra += @max(count, 1);
        _ = self.dirty_gen.fetchAdd(1, .acq_rel);
        self.lock.unlock();
    }

    /// El indexador terminó un refresco que empezó en la generación `gen`:
    /// lo marcado antes de esa generación ya está en el índice.
    pub fn clearDirtyUpTo(self: *Runtime, gen: u32) void {
        self.lock.lock();
        defer self.lock.unlock();
        // Bajo el lock: una marca que llega entre la comparación y el
        // borrado no se pierde.
        if (self.dirty_gen.load(.acquire) != gen) return;
        for (self.dirty_named.items) |p| self.alloc.free(p);
        self.dirty_named.clearRetainingCapacity();
        self.dirty_extra = 0;
    }

    pub const DirtyView = struct { named: []const []const u8, extra: usize };

    /// Copia de lo sucio (memoria de `alloc`).
    pub fn dirtySnapshot(self: *Runtime, alloc: Allocator, max: usize) !DirtyView {
        self.lock.lock();
        defer self.lock.unlock();
        const n = @min(max, self.dirty_named.items.len);
        const out = try alloc.alloc([]const u8, n);
        for (self.dirty_named.items[0..n], 0..) |p, i| out[i] = try alloc.dupe(u8, p);
        return .{ .named = out, .extra = self.dirty_extra + (self.dirty_named.items.len - n) };
    }

    pub fn isDirty(self: *Runtime) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return self.dirty_named.items.len > 0 or self.dirty_extra > 0;
    }
};
