//! Indexador de fondo de Grepy: el ÚNICO que escribe índices en una sesión
//! (PLAN_GREPY_INDEXACION fase 6b).
//!
//! Antes el índice se construía bloqueando la terminal (6 minutos en el
//! monorepo, con SIGKILL a los 900 s) y después nunca se refrescaba. Ahora:
//! - el arranque solo detecta (≤3 s) y la sesión arranca de inmediato;
//! - este hilo construye o refresca en serie (semble, cbm, codegraph), bajo
//!   `nice`, sin el timeout de 30 s de la TUI ni el de 60 s viejo;
//! - un `flock` por raíz impide que dos sesiones escriban a la vez;
//! - lo que la sesión escribe (o un `git pull`) marca sucio y despierta el
//!   refresco, coalescido; una huella git cada 30 s ve lo que hace el IDE.
//! - Al salir se aborta lo que corra (TERM, gracia, KILL); lo que quede a
//!   medias lo detecta la próxima sesión como `partial` y se repara.
const std = @import("std");
const grepy = @import("grepy.zig");
const grepy_state = @import("grepy_state.zig");
const grepy_runtime = @import("grepy_runtime.zig");
const grepy_setup = @import("grepy_setup.zig");
const grepy_semble_daemon = @import("grepy_semble_daemon.zig");
const procrun = @import("procrun.zig");
const io_mod = @import("tui/shared/io.zig");
const fsutil = @import("fsutil.zig");

const Allocator = std.mem.Allocator;

pub const Step = enum {
    semble_build,
    zg_index,
    cbm_index,
    codegraph_init,
    codegraph_sync,
    codegraph_rebuild,
    /// Muchos pendientes y memoria de sobra: init en `.codegraph-shadow` y
    /// rename (el grafo viejo sigue respondiendo mientras tanto).
    codegraph_shadow,
};

pub const EngineState = enum { unused, missing, stale, ready };

pub const PlanInput = struct {
    semble: EngineState = .unused,
    /// zg solo cuando semble no hace concept (sin `uv`, o modo classic).
    zg: EngineState = .unused,
    cbm: EngineState = .unused,
    codegraph: ?grepy_state.Health = null,
    /// Archivos pendientes de codegraph y memoria libre (rebuild en sombra).
    codegraph_pending: u64 = 0,
    free_mem: ?u64 = null,
    codegraph_daemon: bool = false,
};

pub const Plan = struct {
    steps: [6]Step = undefined,
    len: usize = 0,

    pub fn add(self: *Plan, s: Step) void {
        self.steps[self.len] = s;
        self.len += 1;
    }

    pub fn items(self: *const Plan) []const Step {
        return self.steps[0..self.len];
    }
};

/// Qué construir o refrescar, en orden: semble primero (concept listo en
/// menos de un minuto), luego cbm (segundos en Zig/Rust) y al final
/// codegraph (lee mientras sincroniza). Todo en serie: la MacBook Air no
/// tiene ventilador.
pub fn planSteps(in: PlanInput) Plan {
    var p: Plan = .{};
    switch (in.semble) {
        .missing, .stale => p.add(.semble_build),
        .unused, .ready => {},
    }
    switch (in.zg) {
        // `zg index` retoma lo que falte y no re-embebe lo que no cambió.
        .missing, .stale => p.add(.zg_index),
        .unused, .ready => {},
    }
    switch (in.cbm) {
        .missing, .stale => p.add(.cbm_index),
        .unused, .ready => {},
    }
    if (in.codegraph) |h| switch (h) {
        .missing => p.add(.codegraph_init),
        // Un sync repara un índice parcial (un init/sync matado) y pone al
        // día uno viejo; `init -y` no hace nada sobre uno parcial.
        .partial => p.add(.codegraph_sync),
        .stale => p.add(if (grepy_state.shadowRebuildWins(in.codegraph_pending, in.free_mem, in.codegraph_daemon)) .codegraph_shadow else .codegraph_sync),
        .corrupt => p.add(.codegraph_rebuild),
        .ready, .no_symbols, .unreadable, .busy => {},
    };
    return p;
}

/// El plan partido en lo que FALTA (motor sin índice: en un repo chico se
/// construye antes de abrir la TUI) y lo que está viejo (se refresca en
/// segundo plano). Antes el build bloqueante solo corría si faltaba todo o
/// faltaba codegraph: un repo Zig con índice de zg y sin cbm (el caso de
/// actualizar Thrifty) contestaba "still being built" a la primera pregunta.
pub const SplitPlan = struct { missing: Plan, rest: Plan };

pub fn splitPlan(in: PlanInput) SplitPlan {
    var out: SplitPlan = .{ .missing = .{}, .rest = .{} };
    const all = planSteps(in);
    for (all.items()) |step| {
        const missing = switch (step) {
            .semble_build => in.semble == .missing,
            .zg_index => in.zg == .missing,
            .cbm_index => in.cbm == .missing,
            .codegraph_init => true,
            .codegraph_sync, .codegraph_rebuild, .codegraph_shadow => false,
        };
        if (missing) out.missing.add(step) else out.rest.add(step);
    }
    return out;
}

/// Cómo correr los motores (lo arma grepy_setup).
pub const Setup = struct {
    root: []const u8,
    use_semble: bool = false,
    use_zg: bool = false,
    use_cbm: bool = false,
    use_codegraph: bool = false,
    semble: grepy.SembleSetup = .{},
    cbm: grepy.CbmSetup = .{},
    /// Archivo de lock por raíz (entre sesiones).
    lock_path: []const u8 = "",
    /// Estampa de cbm (huella del working tree que indexó).
    cbm_stamp_path: []const u8 = "",
    /// Estampa de zg (huella del último `zg index` completo).
    zg_stamp_path: []const u8 = "",
    /// Estampa de semble (huella del último precalentado).
    semble_stamp_path: []const u8 = "",
    /// Carpeta del índice de semble (lista cuando existe metadata.json).
    semble_index_dir: []const u8 = "",
    /// Puerto de UI propio de cbm (su daemon siempre abre uno).
    cbm_ui_port: u16 = 29751,
};

pub const Indexer = struct {
    alloc: Allocator,
    rt: *grepy_runtime.Runtime,
    setup: Setup,
    envp: []const ?[*:0]const u8,
    initial: Plan,
    thread: ?std.Thread = null,
    abort: std.atomic.Value(bool) = .init(false),
    kicks: std.atomic.Value(u32) = .init(0),
    /// Turnos del usuario: cada uno pide comparar la huella YA (sin el
    /// coalescido de las escrituras). Antes la huella era un poll de 30 s y
    /// un turno que empezaba tras un `git pull` en otra terminal no lo veía.
    turns: std.atomic.Value(u32) = .init(0),
    last_fp: u64 = 0,
    cbm_configured: bool = false,
    /// Pasos que no corrieron porque otra sesión tenía el lock: se
    /// reintentan (antes se perdían y esta sesión nunca tenía índice).
    retry: Plan = .{},
    /// El primer build falló: el primer refresco lo reintenta.
    retry_failed: bool = false,

    pub fn init(alloc: Allocator, rt: *grepy_runtime.Runtime, setup: Setup, initial: Plan, fp: u64) !*Indexer {
        const self = try alloc.create(Indexer);
        self.* = .{
            .alloc = alloc,
            .rt = rt,
            .setup = setup,
            .envp = try childEnv(alloc),
            .initial = initial,
            .last_fp = fp,
        };
        return self;
    }

    /// Corre el plan inicial en el hilo del llamador (repo chico: bloquea
    /// unos segundos antes de abrir la TUI, como el arranque de siempre).
    /// .ok = todo listo; .skipped = otra sesión tiene el lock; .failed = algo
    /// falló (se reintenta en segundo plano).
    pub fn runInitialNow(self: *Indexer) StepResult {
        const gen0 = self.rt.dirty_gen.load(.acquire);
        const r = self.runSteps(self.initial.items());
        self.retry = r.skipped;
        if (r.clean()) self.rt.clearDirtyUpTo(gen0);
        if (r.failed) self.retry_failed = true;
        return if (r.failed) .failed else if (r.skipped.len > 0) .skipped else .ok;
    }

    pub fn start(self: *Indexer) !void {
        // El índice de concept planeado cuenta como "construyéndose" desde ya:
        // una búsqueda que llega antes de que su paso arranque lo espera en
        // vez de quedarse con el respaldo de texto.
        for (self.initial.items()) |st| switch (st) {
            .semble_build => self.rt.setRefreshing(.semble, true),
            .zg_index => self.rt.setRefreshing(.zg, true),
            else => {},
        };
        errdefer self.clearPlannedRefreshing();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Lo que `start` marcó y el plan inicial no llegó a correr (lock ajeno,
    /// abort) deja de contar como en construcción.
    fn clearPlannedRefreshing(self: *Indexer) void {
        for (self.initial.items()) |st| switch (st) {
            .semble_build => self.rt.setRefreshing(.semble, false),
            .zg_index => self.rt.setRefreshing(.zg, false),
            else => {},
        };
    }

    /// "Algo cambió en el workspace": refresco coalescido.
    pub fn kick(self: *Indexer) void {
        _ = self.kicks.fetchAdd(1, .acq_rel);
    }

    pub fn kickOpaque(ctx: *anyopaque) void {
        const self: *Indexer = @ptrCast(@alignCast(ctx));
        self.kick();
    }

    /// "Empieza un turno del usuario": la huella se compara en el próximo
    /// ciclo (≤ 250 ms), antes de que el modelo pida nada.
    pub fn turn(self: *Indexer) void {
        _ = self.turns.fetchAdd(1, .acq_rel);
    }

    pub fn turnOpaque(ctx: *anyopaque) void {
        const self: *Indexer = @ptrCast(@alignCast(ctx));
        self.turn();
    }

    /// Una vuelta de la huella por turno: marca sucio y pide refresco si el
    /// árbol cambió desde el último índice. Devuelve si hay que refrescar.
    pub fn checkTurnFingerprint(self: *Indexer) bool {
        const fp = workingTreeFingerprint(self.alloc, self.setup.root, self.envp) catch return false;
        if (fp == 0 or fp == self.last_fp) return false;
        if (!self.rt.isDirty()) self.rt.markDirtyUnnamed(1);
        return true;
    }

    /// Aborta lo que corra y espera al hilo.
    pub fn stop(self: *Indexer) void {
        self.abort.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    fn aborted(self: *const Indexer) bool {
        return self.abort.load(.acquire);
    }

    fn sleepMs(self: *const Indexer, ms: u64) void {
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        var left = ms;
        while (left > 0 and !self.aborted()) {
            const chunk = @min(left, 200);
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@intCast(chunk)), .awake) catch {};
            left -= chunk;
        }
    }

    fn run(self: *Indexer) void {
        // Lo que la sesión escriba DURANTE el primer build dispara un
        // refresco al terminar (antes se perdía).
        var handled = self.kicks.load(.acquire);
        // Desde 0: el primer turno de la sesión puede llegar antes de que este
        // hilo arranque (o durante el primer build) y no debe perderse.
        var handled_turns: u32 = 0;
        if (self.initial.len > 0) {
            const gen0 = self.rt.dirty_gen.load(.acquire);
            const r = self.runSteps(self.initial.items());
            self.clearPlannedRefreshing();
            self.retry = r.skipped;
            if (r.failed) self.retry_failed = true;
            if (r.clean() and !self.aborted()) self.rt.clearDirtyUpTo(gen0);
        }
        var since_fp_ms: u64 = 0;
        var since_refresh_ms: u64 = 0;
        var since_retry_ms: u64 = 0;
        const poll_ms: u64 = 250;
        // Un primer build que falló se reintenta en el primer refresco.
        var force = self.retry_failed;
        self.retry_failed = false;
        while (!self.aborted()) {
            self.sleepMs(poll_ms);
            since_fp_ms += poll_ms;
            since_refresh_ms += poll_ms;
            since_retry_ms += poll_ms;
            // Otra sesión tenía el lock: reintentar lo pendiente cada 30 s.
            if (self.retry.len > 0 and since_retry_ms >= 30_000) {
                since_retry_ms = 0;
                const gen0 = self.rt.dirty_gen.load(.acquire);
                const pending = self.retry;
                const r = self.runSteps(pending.items());
                self.retry = r.skipped;
                if (r.clean() and !self.aborted()) self.rt.clearDirtyUpTo(gen0);
                continue;
            }
            const k = self.kicks.load(.acquire);
            const t = self.turns.load(.acquire);
            var want = false;
            if (force) {
                force = false;
                want = true;
            } else if (t != handled_turns and k == handled) {
                // Turno nuevo del usuario: la huella, sin esperar al poll.
                handled_turns = t;
                since_fp_ms = 0;
                want = self.checkTurnFingerprint();
            } else if (k != handled) {
                // Coalescer: esperar a que las escrituras se calmen.
                self.sleepMs(1500);
                if (self.kicks.load(.acquire) != k) continue;
                handled = k;
                // Un comando que no nombró archivos (npm test, git pull):
                // la huella dice si cambió algo de verdad.
                const fp = workingTreeFingerprint(self.alloc, self.setup.root, self.envp) catch 0;
                if (fp != 0 and fp == self.last_fp and !self.rt.isDirty()) continue;
                if (fp != 0 and fp != self.last_fp) self.rt.markDirtyUnnamed(1);
                want = true;
            } else if (since_fp_ms >= 30_000) {
                // Lo que la sesión no ve (el IDE, otro git): la huella.
                since_fp_ms = 0;
                const fp = workingTreeFingerprint(self.alloc, self.setup.root, self.envp) catch 0;
                if (fp != 0 and fp != self.last_fp) {
                    self.rt.markDirtyUnnamed(1);
                    if (since_refresh_ms >= 180_000) want = true;
                }
            }
            if (!want or self.aborted()) continue;
            since_refresh_ms = 0;
            const gen = self.rt.dirty_gen.load(.acquire);
            // Todo motor en uso, listo o no: lo que falló o se saltó al
            // arrancar se vuelve a intentar aquí.
            const fp_before = workingTreeFingerprint(self.alloc, self.setup.root, self.envp) catch self.last_fp;
            // #19: la huella no cambió y todos los motores están listos: no
            // hay nada que refrescar (antes corrían semble warm ~1 GB, cbm y
            // codegraph sync unas 50 veces de más por sesión de editar →
            // build → editar; el build solo toca carpetas ignoradas). Lo
            // marcado como sucio sin cambio real se limpia.
            if (fp_before != 0 and fp_before == self.last_fp and self.allEnginesReady()) {
                self.rt.clearDirtyUpTo(gen);
                continue;
            }
            var p: Plan = .{};
            if (self.setup.use_semble) p.add(.semble_build);
            if (self.setup.use_zg) p.add(.zg_index);
            if (self.setup.use_cbm) p.add(.cbm_index);
            if (self.setup.use_codegraph) {
                if (self.rt.isReady(.codegraph)) {
                    p.add(.codegraph_sync);
                } else if (self.codegraphStep()) |step| p.add(step);
            }
            const r = self.runSteps(p.items());
            if (r.skipped.len > 0) self.retry = r.skipped;
            if (r.clean() and !self.aborted()) {
                self.last_fp = fp_before;
                self.rt.clearDirtyUpTo(gen);
            }
        }
    }

    /// Todo motor en uso tiene índice listo: un refresco sin cambios en el
    /// árbol no tendría nada que hacer.
    pub fn allEnginesReady(self: *const Indexer) bool {
        if (self.setup.use_semble and !self.rt.isReady(.semble)) return false;
        if (self.setup.use_zg and !self.rt.isReady(.zg)) return false;
        if (self.setup.use_cbm and !self.rt.isReady(.cbm)) return false;
        if (self.setup.use_codegraph and !self.rt.isReady(.codegraph)) return false;
        return true;
    }

    pub const StepResult = enum { ok, failed, skipped };

    pub const RunOutcome = struct {
        skipped: Plan = .{},
        failed: bool = false,

        pub fn clean(self: RunOutcome) bool {
            return self.skipped.len == 0 and !self.failed;
        }
    };

    /// El paso de codegraph que toca según su status de AHORA (para un
    /// grafo que no quedó listo al arrancar).
    fn codegraphStep(self: *Indexer) ?Step {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const st = self.exec(a, "codegraph status --json") catch return null;
        const busy = codegraphLockAlive(a, self.setup.root);
        const plan = planSteps(.{ .codegraph = grepy_state.codegraphHealth(a, st.output, busy) });
        return if (plan.len > 0) plan.steps[0] else null;
    }

    /// Corre los pasos en orden: los que no pudieron correr porque otra
    /// sesión tenía el lock, y si alguno falló.
    fn runSteps(self: *Indexer, steps: []const Step) RunOutcome {
        var out: RunOutcome = .{};
        for (steps) |s| {
            if (self.aborted()) {
                out.failed = true;
                return out;
            }
            // No pisar el índice mientras corre un comando de la sesión (el
            // radio post-edición consulta el índice de antes).
            while (self.rt.foregroundBusy() and !self.aborted()) self.sleepMs(200);
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            switch (self.runStep(arena.allocator(), s) catch .failed) {
                .ok => {},
                .failed => out.failed = true,
                .skipped => out.skipped.add(s),
            }
        }
        return out;
    }

    fn engineOf(s: Step) grepy_runtime.Engine {
        return switch (s) {
            .semble_build => .semble,
            .zg_index => .zg,
            .cbm_index => .cbm,
            .codegraph_init, .codegraph_sync, .codegraph_rebuild, .codegraph_shadow => .codegraph,
        };
    }

    fn runStep(self: *Indexer, a: Allocator, s: Step) !StepResult {
        const eng = engineOf(s);
        // Un solo escritor por raíz entre sesiones.
        const lock_fd: c_int = switch (acquireLock(a, self.setup.lock_path)) {
            .acquired => |fd| fd,
            .none => -1,
            .contended => {
                self.rt.other_writer.store(true, .release);
                return .skipped;
            },
            .failed => return .failed,
        };
        defer releaseLock(lock_fd);
        self.rt.other_writer.store(false, .release);
        self.rt.setRefreshing(eng, true);
        defer self.rt.setRefreshing(eng, false);
        // La huella de ANTES del paso: lo que cambie mientras corre deja la
        // estampa vieja y el próximo arranque lo refresca.
        const fp_before = workingTreeFingerprint(a, self.setup.root, self.envp) catch 0;
        const result = try self.runStepBody(a, s, fp_before);
        // codegraph no suelta su lock si lo matan: uno con pid muerto se
        // borra para que el próximo arranque no lo tome por otro escritor.
        if (engineOf(s) == .codegraph) clearDeadCodegraphLock(a, self.setup.root);
        return result;
    }

    fn runStepBody(self: *Indexer, a: Allocator, s: Step, fp_before: u64) !StepResult {
        switch (s) {
            .semble_build => {
                const offline = self.rt.semble_offline.load(.acquire);
                var res = try self.exec(a, try sembleWarmCommand(a, self.setup, offline));
                const meta = try std.fmt.allocPrint(a, "{s}/metadata.json", .{self.setup.semble_index_dir});
                if (res.returncode != 0 and offline and !self.aborted()) {
                    // #44: un snapshot del modelo a medias con HF_HUB_OFFLINE=1
                    // falla para siempre; una vez con red lo completa.
                    self.rt.semble_offline.store(false, .release);
                    res = try self.exec(a, try sembleWarmCommand(a, self.setup, false));
                }
                if (res.returncode != 0 or !fsutil.fileExists(a, meta)) return .failed;
                // El modelo ya está completo en cache: sin red de aquí en
                // adelante, y el marcador lo recuerda para las próximas
                // sesiones (antes bastaba que existiera `hf/hub`).
                self.rt.semble_offline.store(true, .release);
                if (self.setup.semble.hf_home.len > 0) {
                    if (grepy_setup.sembleModelOkPath(a, self.setup.semble.hf_home)) |mark| {
                        const tag = if (self.setup.semble.model.len > 0)
                            try std.fmt.allocPrint(a, "{s}\n", .{self.setup.semble.model})
                        else
                            "ok\n";
                        fsutil.writeFile(a, mark, tag) catch {};
                    } else |_| {}
                }
                self.rt.setReady(.semble, true);
                writeStamp(a, self.setup.semble_stamp_path, fp_before);
                if (self.setup.semble.sock_path.len > 0) {
                    grepy_semble_daemon.notifyInvalidate(a, self.setup.semble.sock_path, self.setup.root);
                    var warm_s = self.setup.semble;
                    warm_s.offline = true;
                    grepy_semble_daemon.spawnBackground(a, self.envp, warm_s);
                }
                return .ok;
            },
            .zg_index => {
                // Mientras zg escribe, sus lectores fallan con LOCK.BUSY: el
                // post-proceso Grepy reintenta; el índice no queda a medias
                // porque `zg index` retoma lo que falte.
                const res = try self.exec(a, "nice -n 10 zg index");
                if (res.returncode != 0) return .failed;
                self.rt.setReady(.zg, true);
                const ignore = try std.fmt.allocPrint(a, "{s}/.zvec-grep/.gitignore", .{self.setup.root});
                if (!fsutil.fileExists(a, ignore)) fsutil.writeFile(a, ignore, "*\n") catch {};
                writeStamp(a, self.setup.zg_stamp_path, fp_before);
                return .ok;
            },
            .cbm_index => {
                if (!self.cbm_configured) {
                    _ = try self.exec(a, try cbmConfigCommand(a, self.setup));
                    self.cbm_configured = true;
                }
                const res = try self.exec(a, try cbmIndexCommand(a, self.setup));
                if (res.returncode != 0) return .failed;
                self.rt.setReady(.cbm, true);
                writeStamp(a, self.setup.cbm_stamp_path, fp_before);
                return .ok;
            },
            .codegraph_init, .codegraph_rebuild => {
                if (s == .codegraph_rebuild) try self.moveCorruptAside(a);
                var res = try self.exec(a, "nice -n 10 codegraph init -y");
                // Una base que el status no ve como corrupta ("not a SQLite
                // database" al inicializar): a un lado y de nuevo.
                if (res.returncode != 0 and grepy_state.corruptText(res.output) and s == .codegraph_init) {
                    try self.moveCorruptAside(a);
                    res = try self.exec(a, "nice -n 10 codegraph init -y");
                }
                if (res.returncode != 0) return .failed;
                const st = try self.exec(a, "codegraph status --json");
                switch (grepy_state.codegraphHealth(a, st.output, false)) {
                    .no_symbols => {
                        // Sin gramática (p. ej. solo YAML): se deshace y el
                        // grafo queda para cbm o para nadie. Desactivarlo en
                        // `setup` evita repetir init -> uninit en cada turno.
                        _ = try self.exec(a, "codegraph uninit -f");
                        self.rt.setReady(.codegraph, false);
                        self.setup.use_codegraph = false;
                        if (!self.setup.use_cbm) self.rt.setGraphPrimary(.none);
                    },
                    else => self.rt.setReady(.codegraph, true),
                }
                return .ok;
            },
            .codegraph_sync => return self.syncCodegraph(a),
            .codegraph_shadow => {
                // El índice nuevo se construye a un lado; el de siempre sigue
                // respondiendo (con su nota de frescura) hasta el rename.
                _ = try self.exec(a, "rm -rf .codegraph-shadow");
                const built = try self.exec(a, "nice -n 10 env CODEGRAPH_DIR=.codegraph-shadow codegraph init -y");
                const healthy = built.returncode == 0 and !self.aborted() and blk: {
                    const st = try self.exec(a, "env CODEGRAPH_DIR=.codegraph-shadow codegraph status --json");
                    break :blk grepy_state.codegraphHealth(a, st.output, false) == .ready;
                };
                if (!healthy) {
                    _ = try self.exec(a, "rm -rf .codegraph-shadow");
                    if (self.aborted()) return .failed;
                    return self.syncCodegraph(a);
                }
                const ts: i64 = @intFromFloat(fsutil.nowF64());
                const swap = try self.exec(a, try std.fmt.allocPrint(a, "mv .codegraph .codegraph.old-{d} && mv .codegraph-shadow .codegraph && rm -rf .codegraph.old-{d}", .{ ts, ts }));
                if (swap.returncode != 0) {
                    // Deshacer a medias: el índice viejo vuelve a su lugar.
                    _ = try self.exec(a, try std.fmt.allocPrint(a, "[ -d .codegraph ] || mv .codegraph.old-{d} .codegraph; rm -rf .codegraph-shadow", .{ts}));
                    return self.syncCodegraph(a);
                }
                self.rt.setReady(.codegraph, true);
                return .ok;
            },
        }
    }

    fn syncCodegraph(self: *Indexer, a: Allocator) !StepResult {
        const res = try self.exec(a, "nice -n 10 codegraph sync -q");
        if (res.returncode == 0) {
            self.rt.setReady(.codegraph, true);
            return .ok;
        }
        // rc 1 "locked by another process": el daemon de codegraph u otra
        // sesión sincroniza; se reintenta más tarde.
        if (std.mem.indexOf(u8, res.output, "locked by another process") != null) {
            self.rt.other_writer.store(true, .release);
            return .skipped;
        }
        // "database disk image is malformed": reconstruir.
        if (grepy_state.corruptText(res.output)) {
            try self.moveCorruptAside(a);
            const rebuilt = try self.exec(a, "nice -n 10 codegraph init -y");
            if (rebuilt.returncode == 0) {
                self.rt.setReady(.codegraph, true);
                return .ok;
            }
        }
        return .failed;
    }

    fn moveCorruptAside(self: *Indexer, a: Allocator) !void {
        const ts: i64 = @intFromFloat(fsutil.nowF64());
        _ = try self.exec(a, try std.fmt.allocPrint(a, "[ -e .codegraph ] && mv .codegraph .codegraph.corrupt-{d}; true", .{ts}));
        self.rt.setReady(.codegraph, false);
    }

    fn exec(self: *Indexer, a: Allocator, cmd: []const u8) !procrun.SessionResult {
        return procrun.runSessionAbortableOpts(a, &[_][]const u8{ "/bin/sh", "-c", cmd }, self.setup.root, self.envp, 3600, true, .{
            .abort = &self.abort,
            .role = .background,
        });
    }
};

fn shq(alloc: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(alloc, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, ch);
    }
    try out.append(alloc, '\'');
    return out.items;
}

/// Construye (o refresca) el índice de semble con una búsqueda mínima: el
/// CLI indexa antes de buscar y guarda al terminar.
pub fn sembleWarmCommand(alloc: Allocator, s: Setup, offline: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "nice -n 10 env");
    if (s.semble.cache_dir.len > 0) try out.print(alloc, " SEMBLE_CACHE_LOCATION={s}", .{try shq(alloc, s.semble.cache_dir)});
    if (s.semble.hf_home.len > 0) try out.print(alloc, " HF_HOME={s}", .{try shq(alloc, s.semble.hf_home)});
    if (s.semble.model.len > 0) try out.print(alloc, " SEMBLE_MODEL_NAME={s}", .{try shq(alloc, s.semble.model)});
    if (offline) try out.appendSlice(alloc, " HF_HUB_OFFLINE=1");
    try out.appendSlice(alloc, " HF_HUB_DISABLE_TELEMETRY=1 TOKENIZERS_PARALLELISM=false ");
    try out.appendSlice(alloc, try shq(alloc, s.semble.bin));
    try out.print(alloc, " search -k 1 --format json --max-snippet-lines 0 -- 'warm up' {s} >/dev/null", .{try shq(alloc, s.root)});
    return out.items;
}

pub fn cbmConfigCommand(alloc: Allocator, s: Setup) ![]const u8 {
    const env = try std.fmt.allocPrint(alloc, "CBM_CACHE_DIR={s} DO_NOT_TRACK=1 NO_COLOR=1 {s}", .{ try shq(alloc, s.cbm.cache_dir), try shq(alloc, s.cbm.bin) });
    return std.fmt.allocPrint(alloc, "{s} config set ui_port {d} >/dev/null 2>&1; {s} config set watcher_enabled false >/dev/null 2>&1; {s} config set auto_watch false >/dev/null 2>&1; true", .{ env, s.cbm_ui_port, env, env });
}

pub fn cbmIndexCommand(alloc: Allocator, s: Setup) ![]const u8 {
    return std.fmt.allocPrint(alloc, "nice -n 10 env CBM_CACHE_DIR={s} DO_NOT_TRACK=1 NO_COLOR=1 {s} cli --quiet index_repository --repo-path {s} --name {s}", .{
        try shq(alloc, s.cbm.cache_dir), try shq(alloc, s.cbm.bin), try shq(alloc, s.root), try shq(alloc, s.cbm.project),
    });
}

/// Entorno de los hijos del indexador: el del proceso + DO_NOT_TRACK=1.
pub fn childEnv(alloc: Allocator) ![]const ?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    var i: usize = 0;
    while (std.c.environ[i]) |e| : (i += 1) {
        const entry = std.mem.span(e);
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse entry.len;
        if (std.mem.eql(u8, entry[0..eq], "DO_NOT_TRACK")) continue;
        try list.append(alloc, e);
    }
    try list.append(alloc, "DO_NOT_TRACK=1");
    try list.append(alloc, null);
    return list.items;
}

const LockResult = union(enum) {
    acquired: c_int,
    contended,
    failed,
    none,
};

fn acquireLock(alloc: Allocator, path: []const u8) LockResult {
    if (path.len == 0) return .none;
    if (std.fs.path.dirname(path)) |dir| fsutil.makeDirPath(alloc, dir) catch {};
    const z = alloc.dupeSentinel(u8, path, 0) catch return .failed;
    // CLOEXEC: un hijo que escape del grupo no hereda el lock.
    const fd = std.c.open(z, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return .failed;
    const LOCK_EX: c_int = 2;
    const LOCK_NB: c_int = 4;
    if (std.c.flock(fd, LOCK_EX | LOCK_NB) != 0) {
        const err = std.c.errno(-1);
        _ = std.c.close(fd);
        if (err == .AGAIN) return .contended;
        return .failed;
    }
    return .{ .acquired = fd };
}

fn releaseLock(fd: c_int) void {
    if (fd < 0) return;
    const LOCK_UN: c_int = 8;
    _ = std.c.flock(fd, LOCK_UN);
    _ = std.c.close(fd);
}

pub fn writeStamp(alloc: Allocator, path: []const u8, fp: u64) void {
    if (path.len == 0 or fp == 0) return;
    if (std.fs.path.dirname(path)) |dir| fsutil.makeDirPath(alloc, dir) catch {};
    const text = grepy_state.formatStamp(alloc, .{ .fp = fp, .at = @intFromFloat(fsutil.nowF64()) }) catch return;
    fsutil.writeFile(alloc, path, text) catch {};
}

pub fn readStamp(alloc: Allocator, path: []const u8) ?grepy_state.Stamp {
    if (path.len == 0) return null;
    const text = fsutil.readFileAlloc(alloc, path) catch return null;
    return grepy_state.parseStamp(alloc, text);
}

/// ¿Vive el proceso que dejó `.codegraph/codegraph.lock`? (codegraph
/// escribe su pid en texto plano y no lo borra si lo matan.)
pub fn codegraphLockAlive(alloc: Allocator, root: []const u8) bool {
    const path = std.fmt.allocPrint(alloc, "{s}/.codegraph/codegraph.lock", .{root}) catch return false;
    const text = fsutil.readFileAlloc(alloc, path) catch return false;
    const pid = std.fmt.parseInt(std.c.pid_t, std.mem.trim(u8, text, " \r\n\t"), 10) catch return true;
    if (pid <= 0) return false;
    if (std.c.kill(pid, @fromBackingInt(@intCast(0))) == 0) return true;
    return std.c.errno(-1) == .PERM;
}

fn clearDeadCodegraphLock(alloc: Allocator, root: []const u8) void {
    const path = std.fmt.allocPrint(alloc, "{s}/.codegraph/codegraph.lock", .{root}) catch return;
    if (!fsutil.fileExists(alloc, path)) return;
    if (codegraphLockAlive(alloc, root)) return;
    fsutil.deleteFile(alloc, path) catch {};
}

/// Huella del working tree bajo `root`: HEAD + `git status -z` (rutas sin
/// comillas, relativas al toplevel) + tamaño y mtime de lo listado. Fuera de
/// git, la lista de `rg --files` con sus tamaños y mtimes.
pub fn workingTreeFingerprint(alloc: Allocator, root: []const u8, envp: []const ?[*:0]const u8) !u64 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const io = io_mod.getIo();
    const combined_cmd =
        "top=$(git rev-parse --show-toplevel 2>/dev/null) || exit 11; " ++
        "head=$(git rev-parse HEAD 2>/dev/null || printf 'no-head'); " ++
        "printf '%s\\0%s\\0' \"$top\" \"$head\"; " ++
        "exec git --no-optional-locks status --porcelain -z -uall -- . 2>/dev/null";
    const combined = try procrun.runSession(a, &[_][]const u8{ "/bin/sh", "-c", combined_cmd }, root, envp, 30, false);
    if (combined.returncode == 11) return nonGitFingerprint(a, io, root, envp);
    if (combined.returncode != 0 or combined.timed_out) return 0;
    const nul1 = std.mem.indexOfScalar(u8, combined.output, 0) orelse return 0;
    const toplevel = std.mem.trim(u8, combined.output[0..nul1], " \r\n");
    const rest1 = combined.output[nul1 + 1 ..];
    const nul2 = std.mem.indexOfScalar(u8, rest1, 0) orelse return 0;
    const head_str = std.mem.trim(u8, rest1[0..nul2], " \r\n");
    const st_output = rest1[nul2 + 1 ..];
    const paths = try grepy_state.porcelainPathsZ(a, st_output);
    var stats: std.ArrayList(grepy_state.FileStat) = .empty;
    for (paths[0..@min(paths.len, 4000)]) |p| {
        const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ toplevel, p });
        const s = std.Io.Dir.cwd().statFile(io, full, .{}) catch {
            try stats.append(a, .{});
            continue;
        };
        try stats.append(a, .{ .size = s.size, .mtime_ns = s.mtime.toNanoseconds() });
    }
    const fp = grepy_state.fingerprint(head_str, st_output, stats.items);
    return if (fp == 0) 1 else fp;
}

fn nonGitFingerprint(a: Allocator, io: std.Io, root: []const u8, envp: []const ?[*:0]const u8) !u64 {
    const ls = try procrun.runSession(a, &[_][]const u8{ "/bin/sh", "-c", "rg --files 2>/dev/null | head -n 20000" }, root, envp, 30, false);
    if (ls.timed_out) return 0;
    var stats: std.ArrayList(grepy_state.FileStat) = .empty;
    var it = std.mem.splitScalar(u8, ls.output, '\n');
    while (it.next()) |p| {
        if (p.len == 0) continue;
        const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, p });
        const s = std.Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        try stats.append(a, .{ .size = s.size, .mtime_ns = s.mtime.toNanoseconds() });
    }
    const fp = grepy_state.fingerprint("no-git", ls.output, stats.items);
    return if (fp == 0) 1 else fp;
}
