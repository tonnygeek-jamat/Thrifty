//! ThriftyApp (PLAN_CARCASA §C6): el puente entre el arnés de Thrifty
//! (modelos/agentes del clon de mini-swe-agent) y la carcasa TUI REAL de fx.
//! Módulo NUEVO de Thrifty — no existe en fx; su cobertura es el contrato
//! unit:tui-app-bridge (más integration:tui-boot-v3 y e2e:tui-cli).
//!
//! Posee las piezas reales del cascarón:
//!   - composer.Runtime (core/input verbatim de fx, C2): la línea de entrada
//!     se edita con el motor completo (inserción/historial/kill ring/undo).
//!   - TranscriptRuntime (ui/transcript/runtime.zig verbatim, C5): los
//!     turnos se escriben con el pipeline real (writeUserPromptCard /
//!     writeTranscript); el texto queda en el transcript renderizado del
//!     runtime, no en un buffer improvisado.
//! La entrada sigue la semántica del Host v2 (decoder verbatim + paste
//! framing por byte + \r/\n submit + 0x03 exit + 0x7f codepoint) pero cada
//! byte aterriza en el composer real. El costo de cada turno alimenta la
//! vista de uso (decisión aprobada: msg.extra.cost).
//!
//! Hermético: cero env vars, cero config global. Ownership: TODAS las
//! asignaciones de init pertenecen al allocator recibido (callers usan
//! arena); deinit libera los buffers propios y el struct.

const std = @import("std");
const builtin = @import("builtin");

/// Sleep bloqueante (mismo patrón que litellm.realSleep: Io.Threaded por
/// llamada; Zig 0.17 no tiene std.Thread.sleep/std.time.sleep).
fn sleepMs(ms: u64) void {
    const alloc = std.heap.page_allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    std.Io.sleep(io, std.Io.Duration.fromNanoseconds(ms * std.time.ns_per_ms), .awake) catch {};
}
/// Tick de repintado mientras corre un grupo paralelo: la espera se corta
/// antes si termina algún comando.
const parallel_repaint_ms: u64 = 60;
/// Tick de repintado mientras corre un comando solo.
const command_repaint_ms: u64 = 90;
/// Tick de repintado mientras el modelo piensa (reloj, vista previa del
/// razonamiento, teclado). La espera se corta en cuanto llega la respuesta.
const query_repaint_ms: u64 = 120;
/// Lo que espera un ESC desnudo en reposo antes de leerse como Esc (fx
/// escape timeout): el commit del frame lo resuelve.
const idle_escape_timeout_ms: i64 = 25;
/// Tope de la espera de la sonda del resize aunque nadie haya leído la
/// entrada (ver ThriftyApp.input_checked_at_ms): el frame no se retiene más.
const resize_probe_cap_ms: i64 = 300;
/// Espera entre frames de un turno con la sonda del resize en vuelo.
const turn_probe_wait_ms: i64 = 10;
/// Hasta cuánto después de cambiar su grilla avisa tmux el tamaño (junta
/// los resizes de un panel): un frame escrito en ese hueco pudo caer sobre
/// la grilla nueva.
const resize_frame_race_ms: i64 = 300;
/// Refresco periódico de OSC 9;4 mientras el proceso sigue activo (Ghostty
/// borra la barra tras ~15 s sin keepalive).
const osc94_keepalive_ms: i64 = 4_000;
/// Lo más que la salida espera a que un resize pendiente se asiente y se
/// mida (ver ThriftyApp.settleResizeBeforeExit).
const exit_resize_wait_ms: i64 = 700;

/// Duerme hasta que `word` deje de valer `seen` o pasen `ms`: el hilo que
/// termina un comando incrementa la palabra y despierta a quien espera.
fn waitWord(word: *std.atomic.Value(u32), seen: u32, ms: u64) void {
    std.Io.futexWaitTimeout(io_mod.getIo(), u32, &word.raw, seen, .{ .duration = .{
        .raw = std.Io.Duration.fromMilliseconds(@intCast(ms)),
        .clock = .awake,
    } }) catch {};
}

/// Tope de los comandos del ARNÉS (seguimientos de Grepy, radio de edición,
/// sync del grafo) y de las llamadas a Grepy del modelo: el límite de 30 s
/// que antes tenía todo comando. El bash del modelo ya no tiene límite (lo
/// fija `environment.tui_timeout`, 0 por defecto): un `sleep 7200` o un
/// build largo terminan normal; un codegraph colgado no bloquea la noche.
pub const harness_command_timeout_s: u32 = 30;

/// Espera del reintento automático `attempt` (1, 2, …): base × 1, 2, 4, 8 y
/// luego × 20, recortada a lo que queda de ventana.
pub fn autoRetryDelayS(base_s: u32, attempt: u32, remaining_s: u64) u64 {
    const factors = [_]u64{ 1, 2, 4, 8, 20 };
    const idx: usize = if (attempt == 0) 0 else @min(attempt - 1, factors.len - 1);
    const want: u64 = @as(u64, base_s) * factors[idx];
    return @min(want, remaining_s);
}

/// Ventana del reintento automático por defecto en el binario (8 h).
pub const default_auto_retry_window_s: u32 = 8 * 60 * 60;
/// Espera base por defecto del reintento automático.
pub const default_auto_retry_base_delay_s: u32 = 15;

pub const AutoRetryOptions = struct {
    window_s: u32 = default_auto_retry_window_s,
    base_delay_s: u32 = default_auto_retry_base_delay_s,
};

/// THRIFTY_AUTO_RETRY_WINDOW (s; 0 apaga) y THRIFTY_AUTO_RETRY_BASE_DELAY
/// (s). Un valor inválido cae al default.
pub fn autoRetryOptionsFromEnv(env: anytype) AutoRetryOptions {
    var out: AutoRetryOptions = .{};
    if (env.get("THRIFTY_AUTO_RETRY_WINDOW")) |v| {
        if (std.fmt.parseInt(u32, std.mem.trim(u8, v, " \t"), 10)) |n| out.window_s = n else |_| {}
    }
    if (env.get("THRIFTY_AUTO_RETRY_BASE_DELAY")) |v| {
        if (std.fmt.parseInt(u32, std.mem.trim(u8, v, " \t"), 10)) |n| out.base_delay_s = n else |_| {}
    }
    return out;
}

/// «8 h», «20 min», «45 s»: duración corta para los avisos del reintento.
fn fmtShortDuration(buf: []u8, seconds: u64) []const u8 {
    if (seconds >= 3600 and seconds % 3600 == 0) return std.fmt.bufPrint(buf, "{d} h", .{seconds / 3600}) catch "";
    if (seconds >= 3600) return std.fmt.bufPrint(buf, "{d} h {d} min", .{ seconds / 3600, (seconds % 3600) / 60 }) catch "";
    if (seconds >= 60) return std.fmt.bufPrint(buf, "{d} min", .{seconds / 60}) catch "";
    return std.fmt.bufPrint(buf, "{d} s", .{seconds}) catch "";
}
const event_loop = @import("event_loop.zig");
const terminal_mod = @import("terminal/terminal.zig");
const types = @import("shared/types.zig");
const io_mod = @import("shared/io.zig");
const local_time = @import("shared/local_time.zig");
const decoder_mod = @import("input/terminal_action_decoder.zig");
const input_action = @import("input/input_action.zig");
const paste_framing = @import("input/paste_framing.zig");
const text_scalar = @import("input/text_scalar.zig");
const text_boundaries = @import("input/text_boundaries.zig");
const shortcuts = @import("input/shortcuts.zig");
const escape_parser = @import("input/escape_parser.zig");
const composer_runtime = @import("input/runtime.zig");
const transcript_runtime = @import("transcript/runtime.zig");
const transcript_store = @import("transcript/store.zig");
const visual_layout = @import("input/visual_layout.zig");
const render_input = @import("footer/render_input.zig");
const footer_paint_plan = @import("footer/paint_plan.zig");
const footer_surface_frame = @import("footer/surface_frame.zig");
const footer_layout = @import("render_engine/footer_layout.zig");
const footer_viewport = @import("footer/viewport.zig");
const assistant_presentation = @import("agent/assistant_presentation.zig");
const block_spacing = @import("assistant/block_spacing.zig");
const answer_reflow = @import("assistant/answer_reflow.zig");
const compaction_activity = @import("output/compaction_activity.zig");
const transcript_blocks = @import("render_engine/transcript_blocks.zig");
const assistant_wrap = @import("render_engine/assistant_wrap.zig");
const command_output_runtime = @import("transcript/command_output_runtime.zig");
const display_width = @import("shared/display_width.zig");
const tool_group_projection = @import("transcript/tool_group_projection.zig");
const tool_rows = @import("output/tool_rows.zig");
const approval_card = @import("output/approval_card.zig");
const edit_watch = @import("execution/edit_watch.zig");
const edit_radius = @import("execution/edit_radius.zig");
const undo_journal = @import("execution/undo_journal.zig");
const parallel_execution = @import("execution/parallel_execution.zig");
const command_guard = @import("execution/command_guard.zig");
const isDestructiveCommand = command_guard.isDestructiveCommand;
const user_message_card = @import("assistant/user_message_card.zig");
const thrifty_commands = @import("slash_commands/thrifty_commands.zig");
const command_specs = @import("slash_commands/command_specs.zig");
const usage_series = @import("usage_series.zig");
const cache_meter = @import("cache_meter.zig");
const picker_presentation = @import("footer/picker_presentation.zig");
const model_menu_presentation = @import("footer/model_menu_presentation.zig");
const model_cache_runtime = @import("app/model_cache_runtime.zig");
const ui_messages = @import("app/ui_messages.zig");
const file_picker_path = @import("input/file_picker_path.zig");
const file_index = @import("workspace/file_index.zig");
const file_search = @import("workspace/file_search.zig");
const workspace_walk = @import("workspace/workspace_walk.zig");
const session_store = @import("session/session_store.zig");
const session_catalog = @import("session/session_catalog.zig");
const session_history = @import("session/session_history.zig");
const session_list = @import("session/session_list.zig");
const session_display_metadata = @import("session/session_display_metadata.zig");
const list_window = @import("shared/list_window.zig");
const compaction = @import("compaction/root.zig");
const resume_menu_presentation = @import("footer/resume_menu_presentation.zig");
const activity_status = @import("output/activity_status.zig");
const thinking_preview = @import("output/thinking_preview.zig");
/// "  │ " delante de cada fila de vista previa del razonamiento.
const thinking_preview_gutter_cols: usize = 4;
const input_presentation = @import("footer/input_presentation.zig");
const fsutil = @import("../fsutil.zig");
const grepy_mod = @import("../grepy.zig");
const grepy_shape = @import("../grepy_shape.zig");
const grepy_runtime = @import("../grepy_runtime.zig");
const grepy_cbm = @import("../grepy_cbm.zig");
const grepy_cbm_sql = @import("../grepy_cbm_sql.zig");
const grepy_semble_daemon = @import("../grepy_semble_daemon.zig");
const grepy_read = @import("../grepy_read.zig");
const grepy_query = @import("../grepy_query.zig");
const aider = @import("../aider.zig");
const utf8safe = @import("../utf8safe.zig");
const serialize_mod = @import("../serialize.zig");
const ui_render = @import("render.zig");
const shared_theme = @import("shared/theme.zig");
const thrifty_theme = @import("shared/thrifty_theme.zig");

/// El tema de la TUI: el de fx con color en la respuesta (código en línea,
/// tareas, sintaxis). Lo usan el arranque, /theme y la preferencia guardada.
fn applyThriftyTheme(light: bool) void {
    ui_render.applyTheme(thrifty_theme.builtin(light), null);
}

fn appendWrappedHelpEntry(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    label: []const u8,
    sep: []const u8,
    desc: []const u8,
    max_cols: usize,
) !void {
    const label_w = display_width.visibleWidth(label);
    const sep_w = display_width.visibleWidth(sep);
    const indent_w = 2 + label_w + sep_w;
    if (desc.len == 0 or max_cols < 24 or indent_w + 10 >= max_cols or
        indent_w + display_width.visibleWidth(desc) <= max_cols)
    {
        try out.print(alloc, "  {s}{s}{s}{s}{s}{s}{s}\n", .{
            ui_render.tag_style,
            label,
            ui_render.reset_style,
            sep,
            ui_render.system_notice_text_style,
            desc,
            ui_render.reset_style,
        });
        return;
    }
    const avail = max_cols - indent_w;
    var rest = std.mem.trim(u8, desc, " \t");
    var first = true;
    while (rest.len > 0 or first) {
        var cut = display_width.wrapCutIgnoringAnsi(rest, avail);
        if (cut.len == 0) {
            const unit = display_width.displayUnitAt(rest, 0);
            cut = rest[0..@max(unit.byte_len, 1)];
        }
        if (first) {
            try out.print(alloc, "  {s}{s}{s}{s}{s}{s}{s}\n", .{
                ui_render.tag_style,
                label,
                ui_render.reset_style,
                sep,
                ui_render.system_notice_text_style,
                std.mem.trimEnd(u8, cut, " \t"),
                ui_render.reset_style,
            });
            first = false;
        } else {
            var k: usize = 0;
            while (k < indent_w) : (k += 1) try out.append(alloc, ' ');
            try out.print(alloc, "{s}{s}{s}\n", .{
                ui_render.system_notice_text_style,
                std.mem.trimEnd(u8, cut, " \t"),
                ui_render.reset_style,
            });
        }
        rest = std.mem.trimStart(u8, rest[cut.len..], " \t");
    }
}
const image_attachments = @import("images/image_attachments.zig");
const clipboard_image = @import("images/clipboard_image.zig");
const model_capabilities = @import("config/model_capabilities.zig");
const build_options = @import("build_options.zig");
const exit_guard = @import("terminal/exit_guard.zig");
const resize_model = @import("terminal/resize_model.zig");
const cursor_probe = @import("terminal/cursor_probe.zig");
const resize_signal = @import("terminal/resize_signal.zig");
const root = @import("../../miniswe.zig");

/// Señal al indexador de Grepy ("algo cambió en el workspace").
/// Tope del registro local de uso de Grepy: al pasarlo se rota a `.1`.
pub const grepy_usage_max_bytes: u64 = 8 * 1024 * 1024;
/// PLAN_CONCEPT 2.5: respaldos de concept por cadena de adivinanzas, por
/// sesión (como el tope de la pista 2.2).
pub const concept_chain_max: u8 = 3;

pub const GrepyKick = struct {
    ctx: *anyopaque,
    call: *const fn (*anyopaque) void,
};

pub const Options = struct {
    replies: []const []const u8 = &.{},
    /// Respuestas ya parseadas (Value assistant) para contratos UX con
    /// tool calls; si está presente sustituye a replies.
    reply_values: []const std.json.Value = &.{},
    /// Entorno de ejecución del arnés (bash). Sin entorno no hay loop de
    /// herramientas: cada turno es un solo query.
    env: ?root.environments.Environment = null,
    /// System prompt del arnés (mini.yaml) para que el modelo use bash.
    system_prompt: []const u8 = "",
    /// Nota de entorno del PRIMER turno (`<harness_note>`): cwd/sistema/
    /// locale/timeout viven FUERA del system prompt para que el prefijo del
    /// cache no dependa del proyecto. El binario la construye con
    /// `system_prompt.environmentNote`; los contratos la omiten.
    initial_harness_note: []const u8 = "",
    ui_locale: []const u8 = "",
    /// Límite de FormatError consecutivos por turno (mini-swe-agent).
    format_error_limit: usize = 3,
    /// Reintento automático del paso tras un fallo transitorio de la API
    /// (timeout, conexión, 5xx, 429 sin cuota agotada): segundos que la TUI
    /// sigue reintentando desde el primer fallo. 0 = apagado (el turno se
    /// cierra con el aviso, como antes). El binario lo enciende con 8 h
    /// (THRIFTY_AUTO_RETRY_WINDOW); los contratos que arman la app lo dejan
    /// apagado salvo que lo pidan.
    auto_retry_window_s: u32 = 0,
    /// Espera base del reintento automático: base × 1, 2, 4, 8 y luego × 20
    /// (15 s → 30 s → 1 min → 2 min → 5 min…). 0 = sin espera (contratos).
    auto_retry_base_delay_s: u32 = 15,
    /// Límite de costo del turno (default.py cost_limit; 0 = sin límite).
    /// El original corta cuando cost >= limit, con exit LimitsExceeded.
    cost_limit: f64 = 0,
    /// Sondeo de cancelación (Ctrl+C) durante el turno. En el binario real
    /// se inyecta un hook que lee fd 0; los contratos inyectan el suyo.
    cancel_hook: ?*const fn (ctx: *anyopaque) bool = null,
    cancel_ctx: ?*anyopaque = null,
    clipboard_capture: ?*const fn (ctx: *anyopaque, alloc: std.mem.Allocator) clipboard_image.CaptureError!clipboard_image.Captured = null,
    clipboard_ctx: ?*anyopaque = null,
    cwd: []const u8 = "",
    task: []const u8 = "",
    step_limit: usize = 10,
    rows: u16 = 24,
    cols: u16 = 80,
    model: ?root.Model = null,
    frame_sink: ?FrameSink = null,
    /// Ctrl-Z en reposo: el binario real inyecta el ciclo TSTP/CONT. Los
    /// contratos lo dejan en null y el byte 0x1a conserva el comportamiento
    /// de hoy (no hace nada).
    job_control: ?JobControl = null,
    /// Etiqueta del modelo para la fila de estado del footer fx.
    model_label: []const u8 = "thrifty",
    /// Fábrica de modelos para el cambio en caliente (/model, /effort): el
    /// binario la inyecta con su config/env reales; los contratos, con una
    /// determinista.
    model_factory: ?ModelFactory = null,
    /// Nombre canónico del modelo inicial (para reconstruirlo al cambiar effort).
    model_name: []const u8 = "",
    /// Directorio del historial de sesiones (`sessions.db`, /resume). Vacío =
    /// sin historial: los contratos no escriben en el $HOME del usuario; el
    /// binario pasa `~/.thrifty/sessions` (o THRIFTY_SESSIONS_DIR).
    sessions_dir: []const u8 = "",
    /// Candado por sesión entre terminales (flock): una sesión abierta en
    /// otra terminal se restaura como copia nueva en vez de escribirse a dos
    /// manos. El binario lo enciende.
    lock_sessions: bool = false,
    /// La clave de prompt cache sigue al id de la sesión (`thrifty-<id>`):
    /// `thrifty -c` tras cerrar la terminal vuelve a la misma credencial del
    /// gateway, donde el prefijo de la sesión puede seguir cacheado. El
    /// binario lo enciende salvo que el usuario fije THRIFTY_CACHE_SESSION.
    session_cache_key: bool = false,
    /// Sondeo del tamaño real del terminal en cada commit de frame: si
    /// cambió (SIGWINCH/TIOCGWINSZ), la geometría se re-resuelve (fx:
    /// resize_runtime). El binario real inyecta el probe; los contratos
    /// corren con layout fijo.
    size_probe: ?SizeProbe = null,
    /// Fila viva donde arranca la sesión inline: el binario la siembra con
    /// el probe CPR (dónde está el prompt del shell, como fx main.zig); 0 =
    /// sembrar al fondo. Los contratos la fijan explícita.
    start_row: u16 = 0,
    /// La sesión corre dentro de tmux (el binario lo sabe por $TMUX). Al
    /// encoger la ventana tmux borra primero las filas BAJO el cursor
    /// (barra de estado incluida) y recién después sube filas al historial;
    /// el reconcile lo tiene en cuenta para no borrar filas del documento
    /// que quedaron en pantalla.
    tmux: bool = false,
    /// Terminal que hospeda la sesión fuera de tmux (el binario lo deduce de
    /// TERM_PROGRAM): cada uno cambia la pantalla a su manera en un resize.
    /// `.unknown` usa el modelo más conservador.
    terminal: resize_model.Kind = .unknown,
    /// Ronda 4: tras un resize, preguntar al terminal dónde quedó el cursor
    /// (la sonda CPR etiquetada del arranque, como fx) y repintar con eso:
    /// el terminal lleva el cursor con su línea, así que las filas del
    /// documento que siguen a la vista se cuentan en vez de suponerse. El
    /// binario la enciende; sin ella (los contratos de antes) el reconcile
    /// usa el modelo del terminal al instante.
    resize_measure: bool = false,
    /// Ronda 4: ms sin cambios de tamaño antes de repintar (fx espera 100).
    /// Mientras se arrastra la ventana no se pinta nada: cada frame supone
    /// una geometría y tmux lo aplicaba sobre la del resize siguiente.
    /// 0 = al instante.
    resize_settle_ms: u16 = 0,
    /// Filas que el arranque subió al historial (launchPushCount). Sin la
    /// medida, el empuje del reconcile nunca sube al historial más filas
    /// del shell que esas: en una pestaña nueva el historial está casi
    /// vacío y el terminal baja menos de lo que el modelo supone. null = sin
    /// tope.
    launch_history_rows: ?u32 = null,
    /// Ventana de contexto REAL del modelo (tokens de entrada). `null` cuando
    /// no se conoce: el statusline y el badge publican sólo lo usado, sin un
    /// denominador inventado (CONTRATO_CACHE_TOKENS §ventana).
    context_window: ?u32 = null,
    /// Override explícito fijado por configuración o variable de entorno
    /// (MSWEA_CONTEXT_WINDOW o model.context_window).
    explicit_context_window: ?u32 = null,
    /// Cómo se pintan los pasos de herramientas. `fx_compact` es la fila
    /// "● Ran <cmd>" de fx (la que fijan los contratos de paridad);
    /// `detailed`, la de Thrifty: "⏺ <qué hace>" + "⎿ $ <cmd>" + vista previa
    /// del resultado + el diff de cada archivo que el comando cambió.
    tool_rows: ToolRowsMode = .fx_compact,
    /// Radio obligatorio tras editar una definición (execution/edit_radius):
    /// el arnés corre `codegraph impact` sobre la firma vieja y anexa los
    /// dependientes a la observación. Requiere codegraph listo (Grepy).
    edit_radius: bool = false,
    /// Grepy en la lectura (grepy_read): las lecturas con bash no repiten lo
    /// que ya está en el contexto, se cortan en líneas enteras con el mapa
    /// de lo omitido y adjuntan una vez el mapa de un archivo largo; exact
    /// lleva sus pistas. `MSWEA_GREPY_READS=0` lo apaga.
    grepy_reads: bool = false,
    /// Despierta al indexador de fondo de Grepy cuando un comando escribió
    /// (lo arma mini_tui con su runtime; null = sin indexador).
    grepy_kick: ?GrepyKick = null,
    /// Avisa al indexador que empieza un turno del usuario (compara la
    /// huella git antes de la primera consulta; null = sin indexador).
    grepy_turn: ?GrepyKick = null,
    /// Registro local de uso de Grepy (una línea JSON por llamada); "" = no
    /// se registra (pendiente #1 de Grepy.md).
    grepy_usage_path: []const u8 = "",
    /// PLAN_CONCEPT 2.4: la orientación del turno (concept antes del primer
    /// paso del modelo). `MSWEA_GREPY_ORIENTATION=0` la apaga.
    grepy_orientation: bool = true,
    /// AIDER (src/miniswe/aider.zig): revisión de sintaxis tras editar
    /// (edit_check, a lo más 3 notas por turno), mapa de Grepy de los
    /// archivos largos que nombra el usuario, turnos de "solo análisis" sin
    /// escrituras y las convenciones del proyecto en la nota del primer
    /// turno. El binario la enciende (`MSWEA_AIDER=0` la apaga); los
    /// contratos la dejan apagada y nada cambia. Los mapas requieren
    /// además `grepy_reads`.
    aider: bool = false,
    /// Registro local de uso de AIDER (una línea JSON por evento); "" = no
    /// se registra (`MSWEA_AIDER_USAGE_LOG=0` lo apaga en el binario).
    aider_usage_path: []const u8 = "",
    /// Convenciones del proyecto (para el registro de uso): archivo
    /// relativo, bytes del bloque y si se recortó. "" = no hubo.
    aider_conventions_file: []const u8 = "",
    aider_conventions_bytes: usize = 0,
    aider_conventions_truncated: bool = false,
    /// AIDER F4: el bloque de convenciones (aider.conventions.render). Viaja
    /// en la nota del turno cuando NO está ya en lo que se manda: el primer
    /// turno, y otra vez si una compactación lo sacó; /resume no lo duplica
    /// (revisión 2026-11-01). "" = sin convenciones.
    aider_conventions_note: []const u8 = "",
    /// AIDER F1, para contratos: entorno de los revisores de edit_check
    /// (terminado en null). null = el del proceso sin NODE_OPTIONS.
    aider_checker_env: ?[]const ?[*:0]const u8 = null,
    /// AIDER F3: veto de los comandos que escriben en un turno de "solo
    /// análisis". false (el default) = solo el aviso en la nota del turno
    /// (`advisory_note`), sin veto: todo corre y una escritura queda en el
    /// registro de uso (`analysis_only_write`). true = la nota del veto
    /// (`turn_note`) y el veto (`veto_output`). Decisión del usuario
    /// 2026-11-01: el veto frenaba scripts de Python que solo inspeccionaban
    /// y, sin él, ningún modelo escribió. El binario lo enciende con
    /// `MSWEA_AIDER_ANALYSIS_VETO=1`.
    aider_analysis_veto: bool = false,
    /// Header de bienvenida con el robot de Thrifty (welcomeArtHeader). Lo
    /// enciende el binario; apagado, el header es la línea de fx que fijan
    /// los contratos de geometría (2 filas con la de aire).
    welcome_art: bool = false,
    /// $HOME, solo para mostrar el cwd del header con `~` (init no lee env).
    home: []const u8 = "",
    /// Modo de confirmación para ejecución de comandos bash (finding #18).
    /// `true` = pide confirmación interactiva al usuario antes de ejecutar cada comando.
    /// `false` = ejecuta directamente (modo YOLO). Por defecto false para tests.
    confirm_mode: bool = false,
    /// Full access (`thrifty --yolo`): ningún comando pide confirmación,
    /// tampoco los destructivos, y el footer lo anuncia ("full access").
    full_access: bool = false,
    /// Vista previa del razonamiento bajo «• Thinking» (pide el request en
    /// streaming). El binario la enciende según `agent.show_thinking`; los
    /// contratos la piden explícita para no cambiar sus requests.
    show_thinking: bool = false,
    /// Ejecución multitask de herramientas en paralelo (MULTITASK).
    multitask: bool = true,
    /// Tema detectado del terminal en el arranque (`null` usa el default).
    initial_theme_light: ?bool = null,
    /// Hook de confirmación para pruebas automatizadas (finding #18).
    confirm_hook: ?*const fn (ctx: *anyopaque, cmd: []const u8) bool = null,
    confirm_ctx: ?*anyopaque = null,
    /// Registra cada frame pintado en `self.frame` para `frameBytes()` en tests.
    /// El binario en vivo puede apagarlo para ahorrar memoria y copias.
    record_frame_log: bool = true,
};

pub const ToolRowsMode = enum { fx_compact, detailed };

pub const JobControl = struct {
    ctx: *anyopaque,
    suspend_now: *const fn (ctx: *anyopaque) void,
};

pub const FrameSink = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, bytes: []const u8) void,
};

/// Fábrica de modelos del arnés: recibe el nombre y el effort ("auto"/"low"/
/// "medium"/"high") y devuelve el Model listo para consultar.
pub const ModelFactory = struct {
    ctx: *anyopaque,
    make: *const fn (
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        model_name: []const u8,
        effort: []const u8,
    ) anyerror!root.Model,
};

/// Probe de TIOCGWINSZ para re-solver la geometría en cada frame (fx: resize).
pub const SizeProbe = struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque) ?types.Layout,
    /// Llegó un SIGWINCH desde la última vez (y se consume). Una ráfaga que
    /// vuelve al tamaño de antes entre dos lecturas de TIOCGWINSZ no se ve
    /// de otro modo, y el terminal igual movió la pantalla (ronda 4).
    signaled: ?*const fn (ctx: *anyopaque) bool = null,
};

/// Re-export para que el binario pueda tipar el probe sin reachear shared/.
pub const Layout = types.Layout;

/// Cache de una fila del frame previo (emisión por filas cambiadas — la
/// función del shadow grid de fx: el parpadeo de 160 ms no repinta todo).
const FrameRowCache = struct {
    row: u16,
    text: []u8,
    last_seq: u64,
};

fn transcriptLineAt(bytes: []const u8, starts: []const usize, idx: usize, total_lines: usize) []const u8 {
    const start = starts[idx];
    const end: usize = if (idx + 1 < total_lines) starts[idx + 1] - 1 else bytes.len;
    return bytes[start..end];
}

/// La última línea del buffer puede arrastrar su \n separador: se suelta
/// antes de medir (un \n no abre una fila visual nueva).
fn trimOneNl(line: []const u8) []const u8 {
    return if (line.len > 0 and line[line.len - 1] == '\n') line[0 .. line.len - 1] else line;
}

/// Índice tras el último '\n' del documento: hasta ahí hay líneas COMPLETAS
/// liberables al scrollback nativo; el resto es la cola parcial del
/// streaming (fila propia que se repinta hasta cerrar su línea).
fn docReleaseBoundary(doc: []const u8) usize {
    var i: usize = doc.len;
    while (i > 0) {
        i -= 1;
        if (doc[i] == '\n') return i + 1;
    }
    return 0;
}

/// Filas visuales de un tramo del documento (wrap/CJK-aware, fx
/// transcript_measure): cada línea cerrada cuenta sus filas envueltas; una
/// cola sin '\n' final cuenta la fila donde el cursor queda escribiendo.
fn docVisualRows(bytes: []const u8, cols: u16) u32 {
    if (bytes.len == 0) return 0;
    var total: u32 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] != '\n') continue;
        total += transcript_blocks.visualRowsForLine(bytes[start..i], cols);
        start = i + 1;
    }
    if (start < bytes.len) total += transcript_blocks.visualRowsForLine(bytes[start..], cols);
    return total;
}

/// Filas que ocupa al ancho `cols` una fila pintada con `text` desde la
/// columna 1 (CUP + EL 2 + texto, sin autowrap) en un terminal de
/// `old_cols` columnas: el alcance de lo escrito, contando los saltos de
/// columna (CHA, CUF) con los que la barra de estado alinea a la derecha su
/// segunda mitad, recortado al ancho viejo (sin autowrap el terminal nunca
/// guardó más). Es lo que tmux e iTerm2 parten al angostar.
fn paintedRowRows(text: []const u8, old_cols: u16, cols: u16) u32 {
    const extent = paintedExtent(text);
    if (extent == 0 or cols == 0) return 1;
    const cells = if (old_cols > 0) @min(extent, old_cols) else extent;
    return (cells + cols - 1) / cols;
}

/// Última columna escrita por una fila pintada (0 = solo borrado).
fn paintedExtent(text: []const u8) u32 {
    var col: u32 = 0;
    var extent: u32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            const end = @max(display_width.ansiSequenceEnd(text, i), i + 1);
            const seq = text[i..@min(end, text.len)];
            if (seq.len >= 3 and seq[1] == '[') {
                const n = std.fmt.parseInt(u32, seq[2 .. seq.len - 1], 10) catch 1;
                switch (seq[seq.len - 1]) {
                    'G' => col = n -| 1,
                    'C' => col += @max(n, 1),
                    else => {},
                }
            }
            i = end;
            continue;
        }
        if (text[i] == '\r') {
            col = 0;
            i += 1;
            continue;
        }
        const unit = display_width.displayUnitAt(text, i);
        col += @intCast(unit.cell_width);
        extent = @max(extent, col);
        i += @max(unit.byte_len, 1);
    }
    return extent;
}

/// Unidades de texto de un tramo de la respuesta: caracteres visibles que
/// no son espacio, dibujo de cajas, bloques ni «…». Son las mismas a
/// cualquier ancho (el reflow solo mueve los cortes, el margen, los bordes
/// de las cajas y lo que una celda de tabla recorta), así que ubican una
/// fila de la respuesta vieja en la nueva.
fn answerTextUnits(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = @max(display_width.ansiSequenceEnd(text, i), i + 1);
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + len, text.len);
        const cp = std.unicode.utf8Decode(text[i..end]) catch 0;
        i = end;
        if (cp <= ' ' or cp == 0x7f) continue;
        if (cp >= 0x2500 and cp <= 0x259f) continue;
        if (cp == 0x2026) continue;
        n += 1;
    }
    return n;
}

/// Una fila con dibujo de cajas (borde o interior de una tabla o de un
/// marco de código).
fn answerBoxRow(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == 0x1b) {
            i = @max(display_width.ansiSequenceEnd(line, i), i + 1);
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        const end = @min(i + len, line.len);
        const cp = std.unicode.utf8Decode(line[i..end]) catch 0;
        i = end;
        if (cp >= 0x2500 and cp <= 0x257f) return true;
    }
    return false;
}

/// Desplazamiento en `now` (la respuesta re-envuelta) de la fila que
/// muestra lo que mostraba la fila de `painted` (la respuesta como el
/// terminal la tiene pintada) que empieza en `off`.
///
/// La respuesta se parte en tramos: prosa (filas sin dibujo de cajas) y
/// cajas (tablas y marcos de código, filas seguidas con dibujo). En la
/// prosa las unidades de texto son las mismas a cualquier ancho (el reflow
/// solo mueve los cortes), así que dentro de su tramo se ubica la fila que
/// contiene la primera unidad desde `off`, más las filas en blanco que la
/// preceden en ambas. Una caja NO: una tabla angosta pasa a fichas y repite
/// las claves en cada ficha (más unidades), y contadas desde el principio
/// de la respuesta corrían todo lo de después (al ensanchar se borraban
/// párrafos: F7). Dentro de una caja se vuelve a su primera fila (repetir
/// antes que perder). Si los tramos no se corresponden (una tabla que no
/// cupo ni en fichas), el principio de la respuesta.
fn mapAnswerOffset(painted: []const u8, off: usize, now: []const u8) usize {
    if (off == 0) return 0;
    if (off >= painted.len) return now.len;
    var p_runs: [answer_max_runs]AnswerRun = undefined;
    var n_runs: [answer_max_runs]AnswerRun = undefined;
    const pr = answerRuns(painted, &p_runs) orelse return 0;
    const nr = answerRuns(now, &n_runs) orelse return 0;
    if (pr.len != nr.len) return 0;
    for (pr, nr) |a, b| if (a.box != b.box) return 0;
    var k: usize = 0;
    while (k + 1 < pr.len and pr[k + 1].start <= off) k += 1;
    const run_p = pr[k];
    const run_n = nr[k];
    if (run_p.box) return run_n.start;
    const target = answerTextUnits(painted[run_p.start..off]);
    // Filas en blanco desde `off` en la pintada.
    var blank_painted: usize = 0;
    var from = off;
    while (from < run_p.end) {
        const line = lineFrom(painted, from);
        if (answerTextUnits(line) != 0) break;
        blank_painted += 1;
        from += line.len + 1;
    }
    var cum: usize = 0;
    var line_start: usize = run_n.start;
    var found: ?usize = null;
    while (line_start < run_n.end) {
        const line = lineFrom(now, line_start);
        const units = answerTextUnits(line);
        if (cum + units > target) {
            found = line_start;
            break;
        }
        cum += units;
        line_start += line.len + 1;
    }
    // Solo blancos desde `off` hasta el final del tramo: el final del tramo.
    var at = found orelse run_n.end;
    var blanks: usize = 0;
    while (blanks < blank_painted) : (blanks += 1) {
        const prev = prevLineStart(now, at) orelse break;
        if (prev < run_n.start) break;
        if (answerTextUnits(lineFrom(now, prev)) != 0) break;
        at = prev;
    }
    return at;
}

const grid_reply_mod = @import("app/grid_reply.zig");
const LateXtversion = grid_reply_mod.LateXtversion;
const GridReply = grid_reply_mod.GridReply;
const GridClass = grid_reply_mod.GridClass;
const classifyGridReply = grid_reply_mod.classifyGridReply;

const answer_max_runs = 256;

/// Un tramo de la respuesta: [start, end) en bytes (end = inicio de la
/// fila que sigue al tramo, o el largo del texto).
const AnswerRun = struct {
    start: usize,
    end: usize,
    box: bool,
};

/// Los tramos de prosa y de cajas, en orden (null si son demasiados).
fn answerRuns(text: []const u8, out: *[answer_max_runs]AnswerRun) ?[]const AnswerRun {
    var n: usize = 0;
    var line_start: usize = 0;
    while (line_start < text.len) {
        const line = lineFrom(text, line_start);
        const box = answerBoxRow(line);
        const next = @min(line_start + line.len + 1, text.len);
        if (n > 0 and out[n - 1].box == box) {
            out[n - 1].end = next;
        } else {
            if (n == out.len) return null;
            out[n] = .{ .start = line_start, .end = next, .box = box };
            n += 1;
        }
        line_start = next;
    }
    return out[0..n];
}

/// La línea de `text` que empieza en `from` (sin su '\n').
fn lineFrom(text: []const u8, from: usize) []const u8 {
    const nl = std.mem.indexOfScalarPos(u8, text, from, '\n') orelse text.len;
    return text[from..nl];
}

/// Una línea sin nada visible (solo espacios y secuencias de estilo).
fn blankLine(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == 0x1b) {
            i = @max(display_width.ansiSequenceEnd(line, i), i + 1);
            continue;
        }
        if (line[i] != ' ' and line[i] != '\t' and line[i] != '\r') return false;
        i += 1;
    }
    return true;
}

/// Inicio de la línea anterior a la que empieza en `at` (null en la primera).
fn prevLineStart(text: []const u8, at: usize) ?usize {
    if (at == 0) return null;
    return if (std.mem.lastIndexOfScalar(u8, text[0 .. at - 1], '\n')) |p| p + 1 else 0;
}

/// Recorre hacia atrás las líneas de `doc` (líneas cerradas) sumando sus
/// filas al ancho `cols` hasta juntar `want`: el inicio de la primera línea
/// contada y las filas juntadas (si la última línea queda cortada por el
/// borde de arriba se cuenta entera; si el documento se acaba, menos).
fn walkBackRows(doc: []const u8, want: u32, cols: u16) struct { start: usize, rows: u32 } {
    var acc: u32 = 0;
    var i = doc.len;
    while (i > 0 and acc < want) {
        const line_end = i - 1;
        const line_start = if (std.mem.lastIndexOfScalar(u8, doc[0..line_end], '\n')) |p| p + 1 else 0;
        acc += transcript_blocks.visualRowsForLine(doc[line_start..line_end], cols);
        i = line_start;
    }
    return .{ .start = i, .rows = acc };
}

/// Fila inferior que ocuparía la franja propia (parcial + banda) partiendo
/// del borde vivo actual.
fn inlineBandWant(owned_top: u16, partial_rows: u32, band_h: u16) u32 {
    return @as(u32, owned_top) + partial_rows + @as(u32, band_h) - 1;
}

/// El robot de Thrifty: cabeza redonda de bloques y cuadrantes (los bordes
/// ▗▖▝▘ redondean el contorno), antena, dos ojos y boca. 8 × 4 celdas.
const welcome_art_rows = [_][]const u8{
    "   ▐▌   ",
    "▗▄████▄▖",
    "██ ██ ██",
    "▝▀█▄▄█▀▘",
};
const welcome_art_width: u16 = 8;
const welcome_art_gap = "   ";
/// Teal 256 colores: se lee igual sobre fondo claro y oscuro.
const welcome_art_style = "\x1b[38;5;37m";
/// Por debajo, el texto al lado del robot no cabe: header de una línea.
const welcome_art_min_cols: u16 = 40;

/// Header con el robot: título y versión, modelo, cwd y la ayuda, cada uno
/// en una fila al lado del arte y recortado al ancho (sin wrap que lo
/// descuadre). Termina con la fila de aire, como el header de fx.
fn welcomeArtHeader(alloc: std.mem.Allocator, opts: Options) ![]u8 {
    const text_cols: usize = opts.cols - welcome_art_width - welcome_art_gap.len;
    const cwd = try session_list.tildePath(alloc, opts.cwd, if (opts.home.len > 0) opts.home else null);
    defer alloc.free(cwd);
    const model = try fitText(alloc, opts.model_label, text_cols, false);
    defer alloc.free(model);
    const place = try fitText(alloc, cwd, text_cols, true);
    defer alloc.free(place);

    const art_style: []const u8 = if (!ui_render.colorEnabled())
        ""
    else if (ui_render.thrifty_theme_active)
        ui_render.user_card_marker_style
    else
        welcome_art_style;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (welcome_art_rows, 0..) |art, i| {
        try out.print(alloc, "{s}{s}{s}{s}", .{ art_style, art, ui_render.reset_style, welcome_art_gap });
        switch (i) {
            0 => try out.print(alloc, "{s}𝒕hrifty{s}{s} v{s}{s}", .{
                ui_render.subtitle_style,
                ui_render.reset_style,
                ui_render.tag_style,
                build_options.app_version,
                ui_render.reset_style,
            }),
            1 => try out.print(alloc, "{s}{s}{s}", .{ ui_render.hint_style, model, ui_render.reset_style }),
            2 => try out.print(alloc, "{s}{s}{s}", .{ ui_render.dim_style, place, ui_render.reset_style }),
            else => try out.print(alloc, "{s}Run /help for commands{s}", .{ ui_render.dim_style, ui_render.reset_style }),
        }
        try out.append(alloc, '\n');
    }
    try out.append(alloc, '\n');
    return out.toOwnedSlice(alloc);
}

const response_extract = @import("app/response_extract.zig");
const text_sanitize = @import("app/text_sanitize.zig");

const fitText = text_sanitize.fitText;
const codepointByteIndex = text_sanitize.codepointByteIndex;
const isImageExtension = text_sanitize.isImageExtension;
const normalizeImagePath = text_sanitize.normalizeImagePath;
const textAfterImagePlaceholders = text_sanitize.textAfterImagePlaceholders;
const isFilesystemPath = text_sanitize.isFilesystemPath;
const looksLikeSlashToken = text_sanitize.looksLikeSlashToken;
const truncateTitle = text_sanitize.truncateTitle;
const slashArg = text_sanitize.slashArg;
const thinkingNeedsGap = text_sanitize.thinkingNeedsGap;
const lineIsBlank = text_sanitize.lineIsBlank;
const excludedPathComponent = text_sanitize.excludedPathComponent;
const indexOfIgnoreCase = text_sanitize.indexOfIgnoreCase;
const phraseAfterConnector = text_sanitize.phraseAfterConnector;

const responseReasoningOf = response_extract.responseReasoningOf;
const responseChoiceMessageOf = response_extract.responseChoiceMessageOf;
const extractFinishReason = response_extract.extractFinishReason;
const isGeminiSafetyFinishReason = response_extract.isGeminiSafetyFinishReason;
const responseSummaryOf = response_extract.responseSummaryOf;
const conversationalAnswerOf = response_extract.conversationalAnswerOf;
const summaryAnswerOf = response_extract.summaryAnswerOf;
const contentHasImagePart = response_extract.contentHasImagePart;
const restoredImagesFromContent = response_extract.restoredImagesFromContent;

const sanitizeAssistantTerminalText = text_sanitize.sanitizeAssistantTerminalText;
pub const prefix_image_max_count = text_sanitize.prefix_image_max_count;
pub const prefix_image_max_bytes = text_sanitize.prefix_image_max_bytes;
pub const prefix_image_count_quantum = text_sanitize.prefix_image_count_quantum;
pub const prefix_image_byte_quantum = text_sanitize.prefix_image_byte_quantum;
pub const prefixImageOffloadCount = text_sanitize.prefixImageOffloadCount;
const imageUrlPayloadLen = text_sanitize.imageUrlPayloadLen;
const stripImageParts = text_sanitize.stripImageParts;
const model_output_cap = text_sanitize.model_output_cap;
const capModelOutput = text_sanitize.capModelOutput;
const hasMojibakeMarkers = text_sanitize.hasMojibakeMarkers;
const repairMojibake = text_sanitize.repairMojibake;
pub const sanitizeToValidUtf8 = text_sanitize.sanitizeToValidUtf8;
const repairLatin1Run = text_sanitize.repairLatin1Run;

/// Un comando ejecutado en el turno. El transcript lleva SOLO la proyección
/// compacta de fx (5 filas + hint + exit code); el detalle completo vive aquí
/// y se abre con ctrl+o, como el full transcript de fx.
const CommandBlock = struct {
    cmd: []u8,
    output: []u8,
    rc: i64,
};

/// Un comando ejecutado dentro del paso, antes de comprometer su bloque:
/// el grupo se emite al cerrar el paso para que la cabecera lleve los
/// outcomes reales (fx re-proyecta; aquí el scrollback es append-only).
/// Respuesta del harness a una entrega vacía (va al modelo como salida del
/// echo de submit). En inglés, como el resto de los templates del arnés.
const empty_submit_feedback =
    "Submission rejected: your final answer is empty. The user only sees your final message, " ++
    "so reply now with a plain-text summary for them: what you did, the results, and anything " ++
    "you could not do and why (failed steps, missing remote, skipped checks). Do not run more commands.";

/// Qué sigue tras una acción (o un grupo paralelo) del paso.
const StepFlow = enum {
    /// La siguiente acción del paso.
    next,
    /// Las observaciones ya están en el historial: se vuelve al modelo sin
    /// correr el resto del paso (el reintento de una entrega vacía).
    requery,
    /// El turno termina: entrega, Esc o error de ejecución.
    end_turn,
};

const StepCommandResult = struct {
    cmd: []const u8,
    out: std.json.Value,
    /// Etiqueta de una llamada Grepy ("concept 'x'"): la fila dice
    /// "Grepy <etiqueta>" en vez del comando traducido.
    label: ?[]const u8 = null,
    /// Título del paso que dio el modelo (`description` del tool bash).
    title: ?[]const u8 = null,
    /// Lista de tareas cuando la acción provino de `todo_write`.
    todo_items: ?[]root.todo.Item = null,
    /// Archivos que el comando cambió (modo detallado o radio post-edición).
    changes: []edit_watch.Change = &.{},
    /// Radio que el arnés corrió porque el comando cambió una definición.
    radius: []RadiusNote = &.{},
};

/// Un `codegraph impact` del radio post-edición: etiqueta Grepy y resumen
/// (lo mismo que se anexa a la observación del modelo).
const RadiusNote = struct {
    label: []u8,
    text: []u8,
};

fn freeRadius(alloc: std.mem.Allocator, notes: []RadiusNote) void {
    for (notes) |n| {
        alloc.free(n.label);
        alloc.free(n.text);
    }
    alloc.free(notes);
}

/// Estado del visor ctrl+o (detalle completo del bloque enfocado).
const DetailView = struct {
    open: bool = false,
    block: usize = 0,
    scroll: usize = 0,
    just_opened: bool = false,
    cached_rendered: ?[]u8 = null,
    cached_lines: std.ArrayList([]const u8) = .empty,
    cached_block: usize = 0,
    cached_cols: u16 = 0,
    cached_live_bytes: u64 = 0,
    cached_live_sec: i64 = -1,
    cached_was_live: bool = false,

    fn clearCache(self: *DetailView, alloc: std.mem.Allocator) void {
        if (self.cached_rendered) |cr| {
            alloc.free(cr);
            self.cached_rendered = null;
        }
        self.cached_lines.clearRetainingCapacity();
    }

    fn populateLines(self: *DetailView, alloc: std.mem.Allocator, full: []const u8) !void {
        self.cached_lines.clearRetainingCapacity();
        var it = std.mem.splitScalar(u8, full, '\n');
        while (it.next()) |line| try self.cached_lines.append(alloc, line);
        if (self.cached_lines.items.len > 0 and self.cached_lines.items[self.cached_lines.items.len - 1].len == 0) {
            _ = self.cached_lines.pop();
        }
    }

    fn deinit(self: *DetailView, alloc: std.mem.Allocator) void {
        if (self.cached_rendered) |cr| {
            alloc.free(cr);
            self.cached_rendered = null;
        }
        self.cached_lines.deinit(alloc);
    }
};

/// Picker de modelos (/model) — fx model menu.
const ModelPicker = struct {
    /// Etapa del menú: primero el catálogo de modelos; al elegir uno con
    /// esfuerzos de razonamiento, el mismo picker pasa a listar sus niveles.
    const Stage = enum { models, effort };

    open: bool = false,
    stage: Stage = .models,
    index: usize = 0,
    window_start: usize = 0,
    /// Pestaña de proveedor ([All] Z.AI Others…): Tab la recorre.
    provider_index: usize = 0,
    /// Filas de la etapa de effort (se arman al elegir el modelo).
    effort_items: std.ArrayList(model_cache_runtime.ModelMenuItem) = .empty,
    filtered_indices: std.ArrayList(u32) = .empty,
    filter_hash: u64 = 0,
    filter_len: usize = 0,
    filter_provider: usize = 0,
    filter_stage: Stage = .models,
    filter_items_len: usize = 0,
    filter_valid: bool = false,
};

/// Picker de archivos (`@`) — fx file picker.
const FilePicker = struct {
    results: std.ArrayList(file_index.SearchResult) = .empty,
    index: usize = 0,
    window_start: usize = 0,
    dismissed: bool = false,
    last_query_hash: u64 = 0,
    last_query_len: usize = 0,
    last_index_gen: u64 = 0,
    query_cached: bool = false,
};

/// Picker de sesiones (/resume) — fx resume menu. El texto del composer
/// filtra la lista (título, id, directorio) y Tab alterna el alcance.
const SessionPicker = struct {
    open: bool = false,
    index: usize = 0,
    window_start: usize = 0,
    scope: session_catalog.Scope = .current_workspace,
    filtered_indices: std.ArrayList(u32) = .empty,
    filter_hash: u64 = 0,
    filter_len: usize = 0,
    filter_scope: session_catalog.Scope = .current_workspace,
    filter_summaries_len: usize = 0,
    filter_valid: bool = false,
};

/// Caché O(1) de métricas de tokens/contexto del footer: evita recorrer
/// `messages` y árboles JSON en cada tecla o tick de 100 ms.
const TokenMetricsCache = struct {
    valid: bool = false,
    msg_len: usize = 0,
    last_msg_hash: u64 = 0,
    aux_len: usize = 0,
    compaction_gen: u32 = 0,
    compaction_first_kept: usize = 0,
    compaction_at: usize = 0,
    summary_len: usize = 0,
    scale_est: usize = 0,
    scale_meas: u64 = 0,
    cumulative: ThriftyApp.TokenTotals = .{},
    context_tokens: u64 = 0,
    estimated_context_tokens: u64 = 0,
    has_measure: bool = false,
    last_measure_val: u64 = 0,
    last_measure_est_req: usize = 0,
    last_measure_trailing: usize = 0,
};

/// Firma de estado observable en reposo para evitar `paintFrame()` redundantes
/// en ticks ociosos del `event_loop` cuando nada visual cambió.
const IdleFrameSignature = struct {
    valid: bool = false,
    rows: u16 = 0,
    cols: u16 = 0,
    input_hash: u64 = 0,
    input_len: usize = 0,
    cursor: usize = 0,
    anchor: ?usize = null,
    transcript_len: usize = 0,
    transcript_ptr: usize = 0,
    msg_len: usize = 0,
    aux_len: usize = 0,
    compaction_gen: u32 = 0,
    steering_len: usize = 0,
    queue_selected: ?usize = null,
    queue_send_now: bool = false,
    todos_len: usize = 0,
    detail_open: bool = false,
    detail_block: usize = 0,
    detail_scroll: usize = 0,
    model_open: bool = false,
    model_index: usize = 0,
    model_provider: usize = 0,
    model_stage: ModelPicker.Stage = .models,
    session_open: bool = false,
    session_index: usize = 0,
    session_scope: session_catalog.Scope = .current_workspace,
    file_active: bool = false,
    file_index: usize = 0,
    file_results_len: usize = 0,
    slash_active: bool = false,
    slash_index: usize = 0,
    ctrl_c_pending: bool = false,
    grepy_refreshing: u8 = 0,
    full_access: bool = false,
    effort: types.ReasoningEffort = .auto,
    model_ptr: usize = 0,
    model_len: usize = 0,
    is_light: bool = false,
};

/// Tope del log de wire acumulado (`ThriftyApp.frame`).
const frame_log_cap: usize = 1 << 20;

const FileIndexJob = struct {
    alloc: std.mem.Allocator,
    cwd: []u8,
    max_files: usize = 4000,
    walked: ?workspace_walk.Result = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    fn run(self: *FileIndexJob) void {
        self.walked = workspace_walk.walk(self.alloc, self.cwd, self.max_files) catch null;
        self.done.store(true, .release);
    }
};

const ModelSummary = struct {
    text: []const u8,
    ledger: compaction.Ledger,
};

/// Qué restaurar al arrancar (`thrifty -c`, `-r`, `-r <id>`).
pub const ResumeRequest = union(enum) {
    /// Abre el picker de sesiones.
    picker,
    /// La sesión más reciente de este directorio.
    latest,
    /// Un id o un prefijo único.
    id: []const u8,
};

/// Guardado de sesión en vuelo. El snapshot (cuerpos JSON, roles,
/// compactación y metadatos) vive en un ARENA PROPIO del job: el hilo UI
/// puede seguir mutando `messages` y el composer mientras el worker hace el
/// commit en SQLite. El worker SOLO llama a `store.write` — toda mutación de
/// estado de la app (session_created, session_persisted, candado, freshId)
/// queda en el hilo UI, en `drainPersistJob`. La conexión abre con
/// SQLITE_OPEN_FULLMUTEX, así el handle es seguro entre hilos.
const PersistJob = struct {
    arena_state: std.heap.ArenaAllocator,
    store: *session_history.Store,
    raw_messages: []std.json.Value = &.{},
    raw_head: ?std.json.Value = null,
    write: session_history.Write,
    /// `messages.items.len` al armar el snapshot: lo que quedará en la base.
    items_len: usize,
    err: ?anyerror = null,
    thread: ?std.Thread = null,

    fn prepareJson(self: *PersistJob) !void {
        const arena = self.arena_state.allocator();
        if (self.raw_messages.len > 0 and self.write.bodies.len == 0) {
            const bodies = try arena.alloc([]const u8, self.raw_messages.len);
            for (self.raw_messages, bodies) |*msg, *body| {
                try utf8safe.sanitizeValue(arena, msg);
                body.* = try std.json.Stringify.valueAlloc(arena, msg.*, .{});
            }
            self.write.bodies = bodies;
        }
        if (self.raw_head) |*head| {
            if (self.write.head_body == null) {
                try utf8safe.sanitizeValue(arena, head);
                self.write.head_body = try std.json.Stringify.valueAlloc(arena, head.*, .{});
            }
        }
    }

    fn run(self: *PersistJob) void {
        self.prepareJson() catch |prep_err| {
            self.err = prep_err;
            return;
        };
        self.store.write(self.write) catch |first_err| {
            if (first_err == error.SqliteFull) {
                // Intenta volcar y truncar el WAL sobre páginas ya asignadas de
                // sessions.db para recuperar bloques antes de reintentar.
                self.store.db.exec("PRAGMA wal_checkpoint(TRUNCATE)") catch {};
            }
            if (first_err == error.SqliteExec or first_err == error.SqliteStep or first_err == error.SqlitePrepare or first_err == error.SqliteFull) {
                sleepMs(150);
                self.store.write(self.write) catch |retry_err| {
                    self.err = retry_err;
                    return;
                };
                return;
            }
            self.err = first_err;
        };
    }
};

pub const ThriftyApp = struct {
    alloc: std.mem.Allocator,
    opts: Options,
    model: ?root.Model,
    det_model: ?*@import("../models/test_models.zig").DeterministicModel = null,
    messages: std.ArrayList(std.json.Value) = .empty,
    /// Compactación de contexto: resumen vigente y corte del historial. La
    /// transcripción visible NUNCA se toca; sólo cambia lo que se envía.
    compaction_state: compaction.State = .{},
    shell: transcript_runtime.TranscriptRuntime,
    composer: composer_runtime.Runtime = .{},
    /// Wire acumulado de la sesión (modelo inline), con tope de 1 MiB. Los
    /// contratos leen la secuencia completa sin que una sesión larga crezca
    /// sin límite.
    frame: std.ArrayList(u8) = .empty,
    /// Wire incremental del tick actual (lo que recibe el sink/terminal).
    frame_delta: std.ArrayList(u8) = .empty,
    paste: paste_framing.State = .{},
    in_delivery_burst: bool = false,
    decoder: decoder_mod.Decoder = .{},
    text_scalar_state: text_scalar.State = .{},
    metrics: types.Metrics = .{},
    steps_used: usize = 0,
    /// El proveedor ya rechazó una vez este turno por tamaño: se compacta
    /// agresivo y se reintenta UNA sola vez.
    overflow_retried: bool = false,
    /// Ventana aprendida de un rechazo por tamaño del proveedor y el modelo
    /// al que vale (PLAN_PARIDAD_CACHE_DSH B2). Solo baja la del registro.
    learned_window: ?u32 = null,
    learned_window_model: []const u8 = "",
    /// Herramienta en vuelo AHORA (`bash: pytest -q`), dueña de la memoria.
    /// Alimenta el segmento del footer para que el turno diga qué hace.
    current_activity: ?[]u8 = null,
    /// Estado de la compactación para el footer de fx: preparing → compacting
    /// → terminal. El footer ya sabía pintarlo; nadie se lo alimentaba.
    compaction_progress: compaction_activity.State = .{},
    total_cost: f64 = 0,
    usage_turns: usize = 0,
    /// Llamadas facturadas que no son mensajes del historial (resúmenes de
    /// compactación) y llamadas abortadas sin uso conocido. Cada registro es
    /// `{"kind", "at", "extra": {...}}`: `extra` con las mismas claves de uso
    /// que un mensaje, así `usageOf` lo lee igual (PLAN_PARIDAD_CACHE_DSH
    /// T5/T12). Se persiste en `sessions.aux_usage`.
    aux_calls: std.ArrayList(std.json.Value) = .empty,
    /// Hay registros auxiliares sin guardar.
    aux_dirty: bool = false,
    /// Primer mensaje y primer registro auxiliar del turno en curso: la línea
    /// del turno suma TODAS sus llamadas, no solo la última (T3).
    turn_msg_start: usize = 0,
    turn_aux_start: usize = 0,
    last_user_entry: ?u32 = null,
    exit_flag: bool = false,
    /// Thrifty UX (post-entrega 4): true mientras el query del modelo está
    /// en vuelo; el footer proyecta "• Thinking" como fx.
    thinking: bool = false,
    /// Label del reintento en vuelo (politica-reintentos): «⚠ reintentando
    /// n/max en Ns · motivo». Memoria propia: la mira el hilo de render.
    retry_label_buf: [160]u8 = undefined,
    /// Reintento automático del paso (Options.auto_retry_window_s): intento
    /// en curso (0 = ninguno), instante del primer fallo de la racha, fin de
    /// la espera en curso (ms reales; 0 = sin espera) y causa para el label.
    auto_retry_attempt: u32 = 0,
    auto_retry_started_s: f64 = 0,
    auto_retry_until_ms: i64 = 0,
    auto_retry_cause_buf: [48]u8 = undefined,
    auto_retry_cause_len: usize = 0,
    /// Instante en que arrancó el turno (para la línea resumen "Ns (↑a ↓b)").
    turn_started_s: f64 = 0,
    /// BEL pendiente: se emite en el primer frame tras un turno largo.
    pending_turn_bell: bool = false,
    /// Estado de progreso/título del terminal ya emitido (OSC 9;4, OSC 7501, OSC 2).
    last_chrome_state: ui_render.TerminalProgressState = .idle,
    last_chrome_title_buf: [ui_render.terminal_title_max_osc_bytes]u8 = undefined,
    last_chrome_title_len: usize = 0,
    last_osc94_sent_ms: ?i64 = null,
    awaiting_approval: bool = false,
    /// Fase del parpadeo del bullet "• Thinking" (fx alterna el marcador
    /// visible/invisible con periodo fijo; ver markerBlinkVisible).
    /// Tokens acumulados de la conversación al arrancar el turno, para el
    /// label "• Thinking (Ns) (↑in ↓out)" con contadores del turno.
    turn_tokens_in: i64 = 0,
    turn_tokens_out: i64 = 0,
    /// Reintentos FormatError del turno actual (límite del arnés:
    /// max_consecutive_format_errors; al llegar, cierra el turno).
    format_errors_in_turn: usize = 0,
    format_error_limit: usize = 3,
    /// Input del usuario durante el turno: teclas al composer (visibles),
    /// Ctrl+C cancela, enter queda diferido (fx: steering/queue).
    cancel_requested: bool = false,
    /// Comunicación con el hilo del query: resultado pendiente.
    query_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Queries terminados (palabra del futex): la espera del modelo despierta
    /// con la respuesta, no al final de un tick fijo (fx: por evento).
    query_done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    query_result: ?std.json.Value = null,
    query_err: ?anyerror = null,
    should_exit: ?*bool = null,
    ib: root.exceptions.InterruptBuffer = .{},
    /// Arenas transitorias de query/comando (fix race §8): cada hilo alloca
    /// aislado del loop de render. El resultado útil se copia al arena de la
    /// conversación y estas se liberan en cuanto el hilo hace join.
    query_arenas: std.ArrayList(*std.heap.ArenaAllocator) = .empty,
    query_arenas_count: usize = 0,
    system_arena: ?*std.heap.ArenaAllocator = null,
    /// Arena de conversación y arena efímera del paso de herramientas en curso.
    conv_arena: ?*std.heap.ArenaAllocator = null,
    step_arena: ?*std.heap.ArenaAllocator = null,
    /// Comando en vuelo (fx: worker de ejecución). El hilo del comando baja
    /// la bandera al terminar; el bucle principal pinta mientras tanto.
    command_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Comandos terminados (palabra del futex): la espera de un comando
    /// despierta apenas termina, no tras un sueño fijo.
    command_done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    command_result: ?std.json.Value = null,
    command_err: ?anyerror = null,
    /// Pipe auto-despertador para multiplexar `poll(stdin, turn_wake_fds[0])`
    /// durante turnos activos y pintar teclas del usuario en <2 ms sin esperar
    /// al vencimiento de 90-120 ms del tick.
    turn_wake_fds: [2]std.c.fd_t = .{ -1, -1 },
    turn_input_dirty: bool = false,
    /// Cache de filas del frame previo + reloj de frame (diff mínimo).
    frame_rows_cache: std.ArrayList(FrameRowCache) = .empty,
    frame_seq: u64 = 0,
    /// ---------- modelo inline de fx (FIX POST-ENTREGA 25) ----------
    /// El documento (transcript) se imprime al buffer PRIMARIO del terminal:
    /// cada línea que no cabe scrollea al scrollback nativo (buscable,
    /// copiable, tmux). La TUI solo POSEE la franja [inline_doc_edge..rows]
    /// (cola parcial + thinking + footer): la banda sigue el borde vivo como
    /// el prompt de un shell y al desbordar se ancla al fondo con newlines de
    /// asiento (fx: adopción/release de filas propias).
    ///
    /// `inline_owned_top` es el tope de la banda contigua (anclada al fondo
    /// una vez asentada); el documento escribe en `inline_doc_edge`.
    inline_owned_top: u16 = 0,
    /// Borde vivo del documento: la fila donde cae la próxima línea liberada.
    /// Cuando la banda asentada encoge queda ARRIBA de `inline_owned_top`:
    /// las filas [inline_doc_edge, inline_owned_top) son filas libres en
    /// blanco que el documento llena antes de cualquier scroll, así que nunca
    /// llegan al scrollback como huecos. La cola parcial, el aire y la fila de
    /// actividad se pintan desde aquí; el footer sigue anclado al fondo.
    inline_doc_edge: u16 = 0,
    inline_doc_emitted: usize = 0,
    /// Ancla de `inline_doc_emitted`: los últimos bytes liberados y el largo
    /// del documento que vio el último frame. Prueban que el offset sigue
    /// apuntando al mismo lugar (ver `keepInlineDocInBounds`).
    inline_doc_anchor: [64]u8 = undefined,
    inline_doc_anchor_len: usize = 0,
    inline_doc_len_seen: usize = 0,
    inline_partial_len: usize = 0,
    inline_prev_band_bottom: u32 = 0,
    /// Geometría del último frame inline pintado (filas del terminal, fondo
    /// de la banda y fila del cursor): el reconcile de un resize deduce qué
    /// filas del documento siguen en pantalla.
    inline_painted_rows: u16 = 0,
    inline_painted_cols: u16 = 0,
    inline_painted_band_bottom: u16 = 0,
    inline_painted_cursor_row: u16 = 0,
    /// Fin del documento liberado que el terminal tiene pintado (offset en
    /// `shell.transcript`; lo que llegó después todavía no está en pantalla).
    /// El reconcile mide desde ahí.
    inline_painted_release: usize = 0,
    /// La respuesta tal como el terminal la tiene pintada, si un cambio de
    /// ancho la re-envolvió en el caché desde el último frame inline: dónde
    /// está ahora y cuánto mide ahora. El reconcile cuenta las filas que el
    /// terminal muestra con las VIEJAS (el terminal re-envuelve las suyas) y
    /// repinta con las nuevas.
    inline_painted_answer: ?[]u8 = null,
    inline_painted_answer_at: usize = 0,
    inline_painted_answer_now_len: usize = 0,
    /// Columna del cursor del último frame inline (la del caret).
    inline_painted_cursor_col: u16 = 0,
    /// ---------- resize asentado y medido (ronda 4) ----------
    /// Cambios de tamaño vistos desde el último reconcile (ráfagas; con un
    /// SIGWINCH sin cambio visible cuentan dos: la ráfaga volvió al tamaño
    /// de antes entre dos lecturas).
    resize_seen: u16 = 0,
    /// Ancho más angosto visto desde el último reconcile.
    resize_min_cols: u16 = 0,
    /// Alto más bajo visto desde el último reconcile.
    resize_min_rows: u16 = 0,
    /// La pantalla pasó por 4 filas o menos desde el último reconcile.
    resize_too_small_seen: bool = false,
    /// Hubo un resize con el visor de detalle abierto (el cursor estaba en
    /// la pantalla alterna: no se mide).
    resize_during_overlay: bool = false,
    /// Desde cuándo (ms) el tamaño se da por asentado (0 = nada que esperar).
    resize_settle_at_ms: i64 = 0,
    /// Sonda CPR del resize: el parser etiquetado de fx (respuestas en las
    /// columnas 1 y 2, distinguibles de cualquier tecla).
    resize_probe: cursor_probe.Parser = .{},
    resize_probe_state: ResizeProbeState = .idle,
    /// La sonda en vuelo es de un tamaño viejo (otro resize llegó después):
    /// su respuesta se descarta.
    resize_probe_stale: bool = false,
    /// Tamaño al que se mandó la sonda.
    resize_probe_rows: u16 = 0,
    resize_probe_cols: u16 = 0,
    /// La sonda va en dos tiempos: primero el tamaño de la grilla del
    /// terminal (un CPR en la esquina 999;999, que el terminal recorta a su
    /// última fila y columna) y después el caret. tmux junta los resizes de
    /// un panel y avisa el tamaño (TIOCSWINSZ) hasta 250 ms después de
    /// cambiar su grilla: medido en ese hueco, el caret es de otra grilla
    /// que la que Thrifty cree y el frame se pintaba para otro tamaño (F1).
    /// Si el tamaño no coincide, se espera a que el aviso llegue.
    resize_grid: GridReply = .{},
    resize_grid_rows: u16 = 0,
    resize_grid_cols: u16 = 0,
    /// Veces seguidas que la grilla no coincidió (tope: sin medida).
    resize_grid_mismatches: u8 = 0,
    /// Lo medido para el tamaño actual (lo consume el reconcile).
    resize_measured: ?resize_model.Measured = null,
    /// Cuándo escribió el último frame (ronda 5).
    last_frame_out_ms: i64 = 0,
    /// Un frame salió poco antes de ver el resize: tmux avisa el tamaño
    /// hasta 250 ms después de cambiar su grilla y, a mitad de turno, el
    /// frame de ese hueco se pinta (con CUP absolutos) sobre la grilla
    /// nueva y deja el cursor donde él lo puso, no donde el terminal llevó
    /// su línea. Una medida igual a esa fila no prueba nada (ver
    /// planInlineReconcile).
    resize_frames_unsure: bool = false,
    /// El aviso de «Terminal too small» ya se pintó en este episodio.
    too_small_shown: bool = false,
    /// /clear vació el historial: el tope del empuje queda en cero.
    history_cleared: bool = false,
    /// Respuesta de XTVERSION que llega tarde (la sonda del arranque venció:
    /// ssh lento, la máquina cargada): `ESC P > | nombre ST`, que ninguna
    /// tecla produce. Se traga en vez de escribirse en el composer (antes
    /// aparecía «>|tmux 3.7c» en el prompt) y, si el terminal seguía sin
    /// nombre, lo nombra.
    late_xtversion: LateXtversion = .{},
    /// ---------- teclas alrededor de la sonda (ronda 5) ----------
    /// ESC del usuario que las sondas soltaron al vencer: vuelven a la
    /// entrada (en orden, antes que lo nuevo) sin pasar otra vez por ellas.
    probe_released: [8]u8 = undefined,
    probe_released_len: u8 = 0,
    /// El byte que acaba de devolver `nextCollectedByte` es uno de esos.
    probe_released_in_flight: bool = false,
    /// Cuándo entró el último byte a las sondas (un ESC retenido solo, sin
    /// nada detrás en el tiempo de un Esc, es del usuario).
    probe_byte_at_ms: i64 = 0,
    /// Cuándo salió la sonda.
    probe_begun_ms: i64 = 0,
    /// Cuándo miró la entrada por última vez quien la lee (el event loop en
    /// reposo, pollCancelled en el turno). La sonda vence solo si el lector
    /// miró DESPUÉS del plazo: a mitad de turno se lee cada 90-120 ms y la
    /// respuesta, que llega en 1 ms, quedaba sin leer y la sonda vencía
    /// igual (R2: los resizes a mitad de turno nunca se medían).
    input_checked_at_ms: i64 = 0,
    inline_seated: bool = false,
    inline_ever_painted: bool = false,
    inline_pending_reconcile: bool = false,
    terminal_too_small: bool = false,
    /// Una entrega vacía ya se devolvió al modelo en este turno.
    empty_submit_retried: bool = false,
    /// La plantilla de observación ya avisó su fallo en esta sesión.
    observation_template_failure_noticed: bool = false,
    /// Ediciones netas por turno, para `/revert`.
    undo: undo_journal.Journal = .{},
    /// Aviso al modelo que viaja con el siguiente prompt tras `/revert`.
    pending_harness_note: ?[]u8 = null,
    /// Escrituras grabadas de la última respuesta del modelo (contrato de costo).
    last_answer_writes: usize = 0,
    /// Respuesta final viva para volver a envolver al ancho vigente.
    answer_reflow_state: answer_reflow.State = .{},
    /// El pacer está escribiendo la respuesta viva (el reflow espera a que
    /// termine).
    answer_writing: bool = false,
    inline_clear_scrollback: bool = false,
    last_cursor_row: u16 = 0,
    last_cursor_col: u16 = 0,
    last_cursor_visible: bool = true,
    /// Estado del stream del turno (fx StreamState): reloj/fase del label
    /// "• Thinking (18m0s) (↑4.3k ↓1.2M)" y blink de 500 ms.
    stream: types.StreamState = .{},
    /// Mensajes encolados durante el turno (fx steering_messages): el
    /// footer los pre-visualiza y al boundary se envían en orden.
    steering_queue: std.ArrayList([]u8) = .empty,
    /// Cola: mensaje elegido con ↑ (índice en `steering_queue`). null = el
    /// foco está en el composer.
    queue_selected: ?usize = null,
    /// Lugar de la cola al que vuelve el mensaje que se subió al composer
    /// para editarlo.
    queue_edit_slot: ?usize = null,
    /// «Enviar ya»: lo encolado para el modelo entra en el siguiente paso del
    /// turno en curso en vez de esperar a que el turno termine.
    queue_send_now: bool = false,
    /// Hay algo encolado para el modelo (no sólo comandos `/`). Se recalcula
    /// cada vez que la cola cambia (`queueSettle`): decidirlo mira el disco
    /// (`/tmp` es una ruta, `/usage` un comando) y el footer lo pregunta en
    /// cada frame.
    queue_for_model: bool = false,
    /// El turno se cerró sin terminar (error del proveedor, límite, oferta
    /// cancelada): lo encolado no se manda solo, vuelve al composer.
    turn_failed: bool = false,
    /// Armado de cancelación (fx "press ctrl+c again to exit").
    cancel_armed: bool = false,
    /// Marca de tiempo del último Ctrl+C; la confirmación caduca.
    cancel_armed_at_ms: ?i64 = null,
    /// Guarda contra turnos anidados: un Enter perdido por un camino antiguo
    /// se convierte en steering, nunca en un segundo submit.
    turn_in_flight: bool = false,
    /// Statusline: workspace del cwd y branch de git (leídos al init).
    workspace_label: []const u8 = "",
    git_branch: ?[]const u8 = null,
    /// Bloques de comando de la sesión (fx command_output_blocks): detalle
    /// completo para el visor ctrl+o.
    command_blocks: std.ArrayList(CommandBlock) = .empty,
    command_blocks_bytes: usize = 0,
    detail: DetailView = .{},
    detail_just_closed: bool = false,
    /// Registro slash del menú de `/`: solo lo que submitText atiende
    /// (slash_commands/thrifty_commands; el de fx ofrecía 40 sin cablear).
    slash_registry: command_specs.SlashRegistry = thrifty_commands.slash_registry,
    /// Menú slash preparado para el footer (fx PreparedSlashMenu): vive
    /// mientras el frame lo referencia; se rehace en cada render.
    prepared_slash_menu: picker_presentation.PreparedSlashMenu = .{},
    /// Picker de modelos (/model) y catálogo estático del arnés.
    model_picker: ModelPicker = .{},
    model_items: std.ArrayList(model_cache_runtime.ModelMenuItem) = .empty,
    effort: types.ReasoningEffort = .auto,
    /// Nombre del modelo vigente (para reconstruirlo al cambiar el effort).
    current_model_name: []const u8 = "",
    /// Etiqueta del modelo de propiedad de la app (el opts apunta aquí).
    model_label_owned: ?[]u8 = null,
    /// Índice de archivos del workspace para `@` (relativo al cwd).
    /// Índice de archivos del picker `@`: minúsculas precalculadas y refresco
    /// perezoso (el índice viejo era una foto del arranque).
    file_index: file_search.Index = .{},
    file_index_job: ?*FileIndexJob = null,
    file_picker: FilePicker = .{},
    /// /verbose: muestra el razonamiento intermedio (en dim).
    verbose: bool = false,
    /// Imágenes adjuntas al turno (/paste, /image, rutas pegadas): se envían
    /// como content-parts cuando el modelo acepta visión.
    attached_images: std.ArrayList(types.ImageAttachment) = .empty,
    /// Contador de ids de adjunto (fx imageIdCounter) para `[Image #N]`.
    image_counter: usize = 1,
    /// Aviso de capacidad de visión: solo una vez por sesión.
    vision_warned: bool = false,
    /// /tools: muestra las filas "● Ran …". Por defecto SÍ: fx pinta la
    /// actividad de herramientas en el transcript (el /tools off la oculta).
    show_tools: bool = true,
    /// Modo de confirmación para comandos bash (finding #18).
    confirm_mode: bool = false,
    /// Full access: /yolo y --yolo; manda sobre confirm_mode.
    full_access: bool = false,
    /// Vista previa del razonamiento: /thinking y `agent.show_thinking`.
    show_thinking: bool = false,
    /// Filas de vista previa ya pintadas en este query: la franja no encoge
    /// mientras el modelo piensa (sin brincos si un reintento vacía el tap).
    thinking_preview_peak: u16 = 0,
    /// Filas de cola en vivo mostradas para el comando activo (0..4).
    live_tail_peak: u16 = 0,
    /// Progreso en vivo del comando único en curso (telemetría de `procrun`).
    live_command_progress: root.procrun.LiveProgress = .{},
    /// Comando crudo en curso (prestado mientras corre `executeCommandLiveOpts`).
    live_command_text: []const u8 = "",
    /// Grupo de ejecución paralela activo mientras `runParallelActionBatch` corre.
    active_parallel_group: ?*parallel_execution.Group = null,
    active_parallel_labels: []const []const u8 = &.{},
    /// Buffer del indicador de indexado de Grepy en la statusline.
    indexing_badge_buf: [48]u8 = undefined,
    /// Ejecución multitask en paralelo (MULTITASK).
    multitask: bool = true,
    /// Grepy en la lectura: qué líneas de qué archivos (y qué mapas) ya están
    /// en el contexto, por llamada. Cada llamada se valida contra el
    /// historial antes de omitir algo (una compactación o un rewind la sacan).
    read_ledger: grepy_read.Ledger = .{},
    /// Llamadas del paso en curso (su observación aún no está en el
    /// historial, pero llega en el mismo lote).
    read_step_calls: std.ArrayList([]const u8) = .empty,
    /// Pistas de exact ya dadas en esta sesión (una de cada tipo).
    read_hint_definition: bool = false,
    read_hint_concept: bool = false,
    /// PLAN_CONCEPT 2.2: pista de nombres adivinados, hasta 3 por sesión y
    /// una por cadena; los dos últimos queries exact (copias propias) para
    /// ver la cadena de re-adivinanzas (3 exact seguidos que comparten
    /// palabras).
    hint_names_given: u8 = 0,
    exact_chain: [2]?[]u8 = .{ null, null },
    /// 2.3/2.4: el respaldo de concept tras un exact vacío ya corrió en este
    /// lote (≤ 1 por grupo) y ya se dijo una vez qué motor es.
    after_miss_in_batch: bool = false,
    after_miss_engine_told: bool = false,
    /// PLAN_CONCEPT 2.5: respaldos de concept por cadena de adivinanzas
    /// dados en la sesión (tope `concept_chain_max`).
    concept_chain_given: u8 = 0,
    /// PLAN_CONCEPT 2.4: la nota de orientación en español ya viajó (una
    /// vez por sesión).
    orientation_spanish_told: bool = false,
    /// #46: en una sesión en subcarpeta, una vez se dice que graph da rutas
    /// desde la raíz.
    graph_root_paths_told: bool = false,
    /// AIDER F1+F5: notas de edit_check ya dadas (archivo + contenido) y
    /// cuántas lleva el turno del usuario en curso.
    aider_checks: aider.edit_check.Ledger = .{},
    /// AIDER: archivos con un error de edit_check avisado y sin arreglar →
    /// `steps_used` cuando se avisó (para `edit_check_resolved`).
    aider_pending_errors: std.StringHashMapUnmanaged(usize) = .empty,
    /// AIDER F3: el mensaje del usuario de este turno pidió solo análisis
    /// (o el último steering, si lo hubo: `injectSteering` lo vuelve a
    /// decidir).
    aider_analysis_only: bool = false,
    /// AIDER F2: el último mapa COMPLETO mostrado de cada archivo (clave de
    /// Grepy): hash del contenido de entonces y la llamada del ledger que lo
    /// trae (graph o un adjunto). Un mapa parcial (lo que falta leer, una
    /// lectura cortada) no lo reemplaza mientras el contenido sea el mismo.
    aider_map_hashes: std.StringHashMapUnmanaged(AiderMapShown) = .empty,
    /// AIDER F2: el ledger tiene llamadas seudo de mensajes del usuario
    /// (mapas adjuntos): readLedgerValid también mira los mensajes user.
    aider_user_calls: bool = false,
    /// AIDER F2: largos de los mensajes del usuario con mapas adjuntos. La
    /// compactación funde su resumen DELANTE del primer mensaje que queda:
    /// el mensaje original sigue entero como sufijo y su mapa sigue ahí.
    aider_user_call_lens: std.ArrayList(usize) = .empty,
    /// AIDER F2: notas cortas ("already in your context") de este paso que
    /// todavía no viajaron. Si una compactación saca el mapa que nombran
    /// antes del request, se reemplazan por el mapa (revisión 2026-11-01).
    aider_stubs: std.ArrayList(AiderStub) = .empty,
    /// AIDER F4: las convenciones de la nota del primer turno ya se
    /// registraron en esta conversación.
    aider_conventions_logged: bool = false,
    /// Sesiones: directorio, id de esta sesión y catálogo de /resume.
    sessions_dir: []const u8 = "",
    session_id: []const u8 = "",
    session_title: ?[]u8 = null,
    session_summaries: std.ArrayList(session_store.SessionSummary) = .empty,
    session_picker: SessionPicker = .{},
    /// Historial en SQLite (null = apagado o no se pudo abrir).
    history: ?session_history.Store = null,
    /// Último fallo de persistencia vigente (se limpia cuando un guardado posterior aterriza).
    history_error: ?anyerror = null,
    /// Si ya se mostró el aviso de fallo de guardado en la sesión actual.
    history_error_notified: bool = false,
    /// La fila de esta sesión ya existe en la base.
    session_created: bool = false,
    /// Mensajes de `messages` que ya están en la base (los siguientes son
    /// los que el próximo guardado agrega).
    session_persisted: usize = 0,
    session_head_dirty: bool = false,
    prompt_history_dirty: bool = false,
    /// Guardado en vuelo (worker de fondo). Solo toca el store; todo su
    /// snapshot vive en su propio arena y el hilo UI puede seguir trabajando
    /// mientras SQLite hace el commit. NULO = nada pendiente.
    persist_job: ?*PersistJob = null,
    session_created_at_ms: i64 = 0,
    session_lock: ?session_history.Lock = null,
    /// Repintando una sesión restaurada: sin pacer ni frames intermedios.
    replaying: bool = false,
    /// Lista viva de tareas (`todo_write`) del turno actual.
    todos: []root.todo.Item = &.{},
    /// Caché de layout visual del composer (evita 3–4 pasadas O(N) por tecla).
    composer_layout_cache: visual_layout.ComposerLayoutCache = .{},
    /// Caché de tokens acumulados y presupuesto de contexto del footer.
    token_cache: TokenMetricsCache = .{},
    /// Caché de prefijo/columnas del menú slash preparado.
    slash_cache_hash: u64 = 0,
    slash_cache_len: usize = 0,
    slash_cache_valid: bool = false,
    /// Firma del último frame pintado en reposo (dirty-gating de `commitFrame`).
    idle_sig: IdleFrameSignature = .{},

    fn findGitBranch(alloc: std.mem.Allocator, start_dir: []const u8) ?[]u8 {
        const cur = start_dir;
        while (cur.len > 0) {
            var head_path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const direct_head = std.fmt.bufPrint(&head_path_buf, "{s}/.git/HEAD", .{cur}) catch break;
            var head_content = fsutil.readFileAlloc(alloc, direct_head) catch null;

            if (head_content == null) {
                var git_path_buf: [std.fs.max_path_bytes]u8 = undefined;
                const git_path = std.fmt.bufPrint(&git_path_buf, "{s}/.git", .{cur}) catch break;
                if (fsutil.readFileAlloc(alloc, git_path) catch null) |git_file| {
                    defer alloc.free(git_file);
                    const trimmed = std.mem.trim(u8, git_file, " \t\r\n");
                    const prefix = "gitdir:";
                    if (std.mem.startsWith(u8, trimmed, prefix)) {
                        const gitdir = std.mem.trim(u8, trimmed[prefix.len..], " \t\r\n");
                        var target_buf: [std.fs.max_path_bytes]u8 = undefined;
                        const target = if (std.fs.path.isAbsolute(gitdir))
                            gitdir
                        else
                            (std.fmt.bufPrint(&target_buf, "{s}/{s}", .{ cur, gitdir }) catch "");
                        if (target.len > 0) {
                            var real_head_buf: [std.fs.max_path_bytes]u8 = undefined;
                            const real_head_path = std.fmt.bufPrint(&real_head_buf, "{s}/HEAD", .{target}) catch "";
                            if (real_head_path.len > 0) {
                                head_content = fsutil.readFileAlloc(alloc, real_head_path) catch null;
                            }
                        }
                    }
                }
            }

            if (head_content) |head| {
                defer alloc.free(head);
                const ref = std.mem.trim(u8, head, " \n\r\t");
                const prefix = "ref: refs/heads/";
                if (std.mem.startsWith(u8, ref, prefix)) {
                    return alloc.dupe(u8, ref[prefix.len..]) catch null;
                } else if (ref.len > 0) {
                    return alloc.dupe(u8, ref[0..@min(ref.len, 7)]) catch null;
                }
            }

            // El statusline describe el proyecto abierto por el usuario. Si
            // este directorio no es un worktree, no tomar la rama del padre:
            // `/repo/subproyecto` mostraba la rama de otro proyecto.
            break;
        }
        return null;
    }

    pub fn init(alloc: std.mem.Allocator, opts: Options) !*ThriftyApp {
        const self = try alloc.create(ThriftyApp);
        var model: ?root.Model = opts.model;
        var det: ?*@import("../models/test_models.zig").DeterministicModel = null;
        if (model == null and opts.reply_values.len > 0) {
            var outputs: std.ArrayList(std.json.Value) = .empty;
            for (opts.reply_values) |rv| try outputs.append(alloc, rv);
            det = try root.models.test_models.DeterministicModel.init(alloc, .{ .outputs = outputs.items });
            model = det.?.interface();
        }
        if (model == null and opts.replies.len > 0) {
            var outputs: std.ArrayList(std.json.Value) = .empty;
            for (opts.replies) |reply| {
                const out = try root.models.test_models.makeOutput(
                    alloc,
                    reply,
                    .{ .array = std.json.Array.init(alloc) },
                    0.0,
                );
                try outputs.append(alloc, out);
            }
            det = try root.models.test_models.DeterministicModel.init(alloc, .{ .outputs = outputs.items });
            model = det.?.interface();
        }
        const is_too_small = opts.rows <= 4;
        const layout = if (is_too_small)
            types.Layout{
                .rows = opts.rows,
                .cols = opts.cols,
                .content_bottom = 0,
                .divider_top_row = 0,
                .input_row = 0,
                .divider_bottom_row = 0,
                .hint_row = 0,
            }
        else
            try terminal_mod.layoutFromSize(opts.rows, opts.cols, 4);
        self.* = .{
            .alloc = alloc,
            .opts = opts,
            .model = model,
            .det_model = det,
            .terminal_too_small = is_too_small,
            // El límite de FormatError es una opción documentada del arnés
            // (max_consecutive_format_errors); sin esta conexión el campo
            // quedaba siempre en su default y la opción se ignoraba.
            .format_error_limit = opts.format_error_limit,
            .confirm_mode = opts.confirm_mode,
            .full_access = opts.full_access,
            .show_thinking = opts.show_thinking,
            .multitask = opts.multitask,
            .shell = .{ .layout = layout },
        };
        if (self.opts.explicit_context_window == null and self.opts.context_window != null) {
            if (self.opts.model_name.len == 0 or root.models.context_windows.lookup(self.opts.model_name) != self.opts.context_window) {
                self.opts.explicit_context_window = self.opts.context_window;
            }
        }
        // Historial y preferencias ANTES del primer render: el tema guardado
        // tiene que pintar también el welcome header.
        if (opts.sessions_dir.len > 0) {
            self.sessions_dir = try alloc.dupe(u8, opts.sessions_dir);
            if (session_history.Store.open(alloc, self.sessions_dir)) |store| {
                self.history = store;
            } else |err| {
                self.history_error = err;
            }
        }
        if (opts.initial_theme_light) |light| applyThriftyTheme(light);
        self.loadInterfacePreferences();
        self.ib.reasoning.setListening(self.show_thinking);
        // Thrifty UX (post-entrega 6): system prompt del arnés como primer
        // mensaje de la conversación (protocolo mini-swe-agent: el modelo
        // responde con bash tool calls).
        if (opts.system_prompt.len > 0) {
            const sa = try alloc.create(std.heap.ArenaAllocator);
            sa.* = std.heap.ArenaAllocator.init(alloc);
            self.system_arena = sa;
            errdefer {
                sa.deinit();
                alloc.destroy(sa);
                self.system_arena = null;
            }
            const sys_alloc = sa.allocator();
            var sys_msg: std.json.ObjectMap = .empty;
            try sys_msg.put(sys_alloc, "role", .{ .string = "system" });
            try sys_msg.put(sys_alloc, "content", .{ .string = try sys_alloc.dupe(u8, opts.system_prompt) });
            try self.messages.append(alloc, .{ .object = sys_msg });
        }
        if (opts.initial_harness_note.len > 0) {
            self.pending_harness_note = try alloc.dupe(u8, opts.initial_harness_note);
        }
        // Thrifty UX (post-entrega 5): welcome header al estilo fx
        // (welcomeMessage): "𝒕hrifty vX · Run /help for commands" como
        // entrada class .welcome del transcript real. Con welcome_art, el
        // robot de Thrifty a la izquierda y la misma información a su lado.
        if (opts.welcome_art and opts.cols >= welcome_art_min_cols) {
            const welcome = try welcomeArtHeader(alloc, opts);
            defer alloc.free(welcome);
            try self.shell.writeTranscriptClassified(alloc, &self.metrics, welcome, true, .welcome);
        } else {
            const welcome = try std.fmt.allocPrint(
                alloc,
                "{s}𝒕hrifty{s}{s} v{s} · Run /help for commands{s}\n\n",
                .{
                    ui_render.subtitle_style,
                    ui_render.reset_style,
                    ui_render.dim_style,
                    build_options.app_version,
                    ui_render.reset_style,
                },
            );
            defer alloc.free(welcome);
            try self.shell.writeTranscriptClassified(alloc, &self.metrics, welcome, true, .welcome);
        }
        // Statusline (post-entrega 17): workspace del cwd + branch de git.
        if (opts.cwd.len > 0) {
            self.workspace_label = try alloc.dupe(u8, std.fs.path.basename(opts.cwd));
            self.git_branch = findGitBranch(alloc, opts.cwd);
        }
        var wake_pipe: [2]std.c.fd_t = .{ -1, -1 };
        if (std.c.pipe(&wake_pipe) == 0) {
            const o_nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
            for (wake_pipe) |fd| {
                _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
                const fl = std.c.fcntl(fd, std.c.F.GETFL);
                if (fl >= 0) _ = std.c.fcntl(fd, std.c.F.SETFL, fl | o_nonblock);
            }
            self.turn_wake_fds = wake_pipe;
        }
        // Catálogo de modelos para /model (verificado; ver context_windows).
        try self.buildModelCatalog();
        var id_buf: [session_history.id_len]u8 = undefined;
        session_history.newId(&id_buf);
        self.session_id = try alloc.dupe(u8, &id_buf);
        self.session_created_at_ms = io_mod.milliTimestamp();
        try self.applySessionCacheKey(self.model);
        if (self.history_error) |err| {
            const notice = try std.fmt.allocPrint(alloc, "historial de sesiones no disponible ({s}): esta sesión no se guardará", .{@errorName(err)});
            defer alloc.free(notice);
            try self.writeNotice(notice);
        }
        return self;
    }

    pub fn deinit(self: *ThriftyApp) void {
        // El worker referencia el store y el snapshot: se drena ANTES de
        // soltar cualquier memoria de la app.
        self.drainPersistJob();
        if (self.model) |m| m.releaseExplicitCache(self.alloc, false);
        self.dropPaintedAnswer();
        self.messages.deinit(self.alloc);
        self.resetStepArena();
        self.resetConversationArena();
        if (self.system_arena) |sa| {
            sa.deinit();
            self.alloc.destroy(sa);
            self.system_arena = null;
        }
        self.aux_calls.deinit(self.alloc);
        if (self.learned_window_model.len > 0) self.alloc.free(self.learned_window_model);
        self.shell.deinit(self.alloc);
        self.composer.deinit(self.alloc);
        self.frame.deinit(self.alloc);
        self.frame_delta.deinit(self.alloc);
        self.paste.deinit(self.alloc);
        for (self.steering_queue.items) |msg| self.alloc.free(msg);
        self.steering_queue.deinit(self.alloc);
        if (self.workspace_label.len > 0) self.alloc.free(self.workspace_label);
        if (self.git_branch) |g| self.alloc.free(g);
        for (self.query_arenas.items) |qa| {
            qa.deinit();
            self.alloc.destroy(qa);
        }
        self.query_arenas.deinit(self.alloc);
        self.detail.deinit(self.alloc);
        for (self.frame_rows_cache.items) |*c| self.alloc.free(c.text);
        self.frame_rows_cache.deinit(self.alloc);
        for (self.command_blocks.items) |*block| {
            self.alloc.free(block.cmd);
            self.alloc.free(block.output);
        }
        self.command_blocks.deinit(self.alloc);
        self.prepared_slash_menu.deinit(self.alloc);
        for (self.attached_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.attached_images.deinit(self.alloc);
        self.compaction_state.deinit(self.alloc);
        if (self.pending_harness_note) |note| self.alloc.free(note);
        self.answer_reflow_state.clear(self.alloc);
        self.undo.deinit(self.alloc);
        self.clearCurrentActivity();
        for (self.model_picker.effort_items.items) |item| self.alloc.free(item.id);
        self.model_picker.effort_items.deinit(self.alloc);
        self.model_picker.filtered_indices.deinit(self.alloc);
        for (self.model_items.items) |item| self.alloc.free(item.id);
        self.model_items.deinit(self.alloc);
        if (self.model_label_owned) |label| self.alloc.free(label);
        self.drainFileIndexJob(true);
        self.file_index.deinit(self.alloc);
        self.file_picker.results.deinit(self.alloc);
        if (self.session_lock) |*lock| lock.release();
        if (self.history) |*store| store.close(self.alloc);
        if (self.sessions_dir.len > 0) self.alloc.free(self.sessions_dir);
        if (self.session_id.len > 0) self.alloc.free(self.session_id);
        if (self.session_title) |title| self.alloc.free(title);
        self.clearSessionSummaries();
        self.session_summaries.deinit(self.alloc);
        self.session_picker.filtered_indices.deinit(self.alloc);
        self.composer_layout_cache.deinit(self.alloc);
        self.read_ledger.deinit(self.alloc);
        for (self.read_step_calls.items) |c| self.alloc.free(c);
        self.read_step_calls.deinit(self.alloc);
        self.resetExactChain();
        self.aiderResetConversation();
        self.aider_pending_errors.deinit(self.alloc);
        self.aider_map_hashes.deinit(self.alloc);
        self.aider_stubs.deinit(self.alloc);
        self.aider_user_call_lens.deinit(self.alloc);
        for (&self.turn_wake_fds) |*fd| {
            if (fd.* >= 0) {
                _ = std.c.close(fd.*);
                fd.* = -1;
            }
        }
        self.clearTodos();
        self.alloc.destroy(self);
    }

    pub fn clearTodos(self: *ThriftyApp) void {
        if (self.todos.len > 0) {
            root.todo.freeItems(self.alloc, self.todos);
            self.todos = &.{};
        }
    }

    pub fn replaceTodos(self: *ThriftyApp, items: []const root.todo.Item) !void {
        const duped = try root.todo.dupeItems(self.alloc, items);
        self.clearTodos();
        self.todos = duped;
    }

    pub fn todoPanelVisible(self: *const ThriftyApp) bool {
        if (self.todos.len == 0 or !self.show_tools) return false;
        if (self.stream.active) return true;
        return !root.todo.countItems(self.todos).allCompleted();
    }

    pub fn todosForTesting(self: *const ThriftyApp) []const root.todo.Item {
        return self.todos;
    }

    pub fn exitRequested(self: *const ThriftyApp) bool {
        return self.exit_flag;
    }

    pub fn stepsUsed(self: *const ThriftyApp) usize {
        return self.steps_used;
    }

    pub fn totalCost(self: *const ThriftyApp) f64 {
        return self.total_cost;
    }

    pub fn usageTurns(self: *const ThriftyApp) usize {
        return self.usage_turns;
    }

    /// Costo explícito de un turno (msg.extra.cost en el arnés real).
    pub fn registerTurnCost(self: *ThriftyApp, cost: f64) void {
        self.total_cost += cost;
        self.usage_turns += 1;
    }

    pub fn frameBytes(self: *const ThriftyApp) []const u8 {
        return self.frame.items;
    }

    pub fn lastUserEntryId(self: *const ThriftyApp) ?u32 {
        return self.last_user_entry;
    }

    /// Texto del transcript del runtime real (para contratos/tests).
    pub fn transcriptTextForTesting(self: *const ThriftyApp, alloc: std.mem.Allocator) ![]const u8 {
        return try alloc.dupe(u8, self.shell.transcript.items);
    }

    /// Texto vivo del composer (contratos del menú slash).
    pub fn composerTextForTesting(self: *const ThriftyApp) []const u8 {
        return self.composer.edit_state.input.items;
    }

    pub fn verboseForTesting(self: *const ThriftyApp) bool {
        return self.verbose;
    }

    pub fn showToolsForTesting(self: *const ThriftyApp) bool {
        return self.show_tools;
    }

    pub fn gitBranchForTesting(self: *const ThriftyApp) ?[]const u8 {
        return self.git_branch;
    }

    /// Contenido del último mensaje de usuario serializado: distingue texto
    /// plano de content-parts con imágenes (contratos del flujo multimodal).
    pub fn lastUserContentJsonForTesting(self: *const ThriftyApp, alloc: std.mem.Allocator) ![]const u8 {
        var index = self.messages.items.len;
        while (index > 0) {
            index -= 1;
            const msg = self.messages.items[index];
            if (msg != .object) continue;
            const role = msg.object.get("role") orelse continue;
            if (role != .string or !std.mem.eql(u8, role.string, "user")) continue;
            const content = msg.object.get("content") orelse
                return try alloc.dupe(u8, "");
            return try root.template.tojson(alloc, content);
        }
        return try alloc.dupe(u8, "");
    }

    /// Historial EXACTAMENTE como se manda al modelo (con las imágenes de
    /// turnos viejos ya podadas), serializado para contratos.
    pub fn queryMessagesJsonForTesting(self: *ThriftyApp, alloc: std.mem.Allocator) ![]const u8 {
        const pruned = try self.prunedMessagesForQuery(alloc);
        var array = std.json.Array.init(alloc);
        for (pruned) |msg| try array.append(msg);
        return try root.template.tojson(alloc, .{ .array = array });
    }

    /// Contrato del cierre conversacional: qué mensaje `FormatError` se acepta
    /// como respuesta final (sin tool calls) y cuál debe reintentarse.
    pub fn conversationalAnswerForTesting(msg: std.json.Value) ?[]const u8 {
        return conversationalAnswerOf(msg);
    }

    /// Contrato de la reparación de mojibake (texto truncado sin panic).
    pub fn repairMojibakeForTesting(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
        return repairMojibake(alloc, text);
    }

    /// Contrato del saneo terminal del texto del modelo.
    pub fn sanitizeAssistantTerminalTextForTesting(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
        return sanitizeAssistantTerminalText(alloc, text);
    }

    /// Contrato del replay visual de imágenes guardadas.
    pub fn restoredImagesFromContentForTesting(alloc: std.mem.Allocator, content: std.json.Value) ![]types.ImageAttachment {
        return restoredImagesFromContent(alloc, content);
    }

    /// Contrato del recorte de la observación que va al modelo.
    pub fn capModelOutputForTesting(alloc: std.mem.Allocator, text: []const u8, limit: usize) ![]const u8 {
        return capModelOutput(alloc, text, limit);
    }

    pub fn paintFrameForTesting(self: *ThriftyApp) !void {
        return self.paintFrame();
    }

    pub fn endTurnStreamForTesting(self: *ThriftyApp) void {
        self.endTurnStream();
    }

    /// Estado del menú de modelos/effort para contratos.
    pub fn modelPickerForTesting(self: *ThriftyApp) struct {
        open: bool,
        effort_stage: bool,
        index: usize,
        item_count: usize,
    } {
        const projection = self.modelMenuProjection();
        return .{
            .open = self.model_picker.open,
            .effort_stage = self.model_picker.stage == .effort,
            .index = self.model_picker.index,
            .item_count = projection.filteredItemCount(),
        };
    }

    /// Id resaltado en el menú (modelo en la 1ª etapa, nivel en la 2ª).
    pub fn modelPickerSelectionForTesting(self: *ThriftyApp) []const u8 {
        const projection = self.modelMenuProjection();
        const item = projection.itemAt(self.model_picker.index) orelse return "";
        return item.id;
    }

    pub fn callbacks(self: *ThriftyApp, should_exit: *bool) event_loop.EventLoopCallbacks {
        self.should_exit = should_exit;
        return .{
            .ctx = self,
            .collect_facts = collectFacts,
            .next_collected_byte = nextCollectedByte,
            .handle_byte = handleByte,
            .settle_delivery_epoch = settleEpoch,
            .commit_frame = commitFrame,
            .poll_timeout_ms = pollTimeout,
        };
    }

    /// Con un resize asentándose o la sonda en vuelo, el event loop despierta
    /// a tiempo para repintar (sin esto esperaba hasta 100 ms de más).
    fn wakeTurnWait(self: *ThriftyApp) void {
        if (self.turn_wake_fds[1] >= 0) {
            const one: [1]u8 = .{1};
            _ = std.c.write(self.turn_wake_fds[1], &one, 1);
        }
    }

    fn drainTurnWakePipe(self: *ThriftyApp) void {
        if (self.turn_wake_fds[0] < 0) return;
        var scratch: [64]u8 = undefined;
        while (true) {
            const n = std.c.read(self.turn_wake_fds[0], &scratch, scratch.len);
            if (n <= 0) break;
        }
    }

    fn waitTurnWordOrInput(self: *ThriftyApp, word: *std.atomic.Value(u32), seen: u32, default_ms: u64) void {
        if (word.load(.acquire) != seen) return;
        var timeout_ms = self.turnRepaintMs(default_ms);
        if (self.decoder.stage != 0 or self.hasHeldEscapes()) {
            timeout_ms = @min(timeout_ms, @as(u64, @intCast(idle_escape_timeout_ms)));
        }
        if (self.opts.cancel_hook != null or self.turn_wake_fds[0] < 0) {
            waitWord(word, seen, timeout_ms);
            return;
        }
        // Drena cualquier marca de un paso anterior antes de volver a comprobar
        // `word != seen` para no hacer spin en 0 ms ni perder un wake en carrera.
        self.drainTurnWakePipe();
        if (word.load(.acquire) != seen) return;
        if (resize_signal.wakeReadFd()) |rfd| {
            var fds3 = [_]std.posix.pollfd{
                .{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = self.turn_wake_fds[0], .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = rfd, .events = std.posix.POLL.IN, .revents = 0 },
            };
            _ = std.posix.poll(&fds3, @intCast(@min(timeout_ms, std.math.maxInt(i32)))) catch {};
            if ((fds3[1].revents & std.posix.POLL.IN) != 0) self.drainTurnWakePipe();
            if ((fds3[2].revents & std.posix.POLL.IN) != 0) resize_signal.drainWakePipe();
            return;
        }
        var fds = [_]std.posix.pollfd{
            .{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = self.turn_wake_fds[0], .events = std.posix.POLL.IN, .revents = 0 },
        };
        _ = std.posix.poll(&fds, @intCast(@min(timeout_ms, std.math.maxInt(i32)))) catch {};
        if ((fds[1].revents & std.posix.POLL.IN) != 0) self.drainTurnWakePipe();
    }

    /// Espera entre dos frames de un turno (comando, modelo, grupo): con un
    /// resize asentándose o la sonda en vuelo, corta (R2). La respuesta de
    /// la sonda llega en 1 ms y se lee en el pase siguiente: con 90-120 ms
    /// de espera vencía antes de leerse y el resize se repintaba con el
    /// modelo, no con la medida.
    fn turnRepaintMs(self: *const ThriftyApp, default_ms: u64) u64 {
        const in_flight = self.resize_probe_state == .awaiting or self.resize_grid.active;
        // Con el visor abierto o la pantalla de 4 filas el resize espera (no
        // se mide ni se repinta): el tick de siempre.
        const waits = self.detail.open or self.terminal_too_small or self.shell.layout.rows <= 4;
        if (!in_flight and (self.resize_seen == 0 or waits)) return default_ms;
        const now = io_mod.milliTimestamp();
        var t: i64 = @intCast(default_ms);
        if (self.resize_settle_at_ms > now) {
            t = @min(t, self.resize_settle_at_ms - now + 1);
        } else {
            t = @min(t, turn_probe_wait_ms);
        }
        return @intCast(@max(t, 1));
    }

    fn pollTimeout(ctx: *anyopaque, default_ms: i32) i32 {
        const self: *ThriftyApp = @ptrCast(@alignCast(ctx));
        const now = io_mod.milliTimestamp();
        var urgent = false;
        var t: i64 = default_ms;
        if (self.resize_seen > 0 and self.resize_settle_at_ms > now) {
            t = @min(t, self.resize_settle_at_ms - now + 1);
            urgent = true;
        }
        if (self.resize_probe_state == .awaiting or self.resize_probe.interceptsInput() or self.resize_grid.active) {
            t = @min(t, 20);
            urgent = true;
        }
        if (self.resize_seen > 0) urgent = true;
        if (self.decoder.stage != 0 or self.hasHeldEscapes()) {
            t = @min(t, idle_escape_timeout_ms);
            urgent = true;
        }
        if (!urgent and default_ms >= 100 and !self.isProcessActive()) {
            const r = grepy_runtime.getCurrent();
            const grepy_busy = if (r) |rt| rt.refreshing.load(.acquire) != 0 else false;
            if (!grepy_busy) {
                if (self.cancel_armed) {
                    if (self.cancel_armed_at_ms) |armed_at| {
                        const rem = 3_000 - (now - armed_at);
                        if (rem > 0) return @intCast(@min(rem + 25, 1_000));
                    }
                }
                if (self.session_picker.open) return 200;
                return 200;
            }
        }
        return @intCast(@max(@min(t, @as(i64, default_ms)), 1));
    }

    fn handleByte(ctx: *anyopaque, byte: u8) anyerror!void {
        const self: *ThriftyApp = @ptrCast(@alignCast(ctx));
        self.in_delivery_burst = true;
        try self.ingestByte(byte);
    }

    fn requestExit(self: *ThriftyApp) void {
        self.exit_flag = true;
        if (self.should_exit) |p| p.* = true;
    }

    // ---------- entrada: decoder verbatim → composer real ----------

    pub fn ingestByte(self: *ThriftyApp, byte: u8) anyerror!void {
        // Lo que una sonda vencida soltó (ver nextCollectedByte) ya pasó
        // por ella: va directo al decoder.
        if (self.probe_released_in_flight) {
            self.probe_released_in_flight = false;
            return self.ingestDecoded(byte);
        }
        // Con la sonda del resize en vuelo, sus respuestas (el tamaño de la
        // grilla y el caret) no son teclas: se quedan; lo demás sigue igual.
        try self.routeProbeByte(byte, self, ingestDecodedThunk);
    }

    fn ingestDecodedThunk(self: *ThriftyApp, byte: u8) anyerror!void {
        return self.ingestDecoded(byte);
    }

    /// Un byte de entrada: una respuesta de XTVERSION tardía se traga (ver
    /// late_xtversion); el resto sigue a las sondas del resize.
    fn routeProbeByte(self: *ThriftyApp, byte: u8, ctx: anytype, comptime emit: fn (@TypeOf(ctx), u8) anyerror!void) anyerror!void {
        const lx = &self.late_xtversion;
        switch (lx.state) {
            .none => {
                // El decoder ya tiene el ESC (etapa 1): «ESC P» le llega
                // entero (lo ignora) y se mira lo que sigue.
                if (byte == 'P' and self.decoder.stage == 1 and !self.resize_grid.active and !self.resize_probe.interceptsInput()) {
                    lx.state = .saw_esc_p;
                }
            },
            .saw_esc_p => {
                if (byte == '>') {
                    lx.state = .saw_gt;
                    return;
                }
                lx.state = .none;
            },
            .saw_gt => {
                if (byte == '|') {
                    lx.state = .in_reply;
                    lx.name_len = 0;
                    lx.held = 0;
                    return;
                }
                lx.state = .none;
                try self.routeProbeLayers('>', ctx, emit);
            },
            .in_reply, .in_reply_esc => {
                lx.held += 1;
                const done = byte == 0x07 or (lx.state == .in_reply_esc and byte == '\\');
                if (done or lx.held > 96) {
                    lx.state = .none;
                    if (done) self.noteLateXtversion(lx.name[0..lx.name_len]);
                    return;
                }
                if (byte == 0x1b) {
                    lx.state = .in_reply_esc;
                    return;
                }
                lx.state = .in_reply;
                if (lx.name_len < lx.name.len) {
                    lx.name[lx.name_len] = byte;
                    lx.name_len += 1;
                }
                return;
            },
        }
        try self.routeProbeLayers(byte, ctx, emit);
    }

    /// Un nombre de XTVERSION que llegó tarde: si el terminal seguía sin
    /// modelo, ahora lo tiene (lo mismo que habría decidido el arranque).
    fn noteLateXtversion(self: *ThriftyApp, name: []const u8) void {
        if (self.opts.tmux or self.opts.terminal != .unknown) return;
        if (resize_model.kindFromXtversion(name)) |kind| self.opts.terminal = kind;
    }

    /// Las sondas del resize en vuelo: lo que es respuesta del terminal se
    /// queda (primero la del tamaño de la grilla, después la del caret: el
    /// terminal contesta en orden); el resto sale por `emit`.
    fn routeProbeLayers(self: *ThriftyApp, byte: u8, ctx: anytype, comptime emit: fn (@TypeOf(ctx), u8) anyerror!void) anyerror!void {
        if (self.resize_grid.active or self.resize_probe.interceptsInput()) self.probe_byte_at_ms = io_mod.milliTimestamp();
        if (self.resize_grid.active) {
            var tmp: [48]u8 = undefined;
            switch (self.resize_grid.feed(byte, &tmp)) {
                .pending => return,
                .done => |size| {
                    self.resize_grid_rows = size.rows;
                    self.resize_grid_cols = size.cols;
                    return;
                },
                .forward => |f| {
                    for (f) |fb| try self.routeCaretProbeByte(fb, ctx, emit);
                    return;
                },
            }
        }
        try self.routeCaretProbeByte(byte, ctx, emit);
    }

    fn routeCaretProbeByte(self: *ThriftyApp, byte: u8, ctx: anytype, comptime emit: fn (@TypeOf(ctx), u8) anyerror!void) anyerror!void {
        if (self.resize_probe.interceptsInput()) {
            switch (self.resize_probe.feed(byte)) {
                .pending, .late_response => {},
                .position => |p| self.noteResizeMeasurement(p),
                .forward => |f| for (f.slice()) |fb| try emit(ctx, fb),
            }
            return;
        }
        try emit(ctx, byte);
    }

    /// Los ESC que las sondas retienen SOLOS (sin '[' detrás) como posible
    /// principio de su respuesta, en orden: el terminal escribe cada
    /// respuesta entera de una vez (su ESC llega con el '[' en la misma
    /// lectura), así que al final de una lectura, o pasado el tiempo de un
    /// Esc, son teclas del usuario y vuelven a la entrada. Antes quedaban
    /// retenidos hasta la respuesta (y se perdían con ella) o, si la sonda
    /// vencía, se tiraban; un Esc seguido de una tecla al rato se leía
    /// como Alt+tecla. Primero lo del caret (bytes más viejos: la grilla se
    /// los pasó) y después lo de la grilla, si el caret no retiene nada.
    fn hasHeldEscapes(self: *const ThriftyApp) bool {
        const caret = &self.resize_probe;
        if (caret.pending_response_len == 0 and caret.candidate_len > 0 and caret.candidate_len <= 2) {
            var only_esc = true;
            for (caret.candidate[0..caret.candidate_len]) |b| {
                if (b != 0x1b) only_esc = false;
            }
            if (only_esc) return true;
        }
        const caret_empty = caret.pending_response_len == 0 and caret.candidate_len == 0;
        return caret_empty and self.resize_grid.holdsOnlyEscapes();
    }

    fn takeHeldEscapes(self: *ThriftyApp, out: *[4]u8) []const u8 {
        var n: usize = 0;
        const caret = &self.resize_probe;
        if (caret.pending_response_len == 0 and caret.candidate_len > 0 and caret.candidate_len <= 2) {
            var only_esc = true;
            for (caret.candidate[0..caret.candidate_len]) |b| {
                if (b != 0x1b) only_esc = false;
            }
            if (only_esc) {
                for (caret.candidate[0..caret.candidate_len]) |b| {
                    out[n] = b;
                    n += 1;
                }
                caret.candidate_len = 0;
            }
        }
        const caret_empty = caret.pending_response_len == 0 and caret.candidate_len == 0;
        if (caret_empty and self.resize_grid.holdsOnlyEscapes() and self.resize_grid.len + n <= out.len) {
            for (self.resize_grid.buf[0..self.resize_grid.len]) |b| {
                out[n] = b;
                n += 1;
            }
            self.resize_grid.len = 0;
        }
        return out[0..n];
    }

    /// Lo que las sondas soltaron al vencer, de a un byte y en orden: lo
    /// que retenía el caret (fx) y después los ESC solos de la grilla.
    fn takeProbeReleasedByte(self: *ThriftyApp) ?u8 {
        if (self.resize_probe.takeDeferredByte()) |b| {
            _ = self.resize_probe.consumeDeferredInputDispatch();
            return b;
        }
        if (self.probe_released_len == 0) return null;
        const b = self.probe_released[0];
        std.mem.copyForwards(u8, self.probe_released[0 .. self.probe_released_len - 1], self.probe_released[1..self.probe_released_len]);
        self.probe_released_len -= 1;
        return b;
    }

    fn queueProbeReleased(self: *ThriftyApp, bytes: []const u8) void {
        for (bytes) |b| {
            if (self.probe_released_len == self.probe_released.len) return;
            self.probe_released[self.probe_released_len] = b;
            self.probe_released_len += 1;
        }
    }

    /// La respuesta del tamaño de la grilla no llegó: lo retenido son
    /// trozos de ella y se tiran, salvo un ESC solo (del usuario), que
    /// vuelve a la entrada.
    fn expireGridReply(self: *ThriftyApp) void {
        const only_esc = self.resize_grid.holdsOnlyEscapes();
        var tmp: [48]u8 = undefined;
        const held = self.resize_grid.expire(&tmp);
        if (only_esc) self.queueProbeReleased(held);
    }

    /// Hay bytes que las sondas soltaron y nadie leyó todavía.
    fn hasProbeReleased(self: *const ThriftyApp) bool {
        return self.probe_released_len > 0 or self.resize_probe.deferred_start < self.resize_probe.deferred_len;
    }

    fn ingestDecoded(self: *ThriftyApp, byte: u8) anyerror!void {
        const ingress = self.decoder.feed(byte, .{
            .now_ms = io_mod.milliTimestamp(),
            .paste_active = self.paste.active(),
            .cancel_pending = false,
        });
        if (ingress.event) |event| try self.routeEvent(event);
        if (ingress.replay_byte_after_routing) |replay| try self.ingestDecoded(replay);
    }

    fn routeEvent(self: *ThriftyApp, event: input_action.TerminalInputEvent) anyerror!void {
        switch (event) {
            .paste_byte => |byte| try self.ingestPasteByte(byte),
            .raw => |raw| {
                // Bytes de control con shortcut del composer adjunto (fx
                // shortcuts.fromControlByte): Ctrl+A/E/B/F/W/U/D/Y/_...
                // LF (0x0a) sigue siendo submit como en el cascaron original.
                if (raw.composer_shortcut) |sc| {
                    if (raw.byte != 0x0a) return self.applyShortcut(sc);
                }
                try self.applyRawByte(raw.byte);
            },
            .action => |decoded| try self.applyAction(decoded.action),
        }
    }

    fn routeRemappedByte(self: *ThriftyApp, byte: u8) anyerror!void {
        if (escape_parser.controlByteFeatureAction(byte)) |action| {
            return self.applyAction(action);
        }
        return self.routeEvent(.{
            .raw = .{ .byte = byte, .composer_shortcut = shortcuts.fromControlByte(byte) },
        });
    }

    fn postEditReconcile(self: *ThriftyApp) void {
        self.composer.picker.reconcileInlinePickerAfterEdit(&self.composer.edit_state);
        self.file_picker.dismissed = false;
        self.refreshFileResults();
    }

    fn switchThriftyTheme(self: *ThriftyApp, light: bool) void {
        const previous = shared_theme.current();
        applyThriftyTheme(light);
        const next = shared_theme.current();
        self.shell.retintEntriesForTheme(self.alloc, previous, next) catch {};
        self.invalidateFrameRowsCache();
        if (self.answer_reflow_state.active() and !self.answer_writing) {
            const saved_cols = self.answer_reflow_state.cols;
            self.answer_reflow_state.cols = 0;
            self.reflowAnswer() catch {
                if (self.answer_reflow_state.active() and self.answer_reflow_state.cols == 0) {
                    self.answer_reflow_state.cols = saved_cols;
                }
            };
        }
    }

    fn isCtrlCPending(self: *const ThriftyApp) bool {
        if (!self.cancel_armed) return false;
        const armed_at = self.cancel_armed_at_ms orelse return false;
        return io_mod.milliTimestamp() - armed_at <= 3_000;
    }

    fn handleCtrlC(self: *ThriftyApp) void {
        if (self.session_picker.open) {
            self.closeSessionPicker() catch {};
        } else if (self.filePickerActive()) {
            self.file_picker.dismissed = true;
            self.file_picker.results.clearRetainingCapacity();
            self.text_scalar_state = .{};
        } else if (self.model_picker.open) {
            self.closeModelPicker();
        } else if (self.slashMenuActive()) {
            self.composer.picker.dismissInlinePicker(.slash);
            self.text_scalar_state = .{};
        } else if (self.composer.edit_state.input.items.len == 0) {
            self.requestExit();
        } else {
            const now = io_mod.milliTimestamp();
            const armed_at = self.cancel_armed_at_ms orelse now - 100_000;
            if (self.cancel_armed and now - armed_at <= 3_000) {
                self.composer.edit_state.setText(self.alloc, "") catch {};
                self.postEditReconcile();
                self.requestExit();
                return;
            }
            self.cancel_armed = true;
            self.cancel_armed_at_ms = now;
            const row = std.fmt.allocPrint(
                self.alloc,
                "{s}press ctrl+c again to exit (the draft stays until you exit){s}\n",
                .{ ui_render.dim_style, ui_render.reset_style },
            ) catch return;
            defer self.alloc.free(row);
            self.shell.writeTranscriptClassified(self.alloc, &self.metrics, row, true, .turn_cancellation) catch {};
        }
    }

    fn navigateVertical(self: *ThriftyApp, delta: i32) !void {
        const text = self.composer.edit_state.input.items;
        const cursor = self.composer.edit_state.cursor;
        if (delta < 0) {
            const cur_line_start = text_boundaries.logicalLineStart(text, cursor);
            if (cur_line_start > 0) {
                const prev_line_end = cur_line_start - 1;
                const prev_line_start = text_boundaries.logicalLineStart(text, prev_line_end);
                const col = display_width.visibleWidth(text[cur_line_start..cursor]);
                const target_rel = display_width.prefixByWidth(text[prev_line_start..prev_line_end], col).len;
                _ = self.composer.edit_state.moveCursorTo(prev_line_start + target_rel, false);
                return;
            }
            try self.navigateComposerHistory(-1);
        } else if (delta > 0) {
            const cur_line_end = text_boundaries.logicalLineEnd(text, cursor);
            if (cur_line_end < text.len) {
                const next_line_start = cur_line_end + 1;
                const next_line_end = text_boundaries.logicalLineEnd(text, next_line_start);
                const cur_line_start = text_boundaries.logicalLineStart(text, cursor);
                const col = display_width.visibleWidth(text[cur_line_start..cursor]);
                const target_rel = display_width.prefixByWidth(text[next_line_start..next_line_end], col).len;
                _ = self.composer.edit_state.moveCursorTo(next_line_start + target_rel, false);
                return;
            }
            try self.navigateComposerHistory(1);
        }
    }

    fn applyRawByte(self: *ThriftyApp, byte: u8) anyerror!void {
        if (self.detail.open) {
            if (byte == '[' or byte == 'p') {
                try self.navigateDetailBlock(-1);
                return;
            } else if (byte == ']' or byte == 'n') {
                try self.navigateDetailBlock(1);
                return;
            } else if (byte == 'q') {
                try self.toggleCommandDetail();
                return;
            }
        }
        switch (byte) {
            '\r', '\n' => {
                self.text_scalar_state = .{};
                try self.submitLine();
            },
            0x03 => {
                self.text_scalar_state = .{};
                self.handleCtrlC();
            },
            // Tab: completa el archivo del picker @ o el comando del slash (fx).
            '\t' => {
                self.text_scalar_state = .{};
                if (self.session_picker.open) {
                    try self.toggleSessionScope();
                } else if (self.model_picker.open) {
                    self.cycleModelProvider();
                } else if (self.filePickerActive()) {
                    try self.insertFileSelection();
                } else {
                    try self.completeSlashSelection();
                }
            },
            0x7f => {
                self.text_scalar_state = .{};
                self.resetSessionSelection();
                self.resetModelSelection();
                _ = self.composer.deletionState(null).delete(self.alloc, .character_left, .clear);
                self.postEditReconcile();
            },
            // Ctrl+V (0x16 / Kitty ESC[118;5u): pega imagen del portapapeles en
            // el área de prompts tanto en reposo como con tarea activa.
            0x16 => {
                self.text_scalar_state = .{};
                self.resetSessionSelection();
                self.resetModelSelection();
                try self.pasteImageFromClipboard();
            },
            0x1a => try self.suspendToShell(),
            else => if (byte >= 0x20) {
                self.resetSessionSelection();
                self.resetModelSelection();
                const trans = text_scalar.advance(self.text_scalar_state, .composer, byte);
                self.text_scalar_state = trans.next;
                if (trans.step.scalar) |s| {
                    try self.composer.insertionState().insertSlice(self.alloc, s.slice(), .clear);
                    self.postEditReconcile();
                }
            },
        }
    }

    /// Suspender sólo en reposo (decisión de producto): durante un turno el
    /// comando en vuelo quedaría sin dueño y sin su timeout real.
    fn suspendToShell(self: *ThriftyApp) anyerror!void {
        const jc = self.opts.job_control orelse return;
        if (self.stream.active) return;
        self.prepareInlineExit();
        jc.suspend_now(jc.ctx);
        self.probeAndApplyTerminalSize();
        self.inline_pending_reconcile = true;
        self.invalidateFrameRowsCache();
        try self.paintFrame();
    }

    /// Resultados del menú slash para el composer actual (comandos + skills;
    /// aquí no hay skills registradas, así que son solo comandos).
    fn slashCompletionCount(self: *ThriftyApp) usize {
        const prefix = input_presentation.slashInputPrefix(
            self.slash_registry,
            self.composer.edit_state.input.items,
        );
        if (prefix.len == 0) return 0;
        return picker_presentation.mixedSlashCompletionCount(self.slash_registry, prefix, &.{});
    }

    fn slashMenuActive(self: *ThriftyApp) bool {
        if (self.composer.picker.isInlinePickerSuppressed(.slash)) return false;
        const trigger = self.composer.picker.inlinePickerTriggerKind(&self.composer.edit_state);
        if (trigger == null or trigger.? != .slash) return false;
        return self.slashCompletionCount() > 0;
    }

    fn moveSlashSelection(self: *ThriftyApp, delta: i32) void {
        const count = self.slashCompletionCount();
        if (count == 0) return;
        const count_i: i32 = @intCast(count);
        var index: i32 = @intCast(self.composer.picker.slash_completion_index % count);
        index += delta;
        if (index < 0) index = count_i - 1;
        if (index >= count_i) index = 0;
        self.composer.picker.slash_completion_index = @intCast(index);
        self.composer.picker.slash_completion_window_start =
            picker_presentation.updateEdgeScrollPickerWindowStart(
                self.composer.picker.slash_completion_window_start,
                count,
                @intCast(index),
                @max(@as(u16, 1), self.shell.layout.rows -| 8),
            );
    }

    /// Tab: sustituye el prefijo por el comando seleccionado del menú.
    fn completeSlashSelection(self: *ThriftyApp) !void {
        if (!self.slashMenuActive()) return;
        const prefix = input_presentation.slashInputPrefix(
            self.slash_registry,
            self.composer.edit_state.input.items,
        );
        const count = self.slashCompletionCount();
        const selected = self.composer.picker.slash_completion_index % count;
        const completion = command_specs.nthSlashCompletion(self.slash_registry, prefix, selected) orelse return;
        // Varios aciertos por subcadena siguen LISTÁNDOSE (fx), pero enter
        // no elige uno por nós: sólo completa un prefijo real o un acierto único.
        if (count > 1 and !std.mem.startsWith(u8, completion, prefix)) return;
        const spec = self.slash_registry.lookup(completion);
        if (spec != null and spec.?.has_args) {
            const completed = try std.fmt.allocPrint(self.alloc, "{s} ", .{completion});
            defer self.alloc.free(completed);
            try self.composer.edit_state.setText(self.alloc, completed);
        } else {
            try self.composer.edit_state.setText(self.alloc, completion);
        }
        self.composer.picker.slash_completion_index = 0;
        self.composer.picker.slash_completion_window_start = 0;
        self.composer.picker.reconcileInlinePickerAfterEdit(&self.composer.edit_state);
    }

    /// Acciones del decoder → edición real del composer (fx): flechas,
    /// historial ↑/↓, borrado por palabra/línea, insert, yank/undo.
    fn applyAction(self: *ThriftyApp, action: input_action.Action) anyerror!void {
        switch (action) {
            // fx: esc cierra el menú slash antes de armar cancelación.
            .escape => {
                if (self.detail.open) {
                    self.closeCommandDetail();
                } else if (self.session_picker.open) {
                    try self.closeSessionPicker();
                } else if (self.filePickerActive()) {
                    self.file_picker.dismissed = true;
                    self.file_picker.results.clearRetainingCapacity();
                    self.text_scalar_state = .{};
                } else if (self.model_picker.open) {
                    self.closeModelPicker();
                } else if (self.slashMenuActive()) {
                    self.composer.picker.dismissInlinePicker(.slash);
                    self.text_scalar_state = .{};
                }
            },
            // fx: ctrl+o (control byte 15 → toggle_full_transcript) abre el
            // detalle completo del último comando.
            .toggle_full_transcript => try self.toggleCommandDetail(),
            .open_all_sessions => try self.openSessionPicker(),
            .open_model_catalog => try self.openModelPicker(),
            .paste_start => self.paste.begin(
                .composer,
                paste_framing.default_input_limits.forOwner(.composer),
            ),
            .remapped_byte => |byte| try self.routeRemappedByte(byte),
            // Con el menú slash abierto, ↑/↓ mueven la selección (fx); si no,
            // recorren filas visuales / historial del composer.
            .history_up, .cursor_up => {
                if (self.session_picker.open) {
                    self.moveSessionSelection(-1);
                } else if (self.filePickerActive()) {
                    self.moveFileSelection(-1);
                } else if (self.model_picker.open) {
                    self.moveModelSelection(-1);
                } else if (self.slashMenuActive()) self.moveSlashSelection(-1) else self.navigateVertical(-1) catch {};
            },
            .history_down, .cursor_down => {
                if (self.session_picker.open) {
                    self.moveSessionSelection(1);
                } else if (self.filePickerActive()) {
                    self.moveFileSelection(1);
                } else if (self.model_picker.open) {
                    self.moveModelSelection(1);
                } else if (self.slashMenuActive()) self.moveSlashSelection(1) else self.navigateVertical(1) catch {};
            },
            .cursor_left => {
                if (self.detail.open) try self.navigateDetailBlock(-1) else _ = self.composer.moveInputCursor(.{ .kind = .character_left });
            },
            .cursor_right => {
                if (self.detail.open) try self.navigateDetailBlock(1) else _ = self.composer.moveInputCursor(.{ .kind = .character_right });
            },
            .word_left => _ = self.composer.moveInputCursor(.{ .kind = .word_left }),
            .word_right => _ = self.composer.moveInputCursor(.{ .kind = .word_right }),
            .home => _ = self.composer.moveInputCursor(.{ .kind = .line_start }),
            .end => _ = self.composer.moveInputCursor(.{ .kind = .line_end }),
            .page_up => {
                if (self.detail.open) try self.scrollDetail(-1) else _ = self.composer.moveInputCursor(.{ .kind = .page_up });
            },
            .page_down => {
                if (self.detail.open) try self.scrollDetail(1) else _ = self.composer.moveInputCursor(.{ .kind = .page_down });
            },
            .delete_next => {
                _ = self.composer.deletionState(null).delete(self.alloc, .character_right, .clear);
                self.postEditReconcile();
            },
            .delete_word_left => {
                _ = self.composer.deletionState(null).delete(self.alloc, .word_left, .clear);
                self.postEditReconcile();
            },
            .delete_word_right => {
                _ = self.composer.deletionState(null).delete(self.alloc, .word_right, .clear);
                self.postEditReconcile();
            },
            .delete_to_line_start => {
                _ = try self.composer.killRingState(null).delete(self.alloc, .line_start);
                self.postEditReconcile();
            },
            .delete_to_line_end => {
                _ = try self.composer.killRingState(null).delete(self.alloc, .line_end);
                self.postEditReconcile();
            },
            .clear_line => {
                _ = try self.composer.killRingState(null).delete(self.alloc, .line_start);
                _ = try self.composer.killRingState(null).delete(self.alloc, .line_end);
                self.postEditReconcile();
            },
            .insert_newline => try self.composer.insertionState().insertSlice(self.alloc, "\n", .clear),
            .composer_shortcut => |sc| try self.applyShortcut(sc),
            else => {},
        }
    }

    fn applyShortcut(self: *ThriftyApp, sc: input_action.ShortcutAction) anyerror!void {
        self.text_scalar_state = .{};
        switch (sc) {
            .move => |intent| _ = self.composer.moveInputCursor(intent),
            .delete_backward => {
                _ = self.composer.deletionState(null).delete(self.alloc, .character_left, .clear);
                self.postEditReconcile();
            },
            .delete_forward => {
                _ = self.composer.deletionState(null).delete(self.alloc, .character_right, .clear);
                self.postEditReconcile();
            },
            .delete_word_left => {
                _ = self.composer.deletionState(null).delete(self.alloc, .word_left, .clear);
                self.postEditReconcile();
            },
            .delete_word_right => {
                _ = self.composer.deletionState(null).delete(self.alloc, .word_right, .clear);
                self.postEditReconcile();
            },
            .delete_whitespace_word_left => {
                _ = try self.composer.killRingState(null).delete(self.alloc, .whitespace_word_left);
                self.postEditReconcile();
            },
            .delete_to_line_start => {
                _ = try self.composer.killRingState(null).delete(self.alloc, .line_start);
                self.postEditReconcile();
            },
            .delete_to_line_end => {
                _ = try self.composer.killRingState(null).delete(self.alloc, .line_end);
                self.postEditReconcile();
            },
            .yank => {
                _ = try self.composer.killRingState(null).yank(self.alloc, 1, std.math.maxInt(usize));
                self.postEditReconcile();
            },
            .undo => {
                _ = try self.composer.undoState().undo(self.alloc);
                self.postEditReconcile();
            },
            .redo => {
                _ = try self.composer.undoState().redo(self.alloc);
                self.postEditReconcile();
            },
            .history_next => self.navigateVertical(1) catch {},
            .redraw => {
                self.invalidateFrameRowsCache();
                self.inline_pending_reconcile = true;
                try self.paintFrame();
            },
            .insert_newline => try self.composer.insertionState().insertSlice(self.alloc, "\n", .clear),
            else => {},
        }
    }

    /// Recall del historial del composer (fx composer_history.navigate).
    fn navigateComposerHistory(self: *ThriftyApp, delta: i32) anyerror!void {
        _ = try self.composer.composer_history.navigate(
            self.alloc,
            delta,
            .{
                .edit = &self.composer.edit_state,
                .entities = &self.composer.entities,
                .picker = &self.composer.picker,
                .vertical_navigation = &self.composer.vertical_navigation,
                .input_limit_rejection = &self.composer.input_limit_rejection,
                .images = null,
            },
            1,
            std.math.maxInt(usize),
        );
    }

    fn ingestPasteByte(self: *ThriftyApp, byte: u8) anyerror!void {
        try self.paste.consumeByte(self.alloc, byte);
        if (!self.in_delivery_burst) {
            try self.settlePasteDelivery();
        }
    }

    fn settlePasteDelivery(self: *ThriftyApp) anyerror!void {
        switch (self.paste.settleDeliveryEpoch()) {
            .none => {},
            .finish => {
                if (self.paste.confirmedOverflowBytes() > 0) {
                    self.paste.resetWithTrace(.{ .input_limit = .composer });
                    self.writeNotice("paste dropped: exceeds 8 MiB limit") catch {};
                    return;
                }
                self.paste.beginHandling();
                var norm: std.ArrayList(u8) = .empty;
                defer norm.deinit(self.alloc);
                const raw = self.paste.buffer.items;
                var idx: usize = 0;
                while (idx < raw.len) {
                    if (raw[idx] == '\r') {
                        try norm.append(self.alloc, '\n');
                        if (idx + 1 < raw.len and raw[idx + 1] == '\n') {
                            idx += 2;
                        } else {
                            idx += 1;
                        }
                    } else {
                        try norm.append(self.alloc, raw[idx]);
                        idx += 1;
                    }
                }
                if (!std.unicode.utf8ValidateSlice(norm.items)) {
                    self.paste.resetWithTrace(.invalid_utf8);
                    self.writeNotice(ui_messages.pasteInvalidUtf8(ui_messages.classifyLocale(self.opts.ui_locale))) catch {};
                    return;
                }
                if (norm.items.len == 0) {
                    self.paste.finishHandled();
                    if (self.opts.clipboard_capture != null or std.c.isatty(0) != 0) {
                        if (self.captureClipboardImage()) |captured_val| {
                            var captured = captured_val;
                            defer captured.deinit(self.alloc);
                            self.attachImage(&captured) catch {};
                        } else |_| {}
                    }
                    return;
                }
                const trimmed_paste = std.mem.trim(u8, norm.items, " \t\r\n");
                if (trimmed_paste.len > 0 and std.mem.indexOfScalar(u8, trimmed_paste, '\n') == null) {
                    const maybe_path = normalizeImagePath(self.alloc, self.opts.home, trimmed_paste) catch null;
                    if (maybe_path) |p| {
                        defer self.alloc.free(p);
                        if (isImageExtension(p) and fsutil.fileExists(self.alloc, p)) {
                            self.paste.finishHandled();
                            self.attachImagePath(p) catch {};
                            return;
                        }
                    }
                }
                try self.composer.insertionState().insertSlice(self.alloc, norm.items, .clear);
                self.postEditReconcile();
                self.paste.finishHandled();
            },
            .reject => self.paste.resetWithTrace(.unsafe_suffix),
        }
    }

    // ---------- submit: un paso del agente por línea ----------

    fn humanErrorMessage(err: anyerror) []const u8 {
        return switch (err) {
            error.AccessDenied => "permiso denegado",
            error.FileNotFound => "archivo o ruta no encontrada",
            error.NotDir => "la ruta esperaba un directorio",
            error.IsDir => "la ruta es un directorio",
            error.DiskQuota, error.NoSpaceLeft => "sin espacio disponible en disco",
            error.ConnectionRefused => "conexión rechazada por el servidor",
            error.NetworkUnreachable, error.HostLacksNetworkAddresses => "red no disponible",
            error.TimedOut => "tiempo de espera agotado",
            error.BrokenPipe => "conexión interrumpida",
            error.SessionLocked => "la sesión está abierta en otra terminal",
            error.InvalidSessionId => "identificador de sesión inválido",
            else => @errorName(err),
        };
    }

    fn submitLine(self: *ThriftyApp) anyerror!void {
        if (self.turn_in_flight) {
            self.enqueueSteeringFromComposer() catch {};
            return;
        }
        self.submitLineInner() catch |err| {
            if (err == error.OutOfMemory) return err;
            try self.writeNotice(humanErrorMessage(err));
            try self.paintFrame();
        };
    }

    fn submitLineInner(self: *ThriftyApp) anyerror!void {
        // Enter cierra la ráfaga de event_loop antes de correr un turno o slash
        // largo: si in_delivery_burst seguía en true durante runAgentTurn, un
        // paste en pleno turno nunca llamaba settlePasteDelivery y bloqueaba el
        // composer hasta terminar la tarea activa.
        self.in_delivery_burst = false;
        try self.settlePasteDelivery();
        // Menú de sesiones abierto: enter carga la sesión elegida (fx).
        if (self.session_picker.open) {
            try self.loadSessionAt(self.session_picker.index);
            return;
        }
        // Picker @ abierto: enter inserta la ruta (fx), no envía el prompt.
        if (self.filePickerActive()) {
            try self.insertFileSelection();
            return;
        }
        // Picker de modelos abierto: enter elige el modelo (fx model menu).
        if (self.model_picker.open) {
            try self.selectModel();
            return;
        }
        // fx: con el menú slash abierto, enter USA el comando seleccionado
        // (hint "enter use") en vez de enviar el prefijo crudo.
        if (self.slashMenuActive()) try self.completeSlashSelection();
        // El visor de detalle no secuestra el composer: enviar lo cierra y
        // el siguiente frame restaura la vista inline.
        if (self.detail.open) {
            self.detail.open = false;
            self.detail.scroll = 0;
            self.detail_just_closed = true;
        }
        // Continución de shell para Terminal.app: `\` + Enter inserta un
        // salto real en vez de depender de Esc+Enter (kitty).
        const current = self.composer.edit_state.input.items;
        if (std.mem.endsWith(u8, current, "\\")) {
            const continued = try self.alloc.alloc(u8, current.len + 1);
            defer self.alloc.free(continued);
            @memcpy(continued[0 .. current.len - 1], current[0 .. current.len - 1]);
            continued[current.len - 1] = '\n';
            continued[current.len] = 0;
            try self.composer.edit_state.setText(self.alloc, continued[0..current.len]);
            _ = self.composer.edit_state.setCursor(current.len);
            try self.paintFrame();
            return;
        }
        const text = try self.alloc.dupe(u8, self.composer.edit_state.input.items);
        defer self.alloc.free(text);
        try self.composer.edit_state.setText(self.alloc, "");
        try self.submitText(text);
    }

    /// Un submit con texto: desde el composer o desde la cola de steering.
    /// Envía `text` como si se hubiera tecleado y presionado Enter, sin pasar
    /// byte a byte por el composer (contratos con mensajes enormes).
    pub fn submitTextForTesting(self: *ThriftyApp, text: []const u8) anyerror!void {
        return self.submitText(text);
    }

    /// Envía el PROMPT inicial de CLI de forma literal (sin pasar byte a byte por
    /// el decoder/pickers ni activar continuación por '\\' final).
    pub fn submitPromptLiteral(self: *ThriftyApp, prompt: []const u8) anyerror!void {
        if (prompt.len == 0) return;
        self.text_scalar_state = .{};
        try self.composer.edit_state.setText(self.alloc, "");
        try self.submitText(prompt);
    }

    fn submitText(self: *ThriftyApp, text: []const u8) anyerror!void {
        self.in_delivery_burst = false;
        try self.settlePasteDelivery();
        const trimmed_text = std.mem.trim(u8, text, " \t\r\n");
        const candidate_cmd_text = textAfterImagePlaceholders(trimmed_text);
        const slash_token_end = std.mem.indexOfAny(u8, candidate_cmd_text, " \t\r\n") orelse candidate_cmd_text.len;
        const slash_token = candidate_cmd_text[0..slash_token_end];
        const is_slash = looksLikeSlashToken(slash_token);

        var cmd_buf: [64]u8 = undefined;
        var cmd: []const u8 = "";
        var arg: []const u8 = "";
        if (is_slash) {
            const sp = std.mem.indexOfAny(u8, candidate_cmd_text, " \t\r\n");
            const raw_c = if (sp) |p| candidate_cmd_text[0..p] else candidate_cmd_text;
            arg = if (sp) |p| std.mem.trim(u8, candidate_cmd_text[p..], " \t\r\n") else "";
            const copy_len = @min(raw_c.len, cmd_buf.len);
            for (raw_c[0..copy_len], 0..) |c, i| {
                cmd_buf[i] = std.ascii.toLower(c);
            }
            cmd = cmd_buf[0..copy_len];
        }

        const is_exit = is_slash and (std.mem.eql(u8, cmd, "/exit") or std.mem.eql(u8, cmd, "/quit"));
        const is_help = is_slash and std.mem.eql(u8, cmd, "/help");
        const is_usage = is_slash and std.mem.eql(u8, cmd, "/usage");
        const is_clear = is_slash and (std.mem.eql(u8, cmd, "/clear") or std.mem.eql(u8, cmd, "/new"));
        const is_theme = is_slash and std.mem.eql(u8, cmd, "/theme");
        const is_yolo = is_slash and std.mem.eql(u8, cmd, "/yolo");
        const is_thinking = is_slash and std.mem.eql(u8, cmd, "/thinking");
        const is_compact = is_slash and std.mem.eql(u8, cmd, "/compact");
        const is_records = is_slash and std.mem.eql(u8, cmd, "/records");
        const is_revert = is_slash and std.mem.eql(u8, cmd, "/revert");
        const is_jobs = is_slash and std.mem.eql(u8, cmd, "/jobs");
        const is_model = is_slash and std.mem.eql(u8, cmd, "/model");
        const is_effort = is_slash and std.mem.eql(u8, cmd, "/effort");
        const is_verbose = is_slash and std.mem.eql(u8, cmd, "/verbose");
        const is_resume = is_slash and std.mem.eql(u8, cmd, "/resume");
        const is_rename = is_slash and std.mem.eql(u8, cmd, "/rename");
        const is_tools = is_slash and std.mem.eql(u8, cmd, "/tools");
        const is_paste = is_slash and std.mem.eql(u8, cmd, "/paste");
        const is_image = is_slash and (std.mem.eql(u8, cmd, "/image") or std.mem.eql(u8, cmd, "/img"));
        const is_command = is_exit or is_help or is_usage or is_clear or is_theme or is_yolo or is_thinking or
            is_compact or is_records or is_model or is_effort or is_verbose or is_resume or
            is_rename or is_tools or is_paste or is_image or is_revert or is_jobs;

        // Los slash también son prompts del usuario: se recuerdan con ↑/↓ y
        // se siembran al restaurar la sesión, aunque no viajen al modelo.
        if (is_command and text.len > 0) {
            self.composer.composer_history.record(
                self.alloc,
                100,
                text,
                &.{},
                &.{},
                &.{},
                &.{},
            ) catch {};
            self.syncComposerHistory();
        }

        // /compact [instrucción]: resume los turnos viejos y libera la ventana.
        // Entra por el MISMO camino que la compactación automática, sin piso
        // artificial ni fugas de error hacia el usuario.
        if (is_compact) {
            const compacted = self.runCompactionMode(self.model, if (arg.len > 0) arg else null, .manual) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                break :blk false;
            };
            if (compacted) self.aiderRepairStubs();
            self.syncSessionForced();
            try self.paintFrame();
            return;
        }
        // /records [consulta]: busca en la evidencia de la última compactación
        // (handles M/T) sin releer la conversación.
        if (is_records) {
            try self.showCompactionRecords(if (arg.len > 0) arg else null);
            try self.paintFrame();
            return;
        }
        if (is_jobs) {
            try self.handleJobsSlashCommand(arg);
            try self.paintFrame();
            return;
        }
        // /model (fx): abre el menú de modelos o cambia directo con /model <id>.
        if (is_model) {
            if (arg.len == 0) {
                try self.openModelPicker();
                return;
            }
            if (self.model_items.items.len == 0) {
                self.buildModelCatalog() catch {};
            }
            var exact_match: ?[]const u8 = null;
            var sub_matches: usize = 0;
            var single_sub: ?[]const u8 = null;
            var exact_buf: [128]u8 = undefined;
            var single_buf: [128]u8 = undefined;
            for (self.model_items.items) |item| {
                var full_buf: [128]u8 = undefined;
                const full_id = std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ item.provider, item.id }) catch item.id;
                if (std.ascii.eqlIgnoreCase(item.id, arg) or std.ascii.eqlIgnoreCase(full_id, arg)) {
                    const chosen = if (std.mem.indexOfScalar(u8, arg, '/') != null) arg else item.id;
                    const len = @min(chosen.len, exact_buf.len);
                    @memcpy(exact_buf[0..len], chosen[0..len]);
                    exact_match = exact_buf[0..len];
                    break;
                }
                var buf_id: [128]u8 = undefined;
                var buf_full: [128]u8 = undefined;
                var buf_arg: [128]u8 = undefined;
                const lower_id = std.ascii.lowerString(&buf_id, item.id);
                const lower_full = std.ascii.lowerString(&buf_full, full_id);
                const lower_arg = std.ascii.lowerString(&buf_arg, arg);
                if (std.mem.indexOf(u8, lower_id, lower_arg) != null or std.mem.indexOf(u8, lower_full, lower_arg) != null) {
                    sub_matches += 1;
                    const chosen = if (std.mem.indexOfScalar(u8, arg, '/') != null) full_id else item.id;
                    const len = @min(chosen.len, single_buf.len);
                    @memcpy(single_buf[0..len], chosen[0..len]);
                    single_sub = single_buf[0..len];
                }
            }
            if (exact_match) |match| {
                try self.applyModel(match);
            } else if (sub_matches == 1) {
                try self.applyModel(single_sub.?);
            } else if (sub_matches > 1) {
                try self.openModelPickerWithQuery(arg);
            } else {
                // El catálogo visual no es la fuente de verdad: los prefijos
                // con ruta propia no están en él y un typo se rechaza en
                // applyModel con la sugerencia del registro real.
                try self.applyModel(arg);
            }
            return;
        }
        // /effort: fija el reasoning effort y reconstruye el modelo.
        if (is_effort) {
            if (arg.len == 0) try self.writeEffortNotice() else try self.applyEffortLabel(arg);
            return;
        }
        // /verbose: muestra el razonamiento intermedio del assistant (dim).
        if (is_verbose) {
            if (arg.len == 0) {
                self.verbose = !self.verbose;
            } else if (std.mem.eql(u8, arg, "on")) {
                self.verbose = true;
            } else if (std.mem.eql(u8, arg, "off")) {
                self.verbose = false;
            } else {
                try self.writeNotice(ui_messages.verboseUsage(ui_messages.classifyLocale(self.opts.ui_locale)));
                return;
            }
            const msg = try std.fmt.allocPrint(self.alloc, "{s}verbose {s}{s}\n", .{
                ui_render.dim_style,
                if (self.verbose) "on" else "off",
                ui_render.reset_style,
            });
            defer self.alloc.free(msg);
            self.persistInterfaceSetting("verbose", if (self.verbose) "on" else "off");
            try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, msg, true, .welcome);
            try self.paintFrame();
            return;
        }
        // /yolo: alternar o fijar full access (finding #18). Sin argumento
        // alterna full_access y confirm_mode lo acompaña inverso.
        if (is_yolo) {
            const enable = if (arg.len == 0)
                !self.full_access
            else if (std.mem.eql(u8, arg, "on"))
                true
            else if (std.mem.eql(u8, arg, "off"))
                false
            else {
                try self.writeNotice("usa /yolo [on|off]");
                return;
            };
            self.confirm_mode = !enable;
            self.full_access = enable;
            const msg = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}\n", .{
                ui_render.dim_style,
                if (enable)
                    "full access on · commands run without confirmation"
                else
                    "full access off · destructive commands ask first",
                ui_render.reset_style,
            });
            defer self.alloc.free(msg);
            try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, msg, true, .welcome);
            try self.paintFrame();
            return;
        }
        // /thinking: vista previa del razonamiento bajo «• Thinking». Apagada,
        // el request vuelve a ser el de siempre (sin streaming).
        if (is_thinking) {
            if (arg.len == 0) {
                self.show_thinking = !self.show_thinking;
            } else if (std.mem.eql(u8, arg, "on")) {
                self.show_thinking = true;
            } else if (std.mem.eql(u8, arg, "off")) {
                self.show_thinking = false;
            } else {
                try self.writeNotice("usa /thinking [on|off]");
                return;
            }
            self.ib.reasoning.setListening(self.show_thinking);
            const msg = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}\n", .{
                ui_render.dim_style,
                if (self.show_thinking)
                    "thinking on · live preview of the model's reasoning"
                else
                    "thinking off",
                ui_render.reset_style,
            });
            defer self.alloc.free(msg);
            self.persistInterfaceSetting("thinking", if (self.show_thinking) "on" else "off");
            try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, msg, true, .welcome);
            try self.paintFrame();
            return;
        }
        // /resume: abre el menú de sesiones (fx); /resume <id> restaura por
        // id o prefijo único; /resume <n>, la n-ésima de la lista (los ids
        // nunca empiezan con dígito).
        if (is_resume) {
            if (arg.len == 0) {
                try self.openSessionPicker();
            } else if (std.fmt.parseInt(usize, arg, 10)) |index| {
                if (index == 0) {
                    try self.writeNotice("usa /resume [id|n]");
                } else {
                    self.session_picker = .{ .scope = .current_workspace };
                    try self.loadSessionSummaries();
                    if (self.session_summaries.items.len == 0) {
                        self.session_picker.scope = .all_workspaces;
                        try self.loadSessionSummaries();
                    }
                    try self.loadSessionAt(index - 1);
                }
            } else |_| {
                _ = try self.resumeSession(arg, true);
            }
            try self.paintFrame();
            return;
        }
        // /rename <título>: el nombre con el que la sesión sale en /resume.
        if (is_rename) {
            // El snapshot en vuelo lleva el puntero al título viejo.
            self.drainPersistJob();
            if (arg.len == 0) {
                try self.writeNotice("usa /rename <título>");
            } else {
                if (self.session_title) |old| self.alloc.free(old);
                self.session_title = try truncateTitle(self.alloc, arg, 120);
                self.syncSessionForced();
                const msg = try std.fmt.allocPrint(self.alloc, "sesión {s} · {s}", .{ self.session_id, self.session_title.? });
                defer self.alloc.free(msg);
                try self.writeInfo(msg);
            }
            try self.paintFrame();
            return;
        }
        // /tools: muestra u oculta la actividad de herramientas.
        if (is_tools) {
            if (arg.len == 0) {
                self.show_tools = !self.show_tools;
            } else if (std.mem.eql(u8, arg, "on")) {
                self.show_tools = true;
            } else if (std.mem.eql(u8, arg, "off")) {
                self.show_tools = false;
            } else {
                try self.writeNotice("usa /tools [on|off]");
                return;
            }
            const msg = try std.fmt.allocPrint(self.alloc, "{s}tools {s}{s}\n", .{
                ui_render.dim_style,
                if (self.show_tools) "on" else "off",
                ui_render.reset_style,
            });
            defer self.alloc.free(msg);
            self.persistInterfaceSetting("tools", if (self.show_tools) "on" else "off");
            try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, msg, true, .welcome);
            try self.paintFrame();
            return;
        }

        // /paste: adjunta la imagen del portapapeles (fx /paste). macOS vía
        // osascript/sips; en otras plataformas sugiere /image <ruta>.
        if (is_paste) {
            try self.pasteImageFromClipboard();
            return;
        }
        // /image <ruta> (alias /img): adjunta una imagen del disco al turno.
        if (is_image) {
            if (arg.len == 0) {
                try self.writeNotice("usa /image <ruta> (o /paste para el portapapeles)");
                try self.paintFrame();
                return;
            }
            try self.attachImagePath(arg);
            return;
        }

        // El menú slash solo ofrece lo cableado (thrifty_commands); un slash
        // escrito a mano que no existe NO se envía al modelo: aviso explícito.
        // Rutas del sistema (/tmp, /Users, etc.) no son comandos slash.
        if (looksLikeSlashToken(slash_token) and !isFilesystemPath(self.alloc, slash_token) and !is_command) {
            const notice = try std.fmt.allocPrint(self.alloc, "{s}{s} todavía no está cableado en esta TUI · /help lista los comandos{s}\n", .{
                ui_render.warning_style,
                candidate_cmd_text,
                ui_render.reset_style,
            });
            defer self.alloc.free(notice);
            try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, notice, true, .welcome);
            try self.paintFrame();
            return;
        }

        if (!is_command and text.len > 0) {
            // El turno del usuario entra al transcript REAL (prompt card) y a
            // la conversación ANTES de limpiar la línea y del query.
            if (self.session_title == null) {
                const trimmed = std.mem.trim(u8, text, " \t\r\n");
                if (trimmed.len > 0) {
                    const line_end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
                    self.session_title = try truncateTitle(self.alloc, trimmed[0..line_end], 80);
                }
            }
            // Imágenes del turno: los adjuntos cuyos placeholders `[Image #N]`
            // aparecen en el texto. El modelo debe aceptar visión; si el
            // catálogo dice explícitamente que no, se envía solo el texto.
            const images = try self.imagesReferencedByText(text);
            defer self.alloc.free(images);
            var send_images: []const types.ImageAttachment = images;
            if (images.len > 0 and !self.modelAcceptsImages()) {
                send_images = &.{};
                if (!self.vision_warned) {
                    self.vision_warned = true;
                    try self.writeNotice(image_attachments.model_image_capability_unavailable_notice);
                }
            }
            const owned = try self.alloc.dupe(u8, text);
            const harness_note = if (self.pending_harness_note) |note| note else null;
            self.pending_harness_note = null;
            defer if (harness_note) |note| self.alloc.free(note);
            // El turno del usuario se pinta ANTES de cualquier trabajo del
            // arnés (mapas de AIDER, orientación de concept): lo que tarde
            // eso no retrasa ver lo que uno escribió.
            const turn: types.UserTurn = .{ .text = @constCast(owned), .images = @constCast(images) };
            // fx (BlockGapPolicy): el turno del usuario es un bloque más: una
            // fila en blanco lo separa de lo anterior.
            try self.ensureBlankLineBefore();
            self.last_user_entry = self.shell.writeUserPromptCard(
                self.alloc,
                &self.metrics,
                turn,
                self.messages.items.len > 0,
                &.{},
            ) catch |err| {
                self.alloc.free(owned);
                return err;
            };
            try self.paintFrame();
            // AIDER: lo que pide ESTE mensaje (solo análisis, mapas de los
            // archivos largos que nombra) va en la nota del turno, después
            // de la de entorno.
            var aider_turn: AiderTurn = if (self.opts.aider) try self.aiderBeginTurn(text, harness_note) else .{};
            defer aider_turn.deinit(self.alloc);
            const aider_note: ?[]u8 = if (aider_turn.note.items.len == 0)
                null
            else if (harness_note) |note|
                try std.fmt.allocPrint(self.alloc, "{s}\n\n{s}", .{ note, aider_turn.note.items })
            else
                try self.alloc.dupe(u8, aider_turn.note.items);
            defer if (aider_note) |note| self.alloc.free(note);
            // PLAN_CONCEPT 2.4: si el mensaje describe un comportamiento y
            // concept está listo, concept ya buscó antes del primer paso
            // (con su actividad en el pie mientras corre).
            const orientation: ?[]u8 = self.grepyOrientationNote(text) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                break :blk null;
            };
            defer if (orientation) |note| self.alloc.free(note);
            const base_note: ?[]const u8 = if (aider_note) |note| note else harness_note;
            const joined_note: ?[]u8 = if (orientation) |o| (if (base_note) |b| try std.fmt.allocPrint(self.alloc, "{s}\n\n{s}", .{ b, o }) else null) else null;
            defer if (joined_note) |note| self.alloc.free(note);
            const turn_note: ?[]const u8 = if (joined_note) |n| n else if (orientation) |o| o else base_note;
            const conv_alloc = try self.conversationAlloc();
            const model_text = if (turn_note) |note|
                try std.fmt.allocPrint(conv_alloc, "<harness_note>\n{s}\n</harness_note>\n\n{s}", .{ note, text })
            else
                text;
            var user_msg: std.json.ObjectMap = .empty;
            try user_msg.put(conv_alloc, "role", .{ .string = "user" });
            try user_msg.put(conv_alloc, "content", try self.buildUserContent(conv_alloc, model_text, send_images));
            try self.messages.append(self.alloc, .{ .object = user_msg });
            // AIDER F2: los mapas adjuntos cuentan como mostrados mientras
            // este mensaje siga en el contexto.
            if (aider_turn.maps.items.len > 0) {
                if (userTextOf(self.messages.items[self.messages.items.len - 1])) |sent| {
                    self.aiderRegisterAttachments(sent, aider_turn.maps.items) catch |err| {
                        if (err == error.OutOfMemory) return err;
                    };
                }
            }
            // finding `limite-imagenes-sesion`:
            // Sacar de attached_images las imágenes referenciadas (sin reiniciar image_counter)
            for (images) |img| {
                var idx: usize = 0;
                while (idx < self.attached_images.items.len) {
                    if (self.attached_images.items[idx].id == img.id) {
                        const removed = self.attached_images.orderedRemove(idx);
                        types.freeImageAttachment(self.alloc, removed);
                    } else {
                        idx += 1;
                    }
                }
            }
            // La petición se guarda ANTES de consultar al modelo: si la
            // terminal se cierra a media respuesta, la sesión ya existe.
            self.syncSession();
        }
        // Historial del composer (fx composer_history): todo submit no vacío
        // queda grabado para recall, incluidos los slash.
        if (!is_command and text.len > 0) {
            self.composer.composer_history.record(
                self.alloc,
                100,
                text,
                &.{},
                &.{},
                &.{},
                &.{},
            ) catch {};
            self.syncComposerHistory();
        }
        if (is_exit) {
            self.requestExit();
            return;
        }
        if (is_help) {
            // Generada del mismo registro que alimenta el menú: lo que /help
            // lista es exactamente lo que el menú ofrece y submitText atiende.
            var help: std.ArrayList(u8) = .empty;
            defer help.deinit(self.alloc);
            const max_cols: usize = self.shell.layout.cols;
            try help.print(self.alloc, "{s}Commands{s}\n", .{ ui_render.subtitle_style, ui_render.reset_style });
            for (self.slash_registry.commands) |spec| {
                const label = spec.help_entry orelse spec.command;
                const desc = spec.completion_description orelse "";
                try appendWrappedHelpEntry(self.alloc, &help, label, " — ", desc, max_cols);
            }
            try help.print(self.alloc, "\n{s}Keyboard Shortcuts{s}\n", .{ ui_render.subtitle_style, ui_render.reset_style });
            const key_shortcuts = [_]struct { key: []const u8, desc: []const u8 }{
                .{ .key = "Enter", .desc = "Send message; during a turn it waits in the queue (empty line: send the queue now)" },
                .{ .key = "Up", .desc = "During a turn, on an empty line: pick a queued message (Enter edits, Backspace removes)" },
                .{ .key = "Alt+Enter", .desc = "Insert newline without sending" },
                .{ .key = "Esc", .desc = "Interrupt model / cancel turn or close pickers" },
                .{ .key = "Ctrl+C", .desc = "Cancel turn or exit" },
                .{ .key = "Ctrl+O", .desc = "Toggle full command output / detail panel" },
                .{ .key = "@", .desc = "Search and mention workspace files" },
                .{ .key = "/", .desc = "Slash command autocomplete menu" },
                .{ .key = "Tab", .desc = "Complete slash command or file mention" },
            };
            for (key_shortcuts) |ks| {
                var key_buf: [16]u8 = undefined;
                const padded = std.fmt.bufPrint(&key_buf, "{s:<10}", .{ks.key}) catch ks.key;
                try appendWrappedHelpEntry(self.alloc, &help, padded, ": ", ks.desc, max_cols);
            }
            try help.append(self.alloc, '\n');
            try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, help.items, true, .welcome);
            try self.paintFrame();
            return;
        }
        // /usage: la banda de cache de la sesión y la de la ÚLTIMA llamada
        // facturada. El badge del footer sólo promedia la sesión; después de
        // compactar hace falta ver si ESA petición pegó al cache.
        if (is_usage) {
            const card = try self.usageCardText(self.alloc);
            defer self.alloc.free(card);
            try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, card, true, .welcome);
            try self.paintFrame();
            return;
        }
        if (is_revert) {
            try self.revertLastTurn();
            try self.paintFrame();
            return;
        }
        if (is_clear) {
            if (self.pending_harness_note) |note| self.alloc.free(note);
            self.pending_harness_note = null;
            self.undo.clear(self.alloc);
            self.usage_turns = 0;
            self.total_cost = 0;
            self.steps_used = 0;
            self.aux_calls.clearRetainingCapacity();
            self.aux_dirty = false;
            self.shell.transcript.clearRetainingCapacity();
            // Los adjuntos de imagen pertenecen a la conversación limpiada.
            for (self.attached_images.items) |image| types.freeImageAttachment(self.alloc, image);
            self.attached_images.clearRetainingCapacity();
            for (self.command_blocks.items) |*block| {
                self.alloc.free(block.cmd);
                self.alloc.free(block.output);
            }
            self.command_blocks.clearRetainingCapacity();
            self.command_blocks_bytes = 0;
            self.detail.deinit(self.alloc);
            self.detail = .{};
            self.text_scalar_state = .{};
            self.releaseQueryArenas();
            self.resetStepArena();
            self.read_ledger.clear(self.alloc);
            self.clearStepCalls();
            if (self.messages.items.len > 0) {
                const first_is_system = blk: {
                    const r0 = self.messages.items[0];
                    break :blk r0 == .object and std.mem.eql(
                        u8,
                        if (r0.object.get("role")) |rv| (if (rv == .string) rv.string else "") else "",
                        "system",
                    );
                };
                const keep: usize = if (first_is_system) 1 else 0;
                self.messages.shrinkRetainingCapacity(keep);
            }
            self.resetConversationArena();
            // El resumen de compactación describe una conversación que ya no
            // existe: se reinicia junto con el historial.
            self.compaction_state.reset(self.alloc);
            self.clearTodos();
            // Conversación nueva = sesión nueva: la anterior queda guardada
            // y se restaura con /resume.
            self.startNewSession();
            self.shell.clearTranscript(self.alloc);
            // Inline: /clear reconstruye desde cero — pantalla Y scrollback.
            self.inline_clear_scrollback = true;
            self.inline_pending_reconcile = true;
            try self.paintFrame();
            return;
        }
        if (is_theme) {
            const theme_arg = if (arg.len > 0) arg else std.mem.trim(u8, text["/theme".len..], " ");
            if (theme_arg.len == 0 or std.ascii.eqlIgnoreCase(theme_arg, "light") or std.ascii.eqlIgnoreCase(theme_arg, "dark") or std.ascii.eqlIgnoreCase(theme_arg, "auto")) {
                const is_auto = std.ascii.eqlIgnoreCase(theme_arg, "auto");
                const target_light = if (theme_arg.len == 0)
                    !ui_render.is_light
                else if (is_auto)
                    (self.opts.initial_theme_light orelse false)
                else
                    std.ascii.eqlIgnoreCase(theme_arg, "light");
                const mode_name: []const u8 = if (target_light) "light" else "dark";
                const persisted: []const u8 = if (is_auto) "auto" else mode_name;
                self.switchThriftyTheme(target_light);
                self.persistInterfaceSetting("theme", persisted);
                const card = if (is_auto)
                    try std.fmt.allocPrint(self.alloc, "{s}theme auto ({s}){s}\n\n", .{ ui_render.subtitle_style, mode_name, ui_render.reset_style })
                else
                    try std.fmt.allocPrint(self.alloc, "{s}theme {s}{s}\n\n", .{ ui_render.subtitle_style, mode_name, ui_render.reset_style });
                defer self.alloc.free(card);
                try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, card, true, .welcome);
            } else {
                const card = try std.fmt.allocPrint(
                    self.alloc,
                    "{s}usage{s}: /theme light|dark|auto\n\n",
                    .{ ui_render.dim_style, ui_render.reset_style },
                );
                defer self.alloc.free(card);
                try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, card, true, .welcome);
            }
            try self.paintFrame();
            return;
        }
        if (trimmed_text.len == 0) {
            // Enter accidental o espacios/saltos invisibles: no hay turno.
            // El composer ya quedó limpio y el modelo no se llama.
            return;
        }
        if (text.len == 0) return;
        // Semántica mini-swe-agent: step_limit 0 = SIN límite.
        if (self.opts.step_limit > 0 and self.steps_used >= self.opts.step_limit) {
            const notice = try std.fmt.allocPrint(self.alloc, "límite de pasos alcanzado ({d}/{d}) · inicia una nueva conversación con /clear o /new", .{ self.steps_used, self.opts.step_limit });
            defer self.alloc.free(notice);
            try self.writeNotice(notice);
            // Lo que seguía en la cola daría contra el mismo límite.
            self.turn_failed = true;
            self.settleQueueAfterTurn();
            try self.paintFrame();
            return;
        }
        // Un turno nuevo vuelve a tener derecho a su recuperación por overflow.
        self.overflow_retried = false;
        self.clearTodos();
        // Pinta el turno del usuario y el indicador "• Thinking" ANTES de
        // la consulta (la red puede tardar segundos): feedback inmediato en
        // pantalla, como fx.
        self.turn_started_s = fsutil.nowF64();
        // fx StreamState: reloj del label y blink de 500 ms del marcador.
        // active es la senal de "hay un turno en vuelo": sin ella el footer
        // cae al label de relleno y la fila de actividad desaparece en cuanto
        // empieza a correr una herramienta.
        self.stream = .{
            .active = true,
            .turn_started_ms = io_mod.milliTimestamp(),
            .phase = .thinking,
        };
        self.cancel_armed = false;
        self.cancel_armed_at_ms = null;
        // Un Esc del turno anterior no debe cancelar este.
        self.cancel_requested = false;
        // Ni un error de fuera de un turno (p. ej. al compactar a mano)
        // cuenta como fallo de éste.
        self.turn_failed = false;
        // El lugar de un mensaje que se subió a editar sólo vale mientras
        // ese texto siga en el composer (un turno que sale de la cola lo deja
        // ahí); si ya se envió o se borró en reposo, no se arrastra.
        if (self.composer.edit_state.input.items.len == 0) self.queue_edit_slot = null;
        self.ib.abort.store(false, .release);
        self.format_errors_in_turn = 0;
        self.empty_submit_retried = false;
        self.resetAutoRetry();
        const cum = self.cumulativeTokens();
        self.turn_tokens_in = @intCast(cum.prompt);
        self.turn_tokens_out = @intCast(cum.completion);
        self.turn_msg_start = self.messages.items.len;
        self.turn_aux_start = self.aux_calls.items.len;
        // La cola del tap es del query anterior: sin esto el primer frame del
        // turno pintaba hasta 4 filas de razonamiento viejo que fetchReply
        // borraba enseguida (la banda crecía y encogía de golpe). Ningún hilo
        // de query vive aquí: el turno anterior ya terminó.
        self.ib.reasoning.reset();
        self.thinking_preview_peak = 0;
        self.thinking = true;
        try self.paintFrame();
        if (self.model) |m| {
            // Thrifty UX (post-entrega 9): el turno NUNCA tumba el event
            // loop; cualquier fuga se pinta como notice y el prompt vive.
            self.turn_in_flight = true;
            defer {
                self.turn_in_flight = false;
                // Al volver a reposo no queda abort en vuelo: sin esto, un Esc
                // en el turno dejaba cancel_requested/ib.abort encendidos y
                // cancelaba al instante cualquier /compact posterior.
                self.cancel_requested = false;
                self.ib.abort.store(false, .release);
            }
            self.undo.beginTurnWith(self.alloc);
            defer self.undo.endTurn(self.alloc) catch {};
            self.runAgentTurn(m) catch |err| {
                if (err == error.OutOfMemory) return err;
                self.writeApiErrorNotice(err, m.lastProviderErrorText(), m.errorContext()) catch {};
            };
            self.thinking = false;
            self.endTurnStream();
            self.settleQueueAfterTurn();
            try self.paintFrame();
        } else {
            self.thinking = false;
            self.endTurnStream();
            self.settleQueueAfterTurn();
        }
    }

    /// Cambia el gutter "  " de la primera fila con texto por "⏺ " (blanco).
    /// Si la fila no abre con el gutter (p. ej. un bloque de código), null.
    fn markAnswerLead(alloc: std.mem.Allocator, wrapped: []const u8) !?[]u8 {
        var i: usize = 0;
        while (i < wrapped.len) {
            if (wrapped[i] == 0x1b) {
                i = @max(display_width.ansiSequenceEnd(wrapped, i), i + 1);
                continue;
            }
            if (wrapped[i] == '\n') {
                i += 1;
                continue;
            }
            break;
        }
        if (i + 2 > wrapped.len or !std.mem.eql(u8, wrapped[i .. i + 2], "  ")) return null;
        if (i + 2 < wrapped.len and wrapped[i + 2] == ' ') return null;
        const pal = if (!ui_render.colorEnabled()) tool_rows.Palette.plain else tool_rows.Palette.forTheme(ui_render.is_light, ui_render.truecolorIsEnabled());
        return try std.fmt.allocPrint(alloc, "{s}{s}{s}{s} {s}", .{ wrapped[0..i], pal.title, tool_rows.done_glyph, pal.reset, wrapped[i + 2 ..] });
    }

    /// Cierra el turno en el StreamState: el label vivo desaparece y el
    /// resumen del turno queda como la unica huella, igual que fx.
    fn endTurnStream(self: *ThriftyApp) void {
        if (self.turn_started_s > 0 and fsutil.nowF64() - self.turn_started_s >= 10) {
            self.pending_turn_bell = true;
        }
        self.clearCurrentActivity();
        self.stream.active = false;
        self.stream.waiting_since_ms = 0;
        self.stream.last_activity_kind = null;
    }

    /// Tokens del turno en curso (acumulado de la sesion menos la base del
    /// turno): es lo que el label publica como "(up 4.3k / down 1.2M)".
    fn syncStreamProgress(self: *ThriftyApp) void {
        if (!self.stream.active) return;
        const cum = self.cumulativeTokens();
        const turn_in: u64 = @intCast(@max(self.turn_tokens_in, 0));
        const turn_out: u64 = @intCast(@max(self.turn_tokens_out, 0));
        self.stream.token_progress = .{
            .input_tokens = cum.prompt -| turn_in,
            .output_tokens = cum.completion -| turn_out,
        };
    }

    fn runAgentTurn(self: *ThriftyApp, m: root.Model) anyerror!void {
        // Lo que cambió fuera de la sesión (otra terminal, el IDE, un pull)
        // se ve al empezar cada turno, no a los 30 s del poll.
        if (self.opts.grepy_turn) |t| t.call(t.ctx);
        {
            // Thrifty UX (post-entrega 6): BUCLE DEL AGENTE del arnés con
            // estatus visible como fx: query (hilo + bullet parpadeante) →
            // si trae tool calls: fila "● bash" + "$ cmd", ejecución en el
            // entorno, salida atenuada, observación → siguiente query; sin
            // tool calls: respuesta final markdown + resumen del turno.
            agent_loop: while (true) {
                // Semántica mini-swe-agent: 0 = sin límite; al cortar por
                // límite se pinta el exit (nunca silencio, como el original).
                if (self.opts.step_limit > 0 and self.steps_used >= self.opts.step_limit) {
                    try self.writeLimitsNotice();
                    break :agent_loop;
                }
                // Steering (pi/maka/fx): lo que el usuario pidió «enviar ya»
                // entra AQUÍ, después de todos los resultados del paso y
                // antes del siguiente request. Ningún comando se salta y el
                // modelo sigue con todo su contexto. Sin «enviar ya», lo
                // encolado espera a que el turno termine (commitFrame).
                if (self.queue_send_now and self.steering_queue.items.len > 0) try self.injectSteering();
                switch (try self.fetchReply(m)) {
                    .done => break :agent_loop,
                    .retry => {
                        try self.paintFrame();
                        continue :agent_loop;
                    },
                    .msg => |raw_msg| {
                        var msg = raw_msg;
                        self.repairMessage(&msg);
                        try self.messages.append(self.alloc, msg);
                        const actions = root.models.litellm.actionsOf(msg);
                        if (actions.len == 0 or self.opts.env == null) {
                            // Respuesta final (o turno sin entorno): markdown + resumen.
                            try self.appendAssistant(msg);
                            break :agent_loop;
                        }
                        const raw_content = self.assistantContentOf(msg);
                        const content = try repairMojibake(self.alloc, raw_content);
                        defer if (content.ptr != raw_content.ptr) self.alloc.free(content);
                        if (try self.runActions(m, msg, actions, content)) break :agent_loop;
                        // Cada paso se manda a disco sin bloquear el turno
                        // (worker de fondo; el siguiente sync drena el
                        // anterior). Un kill o un apagón a media tarea pierden
                        // como mucho el paso en curso y el commit en vuelo.
                        self.syncSession();
                        try self.paintFrame();
                    },
                }
            }
            // Cierre del turno: también la compactación y el modelo vigentes.
            self.syncSessionForced();
            self.thinking = false;
            try self.paintFrame();
            self.drainPersistJob();
        }
    }

    /// Envoltorio del steering para el modelo (fx <user_steering>, maka
    /// "while you were working"): deja claro que es una corrección en vivo
    /// de la tarea en curso, no una tarea nueva que reemplaza a la anterior.
    pub const steering_preamble = "Apply this live update from the user to the current task. Keep working unless the user asks you to stop, the task is complete, or a real blocker prevents progress.";

    /// Vacía la cola de steering al historial: cada mensaje se pinta como
    /// turno del usuario (texto tal cual) y viaja envuelto en
    /// <user_steering>. Los slash commands se quedan en la cola: se ejecutan
    /// al cerrar el turno, no se le mandan al modelo.
    fn injectSteering(self: *ThriftyApp) !void {
        var i: usize = 0;
        while (i < self.steering_queue.items.len) {
            const text = self.steering_queue.items[i];
            if (!steersModel(self.alloc, text)) {
                i += 1;
                continue;
            }
            _ = self.steering_queue.orderedRemove(i);
            defer self.alloc.free(text);
            const images = try self.imagesReferencedByText(text);
            defer self.alloc.free(images);
            const send_images: []const types.ImageAttachment = if (images.len > 0 and !self.modelAcceptsImages()) &.{} else images;
            const owned = try self.alloc.dupe(u8, text);
            const turn: types.UserTurn = .{ .text = @constCast(owned), .images = @constCast(images) };
            try self.ensureBlankLineBefore();
            self.last_user_entry = self.shell.writeUserPromptCard(
                self.alloc,
                &self.metrics,
                turn,
                true,
                &.{},
            ) catch |err| {
                self.alloc.free(owned);
                return err;
            };
            const wrapped = try std.fmt.allocPrint(self.alloc, "<user_steering>\n{s}\n\n{s}\n</user_steering>", .{ steering_preamble, text });
            defer self.alloc.free(wrapped);
            const conv_alloc = try self.conversationAlloc();
            var user_msg: std.json.ObjectMap = .empty;
            try user_msg.put(conv_alloc, "role", .{ .string = "user" });
            try user_msg.put(conv_alloc, "content", try self.buildUserContent(conv_alloc, wrapped, send_images));
            try self.messages.append(self.alloc, .{ .object = user_msg });
            for (images) |img| {
                var idx: usize = 0;
                while (idx < self.attached_images.items.len) {
                    if (self.attached_images.items[idx].id == img.id) {
                        const removed = self.attached_images.orderedRemove(idx);
                        types.freeImageAttachment(self.alloc, removed);
                    } else {
                        idx += 1;
                    }
                }
            }
            // AIDER F3: el modo de solo análisis sigue al último mensaje del
            // usuario, también a un steering: "ok, ahora arreglalo" lo saca
            // (el arreglo pedido ni se veta ni cuenta como escritura) y "solo
            // análisis" lo pone (revisión 2026-11-01, F3-W2).
            if (self.opts.aider) self.aider_analysis_only = aider.analysis_only.detect(text);
            self.composer.composer_history.record(self.alloc, 100, text, &.{}, &.{}, &.{}, &.{}) catch {};
            self.syncComposerHistory();
        }
        // Lo pedido ya entró: lo que se encole después vuelve a esperar al
        // cierre del turno.
        self.queue_send_now = false;
        self.queue_edit_slot = null;
        self.queueSettle();
        self.syncSession();
        try self.paintFrame();
    }

    pub fn recalculateContextWindow(self: *ThriftyApp, model_name: []const u8) void {
        if (self.opts.explicit_context_window) |explicit| {
            self.opts.context_window = explicit;
        } else {
            self.opts.context_window = root.models.context_windows.lookup(model_name);
        }
        if (self.learned_window) |learned| {
            if (std.mem.eql(u8, self.learned_window_model, model_name)) {
                self.opts.context_window = if (self.opts.context_window) |w| @min(w, learned) else learned;
            }
        }
    }

    /// El proveedor rechazó el request por tamaño: su límite real es menor
    /// que la ventana registrada. Se toma la cifra del error, o lo que se
    /// mandaba, y la ventana efectiva baja a eso: así la compactación
    /// automática corre ANTES del próximo overflow en vez de recortar la
    /// vista en cada paso (muse-wonder: 223 llamadas al 56.5% de hit).
    pub fn learnWindowFromOverflow(self: *ThriftyApp, error_text: []const u8) !void {
        const sent = self.estimatedContextTokens();
        const learned: u64 = root.models.context_windows.limitFromOverflowText(error_text) orelse sent;
        if (learned < 1000) return;
        const capped: u32 = @intCast(@min(learned, std.math.maxInt(u32)));
        if (self.opts.context_window) |current| {
            if (capped >= current) return;
        }
        const before = self.opts.context_window;
        self.opts.context_window = capped;
        self.learned_window = capped;
        if (self.learned_window_model.len > 0) self.alloc.free(self.learned_window_model);
        self.learned_window_model = try self.alloc.dupe(u8, self.current_model_name);
        var now_buf: [16]u8 = undefined;
        var was_buf: [16]u8 = undefined;
        const note = if (before) |w|
            try std.fmt.allocPrint(self.alloc, "ventana real ≈{s} (el proveedor rechazó por tamaño; el registro decía {s}) · se compacta antes", .{
                ui_render.compactTokenCount(capped, &now_buf),
                ui_render.compactTokenCount(w, &was_buf),
            })
        else
            try std.fmt.allocPrint(self.alloc, "ventana real ≈{s} (el proveedor rechazó por tamaño) · se compacta antes", .{ui_render.compactTokenCount(capped, &now_buf)});
        defer self.alloc.free(note);
        try self.writeInfo(note);
    }

    /// Un mensaje de la cola es para el modelo salvo que esté vacío o sea un
    /// slash command (esos se ejecutan al cerrar el turno y no cortan nada).
    fn steersModel(alloc: std.mem.Allocator, text: []const u8) bool {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return false;
        if (trimmed[0] != '/') return true;
        const token_end = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
        const token = trimmed[0..token_end];
        if (isFilesystemPath(alloc, token)) return true;
        return !looksLikeSlashToken(token);
    }

    fn hasSteeringForModel(self: *const ThriftyApp) bool {
        return self.queue_for_model;
    }

    fn queueHasModelMessage(self: *const ThriftyApp) bool {
        for (self.steering_queue.items) |text| {
            if (steersModel(self.alloc, text)) return true;
        }
        return false;
    }

    /// El usuario pidió «enviar ya» y hay algo encolado para el modelo.
    fn steerNowPending(self: *const ThriftyApp) bool {
        return self.queue_send_now and self.hasSteeringForModel();
    }

    /// Observación de un comando que no llegó a correr porque el usuario
    /// cortó el turno: cada tool_call necesita su resultado o el siguiente
    /// request lo rechaza el proveedor (pares call/result inválidos).
    pub const not_run_info = "Not run: the user interrupted the turn (Esc) before this command started.";

    fn notRunOutput(self: *ThriftyApp) !std.json.Value {
        const sa = try self.stepAlloc();
        var o: std.json.ObjectMap = .empty;
        try o.put(sa, "output", .{ .string = "" });
        try o.put(sa, "returncode", .{ .integer = -1 });
        try o.put(sa, "exception_info", .{ .string = not_run_info });
        return .{ .object = o };
    }

    /// Cierra un paso cortado por Esc: los comandos que corrieron conservan
    /// su salida (el interrumpido, la parcial), los que faltaban reciben
    /// not_run_info, y todo entra al historial antes del notice. Así la
    /// conversación sigue válida y el modelo sabe exactamente qué pasó.
    fn closeCancelledStep(
        self: *ThriftyApp,
        m: root.Model,
        msg: std.json.Value,
        actions: []const std.json.Value,
        outputs: *std.ArrayList(std.json.Value),
        results: []const StepCommandResult,
    ) !void {
        while (outputs.items.len < actions.len) try outputs.append(self.alloc, try self.notRunOutput());
        try self.flushCommandStep(results);
        self.clearCurrentActivity();
        _ = try self.appendObservationsOrFallback(m, msg, outputs.items);
        try self.writeCancellationNotice();
        try self.paintFrame();
    }

    /// Ejecuta las acciones bash del mensaje, pinta filas/salidas/estatus y
    /// realimenta la observación. Un COMPLETE_TASK del arnés (Submitted)
    /// cierra el turno renderizando la entrega como respuesta final.
    /// Devuelve true cuando el turno debe cerrarse (entrega Submitted,
    /// interrupción o error de ejecución); false para continuar el bucle.
    /// Formatea las observaciones y recorta el TEXTO YA RENDERIZADO. Así el
    /// template del usuario ve la salida real (head/tail y elided exactos) y
    /// el fallback sin template sigue protegido por el tope de 16 KiB.
    fn formatObservations(
        self: *ThriftyApp,
        m: root.Model,
        msg: std.json.Value,
        outputs: []const std.json.Value,
    ) ![]const std.json.Value {
        const conv_alloc = try self.conversationAlloc();
        const obs = try m.formatObservationMessages(conv_alloc, msg, outputs, null);
        try root.text_cap.capObservationMessages(conv_alloc, obs);
        return obs;
    }

    fn observationFallbackMessages(
        self: *ThriftyApp,
        m: root.Model,
        msg: std.json.Value,
        outputs: []const std.json.Value,
        template_err: anyerror,
    ) ![]const std.json.Value {
        const conv_alloc = try self.conversationAlloc();
        const actions = root.models.litellm.actionsOf(msg);
        var fallback: std.ArrayList(std.json.Value) = .empty;
        for (actions, 0..) |action, i| {
            var not_executed: std.json.ObjectMap = .empty;
            try not_executed.put(conv_alloc, "output", .{ .string = "" });
            try not_executed.put(conv_alloc, "returncode", .{ .integer = -1 });
            try not_executed.put(conv_alloc, "exception_info", .{ .string = "action was not executed" });
            const output = if (i < outputs.len) outputs[i] else std.json.Value{ .object = not_executed };
            const raw = try conv_alloc.dupe(u8, outputTextOf(output));
            const content = try std.fmt.allocPrint(
                conv_alloc,
                "<returncode>{d}</returncode>\n<output>\n{s}\n</output>\n<harness_note>The configured observation_template failed ({s}); this is the raw output.</harness_note>",
                .{ outputReturnCodeOf(output), raw, @errorName(template_err) },
            );
            var extra: std.json.ObjectMap = .empty;
            try extra.put(conv_alloc, "raw_output", .{ .string = raw });
            try extra.put(conv_alloc, "returncode", .{ .integer = outputReturnCodeOf(output) });
            try extra.put(conv_alloc, "observation_template_fallback", .{ .bool = true });
            var fallback_msg: std.json.ObjectMap = .empty;
            const call_id = if (action == .object) action.object.get("tool_call_id") else null;
            switch (m) {
                .litellm_response => {
                    try fallback_msg.put(conv_alloc, "type", .{ .string = "function_call_output" });
                    try fallback_msg.put(conv_alloc, "call_id", call_id orelse std.json.Value{ .string = "user" });
                    try fallback_msg.put(conv_alloc, "output", .{ .string = content });
                },
                else => {
                    try fallback_msg.put(conv_alloc, "role", .{ .string = "tool" });
                    try fallback_msg.put(conv_alloc, "tool_call_id", call_id orelse std.json.Value{ .string = "user" });
                    try fallback_msg.put(conv_alloc, "content", .{ .string = content });
                },
            }
            try fallback_msg.put(conv_alloc, "extra", .{ .object = extra });
            try fallback.append(conv_alloc, .{ .object = fallback_msg });
        }
        const result = fallback.items;
        try root.text_cap.capObservationMessages(conv_alloc, result);
        return result;
    }

    fn appendObservationsOrFallback(
        self: *ThriftyApp,
        m: root.Model,
        msg: std.json.Value,
        outputs: []const std.json.Value,
    ) !?anyerror {
        if (self.formatObservations(m, msg, outputs)) |obs| {
            for (obs) |o| try self.messages.append(self.alloc, o);
            return null;
        } else |err| {
            if (err == error.OutOfMemory) return err;
            const fallback = try self.observationFallbackMessages(m, msg, outputs, err);
            for (fallback) |o| try self.messages.append(self.alloc, o);
            if (!self.observation_template_failure_noticed) {
                self.observation_template_failure_noticed = true;
                const notice = try std.fmt.allocPrint(
                    self.alloc,
                    "observation_template falló ({s}): la salida se mandó sin plantilla; revisa tu mini.yaml",
                    .{@errorName(err)},
                );
                defer self.alloc.free(notice);
                try self.writeNotice(notice);
            }
            return @as(?anyerror, err);
        }
    }

    fn runActions(
        self: *ThriftyApp,
        m: root.Model,
        msg: std.json.Value,
        actions: []const std.json.Value,
        content: []const u8,
    ) anyerror!bool {
        self.stream.phase = .running;
        // Grepy en la lectura: las llamadas del paso anterior ya están (o
        // no) en el historial; el ledger las valida desde ahí.
        self.clearStepCalls();
        // PLAN_CONCEPT 2.3: a lo sumo un respaldo de concept por paso.
        self.after_miss_in_batch = false;
        // AIDER: las notas cortas del paso anterior ya viajaron.
        self.aiderClearStubs();
        // El contenido intermedio del assistant (el que acompaña a un tool
        // call) NO es una respuesta: solo se pinta en dim si /verbose está
        // activo, y nunca en el paso que hace submit (esa es la respuesta).
        var submits = false;
        for (actions) |action| {
            if (isSubmitCommand(self.commandOf(action))) {
                submits = true;
                break;
            }
        }
        if (self.verbose and content.len > 0 and !submits) try self.renderPreambleDim(content);
        var outputs: std.ArrayList(std.json.Value) = .empty;
        defer outputs.deinit(self.alloc);
        var results: std.ArrayList(StepCommandResult) = .empty;
        const local_step_arena = try self.alloc.create(std.heap.ArenaAllocator);
        local_step_arena.* = std.heap.ArenaAllocator.init(self.alloc);
        self.resetStepArena();
        self.step_arena = local_step_arena;
        defer {
            for (results.items) |r| {
                edit_watch.freeChanges(self.alloc, r.changes);
                freeRadius(self.alloc, r.radius);
                if (r.todo_items) |items| root.todo.freeItems(self.alloc, items);
            }
            results.deinit(self.alloc);
            self.resetStepArena();
        }
        // Feedback en vivo mientras el paso corre: "• Running (Ns)" en la
        // fila de actividad (el bloque del transcript se compromete al
        // cerrar el paso, cuando ya se conocen los outcomes).
        try self.paintFrame();
        var action_idx: usize = 0;
        while (action_idx < actions.len) {
            if (self.pollCancelled()) {
                try self.closeCancelledStep(m, msg, actions, &outputs, results.items);
                return true;
            }

            const remaining = actions[action_idx..];
            const group = if (self.multitask)
                parallel_execution.leadingParallelGroup(remaining)
            else
                parallel_execution.LeadingGroup{ .kind = .mutating, .len = 1 };

            const width: usize = if (group.kind == .read_only and group.len > 1) group.len else 1;
            const flow = if (width > 1)
                try self.runParallelActionBatch(m, msg, actions, remaining[0..width], &outputs, &results, content)
            else
                try self.runSingleAction(m, msg, actions, actions[action_idx], &outputs, &results, content);
            switch (flow) {
                .next => action_idx += width,
                // Las observaciones del paso ya están en el historial (p. ej.
                // el reintento de una entrega vacía): lo que el modelo puso
                // después no corre y se vuelve a consultar al modelo.
                .requery => return false,
                .end_turn => return true,
            }
        }
        try self.flushCommandStep(results.items);
        // Vuelta a esperar al modelo: la fase deja de ser "Running" y la fila
        // de actividad vuelve a decir Thinking con el comando ya limpio.
        self.clearCurrentActivity();
        self.stream.phase = .thinking;
        try self.paintFrame();
        _ = try self.appendObservationsOrFallback(m, msg, outputs.items);
        return false;
    }

    fn rejectedOf(action: std.json.Value) ?[]const u8 {
        if (action != .object) return null;
        const r = action.object.get("rejected") orelse return null;
        return if (r == .string and r.string.len > 0) r.string else null;
    }

    fn rejectedOutput(self: *ThriftyApp, why: []const u8) !std.json.Value {
        var o: std.json.ObjectMap = .empty;
        try o.put(self.alloc, "output", .{ .string = try self.alloc.dupe(u8, why) });
        try o.put(self.alloc, "returncode", .{ .integer = 1 });
        try o.put(self.alloc, "exception_info", .{ .string = "" });
        return .{ .object = o };
    }

    /// Un comando que no es de lectura terminó: lo que cambió (o el hecho
    /// de que pudo cambiar algo) queda anotado para Grepy.
    fn noteWorkspaceWrite(self: *ThriftyApp, action: std.json.Value, changes: []const edit_watch.Change) void {
        const rt = grepy_runtime.getCurrent() orelse return;
        if (changes.len > 0) {
            var paths: [16][]const u8 = undefined;
            const n = @min(paths.len, changes.len);
            for (changes[0..n], 0..) |c, i| paths[i] = c.path;
            rt.markDirty(paths[0..n]);
        } else if (parallel_execution.isReadOnlyAction(action)) {
            // #19: una lectura (cat, sed -n, ls) no cambia nada: ni marca ni
            // despierta al indexador (antes cada una costaba un `git status`
            // y, marcada como sucia, un refresco completo con semble ~1 GB).
            return;
        }
        // Sin cambios vistos por edit_watch (git pull, un formatter, un
        // build): no se marca a ciegas; el kick hace que el indexador compare
        // la huella y marque solo si el árbol cambió de verdad.
        if (self.opts.grepy_kick) |kick| kick.call(kick.ctx);
    }

    fn metaStr(meta: std.json.ObjectMap, key: []const u8) ?[]const u8 {
        const v = meta.get(key) orelse return null;
        return if (v == .string) v.string else null;
    }

    fn metaBool(meta: std.json.ObjectMap, key: []const u8) bool {
        const v = meta.get(key) orelse return false;
        return v == .bool and v.bool;
    }

    fn makeActionOutput(self: *ThriftyApp, text: []const u8, rc: i64) !std.json.Value {
        const sa = try self.stepAlloc();
        var o: std.json.ObjectMap = .empty;
        try o.put(sa, "output", .{ .string = try sa.dupe(u8, text) });
        try o.put(sa, "returncode", .{ .integer = rc });
        try o.put(sa, "exception_info", .{ .string = "" });
        return .{ .object = o };
    }

    /// Vía rápida en proceso para Grepy (sin levantar shell ni procesos pesados):
    /// 1) `graph` con `cbm` (`callers`, `callees`, `impact`, `affected`, `file_map`)
    ///    lee `<project>.db` en modo SQLite read-only (~2–5 ms en vez de ~1,700–3,600 ms).
    /// 2) `concept` con `semble` consulta el daemon AF_UNIX caliente (~16 ms en vez
    ///    de ~3,500 ms de arranque de Python).
    /// Devuelve `null` si no aplica o si debe caer al comando CLI estándar.
    fn tryDirectGrepyAction(self: *ThriftyApp, action: std.json.Value) !?std.json.Value {
        if (action != .object) return null;
        const meta_v = action.object.get("grepy_meta") orelse return null;
        if (meta_v != .object) return null;
        const meta = meta_v.object;
        const rt = grepy_runtime.getCurrent() orelse return null;
        const opts = rt.buildOptions();

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        const mode = metaStr(meta, "mode") orelse return null;
        const engine = metaStr(meta, "engine") orelse "";
        const query = metaStr(meta, "query") orelse "";
        const op = metaStr(meta, "op") orelse "";
        const limit: ?u32 = if (meta.get("limit")) |l| (if (l == .integer and l.integer > 0) @intCast(@min(l.integer, std.math.maxInt(u32))) else null) else null;

        // 1. concept vía daemon caliente de semble: produce el mismo JSON que `semble search --format json`,
        //    de modo que `finishGrepyOutput` le aplica exactamente el mismo post-proceso (`brg`, notas, log).
        if (std.mem.eql(u8, mode, "concept") and std.mem.eql(u8, engine, "semble") and !opts.concept_unavailable) {
            const args: grepy_mod.Args = .{
                .query = query,
                .mode = .concept,
                .path = metaStr(meta, "path"),
                .file_type = metaStr(meta, "file_type"),
                .include = metaStr(meta, "include"),
                .limit = limit,
            };
            if (try grepy_semble_daemon.searchWarm(a, args, opts, null)) |json_out| {
                return try self.makeActionOutput(json_out, 0);
            }
            return null;
        }

        // 2. graph vía SQLite directo de cbm (<project>.db).
        if (std.mem.eql(u8, mode, "graph") and std.mem.eql(u8, engine, "cbm")) {
            if (std.mem.eql(u8, op, "file_map")) {
                if (try grepy_cbm_sql.queryFileMap(a, opts, query)) |fmap| {
                    // `finishGrepyOutput` -> `grepy_read.fileMapFor("cbm", text, ...)` espera la tabla de cbm,
                    // o si construimos las filas de tabla la valida contra el archivo actual.
                    var tbl: std.ArrayList(u8) = .empty;
                    try tbl.appendSlice(a, "rows: 1  (cols: f.label f.name f.start_line f.end_line)\n");
                    for (fmap.symbols) |sym| {
                        const lbl = if (std.mem.eql(u8, sym.kind, "fn")) "Function" else if (std.mem.eql(u8, sym.kind, "struct")) "Class" else "Variable";
                        try tbl.print(a, "  {s} \"{s}\" \"{d}\" \"{d}\"\n", .{ lbl, sym.name, sym.line, sym.end });
                    }
                    try tbl.appendSlice(a, "returned: 1\n");
                    return try self.makeActionOutput(tbl.items, 0);
                }
                return null;
            }
            if (std.mem.eql(u8, op, "callers") or std.mem.eql(u8, op, "callees") or std.mem.eql(u8, op, "impact")) {
                const inbound = !std.mem.eql(u8, op, "callees");
                const hops: u32 = if (std.mem.eql(u8, op, "impact")) 2 else 1;
                if (try grepy_cbm_sql.queryCalls(a, opts, query, metaStr(meta, "path"), inbound, hops)) |rows| {
                    // Pre-formateado con prefijo centinela para que `finishGrepyOutput` no vuelva a correr parseRows.
                    const formatted = try grepy_cbm.formatCalls(a, rows, query, inbound);
                    const tagged = try std.fmt.allocPrint(a, "__CBM_SQL_READY__\n{s}", .{formatted});
                    return try self.makeActionOutput(tagged, 0);
                }
                return null;
            }
            if (std.mem.eql(u8, op, "affected")) {
                const files = try grepy_cbm.affectedFiles(a, .{ .query = query, .mode = .graph, .graph_op = .affected, .path = metaStr(meta, "path") }, opts);
                if (try grepy_cbm_sql.queryAffected(a, opts, files)) |aff| {
                    var inline_tests: std.ArrayList([]const u8) = .empty;
                    for (files) |f| {
                        if (!(std.mem.endsWith(u8, f, ".zig") or std.mem.endsWith(u8, f, ".rs"))) continue;
                        if (f.len == 0 or f[0] == '/' or std.mem.indexOf(u8, f, "..") != null) continue;
                        const content = fsutil.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ rt.root, f })) catch continue;
                        if (grepy_cbm.hasInlineTests(f, content)) try inline_tests.append(a, f);
                    }
                    const formatted = try grepy_cbm.formatAffected(a, aff.rows, .{ .files = files, .known = aff.known, .inline_tests = inline_tests.items });
                    const tagged = try std.fmt.allocPrint(a, "__CBM_SQL_READY__\n{s}", .{formatted});
                    return try self.makeActionOutput(tagged, 0);
                }
                return null;
            }
        }
        return null;
    }

    /// Corre un comando auxiliar de Grepy (reintento, ventana de brg,
    /// contraste con exact) y devuelve su texto; "" si falló.
    fn grepyFollowup(self: *ThriftyApp, cmd: []const u8) ![]const u8 {
        const executed = try self.executeCommandLiveEx(cmd, false);
        const out = executed.out orelse return "";
        return outputTextOf(out);
    }

    /// Post-proceso Grepy (PLAN_GREPY_INDEXACION fase 5): la forma de la
    /// salida, los follow-ups y las notas, antes de que el modelo la vea.
    fn finishGrepyOutput(self: *ThriftyApp, action: std.json.Value, cmd: []const u8, out: std.json.Value) !std.json.Value {
        if (out != .object or action != .object) return out;
        const meta_v = action.object.get("grepy_meta") orelse return out;
        if (meta_v != .object) return out;
        const meta = meta_v.object;
        // Todo lo intermedio va a una arena de esta llamada; solo el texto
        // final se copia al historial.
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const mode = metaStr(meta, "mode") orelse return out;
        var engine = metaStr(meta, "engine") orelse "";
        const query = metaStr(meta, "query") orelse "";
        const op = metaStr(meta, "op") orelse "";
        const limit: ?u32 = if (meta.get("limit")) |l| (if (l == .integer and l.integer > 0) @intCast(@min(l.integer, std.math.maxInt(u32))) else null) else null;
        const original = outputTextOf(out);
        var text: []const u8 = original;
        var rc = outputReturnCodeOf(out);
        var notes: std.ArrayList([]const u8) = .empty;
        const rt = grepy_runtime.getCurrent();
        const root_dir = if (rt) |r| r.root else "";

        // 1. Otro proceso escribe el índice: reintento corto. Solo en los
        //    motores con índice, con error, y con el aviso al principio (una
        //    búsqueda exact de "LOCK.BUSY" no es un lock).
        //    Hasta ~20 s en total (1+2+3+4+5+5), como prometía el plan
        //    (antes eran 2 × 3 s); Esc corta la espera.
        //    Las decisiones salen de `grepy_shape.postPlan` (pura).
        // concept listo para el respaldo tras un exact vacío (2.3): semble
        // con índice, no construyéndose, y a lo sumo uno por paso.
        const concept_ready_semble = if (rt) |r| (r.concept_semble and r.isReady(.semble) and !r.conceptUnavailable() and !r.conceptBuilding()) else false;
        const plan_in: grepy_shape.PostInput = .{
            .mode = mode,
            .engine = engine,
            .op = op,
            .cmd = cmd,
            .listing = metaBool(meta, "listing"),
            .has_path = metaStr(meta, "path") != null,
            .query = query,
            .concept_ready = concept_ready_semble and !self.after_miss_in_batch,
        };
        var tries: usize = 0;
        while (tries < grepy_shape.lock_retry_delays_s.len and !self.cancel_requested) : (tries += 1) {
            var pi = plan_in;
            pi.rc = rc;
            pi.text = text;
            if (!grepy_shape.postPlan(pi).lock_retry) break;
            const again = try self.grepyFollowupFull(try std.fmt.allocPrint(a, "sleep {d}; {s}", .{ grepy_shape.lock_retry_delays_s[tries], cmd }));
            text = again.text;
            rc = again.rc;
        }
        // 1b. concept mientras se construye su índice (primer build de un
        //     repo grande): hasta 20 s de espera, cortable con Esc. Si
        //     termina, se busca con el motor de verdad; si no, queda el
        //     respaldo de texto con su aviso.
        const wait_plan = blk: {
            var pi = plan_in;
            pi.rc = rc;
            pi.text = text;
            break :blk grepy_shape.postPlan(pi);
        };
        if (wait_plan.concept_wait) if (rt) |r| {
            const t0 = fsutil.nowF64();
            var waited: u64 = 0;
            while (waited < grepy_shape.concept_wait_ms and !self.cancel_requested and r.conceptUnavailable() and r.conceptBuilding()) : (waited += grepy_shape.concept_wait_step_ms) {
                _ = try self.grepyFollowup(try std.fmt.allocPrint(a, "sleep {d}.{d}", .{ grepy_shape.concept_wait_step_ms / 1000, (grepy_shape.concept_wait_step_ms % 1000) / 100 }));
            }
            if (!r.conceptUnavailable() and !self.cancel_requested) {
                const opts = r.buildOptions();
                const args: grepy_mod.Args = .{
                    .query = query,
                    .mode = .concept,
                    .path = metaStr(meta, "path"),
                    .file_type = metaStr(meta, "file_type"),
                    .include = metaStr(meta, "include"),
                    .limit = limit,
                };
                const again = try self.grepyFollowupFull(try grepy_mod.buildCommandWith(a, args, opts));
                text = again.text;
                rc = again.rc;
                engine = @tagName(opts.concept);
                try notes.append(a, try std.fmt.allocPrint(a, "[Grepy: waited {d:.0} s for the concept index to finish its first build.]", .{fsutil.nowF64() - t0}));
            }
        };
        const graph_text = text;
        const plan = blk: {
            var pi = plan_in;
            pi.engine = engine;
            pi.rc = rc;
            pi.text = text;
            break :blk grepy_shape.postPlan(pi);
        };

        // 2. La forma según modo y motor.
        if (plan.shape == .rg_json) {
            text = try grepy_shape.budgetPlain(a, try grepy_shape.shapeRgJson(a, text, limit), grepy_shape.budget_cp);
        } else if (plan.shape == .listing) {
            text = try grepy_shape.budgetPlain(a, text, grepy_shape.budget_cp);
        } else if (plan.shape == .lines) {
            text = try grepy_shape.budgetLines(a, text, grepy_shape.budget_cp);
        } else if (plan.shape == .semble_brg) {
            // semble devuelve rutas relativas a la raíz: el filtro también.
            var path_rel: ?[]const u8 = metaStr(meta, "path");
            if (path_rel) |p| {
                if (p.len > 0 and p[0] == '/') {
                    path_rel = try grepy_mod.rootRelative(a, p, .{ .root = root_dir });
                } else {
                    const cwd_rel = if (rt) |r| r.cwd_rel else "";
                    const joined = try std.fs.path.resolvePosix(a, &.{ "/", cwd_rel, p });
                    path_rel = if (joined.len <= 1) null else joined[1..];
                }
            }
            // Las raíces salen del query limpio o traducido (1.3): `a|b`,
            // camelCase partidos y español técnico pasado a inglés, para que
            // la ventana de brg y el re-rank RRF funcionen también en español.
            const eng_query = try grepy_query.conceptEngineQuery(a, query);
            const stems = try grepy_mod.queryStems(a, eng_query);
            const has_en_stems = grepy_query.langOf(query) != .es or !std.mem.eql(u8, eng_query, try grepy_query.conceptQueryText(a, query));
            const filter: grepy_shape.BrgFilter = .{
                .path = path_rel,
                .file_type = metaStr(meta, "file_type"),
                .include = metaStr(meta, "include"),
                .max_files = if (limit) |n| @min(n, 30) else 10,
                .stems = if (has_en_stems) stems else &.{},
                .dominant_ext = if (rt) |r| r.dominant_ext else null,
            };
            const c_args: grepy_mod.Args = .{
                .query = query,
                .mode = .concept,
                .path = metaStr(meta, "path"),
                .file_type = metaStr(meta, "file_type"),
                .include = metaStr(meta, "include"),
                .limit = limit,
            };
            if (try self.sembleHitsCleanWith(a, text, cmd, c_args, filter, root_dir)) |hits| {
                const rg_out = if (has_en_stems) (if (try grepy_shape.brgCommand(a, hits, stems, root_dir)) |c| try self.grepyFollowup(c) else "") else "";
                text = try grepy_shape.formatBrg(a, hits, rg_out, if (has_en_stems) stems else &.{}, filter);
                // #46: rutas desde el cwd de la sesión, como exact y sed.
                if (rt) |r| text = try grepy_shape.relativizeToCwd(a, text, r.cwd_rel);
                if (grepy_query.langOf(query) == .es) try notes.append(a, grepy_query.spanish_note);
            }
        } else if (plan.freshness == .zg and rc == 0) {
            if (rt) |r| text = try grepy_shape.relativizeToCwd(a, text, r.cwd_rel);
            text = try grepy_shape.budgetPlain(a, text, grepy_shape.budget_cp);
        } else if (plan.shape == .cbm_calls or plan.shape == .cbm_affected or plan.shape == .cbm_node) {
            if (std.mem.startsWith(u8, text, "__CBM_SQL_READY__\n")) {
                text = text["__CBM_SQL_READY__\n".len..];
                rc = 0;
            } else if (plan.shape == .cbm_calls) {
                const impact_hops: u32 = if (std.mem.eql(u8, op, "impact")) 2 else 1;
                var rows = (try grepy_cbm.parseRows(a, text)) orelse null;
                var totals = grepy_cbm.parseTotals(text);
                // `Type::name` cuyo tipo no está en el nombre calificado de
                // cbm (métodos de structs Zig): se pregunta sin el tipo.
                if (rows != null and rows.?.len == 0 and grepy_cbm.splitSymbol(query).qualifier != null) {
                    if (rt) |r| {
                        const again_cmd = try grepy_cbm.buildCallsCommandQuery(a, query, metaStr(meta, "path"), !std.mem.eql(u8, op, "callees"), r.buildOptions(), false, impact_hops);
                        const again = try self.grepyFollowup(again_cmd);
                        rows = (try grepy_cbm.parseRows(a, again)) orelse rows;
                        totals = grepy_cbm.parseTotals(again);
                    }
                }
                if (rows) |r| {
                    text = try grepy_cbm.formatCallsTotals(a, r, query, !std.mem.eql(u8, op, "callees"), totals);
                    rc = 0;
                }
            } else if (plan.shape == .cbm_affected) {
                // Los archivos que llegan al pedido, separando los tests.
                if (try grepy_cbm.parseRows(a, text)) |rows| if (rt) |r| {
                    const opts = r.buildOptions();
                    const files = try grepy_cbm.affectedFiles(a, .{ .query = query, .mode = .graph, .graph_op = .affected, .path = metaStr(meta, "path") }, opts);
                    var known = rows.len > 0;
                    if (!known) for (files) |f| {
                        if (try grepy_cbm.parseRows(a, try self.grepyFollowup(try grepy_cbm.buildFileKnownCommand(a, f, opts)))) |kr| if (kr.len > 0) {
                            known = true;
                            break;
                        };
                    };
                    var inline_tests: std.ArrayList([]const u8) = .empty;
                    for (files) |f| {
                        // Solo fuentes del proyecto (nunca un `..` ni un FIFO).
                        if (!(std.mem.endsWith(u8, f, ".zig") or std.mem.endsWith(u8, f, ".rs"))) continue;
                        if (f.len == 0 or f[0] == '/' or std.mem.indexOf(u8, f, "..") != null) continue;
                        const content = fsutil.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ r.root, f })) catch continue;
                        if (grepy_cbm.hasInlineTests(f, content)) try inline_tests.append(a, f);
                    }
                    text = try grepy_cbm.formatAffected(a, rows, .{ .files = files, .known = known, .inline_tests = inline_tests.items, .totals = grepy_cbm.parseTotals(text) });
                    rc = 0;
                };
            } else if (rt) |r| {
                if (std.mem.eql(u8, op, "node") or std.mem.eql(u8, op, "explore")) {
                    const res = try self.resolveCbmNode(a, r, query, meta, text);
                    text = res.text;
                    if (res.resolved) rc = 0;
                } else {
                    text = try grepy_cbm.relativizePaths(a, text, r.root);
                }
            }
        }

        // 2d. #46: exact con un `path` que no existe desde el cwd pero sí
        //     desde la raíz (sesión en subcarpeta: el modelo copió una ruta de
        //     concept o graph): se busca desde la raíz y se avisa.
        if (std.mem.eql(u8, mode, "exact") and grepy_shape.rgPathMissing(rc, text) and !self.cancel_requested) {
            if (rt) |r| if (r.cwd_rel.len > 0) if (metaStr(meta, "path")) |p| {
                if (p.len > 0 and p[0] != '/' and !std.mem.startsWith(u8, p, "..")) {
                    const abs_from_root = try std.fmt.allocPrint(a, "{s}/{s}", .{ r.root, p });
                    if (fsutil.fileExists(a, abs_from_root)) {
                        // La misma búsqueda con la ruta desde el cwd (`../`×n + p).
                        var depth: usize = 0;
                        var itd = std.mem.tokenizeScalar(u8, r.cwd_rel, '/');
                        while (itd.next()) |_| depth += 1;
                        var rel: std.ArrayList(u8) = .empty;
                        var k: usize = 0;
                        while (k < depth) : (k += 1) try rel.appendSlice(a, "../");
                        try rel.appendSlice(a, p);
                        const quoted_old = try std.fmt.allocPrint(a, "'{s}'", .{p});
                        const quoted_new = try std.fmt.allocPrint(a, "'{s}'", .{rel.items});
                        if (std.mem.indexOf(u8, cmd, quoted_old) != null) {
                            const again = try self.grepyFollowupFull(try std.mem.replaceOwned(u8, a, cmd, quoted_old, quoted_new));
                            if (!self.cancel_requested and again.rc != 2) {
                                const sub_plan = grepy_shape.postPlan(.{
                                    .mode = "exact",
                                    .engine = engine,
                                    .cmd = cmd,
                                    .listing = plan_in.listing,
                                    .rc = again.rc,
                                    .text = again.text,
                                });
                                text = if (again.rc == 0) switch (sub_plan.shape) {
                                    .rg_json => try grepy_shape.budgetPlain(a, try grepy_shape.shapeRgJson(a, again.text, limit), grepy_shape.budget_cp),
                                    .listing => try grepy_shape.budgetPlain(a, again.text, grepy_shape.budget_cp),
                                    else => try grepy_shape.budgetLines(a, again.text, grepy_shape.budget_cp),
                                } else again.text;
                                rc = again.rc;
                                try notes.append(a, try grepy_shape.pathFromRootNote(a, p, rel.items));
                            }
                        }
                    }
                }
            };
        }

        // 2e. PLAN_CONCEPT 2.3 / 2.5 / 2.6: concept (semble) corre sin
        //     decisión del modelo y sus mejores archivos, con su línea de
        //     evidencia, viajan en la misma observación:
        //     - 2.3: exact sin resultados con una idea de varias palabras o
        //       una alternancia de nombres;
        //     - 2.5: cadena de adivinanzas (alternancia de grafías, o el
        //       tercer exact seguido que comparte palabras con los dos
        //       anteriores), con resultados o sin ellos: 127 de 372 exact
        //       reales eran eso y la pista sola no los cortaba;
        //     - 2.6: exact desbordado (recortado) con una pregunta de varias
        //       palabras: concept ordena los archivos por significado.
        //     A lo sumo uno por paso; nunca durante el primer build; nunca
        //     con Esc.
        //     2.5 solo cuando el exact NO resolvió (vacío o desbordado): si la
        //     grafía adivinada acertó y la salida es legible, el modelo ya
        //     tiene su respuesta y el bloque sería ruido (auditoría: un
        //     bloque cayó sobre 6 872 caracteres que ya contestaban). Hasta
        //     `concept_chain_max` por sesión; al correr, la cadena se reinicia
        //     como hacía la pista 2.2.
        var concept_block_ran = false;
        const exact_unresolved = rc != 0 or grepy_shape.wasCut(text);
        const concept_block_header: ?[]const u8 = blk: {
            if (plan.concept_after_miss) break :blk grepy_query.after_miss_header;
            if (!std.mem.eql(u8, mode, "exact") or !concept_ready_semble or self.after_miss_in_batch) break :blk null;
            if (exact_unresolved and self.concept_chain_given < concept_chain_max and
                (grepy_query.guessingIdentifiers(query) or self.exactChainContinues(query))) break :blk grepy_query.after_chain_header;
            if (rc == 0 and grepy_shape.wasCut(text) and grepy_shape.conceptWorthMiss(query)) break :blk grepy_query.after_flood_header;
            break :blk null;
        };
        if (concept_block_header) |header| if (!self.cancel_requested) {
            if (rt) |r| {
                const outside = if (metaStr(meta, "path")) |p| grepy_mod.pathOutsideRoot(p, r.root, r.cwd_rel) else false;
                if (!outside) {
                    self.after_miss_in_batch = true;
                    // En una cadena de grafías el query de concept son las
                    // palabras de esas grafías (2.2), no el regex.
                    const c_query: []const u8 = if (std.mem.eql(u8, header, grepy_query.after_chain_header)) blk2: {
                        const suggested = try grepy_query.suggestConceptQuery(a, query);
                        break :blk2 if (suggested.len >= 3) suggested else query;
                    } else query;
                    if (try self.conceptBlockFor(a, r, c_query, .{
                        .path = metaStr(meta, "path"),
                        .file_type = metaStr(meta, "file_type"),
                        .include = metaStr(meta, "include"),
                    }, header, 5, grepy_shape.after_miss_budget_cp, root_dir)) |block| {
                        concept_block_ran = true;
                        if (std.mem.eql(u8, header, grepy_query.after_chain_header)) {
                            self.concept_chain_given += 1;
                            self.resetExactChain();
                        }
                        const head = std.mem.trimEnd(u8, text, "\n");
                        text = if (head.len > 0) try std.fmt.allocPrint(a, "{s}\n{s}", .{ head, block }) else block;
                    }
                }
            }
        };

        // 2f. #46: graph da rutas desde la raíz del proyecto; en una sesión
        //     en subcarpeta se dice una vez (exact y sed trabajan desde el cwd).
        if (std.mem.eql(u8, mode, "graph") and !self.graph_root_paths_told and plan.shape != .file_map) {
            if (rt) |r| if (r.cwd_rel.len > 0 and !std.mem.eql(u8, engine, "none")) {
                try notes.append(a, try std.fmt.allocPrint(a, "[Grepy: graph paths are relative to the project root ({s}); this session runs in {s}/.]", .{ r.root, r.cwd_rel }));
                self.graph_root_paths_told = true;
            };
        }

        // 2a. El mapa de un archivo (graph node con una ruta, grepy_read): el
        //     del motor si describe el contenido actual; si no lo conoce o
        //     quedó viejo, el nativo (del contenido, sin índice).
        var map_key: ?[]const u8 = null;
        if (plan.shape == .file_map) {
            const base = self.sessionDirAlloc(a) catch "";
            var resolved_key: ?[]const u8 = std.fs.path.resolve(a, &.{ base, query }) catch null;
            var read_content: ?[]const u8 = if (resolved_key) |k| (fsutil.readFileAlloc(a, k) catch null) else null;
            if (read_content == null) {
                if (rt) |r| if (r.cwd_rel.len > 0 and query.len > 0 and query[0] != '/' and !std.mem.startsWith(u8, query, "..")) {
                    if (std.fs.path.resolve(a, &.{ r.root, query })) |root_key| {
                        if (fsutil.readFileAlloc(a, root_key)) |rc_text| {
                            resolved_key = root_key;
                            read_content = rc_text;
                        } else |_| {}
                    } else |_| {}
                };
            }
            if (resolved_key) |key| if (read_content) |content| {
                if (content.len <= grepy_read.max_file_bytes) {
                    const fl = try grepy_read.splitFileLines(a, content);
                    const hash: u64 = if (self.opts.aider) aiderContentHash(content) else 0;
                    // AIDER: el mapa ya está en el contexto (otro graph,
                    // el de lo que falta leer o un adjunto) y el archivo
                    // no cambió desde entonces: la nota corta, no otra
                    // copia. Si cambió o el mapa salió del contexto, como
                    // siempre.
                    if (self.opts.aider and self.opts.grepy_reads and self.aiderMapAbove(key, hash, try self.readLedgerValid(a))) {
                        text = try aider.mentions.mapRepeatNote(a, query);
                        rc = 0;
                        self.logAider(.{ .feature = .map_repeat_avoided, .file = query, .lines = fl.lines.len, .source = "graph" });
                        // Si una compactación saca ese mapa antes del
                        // request, la nota se cambia por el mapa.
                        self.aiderRecordStub(callIdOf(action), key, query, text, hash);
                    } else {
                        const map = try grepy_read.fileMapFor(a, engine, text, key, fl.lines);
                        text = try grepy_read.formatFullMap(a, query, @intCast(fl.lines.len), map);
                        rc = 0;
                        map_key = key;
                        engine = @tagName(map.source);
                        if (self.opts.aider and self.opts.grepy_reads) {
                            const call_id = callIdOf(action);
                            const ci: ?u32 = if (call_id.len > 0) try self.read_ledger.callIndex(self.alloc, call_id) else null;
                            self.aiderNoteMapHash(key, hash, ci);
                        }
                    }
                }
            };
        }

        // 2b. codegraph no conoce el símbolo (su PRIMERA línea lo dice) y
        //     cbm sí indexó el proyecto: se le pregunta a cbm.
        var answered_by_cbm = false;
        if ((plan.cbm_fallback or plan.rust_via_cbm) and !self.cancel_requested) {
            if (rt) |r| if (r.isReady(.cbm)) {
                var opts = r.buildOptions();
                opts.codegraph_ready = false;
                opts.graph_primary = .cbm;
                const calls = std.mem.eql(u8, op, "callers") or std.mem.eql(u8, op, "callees") or std.mem.eql(u8, op, "impact");
                const why = if (plan.rust_via_cbm) "[Grepy: Rust symbol; answered by codebase-memory-mcp, more accurate than codegraph on Rust.]" else "[Grepy: codegraph does not know this symbol; answered by codebase-memory-mcp.]";
                if (calls) {
                    const inbound = !std.mem.eql(u8, op, "callees");
                    const hops: u32 = if (std.mem.eql(u8, op, "impact")) 2 else 1;
                    if (try grepy_cbm_sql.queryCalls(a, opts, query, metaStr(meta, "path"), inbound, hops)) |sql_rows| {
                        if (sql_rows.len > 0) {
                            text = try std.fmt.allocPrint(a, "{s}\n{s}", .{ why, try grepy_cbm.formatCalls(a, sql_rows, query, inbound) });
                            rc = 0;
                            answered_by_cbm = true;
                        }
                    } else {
                        const args: grepy_mod.Args = .{ .query = query, .mode = .graph, .graph_op = grepy_mod.parseGraphOp(op), .path = metaStr(meta, "path") };
                        const alt_cmd = try grepy_mod.buildCommandWith(a, args, opts);
                        const alt = try self.grepyFollowup(alt_cmd);
                        var rows = try grepy_cbm.parseRows(a, alt);
                        var totals = grepy_cbm.parseTotals(alt);
                        if (rows != null and rows.?.len == 0 and grepy_cbm.splitSymbol(query).qualifier != null) {
                            const again_cmd = try grepy_cbm.buildCallsCommandQuery(a, query, metaStr(meta, "path"), inbound, opts, false, hops);
                            const again = try self.grepyFollowup(again_cmd);
                            rows = (try grepy_cbm.parseRows(a, again)) orelse rows;
                            totals = grepy_cbm.parseTotals(again);
                        }
                        if (rows) |rs| if (rs.len > 0) {
                            text = try std.fmt.allocPrint(a, "{s}\n{s}", .{ why, try grepy_cbm.formatCallsTotals(a, rs, query, inbound, totals) });
                            rc = 0;
                            answered_by_cbm = true;
                        };
                    }
                } else {
                    const args: grepy_mod.Args = .{ .query = query, .mode = .graph, .graph_op = grepy_mod.parseGraphOp(op), .path = metaStr(meta, "path") };
                    const alt_cmd = try grepy_mod.buildCommandWith(a, args, opts);
                    const alt = try self.grepyFollowup(alt_cmd);
                    const res = try self.resolveCbmNode(a, r, query, meta, alt);
                    if (res.resolved) {
                        text = try std.fmt.allocPrint(a, "[Grepy: codegraph does not know this symbol; answered by codebase-memory-mcp.]\n{s}", .{res.text});
                        rc = 0;
                        answered_by_cbm = true;
                    }
                }
            };
        }

        // `affected` espera rutas de archivo, no símbolos.
        if (std.mem.eql(u8, mode, "graph") and std.mem.eql(u8, op, "affected") and metaStr(meta, "path") == null) {
            const q_trim = std.mem.trim(u8, query, " \t\r\n");
            if (q_trim.len > 0 and !grepy_read.looksLikeFilePath(q_trim) and std.mem.indexOfAny(u8, q_trim, "/\\.") == null) {
                try notes.append(a, "[Grepy: 'affected' expects file paths (e.g. 'src/auth.rs'), not symbol names; use graph_op='impact' or 'callers' for a symbol.]");
            }
        }

        // 2c. Una ruta fuera del proyecto: concept y graph solo conocen su
        //     índice (antes respondían 0 hits o "not found" sin avisar).
        if (plan.outside_check) {
            if (rt) |r| {
                if (grepy_mod.pathOutsideRoot(metaStr(meta, "path").?, r.root, r.cwd_rel)) {
                    try notes.append(a, try std.fmt.allocPrint(a, "[Grepy: path '{s}' is outside the indexed project ({s}); concept and graph only cover that project. exact can search any folder.]", .{ metaStr(meta, "path").?, r.root }));
                }
            }
        }

        // 3. Un grafo que no vio nada se contrasta con exact (desde la raíz,
        //    descontando la propia definición).
        if (plan.contrast and !answered_by_cbm and !self.cancel_requested) {
            const none = if (std.mem.eql(u8, engine, "codegraph"))
                grepy_shape.codegraphFoundNone(op, graph_text)
            else
                std.mem.startsWith(u8, text, "No callers of");
            if (none) if (try grepy_shape.crossCheckCommandIn(a, query, root_dir)) |c| {
                const res = try self.grepyFollowupFull(c);
                // Esc o un error del contraste: no se afirma nada.
                if (!self.cancel_requested and (res.rc == 0 or res.rc == 1)) {
                    const defs = try grepy_shape.codegraphDefinitionFiles(a, graph_text);
                    if (try grepy_shape.crossCheckNoteMinus(a, query, res.text, defs)) |note| try notes.append(a, note);
                }
            };
        }

        // Toda salida de graph cabe bajo los cortes, en líneas enteras.
        if (plan.budget_graph) text = try grepy_shape.budgetPlain(a, text, grepy_shape.budget_cp);
        // Grepy en la lectura: el código de `graph node` que ya está en el
        // contexto sin cambios no se repite (la traza sí).
        if (self.opts.grepy_reads and std.mem.eql(u8, mode, "graph") and std.mem.eql(u8, op, "node")) {
            const valid = try self.readLedgerValid(a);
            if (try grepy_read.dedupeNodeSource(a, text, if (rt) |r| r.root else try self.sessionDirAlloc(a), &self.read_ledger, valid)) |t| text = t;
        }

        // 4. Frescura: el grafo (y zg) no ven lo que cambió después de su
        //    índice; semble se refresca al consultar.
        if (rt) |r| {
            const zg_stale = plan.freshness == .zg;
            if (plan.freshness != .none and r.isDirty()) {
                const view = try r.dirtySnapshot(a, 5);
                const which: grepy_runtime.Engine = if (std.mem.eql(u8, engine, "cbm")) .cbm else if (zg_stale) .zg else .codegraph;
                if (try grepy_shape.staleNote(a, view.named, view.extra, r.isRefreshing(which))) |note| try notes.append(a, note);
            }
        }

        // 5. Pistas de exact (Grepy en la lectura), una de cada tipo por
        //    sesión: buscar una definición conocida → graph node; adivinar
        //    palabras → concept.
        if (self.opts.grepy_reads and std.mem.eql(u8, mode, "exact")) {
            if (rt) |r| {
                if (!self.read_hint_definition and (r.isReady(.codegraph) or r.isReady(.cbm))) {
                    if (grepy_read.definitionSearchName(query)) |name| {
                        try notes.append(a, try std.fmt.allocPrint(a, grepy_read.hint_definition_fmt, .{name}));
                        self.read_hint_definition = true;
                    }
                }
                if (!self.read_hint_concept and !r.conceptUnavailable() and
                    (grepy_read.guessingWords(query) or (rc == 1 and grepy_read.plainPhrase(query))))
                {
                    try notes.append(a, grepy_read.hint_concept);
                    self.read_hint_concept = true;
                }
            }
        }
        // 5b. PLAN_CONCEPT 2.2 (con Grepy, sin depender de las lecturas):
        //     nombres adivinados (`payDebt|debtPayment`, la forma dominante
        //     del exact real) o el tercer exact seguido que comparte palabras
        //     con los dos anteriores. Propone el query de concept hecho de
        //     las palabras de esas grafías. Una por cadena, hasta 3 por
        //     sesión, no si el respaldo de concept ya corrió en esta misma
        //     observación, nunca con concept en construcción.
        if (std.mem.eql(u8, mode, "exact")) {
            if (rt) |r| {
                if (!r.conceptUnavailable() and self.hint_names_given < 3 and !concept_block_ran) {
                    const chain = self.exactChainContinues(query);
                    if (grepy_query.guessingIdentifiers(query) or chain) {
                        const suggested = try grepy_query.suggestConceptQuery(a, query);
                        if (suggested.len >= 3) {
                            try notes.append(a, try grepy_query.hintNames(a, suggested));
                            self.hint_names_given += 1;
                            self.resetExactChain();
                        }
                    }
                }
                self.pushExactChain(query);
            }
        }

        const head_note = metaStr(meta, "note");
        if (notes.items.len == 0 and head_note == null and std.mem.eql(u8, text, original) and rc == outputReturnCodeOf(out)) {
            self.logGrepyUsage(a, action, meta, engine, rc, original, original);
            self.recordGrepyShown(a, action, mode, op, original, map_key);
            return out;
        }
        var body: std.ArrayList(u8) = .empty;
        if (head_note) |n| try body.print(a, "{s}\n", .{n});
        try body.appendSlice(a, text);
        for (notes.items) |n| try body.print(a, "\n{s}", .{n});
        self.logGrepyUsage(a, action, meta, engine, rc, original, body.items);
        self.recordGrepyShown(a, action, mode, op, body.items, map_key);
        const sa = try self.stepAlloc();
        var obj = try out.object.clone(sa);
        try obj.put(sa, "output", .{ .string = try sa.dupe(u8, body.items) });
        try obj.put(sa, "returncode", .{ .integer = rc });
        return .{ .object = obj };
    }

    const ConceptScope = struct { path: ?[]const u8 = null, file_type: ?[]const u8 = null, include: ?[]const u8 = null };

    /// Corre concept (semble) con `query` y devuelve el bloque formateado
    /// (cabecera + los `max_files` mejores archivos con su línea de
    /// evidencia, bajo `budget`), o null si no hubo archivos, falló o se
    /// canceló. Es lo que comparten el respaldo tras un exact vacío (2.3),
    /// la cadena de adivinanzas (2.5), el desborde (2.6) y la orientación
    /// del turno (2.4).
    fn conceptBlockFor(self: *ThriftyApp, a: std.mem.Allocator, r: *grepy_runtime.Runtime, query: []const u8, scope: ConceptScope, header: []const u8, max_files: usize, budget: usize, root_dir: []const u8) !?[]const u8 {
        return self.conceptBlockForTimed(a, r, query, scope, header, max_files, budget, root_dir, harness_command_timeout_s);
    }

    fn conceptBlockForTimed(self: *ThriftyApp, a: std.mem.Allocator, r: *grepy_runtime.Runtime, query: []const u8, scope: ConceptScope, header: []const u8, max_files: usize, budget: usize, root_dir: []const u8, timeout_s: u32) !?[]const u8 {
        const opts = r.buildOptions();
        const args: grepy_mod.Args = .{
            .query = query,
            .mode = .concept,
            .path = scope.path,
            .file_type = scope.file_type,
            .include = scope.include,
        };
        const c_cmd = try grepy_mod.buildCommandWith(a, args, opts);
        const warm_json = if (opts.concept == .semble) try grepy_semble_daemon.searchWarm(a, args, opts, null) else null;
        const res = if (warm_json) |wj| blk: {
            break :blk FollowupResult{ .text = wj, .rc = 0 };
        } else try self.grepyFollowupFullTimed(c_cmd, timeout_s);
        if (self.cancel_requested or res.rc != 0) return null;
        var path_rel: ?[]const u8 = scope.path;
        if (path_rel) |p| {
            if (p.len > 0 and p[0] == '/') {
                path_rel = try grepy_mod.rootRelative(a, p, .{ .root = root_dir });
            } else {
                const joined = try std.fs.path.resolvePosix(a, &.{ "/", r.cwd_rel, p });
                path_rel = if (joined.len <= 1) null else joined[1..];
            }
        }
        const eng_query = try grepy_query.conceptEngineQuery(a, query);
        const stems = try grepy_mod.queryStems(a, eng_query);
        const has_en_stems = grepy_query.langOf(query) != .es or !std.mem.eql(u8, eng_query, try grepy_query.conceptQueryText(a, query));
        const filter: grepy_shape.BrgFilter = .{
            .path = path_rel,
            .file_type = scope.file_type,
            .include = scope.include,
            .max_files = max_files,
            .stems = if (has_en_stems) stems else &.{},
            .dominant_ext = r.dominant_ext,
        };
        const hits = (try self.sembleHitsCleanWith(a, res.text, c_cmd, args, filter, root_dir)) orelse return null;
        if (hits.files.len == 0) return null;
        const rg_out = if (has_en_stems) (if (try grepy_shape.brgCommand(a, hits, stems, root_dir)) |c| try self.grepyFollowup(c) else "") else "";
        var brg = try grepy_shape.formatBrg(a, hits, rg_out, if (has_en_stems) stems else &.{}, filter);
        brg = try grepy_shape.relativizeToCwd(a, brg, r.cwd_rel);
        const block = (try grepy_shape.formatConceptBlock(a, brg, header, !self.after_miss_engine_told, budget)) orelse return null;
        self.after_miss_engine_told = true;
        return block;
    }

    /// PLAN_CONCEPT 2.4: la orientación del turno. Si el mensaje del usuario
    /// describe un comportamiento y concept está listo, concept ya buscó
    /// cuando el modelo da su primer paso: los mejores archivos viajan en la
    /// nota del turno. En español (recall 0,26) solo se le recuerda al modelo
    /// que concept está listo. null si nada aplica. Se registra en el log de
    /// uso como una llamada de concept con op "orientation".
    fn grepyOrientationNote(self: *ThriftyApp, text: []const u8) !?[]u8 {
        if (!self.opts.grepy_orientation) return null;
        if (!grepy_query.orientationWorth(text)) return null;
        const r = grepy_runtime.getCurrent() orelse return null;
        if (!(r.concept_semble and r.isReady(.semble) and !r.conceptUnavailable() and !r.conceptBuilding())) return null;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const t0 = fsutil.nowF64();
        const query = if (grepy_query.langOf(text) == .es) blk: {
            if (try grepy_query.spanishCodeOrientationQuery(a, text)) |es_code_q| {
                break :blk es_code_q;
            }
            // Prosa pura en español sin símbolos de código: nota estática una vez por sesión.
            if (self.orientation_spanish_told) return null;
            self.orientation_spanish_told = true;
            self.logConceptOrientation(a, "note", 0, 0, grepy_query.orientation_spanish_note.len, t0);
            return try self.alloc.dupe(u8, grepy_query.orientation_spanish_note);
        } else try grepy_query.orientationQuery(a, text);
        if (query.len < 12) return null;
        // El pie dice qué pasa mientras semble corre (≈16 ms en caliente; tope 4 s en frío).
        self.setCurrentActivityAs("Grepy", "concept orientation");
        defer self.clearCurrentActivity();
        self.paintFrame() catch {};
        const block = (try self.conceptBlockForTimed(a, r, query, .{}, grepy_query.orientation_header, 5, grepy_shape.orientation_budget_cp, r.root, 4)) orelse {
            self.logConceptOrientation(a, "none", 1, query.len, 0, t0);
            return null;
        };
        const note = try std.fmt.allocPrint(self.alloc, "{s}\n{s}", .{ block, grepy_query.orientation_footer });
        self.logConceptOrientation(a, "block", 0, query.len, note.len, t0);
        return note;
    }

    /// Línea del log de uso para la orientación (misma forma que las
    /// llamadas de Grepy; call_id "orientation", op "orientation";
    /// `waited_s` guarda aquí lo que tardó la orientación entera).
    fn logConceptOrientation(self: *ThriftyApp, a: std.mem.Allocator, kind: []const u8, rc: i64, query_chars: usize, out_chars: usize, t0: f64) void {
        if (self.opts.grepy_usage_path.len == 0) return;
        const kinds = [_][]const u8{ "concept_orientation", kind };
        const line = grepy_shape.usageLine(a, .{
            .ts = fsutil.nowF64(),
            .session = self.session_id,
            .call_id = "orientation",
            .mode = "concept",
            .op = "orientation",
            .engine = "semble",
            .rc = rc,
            .chars_raw = 0,
            .chars_out = out_chars,
            .query_chars = query_chars,
            .has_path = false,
            .multiline = false,
            .kinds = &kinds,
            .waited_s = fsutil.nowF64() - t0,
            .shape = "",
            .lang = "",
        }) catch return;
        fsutil.appendFile(a, self.opts.grepy_usage_path, line, grepy_usage_max_bytes) catch {};
    }

    /// Resuelve `get_code_snippet` en `cbm`: reintenta sin calificador para
    /// Zig/C++/rutas (`Store::save`, `file.rs::fn`), desambigua por `path` o
    /// `.Tipo.`, relativiza rutas y numera las líneas del snippet.
    fn resolveCbmNode(
        self: *ThriftyApp,
        a: std.mem.Allocator,
        r: *grepy_runtime.Runtime,
        query: []const u8,
        meta: std.json.ObjectMap,
        initial: []const u8,
    ) !struct { text: []const u8, resolved: bool } {
        const opts = r.buildOptions();
        const sym = grepy_cbm.splitSymbol(query);
        const path_hint = metaStr(meta, "path") orelse sym.file;
        var cur = initial;
        const cbmNotFound = struct {
            fn f(s: []const u8) bool {
                return std.mem.indexOf(u8, s, "symbol not found") != null or
                    (std.mem.indexOf(u8, s, "not found") != null and std.mem.indexOf(u8, s, "\"status\":\"ambiguous\"") == null);
            }
        }.f;
        if (cbmNotFound(cur) and (sym.qualifier != null or sym.file != null) and !self.cancel_requested) {
            if (!std.mem.eql(u8, sym.name, std.mem.trim(u8, query, " \t\r\n"))) {
                cur = try self.grepyFollowup(try grepy_cbm.nodeCommand(a, sym.name, opts));
            }
        }
        if (try grepy_cbm.parseAmbiguity(a, cur)) |amb| {
            var picked: ?[]const u8 = if (path_hint) |p| grepy_cbm.pickByPath(amb, p) else null;
            if (picked == null and path_hint == null and sym.qualifier != null) {
                picked = try grepy_cbm.pickByQualifier(a, amb, sym.qualifier.?);
            }
            if (picked) |qn| {
                cur = try self.grepyFollowup(try grepy_cbm.nodeCommand(a, qn, opts));
            } else {
                const rel = try grepy_cbm.formatAmbiguity(a, amb, query);
                return .{ .text = try grepy_cbm.relativizePaths(a, rel, r.root), .resolved = true };
            }
        }
        if (cur.len == 0 or cbmNotFound(cur) or std.mem.indexOf(u8, cur, "\"status\":\"ambiguous\"") != null or std.mem.indexOf(u8, cur, "\"error\"") != null) {
            return .{ .text = cur, .resolved = false };
        }
        cur = try grepy_cbm.relativizePaths(a, cur, r.root);
        cur = try grepy_cbm.numberSnippet(a, cur);
        return .{ .text = cur, .resolved = true };
    }

    /// Hits de semble sin ruido (PLAN_CONCEPT 1.1): se descartan las
    /// carpetas de copias e índices (`noise_dirs`), lo que `git
    /// check-ignore` marque de lo que quedó, y si el ruido se comió más de
    /// un tercio de la lista se vuelve a pedir una vez con `-k 60`.
    fn sembleHitsClean(self: *ThriftyApp, a: std.mem.Allocator, text: []const u8, cmd: []const u8, filter: grepy_shape.BrgFilter, root_dir: []const u8) !?grepy_shape.SembleHits {
        return self.sembleHitsCleanWith(a, text, cmd, null, filter, root_dir);
    }

    fn sembleHitsCleanWith(self: *ThriftyApp, a: std.mem.Allocator, text: []const u8, cmd: []const u8, args_opt: ?grepy_mod.Args, filter: grepy_shape.BrgFilter, root_dir: []const u8) !?grepy_shape.SembleHits {
        var hits = (try grepy_shape.parseSemble(a, text, filter)) orelse return null;
        if (grepy_shape.sembleRetryK(hits)) |k| if (!self.cancel_requested) {
            var more_text: ?[]const u8 = null;
            if (args_opt) |args| if (grepy_runtime.getCurrent()) |rt| {
                const opts = rt.buildOptions();
                if (opts.concept == .semble) {
                    more_text = try grepy_semble_daemon.searchWarm(a, args, opts, k);
                }
            };
            if (more_text == null) {
                const again = try self.grepyFollowupFull(try grepy_mod.withSembleK(a, cmd, k));
                if (again.rc == 0) more_text = again.text;
            }
            if (more_text) |mt| {
                if (try grepy_shape.parseSemble(a, mt, filter)) |more| {
                    if (more.files.len >= hits.files.len) hits = more;
                }
            }
        };
        if (root_dir.len > 0 and !self.cancel_requested) {
            if (try grepy_shape.checkIgnoreCommand(a, hits, root_dir)) |c| {
                const res = try self.grepyFollowupFull(c);
                // rc 0 = alguna ignorada (las imprime); rc 1 = ninguna; otro
                // rc (sin git) no cambia nada.
                if (res.rc == 0) hits = try grepy_shape.dropIgnored(a, hits, res.text);
            }
        }
        return hits;
    }

    /// Cadena de re-adivinanzas (2.2): ¿este exact comparte palabras con los
    /// dos anteriores?
    fn exactChainContinues(self: *ThriftyApp, query: []const u8) bool {
        const p0 = self.exact_chain[0] orelse return false;
        const p1 = self.exact_chain[1] orelse return false;
        return grepy_query.sharesTokens(query, p0) and grepy_query.sharesTokens(query, p1);
    }

    fn pushExactChain(self: *ThriftyApp, query: []const u8) void {
        if (self.exact_chain[0]) |old| self.alloc.free(old);
        self.exact_chain[0] = self.exact_chain[1];
        self.exact_chain[1] = self.alloc.dupe(u8, query) catch null;
    }

    fn resetExactChain(self: *ThriftyApp) void {
        for (&self.exact_chain) |*slot| {
            if (slot.*) |old| self.alloc.free(old);
            slot.* = null;
        }
    }

    /// Una línea por llamada en el registro local de uso (si está activo).
    /// Un error al escribir nunca afecta a la sesión.
    fn logGrepyUsage(self: *ThriftyApp, a: std.mem.Allocator, action: std.json.Value, meta: std.json.ObjectMap, engine: []const u8, rc: i64, raw: []const u8, final: []const u8) void {
        if (self.opts.grepy_usage_path.len == 0) return;
        const kinds = grepy_shape.noteKinds(a, final) catch return;
        const q = metaStr(meta, "query") orelse "";
        const call_id: []const u8 = if (action == .object) if (action.object.get("tool_call_id")) |v| (if (v == .string) v.string else "") else "" else "";
        const waited: f64 = blk: {
            const i = std.mem.indexOf(u8, final, "[Grepy: waited ") orelse break :blk 0;
            const rest = final[i + "[Grepy: waited ".len ..];
            const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse break :blk 0;
            break :blk std.fmt.parseFloat(f64, rest[0..sp]) catch 0;
        };
        const line = grepy_shape.usageLine(a, .{
            .ts = fsutil.nowF64(),
            .session = self.session_id,
            .call_id = call_id,
            .mode = metaStr(meta, "mode") orelse "",
            .op = metaStr(meta, "op") orelse "",
            .engine = engine,
            .rc = rc,
            .chars_raw = raw.len,
            .chars_out = final.len,
            .query_chars = q.len,
            .has_path = metaStr(meta, "path") != null,
            .multiline = metaBool(meta, "multiline"),
            .kinds = kinds,
            .waited_s = waited,
            // PLAN_CONCEPT 0.2: la forma y el idioma, nunca el texto.
            .shape = grepy_query.shapeName(grepy_query.shapeOf(q)),
            .lang = grepy_query.langName(grepy_query.langOf(q)),
        }) catch return;
        fsutil.appendFile(a, self.opts.grepy_usage_path, line, grepy_usage_max_bytes) catch {};
    }

    // ---------------------------------------------------------------------
    // Grepy en la lectura (grepy_read, 2026-11-01). Las lecturas con bash
    // eran el 58 % de la salida de herramientas de una sesión real.
    // ---------------------------------------------------------------------

    fn sessionDirAlloc(self: *ThriftyApp, a: std.mem.Allocator) ![]const u8 {
        if (self.opts.cwd.len > 0) return self.opts.cwd;
        return fsutil.getCwd(a);
    }

    fn callIdOf(action: std.json.Value) []const u8 {
        if (action != .object) return "";
        const v = action.object.get("tool_call_id") orelse return "";
        return if (v == .string) v.string else "";
    }

    /// ¿La observación de cada llamada del ledger sigue en el contexto? Está
    /// en lo que el PRÓXIMO request manda (la vista de compactación: lo
    /// compactado sigue en `messages` pero el modelo ya no lo ve), sin el
    /// corte a ciegas de la plantilla, o es de este mismo paso (llega en el
    /// mismo lote de observaciones).
    fn readLedgerValid(self: *ThriftyApp, a: std.mem.Allocator) ![]bool {
        const calls = self.read_ledger.calls.items;
        const valid = try a.alloc(bool, calls.len);
        @memset(valid, false);
        if (calls.len == 0) return valid;
        var present: std.StringHashMapUnmanaged(void) = .empty;
        const view = self.prunedMessagesForQuery(a) catch return valid;
        for (view) |msg| {
            if (msg != .object) continue;
            const role = msg.object.get("role") orelse continue;
            if (role != .string or !std.mem.eql(u8, role.string, "tool")) continue;
            const id = msg.object.get("tool_call_id") orelse continue;
            if (id != .string) continue;
            if (msg.object.get("content")) |c| {
                if (c == .string and std.mem.indexOf(u8, c.string, "<elided_chars>") != null) continue;
            }
            try present.put(a, id.string, {});
        }
        // AIDER F2: un mapa adjunto a un mensaje del usuario vale mientras
        // ese mensaje siga, tal cual, en lo que se manda.
        if (self.aider_user_calls) {
            var first_user = true;
            for (view) |msg| {
                if (msg != .object) continue;
                const role = msg.object.get("role") orelse continue;
                if (role != .string or !std.mem.eql(u8, role.string, "user")) continue;
                const t = userTextOf(msg) orelse continue;
                const merged = first_user;
                first_user = false;
                if (std.mem.indexOf(u8, t, "<elided_chars>") != null) continue;
                var buf: [aider_user_call_len]u8 = undefined;
                try present.put(a, try a.dupe(u8, aiderUserCallId(&buf, t)), {});
                // El resumen de una compactación va DELANTE del primer
                // mensaje que queda: el original sigue entero al final.
                if (merged) for (self.aider_user_call_lens.items) |l| {
                    if (l >= t.len) continue;
                    try present.put(a, try a.dupe(u8, aiderUserCallId(&buf, t[t.len - l ..])), {});
                };
            }
        }
        for (self.read_step_calls.items) |id| try present.put(a, id, {});
        for (calls, 0..) |c, i| valid[i] = present.contains(c);
        return valid;
    }

    fn noteStepCall(self: *ThriftyApp, call_id: []const u8) void {
        const copy = self.alloc.dupe(u8, call_id) catch return;
        self.read_step_calls.append(self.alloc, copy) catch self.alloc.free(copy);
    }

    fn clearStepCalls(self: *ThriftyApp) void {
        for (self.read_step_calls.items) |c| self.alloc.free(c);
        self.read_step_calls.clearRetainingCapacity();
    }

    /// Lo que muestra una salida de Grepy entra al ledger: las líneas de
    /// exact y de graph node, y el mapa de un archivo.
    fn recordGrepyShown(self: *ThriftyApp, a: std.mem.Allocator, action: std.json.Value, mode: []const u8, op: []const u8, final: []const u8, map_key: ?[]const u8) void {
        if (!self.opts.grepy_reads) return;
        const call_id = callIdOf(action);
        if (call_id.len == 0) return;
        self.recordGrepyShownInner(a, call_id, mode, op, final, map_key) catch {};
    }

    fn recordGrepyShownInner(self: *ThriftyApp, a: std.mem.Allocator, call_id: []const u8, mode: []const u8, op: []const u8, final: []const u8, map_key: ?[]const u8) !void {
        const base = try self.sessionDirAlloc(a);
        const idx_root = if (grepy_runtime.getCurrent()) |r| r.root else base;
        const lines: []const grepy_read.GrepyLine = if (std.mem.eql(u8, mode, "exact"))
            try grepy_read.exactShownLines(a, final)
        else if (std.mem.eql(u8, mode, "graph") and std.mem.eql(u8, op, "node"))
            try grepy_read.nodeShownLines(a, final)
        else
            &.{};
        if (lines.len == 0 and map_key == null) return;
        const ci = try self.read_ledger.callIndex(self.alloc, call_id);
        // exact imprime rutas relativas al cwd; codegraph, a la raíz.
        const rel_base = if (std.mem.eql(u8, mode, "exact")) base else idx_root;
        for (lines) |l| {
            const key = try std.fs.path.resolve(a, &.{ rel_base, l.path });
            try self.read_ledger.record(self.alloc, key, l.line, l.text, ci);
        }
        if (map_key) |k| try self.read_ledger.recordMap(self.alloc, k, ci);
        self.noteStepCall(call_id);
    }

    /// Mapa de un archivo para una lectura: codegraph si lo conoce (~0,3 s),
    /// SQLite directo de cbm si existe (<2 ms, sin el CLI de ~2 s), o nativo.
    fn readMapFor(self: *ThriftyApp, a: std.mem.Allocator, key: []const u8, lines: []const []const u8) !?grepy_read.FileMap {
        if (!grepy_read.nativeMapSupported(key)) return null;
        if (grepy_runtime.getCurrent()) |r| {
            const opts = r.buildOptions();
            const args: grepy_mod.Args = .{ .query = key, .mode = .graph, .graph_op = .node };
            if (r.isReady(.codegraph) and !self.cancel_requested) {
                if (grepy_mod.isFileMap(args) and grepy_mod.fileMapEngineFor(args, opts) == .codegraph) {
                    const text = try self.grepyFollowup(try grepy_mod.buildCommandWith(a, args, opts));
                    if (try grepy_read.parseCodegraphSymbols(a, text)) |m| {
                        if (grepy_read.mapMatchesContent(m, lines)) return m;
                    }
                }
            }
            if (r.isReady(.cbm) and !self.cancel_requested) {
                if (grepy_mod.isFileMap(args) and grepy_mod.fileMapEngineFor(args, opts) == .cbm) {
                    if (try grepy_cbm_sql.queryFileMap(a, opts, key)) |m| {
                        if (grepy_read.mapMatchesContent(m, lines)) return m;
                    }
                }
            }
        }
        return try grepy_read.nativeSymbols(a, key, lines);
    }

    /// Una lectura pura con bash (`sed -n`, `head`, `tail`, `cat`, `nl -ba`,
    /// `awk 'NR..'`): sin repetir lo que ya está en el contexto, cortada en
    /// líneas enteras con el mapa de lo omitido, y con el mapa de lo que
    /// falta leer de un archivo largo (una vez). Si la salida real no es la
    /// que el arnés reconstruye byte a byte, queda tal cual.
    fn finishReadOutput(self: *ThriftyApp, action: std.json.Value, cmd: []const u8, out: std.json.Value) !std.json.Value {
        if (!self.opts.grepy_reads or out != .object) return out;
        const call_id = callIdOf(action);
        if (call_id.len == 0 or outputReturnCodeOf(out) != 0) return out;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const rc = (grepy_read.parseReadCommand(a, cmd) catch return out) orelse return out;
        const base = self.sessionDirAlloc(a) catch return out;
        const files = try a.alloc(?grepy_read.FileLines, rc.pieces.len);
        const infos = try a.alloc(?grepy_read.FileInfo, rc.pieces.len);
        // AIDER: hash del contenido de cada archivo (para no repetir su mapa).
        const hashes = try a.alloc(u64, rc.pieces.len);
        @memset(hashes, 0);
        var op: []const u8 = "";
        for (rc.pieces, 0..) |p, i| {
            files[i] = null;
            infos[i] = null;
            if (p != .file) continue;
            if (op.len == 0) op = if (p.file.numbered) "numbered" else @tagName(p.file.read);
            const key = std.fs.path.resolve(a, &.{ base, rc.dir, p.file.path }) catch return out;
            const content = fsutil.readFileAlloc(a, key) catch return out;
            if (content.len > grepy_read.max_file_bytes) return out;
            if (self.opts.aider) hashes[i] = aiderContentHash(content);
            const fl = try grepy_read.splitFileLines(a, content);
            files[i] = fl;
            infos[i] = .{ .key = key, .shown_path = p.file.path, .lines = fl.lines };
        }
        const rec = (grepy_read.reconstruct(a, rc, files) catch return out) orelse return out;
        const actual = outputTextOf(out);
        if (!grepy_read.sameOutput(actual, rec.text)) return out;
        const valid = try self.readLedgerValid(a);
        var map_source: []const u8 = "";
        for (infos) |*maybe| {
            if (maybe.*) |*info| {
                if (!grepy_read.wantsMap(info.*, rec.text.len, &self.read_ledger, valid)) continue;
                info.map = self.readMapFor(a, info.key, info.lines) catch null;
                if (info.map) |m| map_source = @tagName(m.source);
            }
        }
        const p = try grepy_read.plan(a, .{ .rc = rc, .rec = rec, .files = infos, .ledger = &self.read_ledger, .valid = valid });
        const ci = try self.read_ledger.callIndex(self.alloc, call_id);
        for (p.shown) |s| try self.read_ledger.record(self.alloc, s.key, s.line, s.text, ci);
        for (p.maps) |k| try self.read_ledger.recordMap(self.alloc, k, ci);
        if (self.opts.aider) for (p.maps) |k| {
            for (infos, 0..) |maybe, i| {
                const info = maybe orelse continue;
                if (std.mem.eql(u8, info.key, k)) {
                    self.aiderNoteMapHash(k, hashes[i], null);
                    break;
                }
            }
        };
        self.noteStepCall(call_id);
        const final = p.text orelse actual;
        self.logReadUsage(a, call_id, op, if (p.maps.len > 0) map_source else "", actual.len, final.len, p.kinds);
        const text = p.text orelse return out;
        const sa = try self.stepAlloc();
        var obj = try out.object.clone(sa);
        try obj.put(sa, "output", .{ .string = try sa.dupe(u8, text) });
        return .{ .object = obj };
    }

    /// Una línea por lectura pura en el registro local de uso (modo `read`):
    /// tamaños y lo que hizo el arnés, sin rutas ni contenido.
    fn logReadUsage(self: *ThriftyApp, a: std.mem.Allocator, call_id: []const u8, op: []const u8, engine: []const u8, raw: usize, final: usize, kinds: []const []const u8) void {
        if (self.opts.grepy_usage_path.len == 0) return;
        const line = grepy_shape.usageLine(a, .{
            .ts = fsutil.nowF64(),
            .session = self.session_id,
            .call_id = call_id,
            .mode = "read",
            .op = op,
            .engine = engine,
            .rc = 0,
            .chars_raw = raw,
            .chars_out = final,
            .kinds = kinds,
        }) catch return;
        fsutil.appendFile(a, self.opts.grepy_usage_path, line, grepy_usage_max_bytes) catch {};
    }

    // ---------------------------------------------------------------------
    // AIDER (src/miniswe/aider.zig, 2026-11-01): ideas de aider bajo la
    // bandera `opts.aider`. Con la bandera apagada nada de esto corre.
    // ---------------------------------------------------------------------

    /// Una línea por evento en el registro local de uso de AIDER (si está
    /// activo). Un error al escribir nunca afecta a la sesión.
    fn logAider(self: *ThriftyApp, ev: aider.usage.Event) void {
        if (!self.opts.aider or self.opts.aider_usage_path.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const line = aider.usage.line(a, fsutil.nowF64(), self.session_id, ev) catch return;
        fsutil.appendFile(a, self.opts.aider_usage_path, line, aider.usage.max_bytes) catch {};
    }

    /// Veto de solo análisis: solo el programa vetado (nunca argumentos).
    fn logAiderVeto(self: *ThriftyApp, cmd: []const u8) void {
        if (self.opts.aider_usage_path.len == 0) return;
        const summary = aider.usage.cmdSummary(self.alloc, cmd) catch return;
        defer self.alloc.free(summary);
        self.logAider(.{ .feature = .analysis_only_veto, .cmd = summary });
    }

    /// Escrituras en un turno de solo análisis sin veto: solo el programa
    /// (nunca argumentos ni contenido) y cuántos archivos cambió; sin rutas.
    /// Las del proyecto son `analysis_only_write`; las de afuera (un script
    /// de prueba en /tmp) van aparte, `analysis_only_outside_write`: no
    /// cambian el proyecto (revisión 2026-11-01, F3-W1).
    fn logAiderWrites(self: *ThriftyApp, cmd: []const u8, changes: []const edit_watch.Change) void {
        if (self.opts.aider_usage_path.len == 0) return;
        var inside: usize = 0;
        for (changes) |ch| {
            if (aider.analysis_only.insideProject(ch.path)) inside += 1;
        }
        const outside = changes.len - inside;
        const summary = aider.usage.cmdSummary(self.alloc, cmd) catch return;
        defer self.alloc.free(summary);
        if (inside > 0) self.logAider(.{ .feature = .analysis_only_write, .cmd = summary, .files = inside });
        if (outside > 0) self.logAider(.{ .feature = .analysis_only_outside_write, .cmd = summary, .files = outside });
    }

    /// Conversación nueva (/clear, /new, /resume): el modelo no vio ninguna
    /// nota de AIDER de la anterior; tope, avisos y modo vuelven a cero.
    fn aiderResetConversation(self: *ThriftyApp) void {
        self.aider_checks.deinit(self.alloc);
        self.aider_checks = .{};
        var it = self.aider_pending_errors.iterator();
        while (it.next()) |e| self.alloc.free(e.key_ptr.*);
        self.aider_pending_errors.clearRetainingCapacity();
        var mit = self.aider_map_hashes.iterator();
        while (mit.next()) |e| self.alloc.free(e.key_ptr.*);
        self.aider_map_hashes.clearRetainingCapacity();
        self.aiderClearStubs();
        self.aider_analysis_only = false;
        self.aider_conventions_logged = false;
    }

    /// Tope de tiempo de edit_check por comando (cada revisión tarda ~45 ms;
    /// el plazo de una sola es de 5 s).
    const aider_check_budget_s: f64 = 10;

    /// Un archivo editado que hay que revisar (lo arma el hilo de la TUI;
    /// el resultado lo llena el hilo revisor).
    const AiderCheckJob = struct {
        path: []const u8,
        lang: aider.edit_check.Lang,
        before: ?[]const u8,
        after: []const u8,
        key: u64,
        /// Tenía un error avisado sin arreglar: si la edición no trae
        /// errores nuevos, se revisa si quedó limpio del todo.
        pending: bool,
        done: bool = false,
        issues: ?[]aider.edit_check.Issue = null,
        clean: ?bool = null,
        ms: u64 = 0,
    };

    /// Lo que comparte el hilo revisor con la TUI. Solo el revisor escribe
    /// en `arena` y en los jobs hasta que `finished` sube.
    const AiderCheckBatch = struct {
        jobs: []AiderCheckJob,
        arena: std.heap.ArenaAllocator,
        /// Notas que todavía caben en el turno: con tantos archivos con
        /// errores nuevos el revisor para (lo demás ni se revisa).
        room: u32,
        opts: aider.edit_check.RunOptions,
        wake_fd: std.c.fd_t = -1,
        finished: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    };

    fn runAiderChecksThread(batch: *AiderCheckBatch) void {
        defer {
            batch.finished.store(1, .release);
            std.Io.futexWake(io_mod.getIo(), u32, &batch.finished.raw, 1);
            if (batch.wake_fd >= 0) {
                const one: [1]u8 = .{1};
                _ = std.c.write(batch.wake_fd, &one, 1);
            }
        }
        const ec = aider.edit_check;
        const a = batch.arena.allocator();
        const started = fsutil.nowF64();
        var found: u32 = 0;
        for (batch.jobs) |*job| {
            if (found >= batch.room) break;
            if (batch.opts.abort) |flag| if (flag.load(.acquire)) break;
            // Un comando que editó muchos archivos con un revisor lento: lo
            // que falta no se revisa (mejor callar que frenar).
            if (fsutil.nowF64() - started > aider_check_budget_s) break;
            const t0 = fsutil.nowF64();
            job.issues = ec.checkEditWith(a, job.path, job.before, job.after, batch.opts) catch null;
            if (job.issues) |list| {
                if (list.len > 0) {
                    found += 1;
                } else if (job.pending) {
                    // ¿Arregló un error avisado? Tiene que quedar limpio del
                    // todo, no solo sin errores nuevos.
                    if (ec.runCheckWith(a, job.lang, job.after, batch.opts) catch null) |now| job.clean = now.len == 0;
                }
            }
            job.ms = @intFromFloat(@max(0, (fsutil.nowF64() - t0) * 1000));
            job.done = true;
        }
    }

    /// AIDER F1+F5: revisa la sintaxis de cada archivo que el comando editó
    /// y devuelve las notas (sin las etiquetas `<edit_check>`) con los
    /// errores NUEVOS respecto de antes de la edición; null si no hay nada
    /// que decir. A lo más `edit_check.max_notes_per_turn` notas por turno
    /// del usuario y nunca la misma (archivo + contenido) dos veces: con el
    /// tope alcanzado o la nota ya dada, ni se revisa. Los revisores corren
    /// en un hilo mientras la TUI sigue pintando y leyendo el teclado: Esc
    /// mata el revisor en curso (revisión 2026-11-01).
    fn aiderEditCheck(self: *ThriftyApp, changes: []const edit_watch.Change) !?[]u8 {
        const ec = aider.edit_check;
        if (self.aider_checks.exhausted()) return null;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var jobs: std.ArrayList(AiderCheckJob) = .empty;
        for (changes) |c| {
            const after = c.after orelse continue;
            const lang = ec.langFor(c.path) orelse continue;
            const key = ec.contentKey(c.path, after);
            if (self.aider_checks.seen.contains(key)) continue;
            try jobs.append(a, .{ .path = c.path, .lang = lang, .before = c.before, .after = after, .key = key, .pending = self.aider_pending_errors.contains(c.path) });
        }
        if (jobs.items.len == 0) return null;

        const batch = try a.create(AiderCheckBatch);
        batch.* = .{
            .jobs = jobs.items,
            .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
            .room = ec.max_notes_per_turn -| self.aider_checks.turn_notes,
            .opts = .{ .envp = self.opts.aider_checker_env, .abort = &self.ib.abort },
            .wake_fd = self.turn_wake_fds[1],
        };
        defer batch.arena.deinit();
        self.setCurrentActivityAs("Aider", "syntax check");
        defer self.clearCurrentActivity();
        self.paintFrame() catch {};
        if (std.Thread.spawn(.{}, runAiderChecksThread, .{batch})) |thread| {
            // Repinta cada ~90 ms o en <2 ms en cuanto llega teclado, y sale
            // apenas el revisor termina.
            while (batch.finished.load(.acquire) == 0) {
                self.turn_input_dirty = false;
                _ = self.pollCancelled();
                if (self.turn_input_dirty) {
                    self.turn_input_dirty = false;
                    self.paintFrame() catch {};
                }
                if (batch.finished.load(.acquire) != 0) break;
                self.waitTurnWordOrInput(&batch.finished, 0, command_repaint_ms);
                if (batch.finished.load(.acquire) != 0) break;
                self.paintFrame() catch {};
            }
            thread.join();
        } else |_| {
            runAiderChecksThread(batch);
        }

        var block: std.ArrayList(u8) = .empty;
        for (batch.jobs) |job| {
            if (!job.done) break;
            const issues = job.issues orelse continue;
            if (issues.len == 0) {
                if (job.clean) |clean| if (clean) {
                    if (self.aider_pending_errors.get(job.path)) |noted_at| {
                        self.logAider(.{ .feature = .edit_check_resolved, .file = job.path, .lang = @tagName(job.lang), .steps = self.steps_used -| noted_at });
                    }
                    if (self.aider_pending_errors.fetchRemove(job.path)) |kv| self.alloc.free(kv.key);
                };
                self.logAider(.{ .feature = .edit_check, .file = job.path, .lang = @tagName(job.lang), .new_errors = 0, .ms = job.ms });
                continue;
            }
            const noted = try self.aider_checks.admit(self.alloc, job.key);
            self.logAider(.{ .feature = .edit_check, .file = job.path, .lang = @tagName(job.lang), .new_errors = issues.len, .noted = noted, .ms = job.ms });
            if (!noted) continue;
            try block.appendSlice(a, try ec.renderNote(a, job.path, issues, job.after));
            const gop = try self.aider_pending_errors.getOrPut(self.alloc, job.path);
            if (!gop.found_existing) {
                gop.key_ptr.* = self.alloc.dupe(u8, job.path) catch |err| {
                    self.aider_pending_errors.removeByPtr(gop.key_ptr);
                    return err;
                };
            }
            gop.value_ptr.* = self.steps_used;
        }
        if (block.items.len == 0) return null;
        return try self.alloc.dupe(u8, block.items);
    }

    /// Lo que AIDER suma a un turno nuevo del usuario.
    const AiderTurn = struct {
        /// Texto para la nota del arnés de este turno (vacío = nada).
        note: std.ArrayList(u8) = .empty,
        /// Mapas adjuntos (se registran en el ledger cuando el mensaje ya
        /// tiene su contenido final).
        maps: std.ArrayList(AiderAttachedMap) = .empty,

        fn deinit(self: *AiderTurn, alloc: std.mem.Allocator) void {
            self.note.deinit(alloc);
            for (self.maps.items) |m| alloc.free(m.key);
            self.maps.deinit(alloc);
        }
    };

    /// `full`: el adjunto vale por el mapa que daría `graph node <archivo>`
    /// (mismo motor y sin recortar más que graph).
    const AiderAttachedMap = struct { key: []u8, hash: u64, full: bool };

    /// El último mapa COMPLETO de un archivo que vio el modelo: hash del
    /// contenido de entonces y la llamada del ledger que lo trae.
    const AiderMapShown = struct { hash: u64, full_call: ?u32 };

    /// Una nota corta de `graph` que todavía no viajó.
    const AiderStub = struct { call_id: []u8, key: []u8, query: []u8, note: []u8, hash: u64 };

    fn aiderClearStubs(self: *ThriftyApp) void {
        for (self.aider_stubs.items) |st| {
            self.alloc.free(st.call_id);
            self.alloc.free(st.key);
            self.alloc.free(st.query);
            self.alloc.free(st.note);
        }
        self.aider_stubs.clearRetainingCapacity();
    }

    fn aiderRecordStub(self: *ThriftyApp, call_id: []const u8, key: []const u8, query: []const u8, note: []const u8, hash: u64) void {
        if (call_id.len == 0) return;
        const st: AiderStub = .{
            .call_id = self.alloc.dupe(u8, call_id) catch return,
            .key = self.alloc.dupe(u8, key) catch return,
            .query = self.alloc.dupe(u8, query) catch return,
            .note = self.alloc.dupe(u8, note) catch return,
            .hash = hash,
        };
        self.aider_stubs.append(self.alloc, st) catch {};
    }

    /// Tras una compactación ANTES del request: cada nota corta de este
    /// paso cuyo mapa ya no está en lo que se manda se reemplaza, en su
    /// observación, por el mapa completo (revisión 2026-11-01,
    /// autocompact-race-stale-stub). Nunca viaja un "ya está arriba" falso.
    fn aiderRepairStubs(self: *ThriftyApp) void {
        if (!self.opts.aider or self.aider_stubs.items.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const valid = self.readLedgerValid(a) catch return;
        for (self.aider_stubs.items) |st| {
            if (self.aiderMapAbove(st.key, st.hash, valid)) continue;
            self.aiderRepairStub(a, st) catch {};
        }
        self.aiderClearStubs();
    }

    fn aiderRepairStub(self: *ThriftyApp, a: std.mem.Allocator, st: AiderStub) !void {
        const content = try fsutil.readFileAlloc(a, st.key);
        if (content.len > grepy_read.max_file_bytes) return;
        const fl = try grepy_read.splitFileLines(a, content);
        const map = (try self.readMapFor(a, st.key, fl.lines)) orelse return;
        const full = try grepy_read.formatFullMap(a, st.query, @intCast(fl.lines.len), map);
        const text = try grepy_shape.budgetPlain(a, full, grepy_shape.budget_cp);
        var i = self.messages.items.len;
        while (i > 0) {
            i -= 1;
            const msg = self.messages.items[i];
            if (msg != .object) continue;
            const id = msg.object.get("tool_call_id") orelse continue;
            if (id != .string or !std.mem.eql(u8, id.string, st.call_id)) continue;
            const c = msg.object.get("content") orelse return;
            if (c != .string) return;
            const at = std.mem.indexOf(u8, c.string, st.note) orelse return;
            const conv_alloc = try self.conversationAlloc();
            const fixed = try std.fmt.allocPrint(conv_alloc, "{s}{s}{s}", .{ c.string[0..at], text, c.string[at + st.note.len ..] });
            try self.messages.items[i].object.put(conv_alloc, "content", .{ .string = fixed });
            const ci = try self.read_ledger.callIndex(self.alloc, st.call_id);
            try self.read_ledger.recordMap(self.alloc, st.key, ci);
            self.aiderNoteMapHash(st.key, aiderContentHash(content), ci);
            return;
        }
    }

    /// ¿La compactación automática correrá antes del próximo request si se
    /// suman `extra_chars`? (Entonces lo que está arriba puede no viajar.)
    fn aiderCompactionSoon(self: *const ThriftyApp, extra_chars: usize) bool {
        const threshold = self.compactionThreshold();
        if (self.messages.items.len + 1 < 4) return false;
        return self.estimatedContextTokens() +| (extra_chars / 4) > threshold;
    }

    /// Turno nuevo del usuario: el tope de edit_check vuelve a cero, el modo
    /// de solo análisis se decide con ESTE mensaje, las convenciones viajan
    /// si no están ya en lo que se manda y los archivos largos que nombra
    /// traen su mapa.
    fn aiderBeginTurn(self: *ThriftyApp, text: []const u8, sent_note: ?[]const u8) !AiderTurn {
        var turn: AiderTurn = .{};
        errdefer turn.deinit(self.alloc);
        self.aider_checks.startTurn();
        self.aiderClearStubs();
        // F4 primero: así sigue a la nota de entorno, como antes.
        if (self.opts.aider_conventions_note.len > 0 and !self.aiderConventionsInView(sent_note)) {
            try turn.note.appendSlice(self.alloc, self.opts.aider_conventions_note);
            self.logAider(.{
                .feature = .conventions,
                .file = self.opts.aider_conventions_file,
                .bytes = self.opts.aider_conventions_bytes,
                .truncated = self.opts.aider_conventions_truncated,
            });
        }
        self.aider_analysis_only = aider.analysis_only.detect(text);
        if (self.aider_analysis_only) {
            if (turn.note.items.len > 0) try turn.note.appendSlice(self.alloc, "\n\n");
            // Sin veto (el default), el aviso; con el veto, la nota que
            // anuncia los 'Not run'.
            try turn.note.appendSlice(self.alloc, if (self.opts.aider_analysis_veto) aider.analysis_only.turn_note else aider.analysis_only.advisory_note);
            self.logAider(.{ .feature = .analysis_only_turn });
        }
        if (self.opts.grepy_reads) {
            self.aiderMentionMaps(text, &turn) catch |err| {
                if (err == error.OutOfMemory) return err;
            };
        }
        // F4 (binarios que aún meten las convenciones en la nota de
        // entorno): se registran una vez por conversación, al mandarla.
        if (self.opts.aider_conventions_note.len == 0 and !self.aider_conventions_logged and self.opts.aider_conventions_file.len > 0) {
            if (sent_note) |n| if (self.opts.initial_harness_note.len > 0 and std.mem.startsWith(u8, n, self.opts.initial_harness_note)) {
                self.aider_conventions_logged = true;
                self.logAider(.{
                    .feature = .conventions,
                    .file = self.opts.aider_conventions_file,
                    .bytes = self.opts.aider_conventions_bytes,
                    .truncated = self.opts.aider_conventions_truncated,
                });
            };
        }
        return turn;
    }

    /// ¿El bloque de convenciones ya viaja? En la nota pendiente o en algún
    /// mensaje del usuario de lo que se manda (una compactación lo saca;
    /// /resume lo trae de vuelta con la conversación restaurada).
    fn aiderConventionsInView(self: *ThriftyApp, sent_note: ?[]const u8) bool {
        const block = self.opts.aider_conventions_note;
        if (sent_note) |n| if (std.mem.indexOf(u8, n, block) != null) return true;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const view = self.prunedMessagesForQuery(arena.allocator()) catch return false;
        for (view) |msg| {
            if (msg != .object) continue;
            const role = msg.object.get("role") orelse continue;
            if (role != .string or !std.mem.eql(u8, role.string, "user")) continue;
            const t = userTextOf(msg) orelse continue;
            if (std.mem.indexOf(u8, t, block) != null) return true;
        }
        return false;
    }

    /// AIDER F2: el mapa de Grepy de cada archivo largo del proyecto que
    /// nombra el mensaje (el mismo de `graph node <ruta>`), salvo que ese
    /// mapa ya esté en el contexto con el mismo contenido. Todos los mapas
    /// de un mensaje caben en el presupuesto de UNA salida de graph.
    fn aiderMentionMaps(self: *ThriftyApp, text: []const u8, turn: *AiderTurn) !void {
        const m = aider.mentions;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const cands = try m.extractCandidates(a, text);
        if (cands.len == 0) return;
        const base = try self.sessionDirAlloc(a);
        var fsr = m.FsResolver.init(a, base) catch return;
        defer fsr.deinit();
        const rels = try m.resolve(a, base, cands, fsr.resolver(), m.max_files);
        if (rels.len == 0) return;
        const valid = try self.readLedgerValid(a);
        // Si la compactación correrá antes del request, lo de arriba puede
        // no viajar: se adjunta igual.
        const compaction_soon = self.aiderCompactionSoon(text.len + grepy_shape.budget_cp);
        var room: usize = grepy_shape.budget_cp;
        for (rels) |rel| {
            if (room < m.min_attachment_cp) break;
            const key = std.fs.path.resolve(a, &.{ base, rel }) catch continue;
            const content = fsutil.readFileAlloc(a, key) catch continue;
            if (content.len > grepy_read.max_file_bytes) continue;
            const fl = try grepy_read.splitFileLines(a, content);
            if (fl.lines.len < m.min_lines) continue;
            const hash = aiderContentHash(content);
            if (!compaction_soon and self.aiderMapAbove(key, hash, valid)) {
                self.logAider(.{ .feature = .map_repeat_avoided, .file = rel, .lines = fl.lines.len, .source = "mention" });
                continue;
            }
            const map = (self.readMapFor(a, key, fl.lines) catch null) orelse continue;
            const map_full = try grepy_read.formatFullMap(a, rel, @intCast(fl.lines.len), map);
            const map_text = try grepy_shape.budgetPlain(a, map_full, room);
            const cut_below_graph = room < grepy_shape.budget_cp and map_text.len < map_full.len;
            const block = try m.renderAttachment(a, rel, fl.lines.len, map_text);
            room -|= std.unicode.utf8CountCodepoints(map_text) catch map_text.len;
            if (turn.note.items.len > 0) try turn.note.appendSlice(self.alloc, "\n\n");
            try turn.note.appendSlice(self.alloc, block);
            const owned = try self.alloc.dupe(u8, key);
            const full = !cut_below_graph and m.attachmentStandsForGraph(@tagName(map.source), self.aiderGraphMapEngine(key));
            turn.maps.append(self.alloc, .{ .key = owned, .hash = hash, .full = full }) catch |err| {
                self.alloc.free(owned);
                return err;
            };
            self.logAider(.{ .feature = .mention_map, .file = rel, .lines = fl.lines.len, .chars = block.len, .source = @tagName(map.source) });
        }
    }

    /// El motor que usaría `graph node <key>` para el mapa del archivo.
    fn aiderGraphMapEngine(self: *ThriftyApp, key: []const u8) []const u8 {
        _ = self;
        const r = grepy_runtime.getCurrent() orelse return "native";
        const args: grepy_mod.Args = .{ .query = key, .mode = .graph, .graph_op = .node };
        return @tagName(grepy_mod.fileMapEngineFor(args, r.buildOptions()));
    }

    /// Los mapas adjuntos quedan en el ledger de Grepy con una llamada seudo
    /// que vale mientras ESTE mensaje del usuario siga, tal cual, en lo que
    /// se manda (una compactación o un rewind lo sacan).
    fn aiderRegisterAttachments(self: *ThriftyApp, user_text: []const u8, maps: []const AiderAttachedMap) !void {
        if (maps.len == 0) return;
        var buf: [aider_user_call_len]u8 = undefined;
        const ci = try self.read_ledger.callIndex(self.alloc, aiderUserCallId(&buf, user_text));
        for (maps) |mp| {
            try self.read_ledger.recordMap(self.alloc, mp.key, ci);
            self.aiderNoteMapHash(mp.key, mp.hash, if (mp.full) ci else null);
        }
        self.aider_user_calls = true;
        for (self.aider_user_call_lens.items) |l| if (l == user_text.len) return;
        try self.aider_user_call_lens.append(self.alloc, user_text.len);
    }

    const aider_user_call_prefix = "aider-user-";
    const aider_user_call_len = aider_user_call_prefix.len + 16;

    /// Id seudo de un mensaje del usuario: el hash de su texto.
    fn aiderUserCallId(buf: *[aider_user_call_len]u8, text: []const u8) []const u8 {
        const h = std.hash.Wyhash.hash(0x6169_6465_725f_7573, text);
        return std.fmt.bufPrint(buf, "{s}{x:0>16}", .{ aider_user_call_prefix, h }) catch unreachable;
    }

    fn aiderContentHash(content: []const u8) u64 {
        return std.hash.Wyhash.hash(0x6169_6465_725f_6d70, content);
    }

    /// El mapa COMPLETO de `key` (de un graph o un adjunto) sigue en el
    /// contexto y el archivo no cambió desde que se mostró. Los mapas
    /// parciales (lo que faltaba leer, el de una lectura cortada) no cuentan.
    fn aiderMapAbove(self: *ThriftyApp, key: []const u8, hash: u64, valid: []const bool) bool {
        const shown = self.aider_map_hashes.get(key) orelse return false;
        const ci = shown.full_call orelse return false;
        if (ci >= valid.len or !valid[ci]) return false;
        return shown.hash == hash;
    }

    /// Se mostró un mapa de `key` con este contenido. `full_call` = la
    /// llamada del ledger que trae el mapa COMPLETO; null = uno parcial, que
    /// no borra un completo del mismo contenido (revisión 2026-11-01,
    /// cut-read-downgrades-full-map).
    fn aiderNoteMapHash(self: *ThriftyApp, key: []const u8, hash: u64, full_call: ?u32) void {
        const gop = self.aider_map_hashes.getOrPut(self.alloc, key) catch return;
        if (!gop.found_existing) {
            gop.key_ptr.* = self.alloc.dupe(u8, key) catch {
                self.aider_map_hashes.removeByPtr(gop.key_ptr);
                return;
            };
        } else if (full_call == null and gop.value_ptr.hash == hash) {
            return;
        }
        gop.value_ptr.* = .{ .hash = hash, .full_call = full_call };
    }

    /// Texto de un mensaje del usuario (cadena o la parte de texto).
    fn userTextOf(msg: std.json.Value) ?[]const u8 {
        if (msg != .object) return null;
        const c = msg.object.get("content") orelse return null;
        if (c == .string) return c.string;
        if (c == .array) for (c.array.items) |p| {
            if (p != .object) continue;
            const t = p.object.get("text") orelse continue;
            if (t == .string) return t.string;
        };
        return null;
    }

    const FollowupResult = struct { text: []const u8, rc: i64 };

    fn grepyFollowupFullTimed(self: *ThriftyApp, cmd: []const u8, timeout_s: u32) !FollowupResult {
        const executed = try self.executeCommandLiveOpts(cmd, .{ .check_confirm = false, .timeout_s = timeout_s });
        const out = executed.out orelse return .{ .text = "", .rc = -1 };
        return .{ .text = outputTextOf(out), .rc = outputReturnCodeOf(out) };
    }

    fn grepyFollowupFull(self: *ThriftyApp, cmd: []const u8) !FollowupResult {
        return self.grepyFollowupFullTimed(cmd, harness_command_timeout_s);
    }

    fn editFileArgsOf(action: std.json.Value) ?root.edit_file.Args {
        if (action != .object) return null;
        const ef = action.object.get("edit_file") orelse return null;
        if (ef != .object) return null;
        const p = ef.object.get("path") orelse return null;
        const old_s = ef.object.get("old_string") orelse return null;
        const new_s = ef.object.get("new_string") orelse return null;
        if (p != .string or old_s != .string or new_s != .string) return null;
        const rep = if (ef.object.get("replace_all")) |r| (r == .bool and r.bool) else false;
        return .{
            .path = p.string,
            .old_string = old_s.string,
            .new_string = new_s.string,
            .replace_all = rep,
        };
    }

    fn runSingleAction(
        self: *ThriftyApp,
        m: root.Model,
        msg: std.json.Value,
        actions: []const std.json.Value,
        action: std.json.Value,
        outputs: *std.ArrayList(std.json.Value),
        results: *std.ArrayList(StepCommandResult),
        content: []const u8,
    ) anyerror!StepFlow {
        // El comando en sí se ejecuta tal cual viene del modelo (sin alterar).
        const cmd = self.commandOf(action);
        const label = self.grepyLabelOf(action);
        const title = if (self.opts.tool_rows == .detailed) descriptionOf(action) else null;
        // Veto parcial (Grepy): este call no corre; su observación es el
        // veto y el resto de la respuesta sí se ejecuta.
        if (rejectedOf(action)) |why| {
            const out = try self.rejectedOutput(why);
            try outputs.append(self.alloc, out);
            try results.append(self.alloc, .{ .cmd = cmd, .out = out, .label = null, .title = "Not run: search with Grepy" });
            return .next;
        }
        if (try root.todo.fromAction(self.alloc, action)) |items| {
            var owned_items: ?[]root.todo.Item = items;
            errdefer if (owned_items) |oi| root.todo.freeItems(self.alloc, oi);
            self.stream.command_count += 1;
            try self.replaceTodos(items);
            var omap: std.json.ObjectMap = .empty;
            try omap.put(self.alloc, "output", .{ .string = try root.todo.formatObservation(self.alloc, items) });
            try omap.put(self.alloc, "returncode", .{ .integer = 0 });
            try omap.put(self.alloc, "exception_info", .{ .string = "" });
            const out: std.json.Value = .{ .object = omap };
            try self.paintFrame();
            try outputs.append(self.alloc, out);
            try results.append(self.alloc, .{ .cmd = cmd, .out = out, .todo_items = items });
            owned_items = null;
            return .next;
        }
        // AIDER F3 con el veto encendido (`aider_analysis_veto`, opcional):
        // el usuario pidió solo análisis en este turno: lo que escribe no
        // corre (lecturas, Grepy, builds y tests sí). Mismo flujo que el
        // veto de Grepy: la observación explica y el resto sigue.
        if (self.opts.aider and self.opts.aider_analysis_veto and self.aider_analysis_only and label == null and
            !parallel_execution.isReadOnlyAction(action) and !aider.analysis_only.isAllowedCommand(cmd))
        {
            const out = try self.rejectedOutput(aider.analysis_only.veto_output);
            try outputs.append(self.alloc, out);
            try results.append(self.alloc, .{ .cmd = cmd, .out = out, .label = null, .title = "Not run: analysis only" });
            self.logAiderVeto(cmd);
            return .next;
        }
        self.stream.command_count += 1;
        // Mientras corre un comando de la sesión (y su radio), el indexador
        // de Grepy no arranca pasos: el radio consulta el índice de ANTES.
        // Las búsquedas Grepy no editan: no frenan al indexador (una espera
        // de concept que lo frenara esperaría a un índice que no arranca).
        const grepy_rt = if (label == null) grepy_runtime.getCurrent() else null;
        if (grepy_rt) |r| r.beginForeground();
        defer if (grepy_rt) |r| r.endForeground();
        // El footer pasa de "Running (2m31s)" a "Running · bash: <cmd>"
        // (o "Running · Grepy: concept 'x'" si vino de Grepy). En modo
        // detallado dice lo que el paso hace: "Running · Read the index".
        if (label) |l| self.setCurrentActivityAs("Grepy", l) else if (title) |t| self.setCurrentActivityText(t) else self.setCurrentActivity(cmd);
        const edit_spec = editFileArgsOf(action);
        // Foto de los archivos que el comando nombra: al terminar se sabe
        // qué editó, se pinta su diff y, si cambió una firma, se corre su
        // radio (las búsquedas de Grepy no editan; edit_file entrega el diff exacto).
        var watch: ?edit_watch.Snapshot = if ((self.opts.tool_rows == .detailed or self.opts.edit_radius or self.opts.aider) and label == null and edit_spec == null)
            edit_watch.capture(self.alloc, if (self.opts.cwd.len > 0) self.opts.cwd else ".", cmd) catch null
        else
            null;
        defer if (watch) |*w| w.deinit(self.alloc);
        // CRÍTICO: pintar ANTES de ejecutar.
        try self.paintFrame();
        var out: std.json.Value = undefined;
        var changes: []edit_watch.Change = &.{};
        if (edit_spec) |espec| {
            const sa = try self.stepAlloc();
            const applied = try root.edit_file.apply(self.alloc, if (self.opts.cwd.len > 0) self.opts.cwd else ".", espec);
            self.clearCurrentActivity();
            const out_text = sa.dupe(u8, applied.output) catch |err| {
                self.alloc.free(applied.output);
                self.alloc.free(applied.display_path);
                if (applied.before) |b| self.alloc.free(b);
                if (applied.after) |a| self.alloc.free(a);
                return err;
            };
            self.alloc.free(applied.output);
            var omap: std.json.ObjectMap = .empty;
            try omap.put(sa, "output", .{ .string = out_text });
            try omap.put(sa, "returncode", .{ .integer = applied.returncode });
            try omap.put(sa, "exception_info", .{ .string = "" });
            out = .{ .object = omap };
            if (applied.ok) {
                const slice = try self.alloc.alloc(edit_watch.Change, 1);
                slice[0] = .{
                    .path = applied.display_path,
                    .before = applied.before,
                    .after = applied.after,
                };
                changes = slice;
            } else {
                self.alloc.free(applied.display_path);
                if (applied.before) |b| self.alloc.free(b);
                if (applied.after) |a| self.alloc.free(a);
            }
        } else if (label != null) {
            if (try self.tryDirectGrepyAction(action)) |direct_out| {
                self.clearCurrentActivity();
                out = try self.finishGrepyOutput(action, cmd, direct_out);
            } else {
                const executed = try self.executeCommandLiveOpts(cmd, .{ .check_confirm = true, .timeout_s = harness_command_timeout_s });
                self.clearCurrentActivity();
                if (executed.err) |err| {
                    try outputs.append(self.alloc, try self.execErrorOutput(err));
                    return self.concludeExecutionError(m, msg, actions, outputs, results, err);
                }
                out = try self.finishGrepyOutput(action, cmd, executed.out.?);
            }
            changes = if (watch) |*w| edit_watch.changes(self.alloc, w) catch &.{} else &.{};
        } else {
            const executed = try self.executeCommandLive(cmd);
            self.clearCurrentActivity();
            if (executed.err) |err| {
                try outputs.append(self.alloc, try self.execErrorOutput(err));
                return self.concludeExecutionError(m, msg, actions, outputs, results, err);
            }
            out = try self.finishReadOutput(action, cmd, executed.out.?);
            changes = if (watch) |*w| edit_watch.changes(self.alloc, w) catch &.{} else &.{};
        }
        self.undo.record(self.alloc, changes) catch {};
        // Lo que el comando escribió deja viejos los índices de Grepy para
        // esos archivos: se anotan (también si el paso se interrumpe) y el
        // indexador los refresca cuando termine el comando y su radio.
        if (label == null) self.noteWorkspaceWrite(action, changes);
        // AIDER F3 sin veto (el default): una escritura en un turno de solo
        // análisis queda en el registro de uso (solo lo que edit_watch ve;
        // las de fuera del proyecto, aparte).
        if (self.opts.aider and !self.opts.aider_analysis_veto and self.aider_analysis_only and changes.len > 0) {
            self.logAiderWrites(cmd, changes);
        }
        if (self.ib.take()) |interrupt| {
            // El comando actual SÍ corrió (p. ej. el echo que dispara
            // COMPLETE_TASK): su bloque se conserva antes de cerrar.
            try outputs.append(self.alloc, out);
            try results.append(self.alloc, .{ .cmd = cmd, .out = out, .label = label, .title = title, .changes = changes, .radius = &.{} });
            return self.concludeInterrupt(m, msg, interrupt, outputs.items.len - 1, outputs, results, content);
        }
        // Radio obligatorio: si el comando cambió una firma, sus callers
        // viajan en la misma observación (el modelo no tiene que acordarse
        // de pedirlo).
        var out_v = out;
        const radius: []RadiusNote = if (self.opts.edit_radius and changes.len > 0 and !self.cancel_requested)
            try self.runEditRadius(changes)
        else
            &.{};
        if (radius.len > 0 and out_v == .object) {
            const sa = try self.stepAlloc();
            var note: std.ArrayList(u8) = .empty;
            defer note.deinit(self.alloc);
            try note.appendSlice(self.alloc, outputTextOf(out_v));
            try note.appendSlice(self.alloc, "\n\n<edit_radius>");
            for (radius) |r| {
                try note.append(self.alloc, '\n');
                try note.appendSlice(self.alloc, r.text);
            }
            try note.appendSlice(self.alloc, "\n</edit_radius>");
            var obj = try out_v.object.clone(sa);
            try obj.put(sa, "output", .{ .string = try sa.dupe(u8, note.items) });
            out_v = .{ .object = obj };
        }
        // AIDER F1+F5: los errores de sintaxis NUEVOS de lo que el comando
        // editó viajan en la misma observación, después del radio (la fila
        // del TUI conserva la salida sin anotar, como con el radio).
        if (self.opts.aider and changes.len > 0 and !self.cancel_requested and out_v == .object) {
            if (try self.aiderEditCheck(changes)) |block| {
                defer self.alloc.free(block);
                const sa = try self.stepAlloc();
                var note: std.ArrayList(u8) = .empty;
                defer note.deinit(self.alloc);
                try note.appendSlice(self.alloc, outputTextOf(out_v));
                try note.appendSlice(self.alloc, "\n\n<edit_check>\n");
                try note.appendSlice(self.alloc, block);
                try note.appendSlice(self.alloc, "</edit_check>");
                const text = try sa.dupe(u8, note.items);
                if (radius.len > 0) {
                    try out_v.object.put(sa, "output", .{ .string = text });
                } else {
                    var obj = try out_v.object.clone(sa);
                    try obj.put(sa, "output", .{ .string = text });
                    out_v = .{ .object = obj };
                }
            }
        }
        try outputs.append(self.alloc, out_v);
        try results.append(self.alloc, .{ .cmd = cmd, .out = out, .label = label, .title = title, .changes = changes, .radius = radius });
        // Esc durante el comando: ya se mató y su salida parcial viene
        // marcada; el resto del paso no corre.
        if (self.cancel_requested) {
            try self.closeCancelledStep(m, msg, actions, outputs, results.items);
            return .end_turn;
        }
        return .next;
    }

    /// Un grupo de lecturas en paralelo (fx: el leading read-only group).
    /// Cada comando corre en su hilo y la TUI sigue pintando; al terminar,
    /// cada llamada recibe SU resultado en su posición y el paso cierra con
    /// el mismo código que un comando solo (entrega, error de ejecución,
    /// Esc). El primer fallo o la primera entrega, en el orden del modelo,
    /// decide el cierre; lo que los hermanos sí hicieron se reporta tal cual.
    fn runParallelActionBatch(
        self: *ThriftyApp,
        m: root.Model,
        msg: std.json.Value,
        actions: []const std.json.Value,
        batch: []const std.json.Value,
        outputs: *std.ArrayList(std.json.Value),
        results: *std.ArrayList(StepCommandResult),
        content: []const u8,
    ) anyerror!StepFlow {
        const env = self.opts.env orelse return error.NoEnvironment;
        self.stream.command_count += batch.len;
        const cmds = try self.alloc.alloc([]const u8, batch.len);
        defer self.alloc.free(cmds);
        const direct_outs = try self.alloc.alloc(?std.json.Value, batch.len);
        defer self.alloc.free(direct_outs);
        for (batch, cmds, direct_outs) |action, *cmd, *dout| {
            dout.* = if (self.grepyLabelOf(action) != null) try self.tryDirectGrepyAction(action) else null;
            cmd.* = if (dout.* != null) ":" else self.commandOf(action);
        }

        var group = try parallel_execution.Group.init(self.alloc, env, self.opts.cwd, cmds, parallel_execution.max_in_flight);
        group.wake_fd = self.turn_wake_fds[1];
        defer group.deinit(self.alloc);
        const labels = try self.alloc.alloc([]const u8, batch.len);
        defer self.alloc.free(labels);
        // Grepy conserva el tope del arnés; semble (~1 GB por proceso) marca
        // `slot.heavy` solo si va al CLI frío (el daemon caliente ya no pesa).
        for (batch, group.slots, labels, direct_outs) |action, *slot, *label, dout| {
            if (dout == null and action == .object) if (action.object.get("grepy_meta")) |meta| {
                if (meta == .object) if (metaStr(meta.object, "engine")) |e| {
                    if (std.mem.eql(u8, e, "semble")) slot.heavy = true;
                };
            };
            if (self.grepyLabelOf(action)) |g| {
                slot.timeout_s = harness_command_timeout_s;
                label.* = g;
            } else {
                label.* = self.commandOf(action);
            }
        }
        if (self.ib.aborted()) group.abort();
        self.active_parallel_group = &group;
        self.active_parallel_labels = labels;
        defer {
            self.active_parallel_group = null;
            self.active_parallel_labels = &.{};
        }
        // Los hooks de los contratos ven el grupo como "comando en curso".
        self.command_pending.store(true, .release);
        defer self.command_pending.store(false, .release);
        var activity: [96]u8 = undefined;
        while (true) {
            group.pump();
            if (group.done()) break;
            if (self.pollCancelled()) group.abort();
            const settled = group.settledCount();
            self.setCurrentActivityText(if (settled == 0)
                std.fmt.bufPrint(&activity, "Running {d} commands in parallel", .{batch.len}) catch ""
            else
                std.fmt.bufPrint(&activity, "Running {d} commands in parallel ({d}/{d} done)", .{ batch.len, settled, batch.len }) catch "");
            try self.paintFrame();
            const seen_fin = group.finished.load(.acquire);
            if (!group.done()) self.waitTurnWordOrInput(&group.finished, seen_fin, parallel_repaint_ms);
        }
        group.join();
        self.clearCurrentActivity();

        var first_error: ?anyerror = null;
        var first_interrupt: ?root.exceptions.Interrupt = null;
        var interrupt_index: usize = 0;
        const sa = try self.stepAlloc();
        for (batch, direct_outs, 0..) |action, dout, i| {
            const orig_cmd = self.commandOf(action);
            const label = self.grepyLabelOf(action);
            const title = if (self.opts.tool_rows == .detailed) descriptionOf(action) else null;
            const decided = first_error != null or first_interrupt != null;
            switch (try group.attempt(sa, i)) {
                .completed => |done| {
                    const base_out = dout orelse done.out;
                    const out = if (label != null) try self.finishGrepyOutput(action, orig_cmd, base_out) else try self.finishReadOutput(action, orig_cmd, base_out);
                    try outputs.append(self.alloc, out);
                    try results.append(self.alloc, .{ .cmd = orig_cmd, .out = out, .label = label, .title = title });
                    if (done.interrupt) |interrupt| {
                        if (!decided) {
                            const conv_alloc = try self.conversationAlloc();
                            const stable_msgs = try conv_alloc.alloc(std.json.Value, interrupt.messages.len);
                            for (interrupt.messages, 0..) |im, k| stable_msgs[k] = try serialize_mod.deepCopy(conv_alloc, im);
                            first_interrupt = .{ .err = interrupt.err, .messages = stable_msgs };
                            interrupt_index = outputs.items.len - 1;
                        }
                    }
                },
                .failed => |err| {
                    try outputs.append(self.alloc, try self.execErrorOutput(err));
                    if (!decided) first_error = err;
                },
                .cancelled => try outputs.append(self.alloc, try self.notRunOutput()),
            }
        }
        if (self.cancel_requested) {
            try self.closeCancelledStep(m, msg, actions, outputs, results.items);
            return .end_turn;
        }
        if (first_error) |err| return self.concludeExecutionError(m, msg, actions, outputs, results, err);
        if (first_interrupt) |interrupt| return self.concludeInterrupt(m, msg, interrupt, interrupt_index, outputs, results, content);
        return .next;
    }

    /// Salida de una acción que el entorno no pudo correr.
    fn execErrorOutput(self: *ThriftyApp, err: anyerror) !std.json.Value {
        const sa = try self.stepAlloc();
        var err_map: std.json.ObjectMap = .empty;
        try err_map.put(sa, "output", .{ .string = "" });
        try err_map.put(sa, "returncode", .{ .integer = -1 });
        try err_map.put(sa, "exception_info", .{ .string = @errorName(err) });
        return .{ .object = err_map };
    }

    /// Error de ejecución: el paso cierra con aviso y cada acción que se
    /// quedó sin salida recibe el error (el siguiente request sigue válido).
    fn concludeExecutionError(
        self: *ThriftyApp,
        m: root.Model,
        msg: std.json.Value,
        actions: []const std.json.Value,
        outputs: *std.ArrayList(std.json.Value),
        results: *std.ArrayList(StepCommandResult),
        err: anyerror,
    ) anyerror!StepFlow {
        try self.flushCommandStep(results.items);
        try self.writeNotice(@errorName(err));
        while (outputs.items.len < actions.len) try outputs.append(self.alloc, try self.execErrorOutput(err));
        _ = try self.appendObservationsOrFallback(m, msg, outputs.items);
        return .end_turn;
    }

    /// La salida de la acción `index` (ya en `outputs`) levantó una
    /// interrupción: la entrega de COMPLETE_TASK. Comprometa las filas del
    /// paso y cierra el turno con la entrega como respuesta final. Es el
    /// mismo cierre para un comando solo y para un grupo paralelo.
    fn concludeInterrupt(
        self: *ThriftyApp,
        m: root.Model,
        msg: std.json.Value,
        interrupt: root.exceptions.Interrupt,
        index: usize,
        outputs: *std.ArrayList(std.json.Value),
        results: *std.ArrayList(StepCommandResult),
        content: []const u8,
    ) anyerror!StepFlow {
        try self.flushCommandStep(results.items);
        if (interrupt.err != error.Submitted) {
            if (interrupt.messages.len > 0) try self.appendAssistant(interrupt.messages[0]);
            return .end_turn;
        }
        // fx: la entrega del arnés ES la respuesta final.
        const submission_raw = if (interrupt.messages.len > 0)
            self.assistantContentOf(interrupt.messages[0])
        else
            "";
        const conv_alloc = try self.conversationAlloc();
        const submission = try repairMojibake(conv_alloc, submission_raw);
        const synth = try self.submissionMessage(msg, submission);
        // La salida del echo trae su salto de línea: vacío es
        // "solo espacios", no len == 0.
        const ws = " \t\r\n";
        if (std.mem.trim(u8, submission, ws).len == 0 and std.mem.trim(u8, content, ws).len == 0) {
            // Entrega VACÍA: ni texto ni nada tras el echo. El
            // usuario solo ve el mensaje final; cerrar aquí lo
            // dejaba sin saber qué pasó (sesión real: push no
            // hecho y nadie lo dijo). Se pide el resumen UNA vez.
            if (!self.empty_submit_retried) {
                self.empty_submit_retried = true;
                // Se parte de la salida REAL del echo: el template
                // de observación usa sus campos (exception_info...).
                const sa = try self.stepAlloc();
                const out = outputs.items[index];
                var fb: std.json.ObjectMap = .empty;
                if (out == .object) {
                    var it = out.object.iterator();
                    while (it.next()) |e| try fb.put(sa, e.key_ptr.*, e.value_ptr.*);
                }
                try fb.put(sa, "output", .{ .string = empty_submit_feedback });
                outputs.items[index] = .{ .object = fb };
                self.clearCurrentActivity();
                self.stream.phase = .thinking;
                try self.paintFrame();
                _ = try self.appendObservationsOrFallback(m, msg, outputs.items);
                return .requery;
            }
            try self.writeNotice("el modelo terminó sin respuesta final (entregó vacío dos veces)");
            // Cada tool_call conserva su resultado: el próximo turno arranca
            // con un historial válido.
            _ = try self.appendObservationsOrFallback(m, msg, outputs.items);
            try self.writeTurnSummary(synth);
            return .end_turn;
        }
        _ = try self.appendObservationsOrFallback(m, msg, outputs.items);
        try self.messages.append(self.alloc, synth);
        if (submission.len > 0) {
            try self.appendAssistant(synth);
        } else if (content.len > 0) {
            try self.renderAssistantMarkdown(content);
            try self.writeTurnSummary(synth);
        } else {
            try self.writeTurnSummary(synth);
        }
        return .end_turn;
    }

    fn isUsageKey(key: []const u8) bool {
        for ([_][]const u8{ "cost", "prompt_tokens", "completion_tokens", "cached_tokens", "cache_miss_tokens", "cache_write_tokens", "usage_missing" }) |k| {
            if (std.mem.eql(u8, key, k)) return true;
        }
        return false;
    }

    /// Mensaje assistant de la entrega: hereda la metadata del paso
    /// (`extra`) pero no sus acciones, así /resume lo pinta como la respuesta
    /// del turno y no como otro paso de herramientas sin salidas.
    fn submissionMessage(self: *ThriftyApp, msg: std.json.Value, submission: []const u8) !std.json.Value {
        const conv_alloc = try self.conversationAlloc();
        var synth: std.json.ObjectMap = .empty;
        try synth.put(conv_alloc, "role", .{ .string = "assistant" });
        try synth.put(conv_alloc, "content", .{ .string = submission });
        if (msg == .object) {
            if (msg.object.get("extra")) |x| {
                if (x == .object) {
                    var extra: std.json.ObjectMap = .empty;
                    var it = x.object.iterator();
                    while (it.next()) |e| {
                        if (std.mem.eql(u8, e.key_ptr.*, "actions")) continue;
                        // El paso (`msg`) ya quedó en el historial con su
                        // costo y su uso: copiarlos aquí contaba la llamada
                        // dos veces en el badge y en `-c`
                        // (PLAN_PARIDAD_CACHE_DSH T16).
                        if (isUsageKey(e.key_ptr.*)) continue;
                        try extra.put(conv_alloc, e.key_ptr.*, e.value_ptr.*);
                    }
                    try synth.put(conv_alloc, "extra", .{ .object = extra });
                } else {
                    try synth.put(conv_alloc, "extra", x);
                }
            }
        }
        return .{ .object = synth };
    }

    /// Ejecución VIVA de un comando (fx: el worker ejecuta, el render sigue).
    ///
    /// El comando corre en un hilo con arena propia (mismo aislamiento que el
    /// hilo del query del modelo) y el bucle principal pinta cada ~90 ms
    /// mientras tanto: el reloj de la fila de actividad avanza, el marcador no
    /// se congela y el teclado sigue vivo (se puede cancelar y el saneo llega
    /// al terminar el comando, como en el arnés original).
    pub const CommandOutcome = struct {
        out: ?std.json.Value = null,
        err: ?anyerror = null,
    };

    /// Comando bash del modelo: confirma lo destructivo y corre sin más
    /// tope que el del entorno (`environment.tui_timeout`, 0 = sin límite).
    fn executeCommandLive(self: *ThriftyApp, cmd: []const u8) !CommandOutcome {
        return self.executeCommandLiveOpts(cmd, .{ .check_confirm = true });
    }

    pub fn executeCommandLiveForTesting(self: *ThriftyApp, cmd: []const u8) !CommandOutcome {
        return self.executeCommandLive(cmd);
    }

    /// Comando del ARNÉS (seguimientos de Grepy, radio, sync): con el tope
    /// de harness_command_timeout_s, como el límite de 30 s de siempre.
    fn executeCommandLiveEx(self: *ThriftyApp, cmd: []const u8, check_confirm: bool) !CommandOutcome {
        return self.executeCommandLiveOpts(cmd, .{ .check_confirm = check_confirm, .timeout_s = harness_command_timeout_s });
    }

    const CommandRunOptions = struct {
        check_confirm: bool = true,
        /// Tope de esta llamada (s); null = el del entorno.
        timeout_s: ?u32 = null,
    };

    fn executeCommandLiveOpts(self: *ThriftyApp, cmd: []const u8, run: CommandRunOptions) !CommandOutcome {
        const check_confirm = run.check_confirm;
        if (check_confirm and self.confirm_mode and !self.full_access and isDestructiveCommand(cmd)) {
            const approved = try self.confirmCommand(cmd);
            if (!approved) {
                // Misma forma que el resultado de un comando real
                // (LocalEnvironment.execute): sin `exception_info` la
                // plantilla de observación fallaba con UndefinedVariable y
                // cada rechazo dejaba «observation_template falló… revisa tu
                // mini.yaml» debajo de la tarjeta.
                const sa = try self.stepAlloc();
                var map: std.json.ObjectMap = .empty;
                try map.put(sa, "returncode", .{ .integer = 130 });
                try map.put(sa, "output", .{ .string = "Command execution rejected by user." });
                try map.put(sa, "exception_info", .{ .string = "" });
                return .{ .out = .{ .object = map } };
            }
        }
        self.command_result = null;
        self.command_err = null;
        self.live_command_progress.reset();
        self.live_command_text = cmd;
        self.ib.command_progress = &self.live_command_progress;
        defer {
            self.ib.command_progress = null;
            self.live_command_progress.reset();
            self.live_command_text = "";
        }
        const command_arena = try self.takeQueryArena();
        var arena_released = false;
        errdefer if (!arena_released) self.releaseQueryArena(command_arena);
        const calloc = command_arena.allocator();
        const seen = self.command_done.load(.acquire);
        self.command_pending.store(true, .release);
        errdefer self.command_pending.store(false, .release);
        const thread = std.Thread.spawn(.{}, runCommandThread, .{ self, cmd, calloc, run.timeout_s }) catch |err| {
            self.command_pending.store(false, .release);
            self.releaseQueryArena(command_arena);
            arena_released = true;
            return .{ .err = err };
        };
        var thread_joined = false;
        errdefer if (!thread_joined) {
            self.ib.abort.store(true, .release);
            thread.join();
        };
        // Repinta cada ~90 ms o en <2 ms al recibir teclado, y sale en cuanto
        // el hilo termina, sin esperar el tick.
        while (self.command_pending.load(.acquire)) {
            self.turn_input_dirty = false;
            _ = self.pollCancelled();
            if (self.turn_input_dirty) {
                self.turn_input_dirty = false;
                try self.paintFrame();
            }
            if (!self.command_pending.load(.acquire)) break;
            self.waitTurnWordOrInput(&self.command_done, seen, command_repaint_ms);
            if (!self.command_pending.load(.acquire)) break;
            try self.paintFrame();
        }
        thread.join();
        thread_joined = true;
        var outcome = CommandOutcome{ .out = self.command_result, .err = self.command_err };
        if (outcome.out) |result| {
            const sa = try self.stepAlloc();
            outcome.out = try serialize_mod.deepCopy(sa, result);
        }
        if (self.ib.peek()) |interrupt| try self.stabilizeInterruptMessages(interrupt);
        self.releaseQueryArena(command_arena);
        arena_released = true;
        return outcome;
    }

    /// La tarjeta de aprobación en el transcript: el comando enmarcado y
    /// resaltado, al ancho de la terminal, con las dos opciones debajo.
    fn writeApprovalCard(self: *ThriftyApp, cmd: []const u8) !void {
        try self.ensureBlankLineBefore();
        const text = try approval_card.renderCurrent(self.alloc, cmd, self.shell.layout.cols);
        defer self.alloc.free(text);
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, text, true, .welcome);
    }

    /// La respuesta del usuario, debajo de la tarjeta.
    fn writeApprovalOutcome(self: *ThriftyApp, approved: bool) !void {
        const text = try approval_card.renderOutcomeCurrent(self.alloc, approved);
        defer self.alloc.free(text);
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, text, true, .welcome);
    }

    const PromptAnswer = enum { yes, no, cancel };

    fn promptAnswerFromEvent(event: input_action.TerminalInputEvent) ?PromptAnswer {
        const b: u8 = switch (event) {
            .raw => |raw| raw.byte,
            .action => |decoded| switch (decoded.action) {
                .escape => return .cancel,
                .remapped_byte => |rb| rb,
                else => return null,
            },
            .paste_byte => return null,
        };
        if (b == '\r' or b == '\n' or b == 'y' or b == 'Y') return .yes;
        if (b == 'n' or b == 'N') return .no;
        if (b == 0x03 or b == 'c' or b == 'C') return .cancel;
        return null;
    }

    /// Espera la respuesta a una pregunta que ya está pintada en el
    /// transcript: Enter o `y` aceptan, `n` dice que no y Esc, Ctrl+C o `c`
    /// cancelan. Flechas, cambios de foco y secuencias CSI desconocidas se ignoran.
    fn readPromptAnswer(self: *ThriftyApp) PromptAnswer {
        var prompt_decoder: decoder_mod.Decoder = .{};
        while (true) {
            if (self.pollCancelled()) return .cancel;
            // Un resize con el aviso en pantalla se repinta en el momento
            // (antes nada se repintaba hasta contestar: F4).
            self.pumpResize();
            var fds = [_]std.posix.pollfd{.{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 }};
            const timeout_ms: i32 = if (prompt_decoder.stage != 0) @intCast(idle_escape_timeout_ms) else 50;
            const n = std.posix.poll(&fds, timeout_ms) catch return .cancel;
            if (n == 0) {
                if (prompt_decoder.stage != 0) {
                    const flushed = prompt_decoder.flush(io_mod.milliTimestamp(), idle_escape_timeout_ms, false);
                    if (flushed.event) |ev| {
                        if (promptAnswerFromEvent(ev)) |ans| return ans;
                    }
                }
                continue;
            }

            var buf: [64]u8 = undefined;
            const got = std.posix.read(0, &buf) catch return .cancel;
            if (got == 0) return .cancel;
            // La respuesta del terminal a la sonda del resize no es una
            // tecla (su ESC rechazaba el comando).
            var keys_buf: [256]u8 = undefined;
            const slice = self.filterTerminalReplies(buf[0..got], &keys_buf);
            if (slice.len == 0) continue;

            if (std.mem.indexOf(u8, slice, "\x1b[3;5u") != null) return .cancel;

            for (slice) |b| {
                const ingress = prompt_decoder.feed(b, .{
                    .now_ms = io_mod.milliTimestamp(),
                    .paste_active = false,
                    .cancel_pending = false,
                });
                if (ingress.event) |ev| {
                    if (promptAnswerFromEvent(ev)) |ans| return ans;
                }
                if (ingress.replay_byte_after_routing) |replay| {
                    const r_ingress = prompt_decoder.feed(replay, .{
                        .now_ms = io_mod.milliTimestamp(),
                        .paste_active = false,
                        .cancel_pending = false,
                    });
                    if (r_ingress.event) |ev| {
                        if (promptAnswerFromEvent(ev)) |ans| return ans;
                    }
                }
            }
        }
    }

    fn confirmCommand(self: *ThriftyApp, cmd: []const u8) !bool {
        if (self.opts.confirm_hook) |hook| {
            const ctx = self.opts.confirm_ctx orelse @as(*anyopaque, @ptrCast(self));
            // La misma tarjeta que ve el usuario; solo cambia quién contesta.
            try self.writeApprovalCard(cmd);
            const approved = hook(ctx, cmd);
            try self.writeApprovalOutcome(approved);
            return approved;
        }

        if (std.c.isatty(0) == 0) return self.full_access;

        self.awaiting_approval = true;
        defer self.awaiting_approval = false;
        try self.writeApprovalCard(cmd);
        try self.paintFrame();

        const is_ok = self.readPromptAnswer() == .yes;
        self.awaiting_approval = false;
        try self.writeApprovalOutcome(is_ok);
        try self.paintFrame();

        return is_ok;
    }

    /// Radio post-edición: `codegraph impact` (dependientes directos) de cada
    /// firma que el comando cambió, sacado del índice de ANTES de la edición
    /// (codegraph no reindexa al consultar), y después `sync` para que las
    /// consultas siguientes del modelo vean el código nuevo. Corre como un
    /// comando más: la fila de actividad lo dice y Esc lo corta.
    fn runEditRadius(self: *ThriftyApp, changes: []const edit_watch.Change) ![]RadiusNote {
        const defs = try edit_radius.changedDefinitions(self.alloc, changes);
        defer self.alloc.free(defs);
        var notes: std.ArrayList(RadiusNote) = .empty;
        errdefer {
            for (notes.items) |n| {
                self.alloc.free(n.label);
                self.alloc.free(n.text);
            }
            notes.deinit(self.alloc);
        }
        for (defs) |def| {
            const label = try edit_radius.label(self.alloc, def.name);
            var keep_label = false;
            defer if (!keep_label) self.alloc.free(label);
            // Zig y Rust: el radio sale de cbm (codegraph no tiene parser de
            // Zig y pierde las llamadas por receptor en Rust); sus filas se
            // pasan al mismo resumen.
            const rt = grepy_runtime.getCurrent();
            const via_cbm = if (rt) |r| r.isReady(.cbm) and (std.mem.endsWith(u8, def.path, ".zig") or std.mem.endsWith(u8, def.path, ".rs")) else false;
            if (!via_cbm) {
                if (rt) |r| if (r.graphPrimary() == .none) continue;
            }
            var query_def = def;
            if (!via_cbm) {
                if (rt) |r| if (r.cwd_rel.len > 0) {
                    query_def.path = try grepy_mod.rootRelative(self.alloc, def.path, r.buildOptions());
                };
            }
            defer if (query_def.path.ptr != def.path.ptr) self.alloc.free(query_def.path);
            var query_line = def.line;
            var used_sql_cbm = false;
            const impact_json = if (via_cbm) blk: {
                const opts = rt.?.buildOptions();
                if (try grepy_cbm_sql.queryCallsAt(self.alloc, opts, def.name, def.path, def.line, 1)) |sql_rows0| {
                    used_sql_cbm = true;
                    var rows = sql_rows0;
                    if (rows.len == 0 and query_line > 0) {
                        query_line = 0;
                        if (try grepy_cbm_sql.queryCallsAt(self.alloc, opts, def.name, def.path, 0, 1)) |sql_rows1| {
                            rows = sql_rows1;
                        }
                    }
                    if (rows.len == 0) {
                        const has_def = (try grepy_cbm_sql.hasDefinition(self.alloc, opts, def.name, def.path)) orelse false;
                        if (!has_def) continue;
                    }
                    break :blk try grepy_cbm.rowsAsImpactJson(self.alloc, def.name, def.path, query_line, rows);
                }
                const cmd = try grepy_cbm.buildCallsCommandAt(self.alloc, def.name, def.path, def.line, opts);
                defer self.alloc.free(cmd);
                self.setCurrentActivityAs("Grepy", label);
                try self.paintFrame();
                const executed = try self.executeCommandLiveEx(cmd, false);
                self.clearCurrentActivity();
                if (self.cancel_requested) break;
                const out = executed.out orelse continue;
                var rows = (try grepy_cbm.parseRows(self.alloc, outputTextOf(out))) orelse continue;
                if (rows.len == 0 and query_line > 0) {
                    query_line = 0;
                    const again = try self.grepyFollowup(try grepy_cbm.buildCallsCommandAt(self.alloc, def.name, def.path, 0, opts));
                    rows = (try grepy_cbm.parseRows(self.alloc, again)) orelse rows;
                }
                if (rows.len == 0) {
                    const def_rows = (try grepy_cbm.parseRows(self.alloc, try self.grepyFollowup(try grepy_cbm.buildDefinitionCommand(self.alloc, def.name, def.path, opts)))) orelse continue;
                    if (def_rows.len == 0) continue;
                }
                break :blk try grepy_cbm.rowsAsImpactJson(self.alloc, def.name, def.path, query_line, rows);
            } else blk2: {
                const cmd = try edit_radius.impactCommand(self.alloc, query_def);
                defer self.alloc.free(cmd);
                self.setCurrentActivityAs("Grepy", label);
                try self.paintFrame();
                const executed = try self.executeCommandLiveEx(cmd, false);
                self.clearCurrentActivity();
                if (self.cancel_requested) break;
                const out = executed.out orelse continue;
                break :blk2 outputTextOf(out);
            };
            var text = (try edit_radius.summarizeWithChanges(self.alloc, def, impact_json, changes)) orelse continue;
            // Un nivel más arriba (pendiente #7): solo con dependientes
            // directos, y en una sola línea con los primeros nombres.
            if (std.mem.indexOf(u8, text, "No other code calls it") == null and !self.cancel_requested) {
                var deep_arena = std.heap.ArenaAllocator.init(self.alloc);
                defer deep_arena.deinit();
                const da = deep_arena.allocator();
                const deep_json = if (via_cbm) blk: {
                    const opts = rt.?.buildOptions();
                    if (used_sql_cbm) {
                        const rows = (try grepy_cbm_sql.queryCallsAt(da, opts, def.name, def.path, query_line, 2)) orelse break :blk "";
                        break :blk try grepy_cbm.rowsAsImpactJson(da, def.name, def.path, query_line, rows);
                    }
                    const deep_cmd = try grepy_cbm.buildCallsCommandDepth(da, def.name, def.path, query_line, 2, opts);
                    const deep_out = try self.grepyFollowup(deep_cmd);
                    const rows = (try grepy_cbm.parseRows(da, deep_out)) orelse break :blk "";
                    break :blk try grepy_cbm.rowsAsImpactJson(da, def.name, def.path, query_line, rows);
                } else try self.grepyFollowup(try edit_radius.impactCommandDepth(da, query_def, 2));
                if (deep_json.len > 0) if (try edit_radius.indirectNote(self.alloc, def, impact_json, deep_json)) |note| {
                    defer self.alloc.free(note);
                    const merged = try std.fmt.allocPrint(self.alloc, "{s}\n{s}", .{ text, note });
                    self.alloc.free(text);
                    text = merged;
                };
            }
            // "Nadie la llama" se contrasta con exact antes de afirmarlo:
            // macros, `dyn`, interfaces y auto-imports no salen en el grafo.
            if (std.mem.indexOf(u8, text, "No other code calls it") != null and !self.cancel_requested) {
                const radius_root = if (grepy_runtime.getCurrent()) |r| r.root else "";
                if (try grepy_shape.crossCheckCommandIn(self.alloc, def.name, radius_root)) |c| {
                    const counts_res = try self.grepyFollowupFull(c);
                    const counts = if (counts_res.rc == 0 or counts_res.rc == 1) counts_res.text else "";
                    if (try grepy_shape.crossCheckNoteExcluding(self.alloc, def.name, counts, def.path)) |note| {
                        const merged = try std.fmt.allocPrint(self.alloc, "{s}\n{s}", .{ text, note });
                        self.alloc.free(text);
                        text = merged;
                    }
                }
            }
            try notes.append(self.alloc, .{ .label = label, .text = text });
            keep_label = true;
        }
        // Misma firma, pero cambió lo que devuelve o lanza (pendiente #6):
        // una línea con sus callers directos; nada si nadie la llama.
        if (!self.cancel_requested) {
            const exits = try edit_radius.changedExits(self.alloc, changes);
            defer self.alloc.free(exits);
            for (exits) |def| {
                if (self.cancel_requested) break;
                const already = for (defs) |d| {
                    if (std.mem.eql(u8, d.name, def.name) and std.mem.eql(u8, d.path, def.path)) break true;
                } else false;
                if (already) continue;
                var ea = std.heap.ArenaAllocator.init(self.alloc);
                defer ea.deinit();
                const xa = ea.allocator();
                const rt = grepy_runtime.getCurrent();
                const via_cbm = if (rt) |r| r.isReady(.cbm) and (std.mem.endsWith(u8, def.path, ".zig") or std.mem.endsWith(u8, def.path, ".rs")) else false;
                if (!via_cbm) {
                    if (rt) |r| if (r.graphPrimary() == .none) continue;
                }
                var query_def = def;
                if (!via_cbm) {
                    if (rt) |r| if (r.cwd_rel.len > 0) {
                        query_def.path = try grepy_mod.rootRelative(xa, def.path, r.buildOptions());
                    };
                }
                const label = try edit_radius.label(self.alloc, def.name);
                var keep_label = false;
                defer if (!keep_label) self.alloc.free(label);
                var query_line = def.line;
                const json = if (via_cbm) blk: {
                    const opts = rt.?.buildOptions();
                    if (try grepy_cbm_sql.queryCallsAt(xa, opts, def.name, def.path, def.line, 1)) |sql_rows0| {
                        var rows = sql_rows0;
                        if (rows.len == 0 and query_line > 0) {
                            query_line = 0;
                            if (try grepy_cbm_sql.queryCallsAt(xa, opts, def.name, def.path, 0, 1)) |sql_rows1| rows = sql_rows1;
                        }
                        break :blk try grepy_cbm.rowsAsImpactJson(xa, def.name, def.path, query_line, rows);
                    }
                    const cmd = try grepy_cbm.buildCallsCommandAt(xa, def.name, def.path, def.line, opts);
                    self.setCurrentActivityAs("Grepy", label);
                    try self.paintFrame();
                    const raw = try self.grepyFollowup(cmd);
                    self.clearCurrentActivity();
                    var rows = (try grepy_cbm.parseRows(xa, raw)) orelse continue;
                    if (rows.len == 0 and query_line > 0) {
                        query_line = 0;
                        const again = try self.grepyFollowup(try grepy_cbm.buildCallsCommandAt(xa, def.name, def.path, 0, opts));
                        rows = (try grepy_cbm.parseRows(xa, again)) orelse rows;
                    }
                    break :blk try grepy_cbm.rowsAsImpactJson(xa, def.name, def.path, query_line, rows);
                } else blk2: {
                    const cmd = try edit_radius.impactCommand(xa, query_def);
                    self.setCurrentActivityAs("Grepy", label);
                    try self.paintFrame();
                    const raw = try self.grepyFollowup(cmd);
                    self.clearCurrentActivity();
                    break :blk2 raw;
                };
                const text = (try edit_radius.summarizeExitChange(self.alloc, def, json)) orelse continue;
                try notes.append(self.alloc, .{ .label = label, .text = text });
                keep_label = true;
            }
        }
        // Con indexador de fondo, el sync es suyo (noteWorkspaceWrite lo
        // despierta): sin el tope de 30 s de la TUI y sin bloquear el paso.
        if (!self.cancel_requested and self.opts.grepy_kick == null) {
            self.setCurrentActivityAs("Grepy", "sync code graph");
            _ = self.executeCommandLiveEx(edit_radius.sync_command, false) catch {};
            self.clearCurrentActivity();
        }
        return notes.toOwnedSlice(self.alloc);
    }

    fn runCommandThread(self: *ThriftyApp, cmd: []const u8, calloc: std.mem.Allocator, timeout_s: ?u32) void {
        defer {
            self.command_pending.store(false, .release);
            _ = self.command_done.fetchAdd(1, .release);
            std.Io.futexWake(io_mod.getIo(), u32, &self.command_done.raw, 1);
            self.wakeTurnWait();
        }
        var command_obj: std.json.ObjectMap = .empty;
        command_obj.put(calloc, "command", .{ .string = cmd }) catch {
            self.command_err = error.OutOfMemory;
            return;
        };
        if (timeout_s) |t| {
            command_obj.put(calloc, "timeout", .{ .integer = t }) catch {
                self.command_err = error.OutOfMemory;
                return;
            };
        }
        const env = self.opts.env orelse {
            self.command_err = error.NoEnvironment;
            return;
        };
        self.command_result = env.execute(
            calloc,
            .{ .object = command_obj },
            self.opts.cwd,
            null,
            &self.ib,
        ) catch |err| {
            self.command_err = err;
            return;
        };
    }

    /// Expiración práctica del cache del proveedor, por ruta; null si no está
    /// medida (DeepSeek guarda horas; otros, sin datos).
    fn cacheExpirySeconds(self: *const ThriftyApp) ?f64 {
        if (self.model) |m| {
            if (m.activeCacheExpirySeconds()) |ttl| return ttl;
        }
        const name = self.current_model_name;
        // z.ai: hits hasta ~989 s y casi todo perdido desde ~1 225 s.
        if (std.mem.startsWith(u8, name, "zai/")) return 900;
        // Anthropic y Gemini vía OpenRouter: 5 min por defecto (1h con THRIFTY_CACHE_TTL=1h).
        if (root.models.usesCacheControlBreakpoints(name)) return 300;
        // Gemini implicit cache (sin CachedContent activo aún) y OpenAI/Codex prefix cache: ~5 min.
        if (root.models.model_registry.isGeminiModelName(name) or root.models.model_registry.isOpenAIModelName(name)) return 300;
        return null;
    }

    /// Lo que se sabe del cache del proveedor en uso: cuánto vive sin
    /// lecturas y si funciona con puntos explícitos (los modelos de
    /// Anthropic y Gemini vía OpenRouter, a los que el arnés marca cabeza y cola).
    fn cacheProvider(self: *const ThriftyApp) compaction.cache_fit.Provider {
        return .{
            .expiry_s = self.cacheExpirySeconds(),
            .breakpoints = root.models.usesCacheControlBreakpoints(self.current_model_name),
        };
    }

    /// Mensaje desde el que cambió la vista enviada (la compactación vigente).
    fn compactionViewReset(self: *const ThriftyApp) usize {
        return if (self.compaction_state.active()) self.compaction_state.messages_at_compaction else 0;
    }

    /// ¿Puede leerse del cache del proveedor un resumen que reusa el prefijo
    /// literal hasta `cut`? Sólo se contesta que no cuando las mediciones lo
    /// dicen: el cache venció o el corte cae antes de su último reinicio.
    fn summaryReplayCanHit(self: *const ThriftyApp, cut: usize) bool {
        return compaction.cache_fit.replayCanHit(
            compaction.cache_fit.snapshot(self.messages.items),
            self.cacheProvider(),
            fsutil.nowF64(),
            cut,
            self.compactionViewReset(),
        );
    }

    /// Con el cache vivo y puntos explícitos, un corte anterior al último
    /// reinicio del cache no tiene punto que leer: el resumen iría como
    /// transcripción recortada. Si adelantar el corte hasta ese reinicio
    /// conserva al menos la mitad de lo que conservaba el corte del
    /// presupuesto, se adelanta: el resumen se lee del cache y el modelo ve
    /// el tramo entero. Cortar más tarde conserva menos, nunca más.
    fn cutThatHitsCache(
        self: *const ThriftyApp,
        tail: []const std.json.Value,
        start: usize,
        plan: compaction.Plan,
    ) ?compaction.Plan {
        const provider = self.cacheProvider();
        if (!provider.breakpoints) return null;
        const snap = compaction.cache_fit.snapshot(self.messages.items);
        const last = snap.last orelse return null;
        if (!compaction.cache_fit.warm(snap, provider, fsutil.nowF64())) return null;
        const view_reset = self.compactionViewReset();
        // Nada enviado desde que cambió la vista: no hay corte que pegue.
        if (view_reset > 0 and last.index < view_reset) return null;
        const floor = @max(snap.reset_index, view_reset);
        if (start + plan.first_kept >= floor or floor <= start) return null;
        const moved = compaction.slice.planFrom(tail, floor - start) orelse return null;
        if (moved.kept_tokens * 2 < plan.kept_tokens) return null;
        return moved;
    }

    /// Antes de un request: si desde la última llamada pasó más que la
    /// expiración del cache de la ruta (una aprobación pendiente, una tool
    /// larga, el usuario fuera), se avisa que este request probablemente
    /// paga el prompt entero. `gm1stjzr` esperó 9.7 h una aprobación
    /// (PLAN_PARIDAD_CACHE_DSH fase C4). Solo con prompts que pesan.
    fn warnIfCacheLikelyExpired(self: *ThriftyApp) !void {
        const expiry = self.cacheExpirySeconds() orelse return;
        var i = self.messages.items.len;
        while (i > 0) {
            i -= 1;
            const m = self.messages.items[i];
            const u = usageOf(m) orelse continue;
            const ts = extraFloat(m, "timestamp") orelse return;
            if (u.inputTotal() < 10_000) return;
            const idle = fsutil.nowF64() - ts;
            if (idle < expiry) return;
            var idle_buf: [24]u8 = undefined;
            var prompt_buf: [16]u8 = undefined;
            const note = try std.fmt.allocPrint(self.alloc, "pasaron {s} desde la última llamada: el cache del proveedor probablemente expiró · este request paga casi todo el prompt (↑{s})", .{
                fmtIdle(&idle_buf, idle),
                ui_render.compactTokenCount(u.inputTotal(), &prompt_buf),
            });
            defer self.alloc.free(note);
            try self.writeInfo(note);
            return;
        }
    }

    /// Resultado de un query del turno.
    pub const FetchOutcome = union(enum) {
        /// Mensaje del modelo con acciones (o final sin entorno).
        msg: std.json.Value,
        /// Respuesta sin tool calls: FormatError realimentado al arnés y
        /// nuevo query (semántica mini-swe-agent, como fx).
        retry: void,
        /// Turno terminado (ya pintado).
        done: void,
    };

    pub const turn_aborted_context =
        "<turn_aborted>\nThe previous turn ended before completion. Any tools or commands may have partially executed. Do not continue this request unless the user explicitly asks to continue.\n</turn_aborted>";

    fn finishCancelledFetch(self: *ThriftyApp, record_abort: bool) !FetchOutcome {
        _ = self.ib.take();
        if (record_abort) self.registerAbortedCall("esc");
        const conv_alloc = try self.conversationAlloc();
        var cancel_msg: std.json.ObjectMap = .empty;
        try cancel_msg.put(conv_alloc, "role", .{ .string = "assistant" });
        try cancel_msg.put(conv_alloc, "content", .{ .string = "[The user interrupted the previous request before a reply was received.]" });
        try self.messages.append(self.alloc, .{ .object = cancel_msg });
        try self.appendTurnAbortedMarker();
        try self.writeCancellationNotice();
        try self.paintFrame();
        return .done;
    }

    /// Un query con parpadeo "• Thinking" (hilo + repaint).
    fn fetchReply(self: *ThriftyApp, m: root.Model) anyerror!FetchOutcome {
        // Compactación automática: si el próximo request se acerca al
        // presupuesto, se resume ANTES de enviarlo. El turno sigue aunque la
        // compactación no pueda hacer nada (siempre hay fallback determinista).
        if (self.shouldAutoCompact()) {
            const compacted = self.runCompactionMode(m, null, .auto) catch false;
            // AIDER: una nota "ya está arriba" de este paso no viaja sin su mapa.
            if (compacted) self.aiderRepairStubs();
            try self.paintFrame();
            if (self.cancel_requested) return self.finishCancelledFetch(true);
        }
        // Guardas de terminación del original (default.py query()): el
        // costo se revisa ANTES de cada query; al cortar, exit visible.
        if (self.opts.cost_limit > 0 and self.total_cost >= self.opts.cost_limit) {
            try self.writeLimitsNotice();
            return .done;
        }
        // Durante un reintento automático el aviso de cache saldría en cada
        // intento: basta con el primero.
        if (self.auto_retry_attempt == 0) self.warnIfCacheLikelyExpired() catch {};
        self.thinking = true;
        self.stream.phase = .thinking;
        self.ib.reasoning.reset();
        self.ib.content.reset();
        self.thinking_preview_peak = 0;
        self.query_result = null;
        self.query_err = null;
        const seen = self.query_done.load(.acquire);
        self.query_pending.store(true, .release);
        // Fix race §8: el hilo del query alloca en SU arena, no en la del
        // loop de render (que pinta cada 160 ms).
        const qa = try self.takeQueryArena();
        var qa_released = false;
        errdefer if (!qa_released) self.releaseQueryArena(qa);
        errdefer {
            self.thinking = false;
            self.thinking_preview_peak = 0;
            self.query_pending.store(false, .release);
        }
        const th = try std.Thread.spawn(.{}, runQueryThread, .{ self, m, qa.allocator() });
        var th_joined = false;
        errdefer if (!th_joined) {
            self.ib.abort.store(true, .release);
            th.join();
        };
        var cancelled = false;
        // fx (claimInterrupt): un «enviar ya» que llega mientras el modelo
        // piensa corta esa respuesta (todavía no ejecutó nada) y el turno la
        // vuelve a pedir con el mensaje ya en el historial. Con un comando
        // corriendo espera al boundary de herramientas (runAgentTurn). Lo
        // encolado sin «enviar ya» no corta nada: espera al cierre del turno.
        var steer_cut = false;
        while (self.query_pending.load(.acquire)) {
            self.turn_input_dirty = false;
            if (self.pollCancelled()) {
                cancelled = true;
                break;
            }
            if (!steer_cut and self.steerNowPending()) {
                steer_cut = true;
                self.ib.abort.store(true, .release);
            }
            if (self.turn_input_dirty) {
                self.turn_input_dirty = false;
                try self.paintFrame();
            }
            if (!self.query_pending.load(.acquire)) break;
            self.waitTurnWordOrInput(&self.query_done, seen, query_repaint_ms);
            if (!self.query_pending.load(.acquire)) break;
            if (self.ib.content.hasData() and self.stream.phase == .thinking) {
                self.stream.phase = .generating;
            }
            try self.paintFrame();
        }
        // La bandera de abort corta el request en vuelo (y el backoff de un
        // reintento): el hilo vuelve en milisegundos y su resultado se descarta.
        th.join();
        th_joined = true;
        // El resultado (o los mensajes del FormatError) se copian al arena de
        // la conversación; la arena grande del request/body vuelve al sistema.
        // En mensajes con acciones se adelgaza `extra.response` a `{id, model, created, usage}`
        // para no retener por duplicado todo el payload HTTP crudo en `conv_arena`.
        if (self.query_result) |result| {
            const conv_alloc = try self.conversationAlloc();
            var copied = try serialize_mod.deepCopy(conv_alloc, result);
            if (copied == .object) {
                if (copied.object.getPtr("extra")) |ex| {
                    if (ex.* == .object) {
                        if (try responseSummaryOf(conv_alloc, ex.*)) |slim_resp| {
                            try ex.object.put(conv_alloc, "response", slim_resp);
                        }
                    }
                }
            }
            self.query_result = copied;
        }
        if (self.ib.peek()) |interrupt| try self.stabilizeInterruptMessages(interrupt);
        self.releaseQueryArena(qa);
        qa_released = true;
        self.thinking = false;
        self.thinking_preview_peak = 0;
        if (cancelled) {
            return self.finishCancelledFetch(self.query_result == null);
        }
        if (steer_cut) {
            self.ib.abort.store(false, .release);
            // Si la respuesta ganó la carrera al corte se procesa normal y el
            // steer entra en el siguiente boundary.
            if (self.query_result == null) {
                if (self.query_err) |err| if (err == error.Aborted) {
                    _ = self.ib.take();
                    self.registerAbortedCall("steering");
                    return .retry;
                };
            }
        }
        const msg = self.query_result orelse {
            const err = self.query_err orelse error.QueryFailed;
            // Fase 3: el proveedor rechazó el request por tamaño (413, o 400
            // con cuerpo de contexto). Se compacta agresivo y se reintenta UNA
            // vez; si vuelve a fallar, el error se muestra como siempre.
            if (err == error.ContextWindowExceededError and !self.overflow_retried) {
                self.overflow_retried = true;
                self.learnWindowFromOverflow(m.lastProviderErrorText()) catch {};
                const reduced = self.runCompactionMode(m, null, .overflow) catch false;
                if (reduced) {
                    self.aiderRepairStubs();
                    try self.paintFrame();
                    return try self.fetchReply(m);
                }
                if (self.cancel_requested) return self.finishCancelledFetch(true);
            }
            if (self.ib.take()) |interrupt| {
                if (interrupt.messages.len > 0) {
                    const fe = interrupt.messages[0];
                    // Respuesta conversacional ("hola", una explicación): se
                    // cierra el turno AQUÍ. Antes se realimentaba el template
                    // de herramienta y el modelo gastaba 1-2 llamadas extra
                    // (el "parpadeo" de dos pasos en una pregunta simple).
                    if (conversationalAnswerOf(fe)) |answer| {
                        self.resetAutoRetry();
                        self.steps_used += 1;
                        self.registerMsgCost(fe);
                        self.format_errors_in_turn = 0;
                        const conv_alloc = try self.conversationAlloc();
                        var final_msg: std.json.ObjectMap = .empty;
                        try final_msg.put(conv_alloc, "role", .{ .string = "assistant" });
                        try final_msg.put(conv_alloc, "content", .{ .string = answer });
                        // Replay literal (PLAN_PARIDAD_CACHE_DSH fase D): el
                        // razonamiento de la respuesta vuelve en el próximo
                        // request, igual que en los pasos con herramientas.
                        // DeepSeek cachea lo que generó; sin él, el prefijo se
                        // corta justo en esta respuesta (medido en vivo).
                        if (responseReasoningOf(fe)) |reasoning| {
                            try final_msg.put(conv_alloc, "reasoning_content", reasoning);
                        }
                        if (fe.object.get("extra")) |x| {
                            if (x == .object) {
                                if (x.object.get("extra_content")) |ec| {
                                    try final_msg.put(conv_alloc, "extra_content", ec);
                                } else if (responseChoiceMessageOf(fe)) |resp_msg| {
                                    if (resp_msg.object.get("extra_content")) |ec| try final_msg.put(conv_alloc, "extra_content", ec);
                                }
                                if (x.object.get("thought_signature")) |ts| {
                                    try final_msg.put(conv_alloc, "thought_signature", ts);
                                } else if (responseChoiceMessageOf(fe)) |resp_msg| {
                                    if (resp_msg.object.get("thought_signature")) |ts| try final_msg.put(conv_alloc, "thought_signature", ts);
                                }
                                var summary_extra: std.json.ObjectMap = .empty;
                                var has_tokens = false;
                                // CONTRATO_CACHE_TOKENS: las cifras del uso
                                // viajan juntas. Copiar sólo prompt y
                                // completion dejaba cached_tokens fuera del
                                // historial y el badge publicaba cached 0 0%
                                // en toda respuesta conversacional, que es
                                // justo donde el cache se nota. También la
                                // hora, el modelo y el costo: sin la hora no
                                // se separaba una expiración de otra pérdida,
                                // y sin el costo `-c` perdía el de este cierre
                                // (T6, T13). El costo vivo ya se registró
                                // arriba; este solo lo lee la restauración.
                                for ([_][]const u8{ "prompt_tokens", "completion_tokens", "cached_tokens", "cache_miss_tokens", "cache_write_tokens", "usage_missing", "timestamp", "model", "effort", "cost", "annotations", "grounding_metadata" }) |key| {
                                    if (x.object.get(key)) |value| {
                                        try summary_extra.put(conv_alloc, key, value);
                                        has_tokens = true;
                                    }
                                }
                                if (try responseSummaryOf(conv_alloc, x)) |resp| {
                                    try summary_extra.put(conv_alloc, "response", resp);
                                }
                                if (has_tokens) {
                                    try final_msg.put(conv_alloc, "extra", .{ .object = summary_extra });
                                }
                            }
                        }
                        const synth = std.json.Value{ .object = final_msg };
                        try self.messages.append(self.alloc, synth);
                        try self.appendAssistant(synth);
                        return .done;
                    }
                    if (extractFinishReason(fe)) |fr| {
                        if (isGeminiSafetyFinishReason(fr)) {
                            self.steps_used += 1;
                            self.registerMsgCost(fe);
                            const raw = self.rawContentOf(fe) orelse "";
                            if (raw.len > 0) {
                                const conv_alloc = try self.conversationAlloc();
                                var final_msg: std.json.ObjectMap = .empty;
                                try final_msg.put(conv_alloc, "role", .{ .string = "assistant" });
                                try final_msg.put(conv_alloc, "content", .{ .string = raw });
                                try self.messages.append(self.alloc, .{ .object = final_msg });
                                try self.appendAssistant(.{ .object = final_msg });
                            }
                            const notice = try std.fmt.allocPrint(self.alloc, "respuesta interrumpida por filtro del proveedor (finish_reason: {s})", .{fr});
                            defer self.alloc.free(notice);
                            self.turn_failed = true;
                            try self.writeNotice(notice);
                            return .done;
                        }
                    }
                    // Semántica del arnés (DefaultAgent.step): respuesta sin
                    // tool calls = FormatError → se realimenta el template y
                    // se reintenta (fx: ↑4 en una pregunta = reintentos). La
                    // llamada SÍ se facturó (default.py: cost += antes del parse).
                    self.steps_used += 1;
                    self.registerMsgCost(fe);
                    self.format_errors_in_turn += 1;
                    if (self.format_errors_in_turn >= self.format_error_limit) {
                        // Sin cooperación tras el límite: la última narración
                        // se muestra como cierre del turno (mejor que un
                        // muro de template), y si no hubo contenido, aviso.
                        try self.messages.append(self.alloc, fe);
                        const raw = self.rawContentOf(fe) orelse "";
                        if (raw.len > 0) {
                            const conv_alloc = try self.conversationAlloc();
                            var final_msg: std.json.ObjectMap = .empty;
                            try final_msg.put(conv_alloc, "role", .{ .string = "assistant" });
                            try final_msg.put(conv_alloc, "content", .{ .string = raw });
                            // CONTRATO_CACHE_TOKENS: el `extra` NO se copia.
                            // El mensaje facturado (`fe`) ya quedó en el
                            // historial con su `extra` (costo y tokens); este
                            // mensaje es sólo la narración de cierre y
                            // duplicar el `extra` contaba la llamada dos veces.
                            const synth = std.json.Value{ .object = final_msg };
                            try self.messages.append(self.alloc, synth);
                            try self.appendAssistant(synth);
                        } else {
                            const fr = if (fe.object.get("extra")) |x| if (x == .object) if (x.object.get("finish_reason")) |r| if (r == .string) r.string else null else null else null else null;
                            const notice = if (fr) |reason|
                                try std.fmt.allocPrint(self.alloc, "el modelo terminó sin respuesta (finish_reason: {s}) tras {d} intentos", .{ reason, self.format_errors_in_turn })
                            else
                                try std.fmt.allocPrint(self.alloc, "el modelo no devolvió ninguna respuesta ni llamada a herramienta tras {d} intentos", .{self.format_errors_in_turn});
                            defer self.alloc.free(notice);
                            self.turn_failed = true;
                            try self.writeNotice(notice);
                        }
                        return .done;
                    }
                    try self.messages.append(self.alloc, fe);
                    // El proveedor contestó: la racha de fallos terminó.
                    self.resetAutoRetry();
                    return .retry;
                }
            }
            // Thrifty UX (post-entrega 9): NINGÚN error del query mata la
            // TUI — se pinta notice (como el blocking status de fx) y el
            // turno cierra limpio; el prompt queda vivo para reintentar.
            if (err == error.OutOfMemory) return err;
            // Fallo transitorio (timeout, conexión, 5xx, 429 sin cuota): la
            // TUI vuelve a pedir el MISMO paso sola, con backoff, hasta agotar
            // la ventana. Antes el turno se cerraba y, con el usuario fuera
            // (sesión j58y71hh, 2026-11-08), se perdía la noche entera.
            if (try self.autoRetryAfterFailure(m, err)) return .retry;
            try self.paintFrame();
            return .done;
        };
        self.format_errors_in_turn = 0;
        self.resetAutoRetry();
        self.steps_used += 1;
        self.registerMsgCost(msg);
        return .{ .msg = msg };
    }

    fn resetAutoRetry(self: *ThriftyApp) void {
        self.auto_retry_attempt = 0;
        self.auto_retry_started_s = 0;
        self.auto_retry_until_ms = 0;
        self.auto_retry_cause_len = 0;
    }

    const AutoRetryWait = enum { elapsed, steering, cancelled };

    /// Tras un query fallido: si el fallo es transitorio y queda ventana,
    /// avisa, espera (Esc cancela; un mensaje del usuario corta la espera) y
    /// devuelve true para que el bucle del agente vuelva a pedir el paso. Si
    /// no, escribe el aviso de cierre y devuelve false.
    fn autoRetryAfterFailure(self: *ThriftyApp, m: root.Model, err: anyerror) !bool {
        const reg = root.models.model_registry;
        const provider_text = m.lastProviderErrorText();
        const ctx = m.errorContext();
        const err_name = @errorName(err);
        const window = self.opts.auto_retry_window_s;
        if (window == 0 or !reg.isTransientFailure(err_name, provider_text, ctx)) {
            try self.writeApiErrorNotice(err, provider_text, ctx);
            return false;
        }
        const now_s = fsutil.nowF64();
        if (self.auto_retry_attempt == 0) self.auto_retry_started_s = now_s;
        const elapsed_s: u64 = @intFromFloat(@max(0, now_s - self.auto_retry_started_s));
        if (elapsed_s >= window) {
            var dur_buf: [32]u8 = undefined;
            const tail = try std.fmt.allocPrint(self.alloc, "el turno se cerró tras {d} {s} en {s}; reintenta", .{
                self.auto_retry_attempt,
                if (self.auto_retry_attempt == 1) "reintento automático" else "reintentos automáticos",
                fmtShortDuration(&dur_buf, elapsed_s),
            });
            defer self.alloc.free(tail);
            self.turn_failed = true;
            try self.writeApiErrorLineWithTail(err, provider_text, ctx, tail, ui_render.red_style, "");
            self.resetAutoRetry();
            return false;
        }
        self.auto_retry_attempt += 1;
        const delay_s = autoRetryDelayS(self.opts.auto_retry_base_delay_s, self.auto_retry_attempt, window - elapsed_s);
        var clock_buf: [8]u8 = undefined;
        const clock: []const u8 = if (local_time.local(io_mod.milliTimestamp())) |t|
            std.fmt.bufPrint(&clock_buf, "{d:0>2}:{d:0>2}", .{ t.hour, t.minute }) catch ""
        else
            "";
        const tail = try std.fmt.allocPrint(self.alloc, "reintento automático {d} en {d}s{s}{s} (Esc cancela)", .{
            self.auto_retry_attempt,
            delay_s,
            if (clock.len > 0) " · " else "",
            clock,
        });
        defer self.alloc.free(tail);
        try self.writeApiErrorLineWithTail(err, provider_text, ctx, tail, ui_render.warning_style, "⚠ ");
        const cause_len = @min(err_name.len, self.auto_retry_cause_buf.len);
        @memcpy(self.auto_retry_cause_buf[0..cause_len], err_name[0..cause_len]);
        self.auto_retry_cause_len = cause_len;
        // Lo hecho hasta aquí queda en disco antes de una espera que puede
        // durar minutos.
        self.syncSession();
        switch (try self.waitAutoRetry(delay_s)) {
            .elapsed, .steering => return true,
            .cancelled => {
                try self.writeApiErrorLineWithTail(err, provider_text, ctx, "reintento automático cancelado; el turno se cerró", ui_render.red_style, "");
                self.resetAutoRetry();
                return false;
            },
        }
    }

    /// Espera del reintento automático: repinta (el label cuenta atrás),
    /// mira el Esc y el steering. Sin hilo: no hay request en vuelo.
    fn waitAutoRetry(self: *ThriftyApp, delay_s: u64) !AutoRetryWait {
        const now_ms: i64 = @intFromFloat(fsutil.nowF64() * 1000);
        self.auto_retry_until_ms = now_ms + @as(i64, @intCast(delay_s * 1000));
        defer self.auto_retry_until_ms = 0;
        try self.paintFrame();
        while (true) {
            if (self.pollCancelled()) return .cancelled;
            if (self.steerNowPending()) return .steering;
            const left = self.auto_retry_until_ms - @as(i64, @intFromFloat(fsutil.nowF64() * 1000));
            if (left <= 0) return .elapsed;
            sleepMs(@intCast(@min(left, @as(i64, @intCast(self.turnRepaintMs(query_repaint_ms))))));
            try self.paintFrame();
        }
    }

    /// Registra el costo reportado por el modelo (extra.cost) — una vez
    /// por query, como el original.
    fn registerMsgCost(self: *ThriftyApp, msg: std.json.Value) void {
        var found_cost = false;
        if (msg == .object) {
            if (msg.object.get("extra")) |extra| {
                if (extra == .object) {
                    if (extra.object.get("cost")) |cost| {
                        if (cost == .float and cost.float > 0) {
                            self.registerTurnCost(cost.float);
                            found_cost = true;
                        }
                    }
                }
            }
        }
        if (!found_cost) {
            self.usage_turns += 1;
        }
    }

    fn assistantContentOf(_: *ThriftyApp, msg: std.json.Value) []const u8 {
        if (msg != .object) return "";
        const c = msg.object.get("content") orelse return "";
        return if (c == .string) c.string else "";
    }

    fn commandOf(_: *ThriftyApp, action: std.json.Value) []const u8 {
        if (action != .object) return "";
        const c = action.object.get("command") orelse return "";
        return if (c == .string) c.string else "";
    }

    /// Etiqueta que el parser pone a las llamadas Grepy (null para bash).
    fn grepyLabelOf(_: *ThriftyApp, action: std.json.Value) ?[]const u8 {
        if (action != .object) return null;
        const v = action.object.get("grepy") orelse return null;
        return if (v == .string and v.string.len > 0) v.string else null;
    }

    /// Exit code reportado por el arnés (0 cuando no hay campo).
    fn returnCodeOf(_: *ThriftyApp, out: std.json.Value) i64 {
        if (out != .object) return 0;
        const value = out.object.get("returncode") orelse return 0;
        return if (value == .integer) value.integer else 0;
    }

    /// Salida de un comando que el usuario cortó con Esc (procrun.abortedDict).
    fn wasInterrupted(out: std.json.Value) bool {
        if (out != .object) return false;
        const extra = out.object.get("extra") orelse return false;
        if (extra != .object) return false;
        const kind = extra.object.get("exception_type") orelse return false;
        return kind == .string and std.mem.eql(u8, kind.string, "UserInterrupt");
    }

    /// Repara el mojibake del mensaje del modelo (content, argumentos de tool
    /// calls y acciones) antes de meterlo en la conversación.
    pub fn repairMessage(self: *ThriftyApp, msg: *std.json.Value) void {
        if (msg.* != .object) return;
        // Lo que queda en el historial es lo que vuelve al proveedor. El
        // mojibake se vio en z.ai; en otra ruta reescribir el texto rompería
        // el prefijo literal que DeepSeek cachea (PLAN_PARIDAD_CACHE_DSH
        // fase D). La pantalla repara aparte (renderAssistantMarkdown).
        // Sin prefijo de proveedor (default zai, contratos sin modelo) se
        // repara como siempre.
        const route = self.current_model_name;
        // Solo z.ai exhibe mojibake y carece de cache por prefijo literal:
        // modelos bare vía CLIProxy (`gemini-4-hydrogen`, `claude-opus-5-5`)
        // también deben mantener su historial intacto para preservar cache.
        const is_zai_route = if (route.len == 0)
            true
        else if (root.models.model_registry.find(route)) |entry|
            entry.route == .zai
        else
            std.mem.startsWith(u8, route, "zai/");
        if (!is_zai_route) return;
        const conv_alloc = self.conversationAlloc() catch return;
        if (msg.object.getPtr("content")) |content| {
            if (content.* == .string) {
                const fixed = repairMojibake(conv_alloc, content.string) catch return;
                if (fixed.ptr != content.string.ptr) content.* = .{ .string = fixed };
            }
        }
        if (msg.object.getPtr("tool_calls")) |calls| {
            if (calls.* != .array) return;
            for (calls.array.items) |*call| {
                if (call.* != .object) continue;
                if (call.object.getPtr("function")) |function| {
                    if (function.* != .object) continue;
                    if (function.object.getPtr("arguments")) |args| {
                        if (args.* != .string) continue;
                        const fixed = repairMojibake(conv_alloc, args.string) catch continue;
                        if (fixed.ptr != args.string.ptr) args.* = .{ .string = fixed };
                    }
                }
            }
        }
        if (msg.object.getPtr("extra")) |extra| {
            if (extra.* != .object) return;
            if (extra.object.getPtr("actions")) |actions| {
                if (actions.* != .array) return;
                for (actions.array.items) |*action| {
                    if (action.* != .object) continue;
                    if (action.object.getPtr("command")) |cmd| {
                        if (cmd.* != .string) continue;
                        const fixed = repairMojibake(conv_alloc, cmd.string) catch continue;
                        if (fixed.ptr != cmd.string.ptr) cmd.* = .{ .string = fixed };
                    }
                }
            }
        }
    }

    /// Catálogo de modelos para /model: los verificados (context_windows)
    /// más el modelo vigente si no está en la lista.
    fn buildModelCatalog(self: *ThriftyApp) !void {
        // Catálogo portado 1:1 desde Maka + el gateway local: 89 modelos con
        // contexto, salida máxima, esfuerzos y visión.
        for (root.models.model_registry.entries) |entry| try self.appendRegistryModel(entry);
        if (self.opts.model_name.len > 0) {
            var found = false;
            for (self.model_items.items) |item| {
                if (std.mem.eql(u8, item.id, self.opts.model_name)) found = true;
            }
            if (!found) {
                try self.appendModelItem(
                    self.opts.model_name,
                    root.models.context_windows.lookup(self.opts.model_name),
                );
            }
        }
        self.current_model_name = if (self.opts.model_name.len > 0)
            self.opts.model_name
        else
            self.opts.model_label;
    }

    fn appendModelItem(self: *ThriftyApp, id: []const u8, window: ?u32) !void {
        const owned = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(owned);
        const provider = if (std.mem.indexOfScalar(u8, owned, '/')) |slash| owned[0..slash] else "zai";
        try self.model_items.append(self.alloc, .{
            .id = owned,
            .provider = provider,
            .capabilities = .{
                .supports_reasoning = true,
                .supports_tool_use = true,
                .context_window = window,
                .max_output_tokens = 128_000,
            },
        });
    }

    /// Entrada del catálogo portado: el proveedor de la fila es la RUTA real
    /// (cliproxy/zai/kimi) y las capacidades salen del mismo registro que usa
    /// el envío, así que `/model` y la puerta de visión nunca discrepan.
    fn appendRegistryModel(self: *ThriftyApp, entry: root.models.model_registry.Entry) !void {
        const owned = try self.alloc.dupe(u8, entry.id);
        errdefer self.alloc.free(owned);
        try self.model_items.append(self.alloc, .{
            .id = owned,
            .provider = @tagName(entry.route),
            .capabilities = self.resolvedModelCapabilities(entry.id),
        });
    }

    /// Capacidades del catálogo portado de Maka (contexto, salida máxima,
    /// esfuerzos y visión), sobre las de la tabla genérica. `resolveForApp` usa
    /// esta función cuando existe, así que la UI y el envío comparten fuente.
    pub fn resolvedModelCapabilities(self: *const ThriftyApp, model: []const u8) model_capabilities.Capabilities {
        _ = self;
        var capabilities = model_capabilities.capabilitiesForModel(model);
        capabilities.supports_implicit_caching = root.models.model_registry.isGeminiModelName(model) or
            root.models.model_registry.isOpenAIModelName(model) or
            root.models.model_registry.isDeepSeekModelName(model);
        const entry = root.models.model_registry.find(model) orelse return capabilities;
        capabilities.context_window = entry.context_window;
        if (entry.max_output > 0) capabilities.max_output_tokens = entry.max_output;
        capabilities.supports_tool_use = true;
        capabilities.supports_vision = entry.vision;
        // Sin visión conocida se bloquea el envío de imágenes; con visión se
        // manda como nativa.
        capabilities.image_input_support = if (entry.vision) .native else .non_native;
        capabilities.supports_web_search = entry.supports_web_search and entry.route == .cliproxy and !std.mem.startsWith(u8, model, "gemini/");
        var options: model_capabilities.ReasoningEffortOptions = .{};
        for (entry.efforts) |name| {
            const effort = types.ReasoningEffort.parseDisplayLabel(name) orelse continue;
            if (options.len >= options.values.len) break;
            options.values[options.len] = effort;
            options.len += 1;
        }
        capabilities.reasoning_efforts = options;
        capabilities.supports_reasoning = options.len > 0;
        return capabilities;
    }

    fn modelMenuProjection(self: *ThriftyApp) render_input.ModelMenuProjection {
        // En la etapa de effort el picker reutiliza el mismo render: las filas
        // son los niveles del modelo elegido.
        const items: []const model_cache_runtime.ModelMenuItem = switch (self.model_picker.stage) {
            .models => self.model_items.items,
            .effort => self.model_picker.effort_items.items,
        };
        const provider_index = if (self.model_picker.stage == .models) self.model_picker.provider_index else 0;
        const query = self.modelPickerQuery();
        var index_ready = false;
        if (self.model_picker.open) {
            const h = std.hash.Wyhash.hash(0x6d6f_645f_666c_7431, query);
            if (!self.model_picker.filter_valid or
                self.model_picker.filter_hash != h or
                self.model_picker.filter_len != query.len or
                self.model_picker.filter_provider != provider_index or
                self.model_picker.filter_stage != self.model_picker.stage or
                self.model_picker.filter_items_len != items.len)
            {
                const pfilter: model_cache_runtime.ModelProviderFilter = @fromBackingInt(@intCast(@min(provider_index, model_cache_runtime.model_provider_filter_count - 1)));
                if (model_cache_runtime.collectFilteredIndices(self.alloc, &self.model_picker.filtered_indices, items, pfilter, query)) |_| {
                    self.model_picker.filter_hash = h;
                    self.model_picker.filter_len = query.len;
                    self.model_picker.filter_provider = provider_index;
                    self.model_picker.filter_stage = self.model_picker.stage;
                    self.model_picker.filter_items_len = items.len;
                    self.model_picker.filter_valid = true;
                    index_ready = true;
                } else |_| {
                    self.model_picker.filter_valid = false;
                }
            } else {
                index_ready = true;
            }
        }
        return .{
            .active = self.model_picker.open,
            .load_state = .ready,
            .items = items,
            .actual_indices = if (index_ready) self.model_picker.filtered_indices.items else &.{},
            .index_ready = index_ready,
            // Los niveles de effort no tienen proveedor: sin pestaña.
            .provider_index = provider_index,
            .selected_index = self.model_picker.index,
            .window_start = self.model_picker.window_start,
            .query = query,
        };
    }

    /// Tab en el picker de modelos: siguiente pestaña de proveedor con
    /// modelos (la misma vuelta que fx ModelMenu.moveProvider).
    fn cycleModelProvider(self: *ThriftyApp) void {
        if (self.model_picker.stage != .models) return;
        const count: usize = model_cache_runtime.model_provider_filter_count;
        var next: usize = @min(self.model_picker.provider_index, count - 1);
        for (0..count) |_| {
            next = (next + 1) % count;
            const filter: model_cache_runtime.ModelProviderFilter = @fromBackingInt(@intCast(next));
            if (!model_cache_runtime.modelProviderFilterAvailable(self.model_items.items, filter)) continue;
            self.model_picker.provider_index = next;
            self.model_picker.index = 0;
            self.model_picker.window_start = 0;
            return;
        }
    }

    /// Con el picker de modelos abierto, lo que se teclea filtra la lista
    /// (el catálogo es largo: escribir es más rápido que bajar con flechas).
    fn modelPickerQuery(self: *const ThriftyApp) []const u8 {
        if (!self.model_picker.open) return "";
        return self.composer.edit_state.input.items;
    }

    /// Lo tecleado cambió el filtro: la selección vuelve al primero.
    fn resetModelSelection(self: *ThriftyApp) void {
        if (!self.model_picker.open) return;
        self.model_picker.index = 0;
        self.model_picker.window_start = 0;
    }

    fn openModelPicker(self: *ThriftyApp) !void {
        return self.openModelPickerWithQuery("");
    }

    fn openModelPickerWithQuery(self: *ThriftyApp, query: []const u8) !void {
        if (self.model_items.items.len == 0) {
            try self.writeNotice("no hay modelos en el catálogo");
            return;
        }
        self.closeModelPicker();
        self.model_picker.open = true;
        if (query.len > 0) {
            self.composer.edit_state.setText(self.alloc, query) catch {};
            self.resetModelSelection();
        } else {
            for (self.model_items.items, 0..) |item, index| {
                if (std.mem.eql(u8, item.id, self.current_model_name)) {
                    self.model_picker.index = index;
                    break;
                }
            }
        }
        try self.paintFrame();
    }

    /// Cierra el picker de modelos y libera las filas de effort.
    fn closeModelPicker(self: *ThriftyApp) void {
        // El filtro tecleado era del picker: no se queda en el composer.
        if (self.model_picker.open) self.composer.edit_state.setText(self.alloc, "") catch {};
        for (self.model_picker.effort_items.items) |item| self.alloc.free(item.id);
        self.model_picker.effort_items.clearRetainingCapacity();
        self.model_picker.filter_valid = false;
        self.model_picker.open = false;
        self.model_picker.stage = .models;
        self.model_picker.index = 0;
        self.model_picker.window_start = 0;
        self.model_picker.provider_index = 0;
        self.text_scalar_state = .{};
    }

    /// Cuántos niveles declara el modelo vigente (0 = no expone esfuerzos).
    /// OJO: no devolver `slice()` de un temporal de `resolvedModelCapabilities`,
    /// que vive en su frame; el slice quedaría colgando.
    fn modelReasoningEffortCount(self: *const ThriftyApp) usize {
        const capabilities = self.resolvedModelCapabilities(self.current_model_name);
        return capabilities.reasoning_efforts.len;
    }

    /// Segunda etapa del menú: los niveles del modelo elegido, con `auto`
    /// delante (deja el modelo sin forzar effort).
    fn openEffortPicker(self: *ThriftyApp) !void {
        // `caps` vive todo el frame: su slice de esfuerzos es válido aquí.
        const caps = self.resolvedModelCapabilities(self.current_model_name);
        const efforts = caps.reasoning_efforts.slice();
        if (efforts.len == 0) return;
        for (self.model_picker.effort_items.items) |item| self.alloc.free(item.id);
        self.model_picker.effort_items.clearRetainingCapacity();
        try self.appendEffortItem("auto");
        for (efforts) |effort| try self.appendEffortItem(effort.displayLabel());
        self.model_picker.stage = .effort;
        self.model_picker.open = true;
        self.model_picker.window_start = 0;
        self.model_picker.index = 0;
        for (self.model_picker.effort_items.items, 0..) |item, index| {
            if (std.mem.eql(u8, item.id, self.effort.label())) {
                self.model_picker.index = index;
                break;
            }
        }
        try self.paintFrame();
    }

    fn appendEffortItem(self: *ThriftyApp, label: []const u8) !void {
        try self.model_picker.effort_items.append(self.alloc, .{
            .id = try self.alloc.dupe(u8, label),
            .provider = "effort",
            .capabilities = .{},
        });
    }

    fn moveModelSelection(self: *ThriftyApp, delta: i32) void {
        const count = self.modelMenuProjection().filteredItemCount();
        if (count == 0) return;
        const count_i: i32 = @intCast(count);
        var index: i32 = @intCast(self.model_picker.index % count);
        index += delta;
        if (index < 0) index = count_i - 1;
        if (index >= count_i) index = 0;
        self.model_picker.index = @intCast(index);
    }

    fn selectModel(self: *ThriftyApp) !void {
        const item = self.modelMenuProjection().itemAt(self.model_picker.index) orelse return;
        // Etapa de effort: aplica el nivel y cierra.
        if (self.model_picker.stage == .effort) {
            const label = try self.alloc.dupe(u8, item.id);
            defer self.alloc.free(label);
            self.closeModelPicker();
            try self.applyEffortLabel(label);
            return;
        }
        const id = try self.alloc.dupe(u8, item.id);
        defer self.alloc.free(id);
        try self.applyModel(id);
        // Encadena el effort del modelo recién elegido (fx: modelo → nivel).
        if (self.modelReasoningEffortCount() > 0) try self.openEffortPicker();
    }

    /// Cambia el modelo real de la sesión (fx /model): la fábrica del binario
    /// reconstruye el Model del arnés con el effort vigente.
    fn applyModel(self: *ThriftyApp, name: []const u8) !void {
        const caps = self.resolvedModelCapabilities(name);
        if (self.effort != .auto) {
            var supported = false;
            for (caps.reasoning_efforts.values[0..caps.reasoning_efforts.len]) |eff| {
                if (std.mem.eql(u8, eff.label(), self.effort.label())) {
                    supported = true;
                    break;
                }
            }
            if (!supported) {
                self.effort = .auto;
                const notice = try std.fmt.allocPrint(self.alloc, "el modelo {s} no soporta el effort anterior; cambiado a auto", .{name});
                defer self.alloc.free(notice);
                self.writeNotice(notice) catch {};
            }
        }
        const factory = self.opts.model_factory orelse {
            try self.writeNotice("cambio de modelo no disponible: el binario no inyectó la fábrica");
            return;
        };
        // ruteo-proveedor-y-clave (opción C): un id sin catálogo y sin prefijo
        // con ruta es un typo; antes caía al fallback OpenAI y mandaba la
        // conversación completa a OPENAI_API_BASE o a api.openai.com. Se
        // rechaza sugiriendo el id más parecido. El nombre con el que ARRANCÓ
        // la sesión se respeta (vino de la config del dueño): sólo corta un
        // nombre NUEVO tecleado en /model.
        if (!std.mem.eql(u8, name, self.current_model_name) and !root.models.provider_routes.isKnownName(name)) {
            const suggestion = root.models.provider_routes.closestCatalogId(name);
            const msg = if (suggestion) |close|
                try std.fmt.allocPrint(self.alloc, "modelo desconocido: {s} · ¿quisiste decir {s}? para un endpoint propio usa openai/{s} con OPENAI_API_BASE", .{ name, close, name })
            else
                try std.fmt.allocPrint(self.alloc, "modelo desconocido: {s} · para un endpoint propio usa openai/{s} con OPENAI_API_BASE", .{ name, name });
            defer self.alloc.free(msg);
            self.closeModelPicker();
            try self.writeNotice(msg);
            try self.paintFrame();
            return;
        }
        const model = factory.make(factory.ctx, self.alloc, name, self.effort.label()) catch |err| {
            try self.writeNotice(@errorName(err));
            return;
        };
        if (!std.mem.eql(u8, name, self.current_model_name)) {
            if (self.model) |old_m| old_m.releaseExplicitCache(self.alloc, true);
        }
        try self.applySessionCacheKey(model);
        self.drainPersistJob();
        self.model = model;
        const owned = try self.alloc.dupe(u8, name);
        if (self.model_label_owned) |old| self.alloc.free(old);
        self.model_label_owned = owned;
        self.opts.model_label = owned;
        self.current_model_name = owned;
        self.opts.model_name = owned;
        self.recalculateContextWindow(name);
        self.closeModelPicker();
        self.syncSessionForced();
        // fx NO escribe el modelo en el transcript: vive en el footer. Antes
        // esto imprimía "model · X" y, al reconstruir por /effort, salía dos
        // veces seguidas.
        // Tampoco se avisa por adelantado: la salud congelada del catálogo
        // daba avisos falsos. Si el modelo falla, writeApiErrorNotice explica
        // el motivo con la respuesta real del gateway.
        try self.paintFrame();
    }

    /// Reconstruye el modelo tras restaurar un esfuerzo/modelo. Si la fábrica
    /// falla, el footer vuelve al effort del modelo vivo: nunca promete una
    /// configuración que no se construyó.
    fn rebuildModelForEffort(self: *ThriftyApp, previous: types.ReasoningEffort) !void {
        const factory = self.opts.model_factory orelse return;
        if (self.current_model_name.len == 0) return;
        const next = self.effort;
        if (factory.make(factory.ctx, self.alloc, self.current_model_name, next.label())) |model| {
            self.model = model;
            try self.applySessionCacheKey(model);
        } else |err| {
            self.effort = previous;
            const msg = try std.fmt.allocPrint(
                self.alloc,
                "no se pudo aplicar el effort {s} de la sesión ({s})",
                .{ next.label(), @errorName(err) },
            );
            defer self.alloc.free(msg);
            try self.writeNotice(msg);
        }
    }

    fn effortFromLabel(label: []const u8) ?types.ReasoningEffort {
        if (std.mem.eql(u8, label, "auto")) return .auto;
        // Cualquier nivel del catálogo (minimal/none/low/…/xhigh/max).
        return types.ReasoningEffort.parseDisplayLabel(label);
    }

    fn applyEffortLabel(self: *ThriftyApp, label: []const u8) !void {
        const effort = effortFromLabel(label) orelse {
            const msg = try std.fmt.allocPrint(self.alloc, "{s}effort desconocido: {s} (auto|low|medium|high){s}\n", .{
                ui_render.warning_style,
                label,
                ui_render.reset_style,
            });
            defer self.alloc.free(msg);
            try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, msg, true, .welcome);
            try self.paintFrame();
            return;
        };
        const caps = self.resolvedModelCapabilities(self.current_model_name);
        if (effort != .auto and caps.supports_reasoning) {
            var supported = false;
            for (caps.reasoning_efforts.values[0..caps.reasoning_efforts.len]) |eff| {
                if (std.mem.eql(u8, eff.label(), effort.label())) {
                    supported = true;
                    break;
                }
            }
            if (!supported) {
                const msg = try std.fmt.allocPrint(self.alloc, "el modelo actual no soporta effort '{s}' · /effort para ver disponibles", .{label});
                defer self.alloc.free(msg);
                try self.writeNotice(msg);
                try self.paintFrame();
                return;
            }
        }
        const changed = !std.mem.eql(u8, self.effort.label(), effort.label());
        const previous_effort = self.effort;
        self.effort = effort;
        // Reconstruye el modelo para que la próxima petición lleve el effort.
        const name = try self.alloc.dupe(u8, self.current_model_name);
        defer self.alloc.free(name);
        if (name.len > 0 and self.opts.model_factory != null) try self.applyModel(name);
        // El effort vive en el footer (fx). Sólo a media conversación se
        // avisa lo que cuesta: cambiar la config de la llamada tira el cache
        // del proveedor (medido en GLM: 0 tokens cacheados en el request
        // siguiente). DSH registra el cambio en vez de dejarlo pasar callado.
        // En z.ai las particiones están medidas: auto/high/max comparten
        // cache y solo low/medium/off lo pierden (PLAN_PARIDAD_CACHE_DSH
        // T15). Sin medición del proveedor se avisa como siempre.
        const breaks = cache_meter.effortChangeBreaksCache(self.current_model_name, previous_effort.label(), effort.label()) orelse true;
        if (changed and self.countUserTurns() > 0 and breaks) {
            // El aviso llega antes de que se envíe nada: dice cuánto se va a
            // reescribir y que volver al nivel anterior no cuesta (la config
            // de la llamada vuelve a ser la que el proveedor tiene en cache).
            // Cinco cambios a media sesión costaron 1.59M tokens, 596K en una
            // sola llamada (auditoría 2026-11-12).
            var amount_buf: [16]u8 = undefined;
            var amount_text_buf: [48]u8 = undefined;
            const context = self.estimatedContextTokens();
            const amount: []const u8 = if (context >= 1_000)
                std.fmt.bufPrint(&amount_text_buf, " · se reescriben ~{s}", .{activity_status.formatTokenCountCompact(&amount_buf, context)}) catch ""
            else
                "";
            const msg = try std.fmt.allocPrint(
                self.alloc,
                "effort {s} · el próximo request se cobra sin cache (cambió la config de la llamada){s} · vuelve a {s} antes de enviar para conservarlo",
                .{ effort.label(), amount, previous_effort.label() },
            );
            defer self.alloc.free(msg);
            try self.writeInfo(msg);
        } else if (changed and self.countUserTurns() > 0) {
            const msg = try std.fmt.allocPrint(self.alloc, "effort {s} · mismo cache que el anterior", .{effort.label()});
            defer self.alloc.free(msg);
            try self.writeInfo(msg);
        }
        self.syncSessionForced();
        try self.paintFrame();
    }

    fn writeEffortNotice(self: *ThriftyApp) !void {
        // `/effort` sin argumento abre el menú de niveles del modelo vigente.
        if (self.modelReasoningEffortCount() > 0) {
            try self.openEffortPicker();
            return;
        }
        const msg = try std.fmt.allocPrint(
            self.alloc,
            "{s}effort · {s} (este modelo no expone niveles configurables){s}\n",
            .{ ui_render.dim_style, self.effort.label(), ui_render.reset_style },
        );
        defer self.alloc.free(msg);
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, msg, true, .welcome);
        try self.paintFrame();
    }

    /// Razonamiento intermedio del assistant en dim (solo con /verbose).
    fn renderPreambleDim(self: *ThriftyApp, content: []const u8) !void {
        const trimmed = std.mem.trim(u8, content, "\n\r\t ");
        if (trimmed.len == 0) return;
        const line = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}\n", .{
            ui_render.dim_style,
            trimmed,
            ui_render.reset_style,
        });
        defer self.alloc.free(line);
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, line, true, .unknown_raw);
    }

    fn sessionMenuProjection(self: *ThriftyApp) render_input.SessionMenuProjection {
        const query = self.sessionPickerQuery();
        var index_ready = false;
        if (self.session_picker.open) {
            const h = std.hash.Wyhash.hash(0x7365_735f_666c_7431, query);
            if (!self.session_picker.filter_valid or
                self.session_picker.filter_hash != h or
                self.session_picker.filter_len != query.len or
                self.session_picker.filter_scope != self.session_picker.scope or
                self.session_picker.filter_summaries_len != self.session_summaries.items.len)
            {
                if (session_catalog.collectFilteredIndices(self.alloc, &self.session_picker.filtered_indices, self.session_summaries.items, query)) |_| {
                    self.session_picker.filter_hash = h;
                    self.session_picker.filter_len = query.len;
                    self.session_picker.filter_scope = self.session_picker.scope;
                    self.session_picker.filter_summaries_len = self.session_summaries.items.len;
                    self.session_picker.filter_valid = true;
                    index_ready = true;
                } else |_| {
                    self.session_picker.filter_valid = false;
                }
            } else {
                index_ready = true;
            }
        }
        return .{
            .active = self.session_picker.open,
            .load_state = .ready,
            .summaries = self.session_summaries.items,
            .actual_indices = if (index_ready) self.session_picker.filtered_indices.items else &.{},
            .index_ready = index_ready,
            .scope = self.session_picker.scope,
            .selected_index = self.session_picker.index,
            .window_start = self.session_picker.window_start,
            .query = query,
            .now_ms = io_mod.milliTimestamp(),
        };
    }

    /// Con el picker abierto, lo que se teclea filtra la lista (título con
    /// id, directorio).
    fn sessionPickerQuery(self: *const ThriftyApp) []const u8 {
        if (!self.session_picker.open) return "";
        return self.composer.edit_state.input.items;
    }

    fn clearSessionSummaries(self: *ThriftyApp) void {
        for (self.session_summaries.items) |summary| {
            self.alloc.free(summary.id);
            if (summary.title) |t| self.alloc.free(t);
            if (summary.workspace_root) |w| self.alloc.free(w);
        }
        self.session_summaries.clearRetainingCapacity();
        self.session_picker.filter_valid = false;
    }

    /// Directorio con el que se guardan y filtran las sesiones.
    fn sessionCwd(self: *const ThriftyApp) []const u8 {
        return self.opts.cwd;
    }

    /// Carga el catálogo del historial (más recientes primero) en el alcance
    /// del picker. La sesión viva no se ofrece a sí misma.
    fn loadSessionSummaries(self: *ThriftyApp) !void {
        // Lista lo que ya está en disco, no lo que está en vuelo.
        self.drainPersistJob();
        self.clearSessionSummaries();
        const store = if (self.history) |*s| s else return;
        const metas = try store.listRecent(self.alloc, .{
            .cwd = if (self.session_picker.scope == .current_workspace) self.sessionCwd() else null,
            .exclude_id = self.session_id,
            .limit = 200,
        });
        defer session_history.freeMetas(self.alloc, metas);
        for (metas, 1..) |meta, num| {
            // El número y el id van delante del título: se ve en la lista (para `thrifty
            // -r <id>` o `/resume <n>`) y el filtro del picker lo encuentra.
            const title = try std.fmt.allocPrint(self.alloc, "{d}. {s}  {s}", .{ num, meta.id, meta.title orelse session_display_metadata.fallback_title });
            errdefer self.alloc.free(title);
            const id = try self.alloc.dupe(u8, meta.id);
            errdefer self.alloc.free(id);
            const workspace: ?[]u8 = if (meta.cwd.len > 0) try self.alloc.dupe(u8, meta.cwd) else null;
            try self.session_summaries.append(self.alloc, .{
                .id = id,
                .title = title,
                .workspace_root = workspace,
                .created_at_ms = meta.created_at_ms,
                .updated_at_ms = meta.updated_at_ms,
                .history_len = meta.user_turns,
            });
        }
        if (self.session_picker.index >= self.session_summaries.items.len) self.session_picker.index = 0;
    }

    fn openSessionPicker(self: *ThriftyApp) !void {
        if (self.history == null) {
            try self.writeNotice("el historial de sesiones está apagado");
            return;
        }
        self.session_picker = .{ .scope = .current_workspace };
        try self.loadSessionSummaries();
        // Nada en este directorio pero sí en otros: se abre en "todos".
        if (self.session_summaries.items.len == 0) {
            self.session_picker.scope = .all_workspaces;
            try self.loadSessionSummaries();
        }
        if (self.session_summaries.items.len == 0) {
            self.session_picker = .{};
            try self.writeNotice("no hay sesiones guardadas");
            return;
        }
        self.session_picker.open = true;
        try self.paintFrame();
    }

    fn closeSessionPicker(self: *ThriftyApp) !void {
        self.session_picker = .{};
        self.text_scalar_state = .{};
        try self.composer.edit_state.setText(self.alloc, "");
    }

    /// Tab en el picker: este directorio ↔ todos.
    fn toggleSessionScope(self: *ThriftyApp) !void {
        self.session_picker.scope = switch (self.session_picker.scope) {
            .current_workspace => .all_workspaces,
            .all_workspaces => .current_workspace,
        };
        self.session_picker.index = 0;
        self.session_picker.window_start = 0;
        try self.loadSessionSummaries();
    }

    /// Lo tecleado cambió el filtro: la selección vuelve al primero.
    fn resetSessionSelection(self: *ThriftyApp) void {
        if (!self.session_picker.open) return;
        self.session_picker.index = 0;
        self.session_picker.window_start = 0;
    }

    fn moveSessionSelection(self: *ThriftyApp, delta: i32) void {
        const count = self.sessionMenuProjection().filteredItemCount();
        list_window.advanceSelectionWithin(
            &self.session_picker.index,
            &self.session_picker.window_start,
            count,
            delta,
            resume_menu_presentation.max_visible_items,
        );
    }

    /// Los mensajes del usuario que son peticiones de verdad (ni salidas de
    /// comandos ni realimentación de formato).
    fn countUserTurns(self: *const ThriftyApp) usize {
        var turns: usize = 0;
        for (self.messages.items) |msg| {
            if (session_history.isUserTurn(msg)) turns += 1;
        }
        return turns;
    }

    /// Guarda lo nuevo de la sesión. Nunca tumba el turno: un fallo del
    /// disco se avisa una vez y la conversación sigue.
    fn syncSession(self: *ThriftyApp) void {
        self.persistSession(false) catch |err| self.noteHistoryFailure(err);
    }

    /// Como syncSession, pero reescribe los metadatos aunque no haya
    /// mensajes nuevos (título, modelo, effort, compactación).
    fn syncSessionForced(self: *ThriftyApp) void {
        self.persistSession(true) catch |err| self.noteHistoryFailure(err);
    }

    fn noteHistoryFailure(self: *ThriftyApp, err: anyerror) void {
        self.history_error = err;
        if (self.history_error_notified) return;
        self.history_error_notified = true;
        if (err == error.SqliteFull) {
            self.writeNotice("no se pudo guardar la sesión: disco lleno (se guardará al liberar espacio)") catch {};
            return;
        }
        const notice = std.fmt.allocPrint(self.alloc, "no se pudo guardar la sesión ({s})", .{@errorName(err)}) catch return;
        defer self.alloc.free(notice);
        self.writeNotice(notice) catch {};
    }

    /// Historial de prompts junto a la sesión (meta de SQLite): `/resume`
    /// siembra ↑/↓ con lo que esa conversación ya usó.
    fn syncComposerHistory(self: *ThriftyApp) void {
        const store = if (self.history) |*s| s else return;
        if (self.persist_job != null) {
            self.prompt_history_dirty = true;
            return;
        }
        if (!self.session_created) {
            self.prompt_history_dirty = true;
            return;
        }
        self.prompt_history_dirty = false;
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const entries = self.composer.composer_history.entries.items;
        const texts = arena.alloc([]const u8, entries.len) catch return;
        for (entries, texts) |*entry, *text| text.* = entry.view().text;
        store.setPromptHistory(arena, self.session_id, texts) catch {};
    }

    fn restoreComposerHistory(self: *ThriftyApp, id: []const u8) void {
        const store = if (self.history) |*s| s else return;
        const entries = store.promptHistory(self.alloc, id) catch return;
        self.composer.composer_history.installTextEntries(self.alloc, entries) catch {
            for (entries) |entry| self.alloc.free(entry);
            self.alloc.free(entries);
            return;
        };
        for (entries) |entry| self.alloc.free(entry);
        self.alloc.free(entries);
    }

    fn loadInterfacePreferences(self: *ThriftyApp) void {
        const store = if (self.history) |*s| s else return;
        if (store.getSetting(self.alloc, "theme")) |maybe| {
            if (maybe) |value| {
                defer self.alloc.free(value);
                if (std.ascii.eqlIgnoreCase(value, "light")) {
                    applyThriftyTheme(true);
                } else if (std.ascii.eqlIgnoreCase(value, "dark")) {
                    applyThriftyTheme(false);
                }
            }
        } else |_| {}
        if (store.getSetting(self.alloc, "verbose")) |maybe| {
            if (maybe) |value| {
                defer self.alloc.free(value);
                self.verbose = std.mem.eql(u8, value, "on");
            }
        } else |_| {}
        if (store.getSetting(self.alloc, "tools")) |maybe| {
            if (maybe) |value| {
                defer self.alloc.free(value);
                self.show_tools = std.mem.eql(u8, value, "on");
            }
        } else |_| {}
        if (store.getSetting(self.alloc, "thinking")) |maybe| {
            if (maybe) |value| {
                defer self.alloc.free(value);
                self.show_thinking = std.mem.eql(u8, value, "on");
            }
        } else |_| {}
    }

    fn persistInterfaceSetting(self: *ThriftyApp, key: []const u8, value: []const u8) void {
        self.drainPersistJob();
        const store = if (self.history) |*s| s else return;
        store.setSetting(key, value) catch {};
    }

    fn persistSession(self: *ThriftyApp, force: bool) !void {
        const store = if (self.history) |*s| s else return;
        // Un guardado en vuelo: se espera (serializa el store y hace suyos
        // session_created/session_persisted) antes de armar el siguiente
        // snapshot. Es la única espera del hilo UI, y solo si hay uno vivo.
        self.drainPersistJob();
        const items = self.messages.items;
        // Sin una sola petición del usuario no hay sesión que guardar.
        const turns = self.countUserTurns();
        if (turns == 0) return;
        if (!force and !self.aux_dirty and !self.session_head_dirty and !self.prompt_history_dirty and self.session_created and items.len == self.session_persisted) return;

        // El snapshot vive en el arena del job: el worker lo necesita MIENTRAS
        // el hilo UI sigue con su vida. Se libera en el drain.
        const job = try self.alloc.create(PersistJob);
        errdefer self.alloc.destroy(job);
        errdefer job.arena_state.deinit();
        job.* = .{
            .arena_state = std.heap.ArenaAllocator.init(self.alloc),
            .store = store,
            .write = undefined,
            .items_len = items.len,
        };
        const arena = job.arena_state.allocator();
        const from = @min(self.session_persisted, items.len);
        const raw_messages = try arena.alloc(std.json.Value, items.len - from);
        const roles = try arena.alloc([]const u8, items.len - from);
        for (items[from..], raw_messages, roles) |msg, *raw_slot, *role| {
            raw_slot.* = try serialize_mod.deepCopy(arena, msg);
            role.* = try arena.dupe(u8, messageRole(msg));
        }
        var raw_head: ?std.json.Value = null;
        var head_role: ?[]const u8 = null;
        if (self.session_head_dirty and from > 0 and items.len > 0) {
            raw_head = try serialize_mod.deepCopy(arena, items[0]);
            head_role = try arena.dupe(u8, messageRole(items[0]));
        }
        self.session_head_dirty = false;
        const prompt_history_copy: ?[]const []const u8 = if (self.prompt_history_dirty or !self.session_created) blk: {
            const entries = self.composer.composer_history.entries.items;
            if (entries.len == 0) break :blk null;
            const texts = try arena.alloc([]const u8, entries.len);
            for (entries, texts) |*entry, *text| text.* = try arena.dupe(u8, entry.view().text);
            break :blk texts;
        } else null;
        self.prompt_history_dirty = false;
        const compaction_json: ?[]const u8 = if (self.compaction_state.active())
            try std.json.Stringify.valueAlloc(arena, .{
                .summary = self.compaction_state.summary,
                .first_kept = self.compaction_state.first_kept,
                .messages_at_compaction = self.compaction_state.messages_at_compaction,
                .generations = self.compaction_state.generations,
                .tokens_before = self.compaction_state.tokens_before,
                .tokens_after = self.compaction_state.tokens_after,
                .records = self.compaction_state.records,
                .scale_estimated = self.compaction_state.scale.estimated,
                .scale_measured = self.compaction_state.scale.measured,
            }, .{})
        else
            null;
        const aux_json: ?[]const u8 = if (self.aux_calls.items.len > 0 or self.aux_dirty) blk: {
            var records = std.json.Array.init(arena);
            try records.appendSlice(self.aux_calls.items);
            break :blk try std.json.Stringify.valueAlloc(arena, std.json.Value{ .array = records }, .{});
        } else null;
        self.aux_dirty = false;
        const write: session_history.Write = .{
            .meta = .{
                .id = try arena.dupe(u8, self.session_id),
                .cwd = try arena.dupe(u8, self.sessionCwd()),
                .title = if (self.session_title) |t| try arena.dupe(u8, t) else null,
                .model = try arena.dupe(u8, self.opts.model_label),
                .effort = try arena.dupe(u8, self.effort.label()),
                .created_at_ms = self.session_created_at_ms,
                .updated_at_ms = io_mod.milliTimestamp(),
                .message_count = items.len,
                .user_turns = turns,
            },
            .create = !self.session_created,
            .from = from,
            .roles = roles,
            .bodies = &.{},
            .head_role = head_role,
            .head_body = null,
            .compaction = compaction_json,
            .aux_usage = aux_json,
            .prompt_history = prompt_history_copy,
        };
        job.raw_messages = raw_messages;
        job.raw_head = raw_head;
        job.write = write;
        // Sin hilos disponibles (host raro): síncrono, igual que antes.
        if (std.Thread.spawn(.{}, PersistJob.run, .{job})) |thread| {
            job.thread = thread;
            self.persist_job = job;
        } else |_| {
            PersistJob.run(job);
            self.finishPersistJob(job);
            job.arena_state.deinit();
            self.alloc.destroy(job);
        }
    }

    /// Espera al guardado en vuelo (si hay) y hace suyos los resultados:
    /// sesión creada, candado, mensajes persistidos o error reportado.
    /// Todo acceso al store desde el hilo UI pasa por aquí primero: los
    /// errores del worker salen por la misma vía que los síncronos.
    fn drainPersistJob(self: *ThriftyApp) void {
        const job = self.persist_job orelse return;
        self.persist_job = null;
        if (job.thread) |thread| thread.join();
        self.finishPersistJob(job);
        job.arena_state.deinit();
        self.alloc.destroy(job);
    }

    fn finishPersistJob(self: *ThriftyApp, job: *PersistJob) void {
        const err = job.err orelse {
            self.commitPersistedState(job.write.create, job.items_len);
            return;
        };
        if (err == error.SessionIdTaken) {
            // Choque de id (1 en ~10^12): otro id y otra vez, síncrono.
            self.retryPersistWithFreshId(job) catch |e| self.noteHistoryFailure(e);
            return;
        }
        self.noteHistoryFailure(err);
    }

    fn commitPersistedState(self: *ThriftyApp, was_create: bool, items_len: usize) void {
        if (was_create and !self.session_created) {
            self.session_created = true;
            if (self.opts.lock_sessions and self.session_lock == null) {
                self.session_lock = session_history.tryLock(self.alloc, self.sessions_dir, self.session_id) catch null;
            }
        }
        self.session_persisted = items_len;
        if (self.history != null) self.history_error = null;
    }

    fn retryPersistWithFreshId(self: *ThriftyApp, job: *PersistJob) !void {
        const fresh = try job.store.freshId(self.alloc);
        self.alloc.free(self.session_id);
        self.session_id = fresh;
        var write = job.write;
        write.meta.id = self.session_id;
        try job.store.write(write);
        self.commitPersistedState(write.create, job.items_len);
    }

    fn messageRole(msg: std.json.Value) []const u8 {
        if (msg != .object) return "";
        const role = msg.object.get("role") orelse return "";
        return if (role == .string) role.string else "";
    }

    fn revertLastTurn(self: *ThriftyApp) !void {
        var result = (try self.undo.revert(self.alloc, self.opts.cwd)) orelse {
            try self.writeNotice("no hay edits que revertir");
            return;
        };
        defer undo_journal.freeRevertResult(self.alloc, &result);

        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.alloc);
        var reverted: std.ArrayList(u8) = .empty;
        defer reverted.deinit(self.alloc);
        var skipped: std.ArrayList(u8) = .empty;
        defer skipped.deinit(self.alloc);
        for (result.reports) |report| {
            const line = switch (report.action) {
                .restored => "restaurado",
                .deleted => "borrado",
                .recreated => "recreado",
                .skipped => "sin tocar: cambió después del turno",
            };
            try text.print(self.alloc, "  {s} {s}\n", .{ report.path, line });
            if (report.action == .skipped) {
                if (skipped.items.len > 0) try skipped.appendSlice(self.alloc, ", ");
                try skipped.appendSlice(self.alloc, report.path);
            } else {
                if (reverted.items.len > 0) try reverted.appendSlice(self.alloc, ", ");
                try reverted.appendSlice(self.alloc, report.path);
            }
        }
        if (text.items.len > 0) {
            const card = try std.fmt.allocPrint(self.alloc, "{s}revert{s}\n{s}", .{
                ui_render.subtitle_style,
                ui_render.reset_style,
                text.items,
            });
            defer self.alloc.free(card);
            try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, card, true, .welcome);
        }

        if (reverted.items.len > 0) {
            if (self.pending_harness_note) |old| self.alloc.free(old);
            self.pending_harness_note = if (skipped.items.len > 0)
                try std.fmt.allocPrint(
                    self.alloc,
                    "The user ran /revert and restored these files to their state before your previous turn: {s}; not reverted (changed afterwards): {s}. Re-read them before relying on their content.",
                    .{ reverted.items, skipped.items },
                )
            else
                try std.fmt.allocPrint(
                    self.alloc,
                    "The user ran /revert and restored these files to their state before your previous turn: {s}. Re-read them before relying on their content.",
                    .{reverted.items},
                );
        }
    }

    /// Conversación nueva (/clear, /new): id nuevo y la anterior queda en el
    /// historial tal como estaba.
    fn startNewSession(self: *ThriftyApp) void {
        // El job en vuelo referencia el id/título que se van a liberar.
        self.drainPersistJob();
        if (self.pending_harness_note) |note| self.alloc.free(note);
        self.pending_harness_note = null;
        // La conversación nueva vuelve a empezar sin contexto: la nota de
        // entorno del primer turno es lo que le dice al modelo dónde está.
        self.reseedEnvironmentNote();
        // AIDER: tope, avisos y modo de solo análisis son de la anterior.
        self.aiderResetConversation();
        self.undo.clear(self.alloc);
        if (self.model) |m| m.releaseExplicitCache(self.alloc, true);
        if (self.session_lock) |*lock| lock.release();
        self.session_lock = null;
        var id_buf: [session_history.id_len]u8 = undefined;
        session_history.newId(&id_buf);
        if (self.alloc.dupe(u8, &id_buf)) |fresh| {
            self.alloc.free(self.session_id);
            self.session_id = fresh;
        } else |_| {}
        self.session_created = false;
        self.session_persisted = 0;
        self.session_head_dirty = false;
        self.prompt_history_dirty = false;
        if (self.history != null) {
            self.history_error = null;
            self.history_error_notified = false;
        }
        self.session_created_at_ms = io_mod.milliTimestamp();
        self.usage_turns = 0;
        self.total_cost = 0;
        self.steps_used = 0;
        self.aux_calls.clearRetainingCapacity();
        self.aux_dirty = false;
        if (self.session_title) |title| self.alloc.free(title);
        self.session_title = null;
        self.applySessionCacheKey(self.model) catch {};
    }

    /// Vuelve a sembrar la nota de entorno del primer turno si el arnés la
    /// trae (`initial_harness_note`). Idempotente: pending queda exactamente
    /// con la nota del proceso vigente.
    fn reseedEnvironmentNote(self: *ThriftyApp) void {
        if (self.opts.initial_harness_note.len == 0) return;
        if (self.pending_harness_note) |note| self.alloc.free(note);
        self.pending_harness_note = self.alloc.dupe(u8, self.opts.initial_harness_note) catch null;
    }

    /// `thrifty-<id de sesión>` como clave de prompt cache del modelo.
    fn applySessionCacheKey(self: *ThriftyApp, model: ?root.Model) !void {
        if (!self.opts.session_cache_key) return;
        const m = model orelse return;
        var buf: [64]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "thrifty-{s}", .{self.session_id}) catch return;
        try m.setPromptCacheKey(self.alloc, key);
    }

    /// Id de la sesión si quedó guardada (para el aviso de salida del binario).
    pub fn savedSessionId(self: *const ThriftyApp) ?[]const u8 {
        if (self.session_created) return self.session_id;
        // Creación en vuelo: el id va a existir en cuanto el worker haga
        // commit; `persistOnExit` drena antes del aviso definitivo.
        if (self.persist_job) |job| {
            if (job.write.create) return self.session_id;
        }
        return null;
    }

    pub const ExitPersistResult = struct {
        id: ?[]const u8 = null,
        incomplete: bool = false,
        err_msg: ?[]const u8 = null,
    };

    pub fn persistOnExit(self: *ThriftyApp) ExitPersistResult {
        // El aviso «sesión guardada» solo es verdad si lo que está en vuelo
        // ya aterrizó: se drena y de ahí en adelante el guardado final es
        // síncrono (aquí no importa bloquear, es la salida).
        self.drainPersistJob();
        if (!self.session_created and self.countUserTurns() == 0) {
            return .{ .id = null, .incomplete = false, .err_msg = null };
        }
        self.persistSession(false) catch |err| {
            var db_err: ?[]const u8 = null;
            if (self.history) |*h| {
                const msg = h.lastErrorMessage();
                if (msg.len > 0 and !std.mem.eql(u8, msg, "not an error")) {
                    db_err = msg;
                }
            }
            return .{
                .id = self.session_id,
                .incomplete = true,
                .err_msg = db_err orelse @errorName(err),
            };
        };
        self.drainPersistJob();
        if (self.session_persisted < self.messages.items.len) {
            return .{
                .id = self.session_id,
                .incomplete = true,
                .err_msg = if (self.history_error) |e| @errorName(e) else "mensajes pendientes",
            };
        }
        return .{
            .id = if (self.session_created) self.session_id else null,
            .incomplete = false,
            .err_msg = null,
        };
    }

    pub fn sessionIdForTesting(self: *const ThriftyApp) []const u8 {
        return self.session_id;
    }

    /// Restauración pedida al arrancar (`thrifty -c`, `-r`, `-r <id>`).
    /// `restore_model` = false cuando el usuario fijó el modelo con -m.
    pub fn resumeAtStartup(self: *ThriftyApp, request: ResumeRequest, restore_model: bool) !void {
        switch (request) {
            .picker => try self.openSessionPicker(),
            .latest => {
                const store = if (self.history) |*s| s else {
                    try self.writeNotice("el historial de sesiones está apagado");
                    return;
                };
                const id = (try store.latest(self.alloc, self.sessionCwd(), self.session_id)) orelse {
                    try self.writeInfo("no hay sesiones anteriores en este directorio: empieza una nueva");
                    try self.paintFrame();
                    return;
                };
                defer self.alloc.free(id);
                _ = try self.resumeSession(id, restore_model);
            },
            .id => |query| _ = try self.resumeSession(query, restore_model),
        }
        try self.paintFrame();
    }

    /// Carga la sesión `index` del catálogo (filtrado por lo tecleado).
    fn loadSessionAt(self: *ThriftyApp, requested: usize) !void {
        const query = self.sessionPickerQuery();
        const count = session_catalog.filteredCount(self.session_summaries.items, query);
        // En el picker la selección navega en círculo; con /resume <n> el
        // número tiene que existir.
        const index = if (self.session_picker.open and count > 0) requested % count else requested;
        const summary = session_catalog.summaryAt(self.session_summaries.items, query, index) orelse {
            if (!self.session_picker.open) try self.writeNotice("no hay una sesión con ese número en /resume");
            return;
        };
        const id = try self.alloc.dupe(u8, summary.id);
        defer self.alloc.free(id);
        try self.closeSessionPicker();
        _ = try self.resumeSession(id, true);
        try self.paintFrame();
    }

    /// Restaura una sesión por id o prefijo único: conversación, compactación,
    /// modelo y effort; la transcripción se repinta desde los mensajes y los
    /// pasos siguientes se guardan en la MISMA sesión. Si otra terminal la
    /// tiene abierta, se continúa en una copia con id nuevo.
    pub fn resumeSession(self: *ThriftyApp, query: []const u8, restore_model: bool) !bool {
        // El job en vuelo pertenece a la sesión actual: aterriza antes de
        // tocar el store y de liberar el id/título que va a reemplazar.
        self.drainPersistJob();
        const store = if (self.history) |*s| s else {
            try self.writeNotice("el historial de sesiones está apagado");
            return false;
        };
        const id = switch (try store.resolve(self.alloc, query)) {
            .found => |found| found,
            .none => {
                const msg = try std.fmt.allocPrint(self.alloc, "no hay ninguna sesión «{s}» (/resume lista las guardadas)", .{query});
                defer self.alloc.free(msg);
                try self.writeNotice(msg);
                return false;
            },
            .ambiguous => |n| {
                const msg = try std.fmt.allocPrint(self.alloc, "«{s}» coincide con {d} sesiones: escribe más caracteres del id", .{ query, n });
                defer self.alloc.free(msg);
                try self.writeNotice(msg);
                return false;
            },
        };
        defer self.alloc.free(id);
        if (self.session_created and std.mem.eql(u8, id, self.session_id)) {
            try self.writeInfo("ya estás en esa sesión");
            return false;
        }

        // Candado: si la tiene otra terminal, se sigue en una copia.
        // Tomamos el candado antes de store.load para evitar carreras con otra terminal.
        var lock: ?session_history.Lock = null;
        var forked = false;
        if (self.opts.lock_sessions) {
            lock = session_history.tryLock(self.alloc, self.sessions_dir, id) catch null;
            forked = lock == null;
        }

        var loaded = (try store.load(self.alloc, id)) orelse {
            if (lock) |*l| l.release();
            try self.writeNotice("la sesión desapareció del historial");
            return false;
        };
        defer loaded.deinit(self.alloc);
        self.releaseQueryArenas();
        if (self.pending_harness_note) |note| self.alloc.free(note);
        self.pending_harness_note = null;
        // El entorno del proceso vigente viaja en el próximo turno: la sesión
        // restaurada puede venir de otro directorio y su nota dice el cwd de
        // entonces (correcto para esos turnos; el nuevo turno actualiza).
        self.reseedEnvironmentNote();
        // AIDER: la sesión restaurada empieza sin tope ni modo de análisis.
        self.aiderResetConversation();
        self.undo.clear(self.alloc);

        // Mensajes: el system prompt es el de ESTE proceso (directorio,
        // entorno y reglas vigentes); el resto, tal cual se guardó.
        var new_conv = try self.alloc.create(std.heap.ArenaAllocator);
        new_conv.* = std.heap.ArenaAllocator.init(self.alloc);
        var new_conv_transferred = false;
        errdefer if (!new_conv_transferred) {
            new_conv.deinit();
            self.alloc.destroy(new_conv);
        };
        const conv_alloc = new_conv.allocator();

        var restored: std.ArrayList(std.json.Value) = .empty;
        defer restored.deinit(self.alloc);
        const own_system: ?std.json.Value = if (self.messages.items.len > 0 and
            std.mem.eql(u8, messageRole(self.messages.items[0]), "system")) self.messages.items[0] else null;
        if (own_system) |sys| try restored.append(self.alloc, sys);
        var stored_system: usize = 0;
        for (loaded.bodies) |body| {
            // alloc_always: los strings del mensaje no pueden apuntar a
            // `body`, que se libera al salir de aquí.
            var value = std.json.parseFromSliceLeaky(std.json.Value, conv_alloc, body, .{ .allocate = .alloc_always }) catch continue;
            utf8safe.reviveByteArrays(conv_alloc, &value);
            if (std.mem.eql(u8, messageRole(value), "system")) {
                stored_system += 1;
                continue;
            }
            try restored.append(self.alloc, value);
        }
        try self.messages.ensureTotalCapacity(self.alloc, restored.items.len);

        if (self.session_lock) |*old| old.release();
        self.session_lock = lock;
        self.messages.clearRetainingCapacity();
        self.resetStepArena();
        self.resetConversationArena();
        self.conv_arena = new_conv;
        new_conv_transferred = true;
        self.read_ledger.clear(self.alloc);
        self.clearStepCalls();
        for (self.attached_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.attached_images.clearRetainingCapacity();
        for (self.command_blocks.items) |*block| {
            self.alloc.free(block.cmd);
            self.alloc.free(block.output);
        }
        self.command_blocks.clearRetainingCapacity();
        self.command_blocks_bytes = 0;
        self.detail.deinit(self.alloc);
        self.detail = .{};
        self.text_scalar_state = .{};
        self.steps_used = 0;
        self.total_cost = 0;
        self.usage_turns = 0;
        // «N calls» cuenta llamadas facturadas, no mensajes assistant: los
        // FormatError (rol user) también se cobraron, y la entrega y el
        // cancelado no son llamadas (PLAN_PARIDAD_CACHE_DSH T6).
        for (restored.items) |msg| {
            if (msg == .object) {
                if (msg.object.get("extra")) |extra| {
                    if (extra == .object) {
                        if (extra.object.get("cost")) |cost| {
                            if (cost == .float and cost.float > 0) {
                                self.total_cost += cost.float;
                            }
                        }
                    }
                }
                if (isBilledCall(msg)) self.usage_turns += 1;
            }
        }
        self.aux_calls.clearRetainingCapacity();
        self.aux_dirty = false;
        if (loaded.aux_usage) |aux_json| self.restoreAuxCalls(aux_json) catch {};
        for (self.aux_calls.items) |record| {
            if (!std.mem.eql(u8, auxKind(record), "summary")) continue;
            self.usage_turns += 1;
            if (extraFloat(record, "cost")) |cost| {
                if (cost > 0) self.total_cost += cost;
            }
        }
        try self.messages.appendSlice(self.alloc, restored.items);
        // Los índices de la compactación se corren si cambió la cabeza.
        self.compaction_state.reset(self.alloc);
        if (loaded.compaction) |cj| {
            const shift: isize = @as(isize, @intFromBool(own_system != null)) - @as(isize, @intCast(stored_system));
            self.restoreCompaction(cj, shift) catch {};
        }
        if (self.session_title) |title| self.alloc.free(title);
        self.session_title = if (loaded.meta.title) |t| try self.alloc.dupe(u8, t) else null;
        if (forked) {
            var id_buf: [session_history.id_len]u8 = undefined;
            session_history.newId(&id_buf);
            self.alloc.free(self.session_id);
            self.session_id = try self.alloc.dupe(u8, &id_buf);
            self.session_created = false;
            self.session_created_at_ms = io_mod.milliTimestamp();
            self.session_persisted = 0;
            self.session_head_dirty = false;
        } else {
            self.alloc.free(self.session_id);
            self.session_id = try self.alloc.dupe(u8, id);
            self.session_created = true;
            self.session_created_at_ms = loaded.meta.created_at_ms;
            if (own_system != null and stored_system == 1 and self.messages.items.len == loaded.bodies.len) {
                self.session_persisted = self.messages.items.len;
                self.session_head_dirty = true;
            } else {
                self.session_persisted = 0;
                self.session_head_dirty = false;
            }
        }
        if (self.history != null) {
            self.history_error = null;
            self.history_error_notified = false;
        }
        try self.applySessionCacheKey(self.model);
        self.restoreComposerHistory(id);

        const old_effort = self.effort;
        const old_model_name = self.current_model_name;
        if (effortFromLabel(loaded.meta.effort)) |effort| self.effort = effort;
        var model_rebuilt = false;
        if (restore_model and loaded.meta.model.len > 0 and !std.mem.eql(u8, loaded.meta.model, self.opts.model_label)) {
            const owned = try self.alloc.dupe(u8, loaded.meta.model);
            if (self.opts.model_factory) |factory| {
                if (factory.make(factory.ctx, self.alloc, owned, self.effort.label())) |model| {
                    self.model = model;
                    model_rebuilt = true;
                    try self.applySessionCacheKey(model);
                    if (self.model_label_owned) |old| self.alloc.free(old);
                    self.model_label_owned = owned;
                    self.opts.model_label = owned;
                    self.current_model_name = owned;
                    self.opts.model_name = owned;
                } else |_| {
                    self.alloc.free(owned);
                }
            } else {
                if (self.model_label_owned) |old| self.alloc.free(old);
                self.model_label_owned = owned;
                self.opts.model_label = owned;
                self.current_model_name = owned;
                self.opts.model_name = owned;
            }
        }
        const model_changed = !std.mem.eql(u8, self.current_model_name, old_model_name);
        const effort_changed = !std.mem.eql(u8, self.effort.label(), old_effort.label());
        if (!model_rebuilt and (model_changed or effort_changed)) {
            try self.rebuildModelForEffort(old_effort);
        }
        self.recalculateContextWindow(self.opts.model_name);
        self.session_picker = .{};

        // finding `resume-sin-separador`: cabecera antes de repintar la conversación restaurada
        const title_label = loaded.meta.title orelse "sin título";
        const sep = try std.fmt.allocPrint(
            self.alloc,
            "\n{s}── sesión {s} · {s} ──{s}\n\n",
            .{ ui_render.dim_style, id, title_label, ui_render.reset_style },
        );
        defer self.alloc.free(sep);
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, sep, true, .welcome);

        try self.replayConversation();
        var age_buf: [32]u8 = undefined;
        const age = session_list.agePhrase(&age_buf, loaded.meta.updated_at_ms, io_mod.milliTimestamp());
        const info = try std.fmt.allocPrint(self.alloc, "sesión {s} restaurada · {d} {s} · {s}", .{
            id,
            loaded.meta.user_turns,
            if (loaded.meta.user_turns == 1) "turno" else "turnos",
            age,
        });
        defer self.alloc.free(info);
        try self.writeInfo(info);
        if (forked) {
            const msg = try std.fmt.allocPrint(self.alloc, "la sesión {s} está abierta en otra terminal: sigues en una copia nueva, {s}", .{ id, self.session_id });
            defer self.alloc.free(msg);
            try self.writeNotice(msg);
        }
        if (loaded.meta.cwd.len > 0 and self.sessionCwd().len > 0 and !std.mem.eql(u8, loaded.meta.cwd, self.sessionCwd())) {
            const msg = try std.fmt.allocPrint(self.alloc, "esta sesión era de {s}; los comandos corren en {s}", .{ loaded.meta.cwd, self.sessionCwd() });
            defer self.alloc.free(msg);
            try self.writeNotice(msg);
        }
        try self.paintFrame();
        return true;
    }

    /// Registros auxiliares guardados (`sessions.aux_usage`).
    fn restoreAuxCalls(self: *ThriftyApp, json_text: []const u8) !void {
        const conv_alloc = try self.conversationAlloc();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, conv_alloc, json_text, .{ .allocate = .alloc_always });
        if (parsed != .array) return;
        for (parsed.array.items) |record| {
            if (record != .object) continue;
            try self.aux_calls.append(self.alloc, record);
        }
    }

    fn restoreCompaction(self: *ThriftyApp, json_text: []const u8, shift: isize) !void {
        const Saved = struct {
            summary: []const u8 = "",
            first_kept: usize = 0,
            messages_at_compaction: usize = 0,
            generations: u32 = 0,
            tokens_before: u64 = 0,
            tokens_after: u64 = 0,
            records: []const u8 = "",
            scale_estimated: usize = 0,
            scale_measured: usize = 0,
        };
        const parsed = try std.json.parseFromSlice(Saved, self.alloc, json_text, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const saved = parsed.value;
        const moved = struct {
            fn apply(index: usize, delta: isize, len: usize) usize {
                const value: isize = @as(isize, @intCast(index)) + delta;
                return @min(@as(usize, @intCast(@max(value, 0))), len);
            }
        }.apply;
        const len = self.messages.items.len;
        const first_kept = moved(saved.first_kept, shift, len);
        if (saved.summary.len == 0 or first_kept == 0) return;
        try self.compaction_state.set(
            self.alloc,
            saved.summary,
            first_kept,
            saved.tokens_before,
            saved.tokens_after,
            moved(saved.messages_at_compaction, shift, len),
        );
        self.compaction_state.generations = saved.generations;
        self.compaction_state.scale = .{ .estimated = saved.scale_estimated, .measured = saved.scale_measured };
        if (saved.records.len > 0) try self.compaction_state.setRecords(self.alloc, saved.records);
    }

    /// Línea informativa atenuada en el transcript (los avisos de error van
    /// por writeNotice).
    fn writeInfo(self: *ThriftyApp, text: []const u8) !void {
        try self.ensureBlankLineBefore();
        const row = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}\n", .{ ui_render.dim_style, text, ui_render.reset_style });
        defer self.alloc.free(row);
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, row, true, .welcome);
    }

    /// Repinta la conversación restaurada con los mismos renderers del turno
    /// en vivo: tarjeta de cada petición, filas de los pasos con la salida
    /// guardada y la respuesta final en markdown. No se re-ejecuta nada.
    fn replayConversation(self: *ThriftyApp) !void {
        self.replaying = true;
        defer self.replaying = false;
        self.clearTodos();
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var latest_turn_todos: ?[]root.todo.Item = null;
        const items = self.messages.items;
        var i: usize = 0;
        while (i < items.len) : (i += 1) {
            const msg = items[i];
            const role = messageRole(msg);
            if (std.mem.eql(u8, role, "system") or isObservation(msg)) continue;
            if (std.mem.eql(u8, role, "user")) {
                if (!session_history.isUserTurn(msg)) continue;
                latest_turn_todos = null;
                const text = try replayUserText(arena, msg);
                if (text.len == 0) continue;
                const restored_images = try restoredImagesFromContent(arena, msg.object.get("content") orelse .null);
                for (restored_images) |*image| {
                    image.id = image_attachments.allocateImageId(&self.image_counter);
                }
                const owned = try self.alloc.dupe(u8, text);
                try self.ensureBlankLineBefore();
                self.last_user_entry = self.shell.writeUserPromptCard(
                    self.alloc,
                    &self.metrics,
                    .{ .text = owned, .images = restored_images },
                    i > 0,
                    &.{},
                ) catch |err| {
                    self.alloc.free(owned);
                    return err;
                };
                continue;
            }
            if (!std.mem.eql(u8, role, "assistant")) {
                if (self.rawContentOf(msg)) |raw| {
                    const is_turn_end = (i + 1 == items.len) or (i + 1 < items.len and session_history.isUserTurn(items[i + 1]));
                    if (raw.len > 0 and is_turn_end) {
                        try self.renderAssistantMarkdown(raw);
                    }
                }
                continue;
            }
            const content = self.assistantContentOf(msg);
            const actions = root.models.litellm.actionsOf(msg);
            if (actions.len == 0) {
                if (content.len > 0) try self.renderAssistantMarkdown(content);
                continue;
            }
            var results: std.ArrayList(StepCommandResult) = .empty;
            var submits = false;
            var next = i + 1;
            for (actions) |action| {
                const cmd = self.commandOf(action);
                if (isSubmitCommand(cmd)) submits = true;
                var out: std.json.Value = .null;
                if (next < items.len and isObservation(items[next])) {
                    out = try observationAsOutput(arena, items[next]);
                    next += 1;
                }
                const split = try splitRadius(arena, out);
                const todo_items = try root.todo.fromAction(arena, action);
                if (todo_items) |ti| latest_turn_todos = ti;
                try results.append(arena, .{
                    .cmd = cmd,
                    .out = split.out,
                    .label = self.grepyLabelOf(action),
                    .title = if (self.opts.tool_rows == .detailed) descriptionOf(action) else null,
                    .todo_items = todo_items,
                    .radius = split.radius,
                });
            }
            if (self.verbose and content.len > 0 and !submits) try self.renderPreambleDim(content);
            try self.flushCommandStep(results.items);
            // La entrega del protocolo viejo (COMPLETE_TASK) no deja
            // observación: su texto es la respuesta del turno.
            if (submits and content.len > 0) try self.renderAssistantMarkdown(content);
            i = next - 1;
        }
        if (latest_turn_todos) |ti| {
            if (ti.len > 0 and !root.todo.countItems(ti).allCompleted()) {
                try self.replaceTodos(ti);
            }
        }
        try self.paintFrame();
    }

    /// Salida de un comando guardada en el historial (rol tool, o user en los
    /// modelos de texto): la trae `extra.raw_output`.
    fn isObservation(msg: std.json.Value) bool {
        if (msg != .object) return false;
        const extra = msg.object.get("extra") orelse return false;
        return extra == .object and extra.object.get("raw_output") != null;
    }

    /// La salida del comando tal como la pintan las filas del paso.
    fn observationAsOutput(arena: std.mem.Allocator, msg: std.json.Value) !std.json.Value {
        const extra = msg.object.get("extra").?.object;
        var out: std.json.ObjectMap = .empty;
        const raw = extra.get("raw_output").?;
        try out.put(arena, "output", if (raw == .string) raw else .{ .string = "" });
        try out.put(arena, "returncode", extra.get("returncode") orelse .{ .integer = 0 });
        if (extra.get("exception_info")) |info| {
            if (info == .string and info.string.len > 0) try out.put(arena, "exception_info", info);
        }
        return .{ .object = out };
    }

    const SplitRadius = struct { out: std.json.Value, radius: []RadiusNote };

    /// El radio post-edición viaja anexado a la salida del comando; al
    /// repintar se separa para mostrarlo como la llamada Grepy que fue.
    fn splitRadius(arena: std.mem.Allocator, out: std.json.Value) !SplitRadius {
        const open_tag = "\n\n<edit_radius>\n";
        const close_tag = "\n</edit_radius>";
        if (out != .object) return .{ .out = out, .radius = &.{} };
        const text = outputTextOf(out);
        const start = std.mem.find(u8, text, open_tag) orelse return .{ .out = out, .radius = &.{} };
        const body_start = start + open_tag.len;
        const end = std.mem.findPos(u8, text, body_start, close_tag) orelse return .{ .out = out, .radius = &.{} };
        const note_text = text[body_start..end];

        var notes_list: std.ArrayList(RadiusNote) = .empty;
        const delim = "This edit changed the definition of ";
        var cur_pos: usize = 0;
        while (std.mem.findPos(u8, note_text, cur_pos, delim)) |found| {
            const next_found = std.mem.findPos(u8, note_text, found + delim.len, delim) orelse note_text.len;
            const piece = std.mem.trim(u8, note_text[found..next_found], " \r\n");
            cur_pos = next_found;
            if (piece.len == 0) continue;

            const name_start = delim.len;
            const name_end = std.mem.findScalarPos(u8, piece, name_start, ' ') orelse piece.len;
            const sym_name = piece[name_start..name_end];
            const sym_label = if (sym_name.len > 0)
                try std.fmt.allocPrint(arena, "graph impact '{s}'", .{sym_name})
            else
                try arena.dupe(u8, "graph impact");
            try notes_list.append(arena, .{ .label = sym_label, .text = try arena.dupe(u8, piece) });
        }
        if (notes_list.items.len == 0) {
            const sym_label = try arena.dupe(u8, "graph impact");
            try notes_list.append(arena, .{ .label = sym_label, .text = try arena.dupe(u8, note_text) });
        }
        var obj = try out.object.clone(arena);
        try obj.put(arena, "output", .{ .string = text[0..start] });
        return .{ .out = .{ .object = obj }, .radius = try notes_list.toOwnedSlice(arena) };
    }

    /// El texto que el usuario escribió: sin el envoltorio del steering y,
    /// si trae imágenes, sólo sus partes de texto.
    fn replayUserText(arena: std.mem.Allocator, msg: std.json.Value) ![]const u8 {
        const content = msg.object.get("content") orelse return "";
        var text: []const u8 = switch (content) {
            .string => |s| s,
            .array => |parts| blk: {
                var joined: std.ArrayList(u8) = .empty;
                for (parts.items) |part| {
                    if (part != .object) continue;
                    const t = part.object.get("text") orelse continue;
                    if (t != .string) continue;
                    try joined.appendSlice(arena, t.string);
                }
                break :blk joined.items;
            },
            else => "",
        };
        const open_tag = "<user_steering>\n" ++ steering_preamble ++ "\n\n";
        const close_tag = "\n</user_steering>";
        if (std.mem.startsWith(u8, text, open_tag) and std.mem.endsWith(u8, text, close_tag)) {
            text = text[open_tag.len .. text.len - close_tag.len];
        }
        if (std.mem.startsWith(u8, text, "<harness_note>\n")) {
            if (std.mem.indexOf(u8, text, "\n</harness_note>\n\n")) |end| {
                text = text[end + "\n</harness_note>\n\n".len ..];
            }
        }
        return std.mem.trim(u8, text, " \t\r\n");
    }

    const max_indexed_files: usize = 4000;
    const max_file_results: usize = 200;
    /// Antigüedad máxima del índice del picker `@` antes de re-walkear.
    const file_index_ttl_ms: i64 = 30_000;

    fn drainFileIndexJob(self: *ThriftyApp, wait: bool) void {
        const job = self.file_index_job orelse return;
        if (!wait and !job.done.load(.acquire)) return;
        self.file_index_job = null;
        if (job.thread) |th| th.join();
        defer {
            self.alloc.free(job.cwd);
            self.alloc.destroy(job);
        }
        if (job.walked) |walked| {
            defer workspace_walk.freeResult(self.alloc, walked);
            self.file_index.clear(self.alloc);
            for (walked.paths) |path| {
                self.file_index.append(self.alloc, path) catch break;
            }
            self.file_index.markBuilt(ThriftyApp.nowMillisForTesting(), walked.truncated);
            self.file_picker.query_cached = false;
        }
    }

    fn spawnFileIndexJob(self: *ThriftyApp) void {
        if (self.file_index_job != null) return;
        const workspace_root = if (self.opts.cwd.len > 0) self.opts.cwd else ".";
        const cwd_copy = self.alloc.dupe(u8, workspace_root) catch return;
        const job = self.alloc.create(FileIndexJob) catch {
            self.alloc.free(cwd_copy);
            return;
        };
        job.* = .{ .alloc = self.alloc, .cwd = cwd_copy, .max_files = max_indexed_files };
        if (std.Thread.spawn(.{}, FileIndexJob.run, .{job})) |th| {
            job.thread = th;
            self.file_index_job = job;
        } else |_| {
            self.alloc.free(cwd_copy);
            self.alloc.destroy(job);
            self.rebuildFileIndex() catch {};
        }
    }

    /// Índice del workspace: walk del cwd (sin red) saltando directorios
    /// ruidosos. Es la fuente del picker `@` y se puede reconstruir: el índice
    /// anterior era una foto del arranque y un archivo creado durante la
    /// sesión no aparecía nunca.
    fn rebuildFileIndex(self: *ThriftyApp) !void {
        self.drainFileIndexJob(true);
        self.file_index.clear(self.alloc);
        const workspace_root = if (self.opts.cwd.len > 0) self.opts.cwd else ".";
        const walked = try workspace_walk.walk(self.alloc, workspace_root, max_indexed_files);
        defer workspace_walk.freeResult(self.alloc, walked);
        for (walked.paths) |path| {
            self.file_index.append(self.alloc, path) catch break;
        }
        self.file_index.markBuilt(ThriftyApp.nowMillisForTesting(), walked.truncated);
        self.file_picker.query_cached = false;
    }

    /// Refresco perezoso: la primera vez construye el índice para que `@` tenga
    /// resultados inmediatos; cuando vence el TTL lanza un worker en background
    /// sin bloquear el hilo UI.
    fn ensureFileIndexFresh(self: *ThriftyApp) void {
        self.drainFileIndexJob(false);
        if (!self.file_index.ready()) {
            self.rebuildFileIndex() catch {};
            return;
        }
        const now = ThriftyApp.nowMillisForTesting();
        if (now - self.file_index.built_ms < file_index_ttl_ms) return;
        self.spawnFileIndexJob();
    }

    /// Generación del índice y cuántos archivos tiene (contratos y `/records`
    /// de diagnóstico).
    pub fn fileIndexGeneration(self: *const ThriftyApp) u64 {
        const mut_self = @constCast(self);
        mut_self.drainFileIndexJob(true);
        if (!mut_self.file_index.ready()) mut_self.rebuildFileIndex() catch {};
        return mut_self.file_index.generation;
    }

    pub fn fileIndexLen(self: *const ThriftyApp) usize {
        const mut_self = @constCast(self);
        mut_self.drainFileIndexJob(true);
        if (!mut_self.file_index.ready()) mut_self.rebuildFileIndex() catch {};
        return mut_self.file_index.len();
    }

    /// Reconstrucción inmediata sin esperar el TTL (tests y uso explícito).
    pub fn rebuildFileIndexNow(self: *ThriftyApp) void {
        self.rebuildFileIndex() catch {};
    }

    fn filePickerQuery(self: *ThriftyApp) ?file_picker_path.Query {
        return file_picker_path.query_at(self.composer.edit_state.input.items, self.composer.edit_state.cursor);
    }

    fn filePickerActive(self: *ThriftyApp) bool {
        if (self.file_picker.dismissed) return false;
        if (self.filePickerQuery() == null) return false;
        return self.file_picker.results.items.len > 0;
    }

    fn refreshFileResults(self: *ThriftyApp) void {
        self.drainFileIndexJob(false);
        const query = self.filePickerQuery() orelse {
            self.file_picker.results.clearRetainingCapacity();
            self.file_picker.query_cached = false;
            return;
        };
        self.ensureFileIndexFresh();
        var buf: [256]u8 = undefined;
        const key = query.decoded_query(&buf) catch query.query;
        const q_hash = std.hash.Wyhash.hash(0x6669_6c65_7172_7931, key);
        if (self.file_picker.query_cached and
            self.file_picker.last_query_hash == q_hash and
            self.file_picker.last_query_len == key.len and
            self.file_picker.last_index_gen == self.file_index.generation)
        {
            if (self.file_picker.index >= self.file_picker.results.items.len) self.file_picker.index = 0;
            return;
        }
        self.file_picker.results.clearRetainingCapacity();
        // Una sola pasada con ranking por escalones y filtro bitmap (ver file_search.zig).
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const found = file_search.search(scratch.allocator(), &self.file_index, key, max_file_results) catch return;
        for (found.items) |hit| {
            self.file_picker.results.append(self.alloc, .{
                .path = hit.path,
                .kind = .file,
                .matched_spans = &.{},
            }) catch {};
        }
        self.file_picker.query_cached = true;
        self.file_picker.last_query_hash = q_hash;
        self.file_picker.last_query_len = key.len;
        self.file_picker.last_index_gen = self.file_index.generation;
        if (self.file_picker.index >= self.file_picker.results.items.len) self.file_picker.index = 0;
    }

    fn moveFileSelection(self: *ThriftyApp, delta: i32) void {
        const count = self.file_picker.results.items.len;
        if (count == 0) return;
        const count_i: i32 = @intCast(count);
        var index: i32 = @intCast(self.file_picker.index % count);
        index += delta;
        if (index < 0) index = count_i - 1;
        if (index >= count_i) index = 0;
        self.file_picker.index = @intCast(index);
    }

    /// Tab/Enter: sustituye el token `@query` por la ruta elegida.
    fn insertFileSelection(self: *ThriftyApp) !void {
        const query = self.filePickerQuery() orelse return;
        if (self.file_picker.results.items.len == 0) return;
        const result = self.file_picker.results.items[self.file_picker.index % self.file_picker.results.items.len];
        const encoded = file_picker_path.encode(self.alloc, result.path, .{ .workspace_relative = true }) catch return;
        defer self.alloc.free(encoded);
        const input = self.composer.edit_state.input.items;
        const before = input[0..query.at_offset];
        const after = input[query.replace_end..];
        const needs_space = after.len == 0 or (after[0] != ' ' and after[0] != '\t' and after[0] != '\r' and after[0] != '\n');
        const separator: []const u8 = if (needs_space) " " else "";
        const joined = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}{s}", .{ before, encoded, separator, after });
        defer self.alloc.free(joined);
        try self.composer.edit_state.setText(self.alloc, joined);
        _ = self.composer.edit_state.setCursor(before.len + encoded.len + separator.len);
        self.file_picker.results.clearRetainingCapacity();
        self.file_picker.dismissed = true;
        self.text_scalar_state = .{};
    }

    /// Bloque de grupo de herramientas de fx: cabecera
    /// "● N tool call(s) · N command(s)" + hijos "├/└ Ran <cmd>" con el
    /// comando resaltado (sh) y clipeado a UNA fila. Se genera con la MISMA
    /// proyección que usa fx (tool_group_projection), sobre entradas y
    /// detalles sintéticos del paso: la cabecera se emite ANTES de ejecutar
    /// (se conoce actions.len) y las salidas se apilan después, igual que el
    /// orden de entradas de fx.
    /// Compromete el bloque del paso: primero el grupo (cabecera con los
    /// outcomes reales + hijos) y luego la salida compacta de cada comando,
    /// en el orden de entradas de fx.
    /// Plumbing del arnés que NO se pinta (mini-swe-agent submite con un echo).
    fn isSubmitCommand(cmd: []const u8) bool {
        const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
        return std.mem.startsWith(u8, trimmed, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT") or
            std.mem.startsWith(u8, trimmed, "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT") or
            std.mem.startsWith(u8, trimmed, "echo \"COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT");
    }

    /// Compromete el paso en modo compacto: guarda el detalle completo de cada
    /// comando (para ctrl+o) y pinta UNA fila "● Ran <cmd>" por comando. La
    /// cabecera del grupo, la salida y el exit code no invaden el transcript.
    fn flushCommandStep(self: *ThriftyApp, results: []const StepCommandResult) !void {
        if (self.opts.tool_rows == .detailed) return self.flushDetailedStep(results);
        var printed: usize = 0;
        for (results) |result| {
            if (isSubmitCommand(result.cmd)) continue;
            if (result.todo_items) |items| {
                try self.storeTodoBlock(items);
            } else {
                try self.storeCommandBlock(result.cmd, result.out);
            }
            printed += 1;
        }
        if (printed == 0) return;
        // fx pinta la actividad de herramientas en el transcript; el detalle
        // completo sigue en ctrl+o y /tools off la oculta.
        if (!self.show_tools) return;
        try self.writeCommandLines(results);
    }

    /// Una fila por comando, con el comando resaltado por la proyección de fx:
    /// se descarta la cabecera del grupo y el conector "├/└" pasa a "●".
    fn writeCommandLines(self: *ThriftyApp, results: []const StepCommandResult) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const scratch = arena.allocator();

        var count: usize = 0;
        for (results) |result| {
            if (!isSubmitCommand(result.cmd)) count += 1;
        }
        if (count == 0) return;
        // fx (BlockGapPolicy.gapBetween): un bloque y el siguiente se separan
        // con UNA fila en blanco; dentro del bloque (las filas del mismo paso
        // de herramientas) no hay hueco.
        try self.ensureBlankLineBefore();

        const entries = try scratch.alloc(transcript_blocks.TranscriptEntry, count);
        const details = try scratch.alloc(transcript_blocks.ToolDetailRecord, count);
        const group_id: types.ToolPresentationGroupId = .{ .turn_id = 0, .anchor_step_id = 0 };
        var index: usize = 0;
        for (results) |result| {
            if (isSubmitCommand(result.cmd)) continue;
            const action_label: []const u8 = if (result.todo_items != null)
                "Tasks"
            else if (result.label != null)
                "Grepy"
            else
                "Ran";
            const cmd = if (result.todo_items) |items| blk: {
                const s = root.todo.summarize(items);
                break :blk if (s.active_content) |ac|
                    try std.fmt.allocPrint(scratch, "{d}/{d} · {s}", .{ s.done, s.total, ac })
                else
                    try std.fmt.allocPrint(scratch, "{d}/{d} completed", .{ s.done, s.total });
            } else result.label orelse result.cmd;
            const rc = self.returnCodeOf(result.out);
            const phrase = try std.fmt.allocPrint(scratch, "● {s} {s}\n", .{ action_label, cmd });
            entries[index] = .{ .raw_bytes = .{
                .id = @intCast(index + 1),
                .bytes = phrase,
                .class = .tool_status,
            } };
            details[index] = .{
                .entry_id = @intCast(index + 1),
                .tool_name = @constCast("run_command"),
                .captured_command = true,
                .activity_kind = .command,
                .command_display = @constCast(cmd),
                .command_action_label = @constCast(action_label),
                .outcome = if (rc == 0 or (result.label != null and rc == 1 and std.mem.trim(u8, outputTextOf(result.out), " \t\r\n").len == 0)) .completed else .failed,
                .command_process_presentation = .{ .exit_code = rc },
                .presentation_group_id = group_id,
            };
            index += 1;
        }

        var projection = try tool_group_projection.buildStyledFocusedInterruptible(
            self.alloc,
            entries,
            details,
            self.shell.layout.cols,
            null,
            false,
            .{
                .marker_style = user_message_card.promptMarkerStyle(),
                .text_style = ui_render.statusline_style,
                .reset_style = ui_render.reset_style,
            },
            commandOutputStyles(),
            null,
        );
        defer projection.deinit(self.alloc);

        const block = switch (projection.entry_actions.items[0]) {
            .override => |override| override.bytes,
            else => return,
        };
        if (block.len == 0) return;

        var lines = std.mem.splitScalar(u8, block, '\n');
        _ = lines.next(); // cabecera del grupo
        for (results) |result| {
            if (isSubmitCommand(result.cmd)) continue;
            const line = lines.next() orelse break;
            if (line.len == 0) continue;
            const phrase = phraseAfterConnector(line);
            // Solo un fallo añade el exit (información relevante); el éxito
            // queda en una fila limpia. El que cortó Esc dice "interrupted"
            // (fx): su -1 no es un fallo del comando.
            const rc = self.returnCodeOf(result.out);
            const is_grepy_empty = result.label != null and isGrepyEmptyOutput(rc, outputTextOf(result.out));
            const row = try formatCompactCommandRow(self.alloc, phrase, wasInterrupted(result.out), rc, is_grepy_empty);
            try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, row, true, .tool_status);
            self.alloc.free(row);
        }
    }

    pub fn isGrepyEmptyOutput(rc: i64, out_text: []const u8) bool {
        if (rc != 1) return false;
        const trimmed = std.mem.trim(u8, out_text, " \t\r\n");
        if (trimmed.len == 0) return true;
        if (std.mem.indexOf(u8, trimmed, "[Grepy: concept (by meaning) suggests") != null or
            std.mem.indexOf(u8, trimmed, "[Grepy: you are guessing names; concept (by meaning) suggests") != null)
        {
            return true;
        }
        var it = std.mem.splitScalar(u8, trimmed, '\n');
        while (it.next()) |raw| {
            const l = std.mem.trim(u8, raw, " \t\r");
            if (l.len == 0) continue;
            if (!std.mem.startsWith(u8, l, "[Grepy:")) return false;
        }
        return true;
    }

    /// Formats a compact `/tools` row with semantic bullet coloring under `thrifty_theme`.
    pub fn formatCompactCommandRow(
        alloc: std.mem.Allocator,
        phrase: []const u8,
        interrupted: bool,
        rc: i64,
        is_grepy_empty: bool,
    ) ![]u8 {
        const failed = !interrupted and rc != 0 and !is_grepy_empty;
        const bullet_style = if (!ui_render.thrifty_theme_active)
            ""
        else if (interrupted)
            ui_render.warning_style
        else if (failed)
            ui_render.red_style
        else
            ui_render.green_style;
        const bullet_reset = if (ui_render.thrifty_theme_active) ui_render.reset_style else "";

        if (interrupted) {
            return std.fmt.allocPrint(alloc, "{s}●{s} {s}{s}{s} · interrupted{s}\n", .{
                bullet_style,
                bullet_reset,
                ui_render.dim_style,
                phrase,
                ui_render.warning_style,
                ui_render.reset_style,
            });
        }
        if (failed) {
            return std.fmt.allocPrint(alloc, "{s}●{s} {s}{s}{s} · exit {d}{s}\n", .{
                bullet_style,
                bullet_reset,
                ui_render.dim_style,
                phrase,
                ui_render.red_style,
                rc,
                ui_render.reset_style,
            });
        }
        return std.fmt.allocPrint(alloc, "{s}●{s} {s}{s}{s}\n", .{
            bullet_style,
            bullet_reset,
            ui_render.dim_style,
            phrase,
            ui_render.reset_style,
        });
    }

    /// Modo detallado: cada comando es un bloque "⏺ <qué hace>" con su
    /// comando y una vista previa del resultado, y cada archivo que cambió,
    /// un bloque Update/Write/Delete con su diff. Una edición pura (salió
    /// bien y no imprimió nada) se cuenta solo con su diff. ctrl+o sigue
    /// teniendo la salida y el diff completos.
    fn flushDetailedStep(self: *ThriftyApp, results: []const StepCommandResult) !void {
        var printed: usize = 0;
        for (results) |result| {
            if (isSubmitCommand(result.cmd)) continue;
            if (result.todo_items) |items| {
                try self.storeTodoBlock(items);
            } else {
                try self.storeCommandBlock(result.cmd, result.out);
            }
            for (result.changes) |change| try self.storeDiffBlock(change.view());
            for (result.radius) |note| try self.storeRadiusBlock(note);
            printed += 1;
        }
        if (printed == 0 or !self.show_tools) return;
        const pal = if (!ui_render.colorEnabled()) tool_rows.Palette.plain else tool_rows.Palette.forTheme(ui_render.is_light, ui_render.truecolorIsEnabled());
        self.probeAndApplyTerminalSize();
        const cols = self.shell.layout.cols;
        for (results) |result| {
            if (isSubmitCommand(result.cmd)) continue;
            if (result.todo_items) |items| {
                const block = try tool_rows.renderTodoList(self.alloc, items, cols, pal);
                defer self.alloc.free(block);
                try self.ensureBlankLineBefore();
                try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, block, true, .tool_status);
                continue;
            }
            const rc = self.returnCodeOf(result.out);
            const is_grepy_empty = result.label != null and isGrepyEmptyOutput(rc, outputTextOf(result.out));
            var outcome = commandOutcome(result.out, rc);
            if (is_grepy_empty) outcome = .ok;
            const output = outputTextOf(result.out);
            const pure_edit = result.changes.len > 0 and outcome == .ok and
                std.mem.trim(u8, output, " \t\r\n").len == 0;
            if (!pure_edit) {
                const fallback = if (result.title == null and result.label == null)
                    try tool_rows.fallbackTitle(self.alloc, result.cmd)
                else
                    null;
                defer if (fallback) |f| self.alloc.free(f);
                const detail = if (result.label) |l| try std.fmt.allocPrint(self.alloc, "({s})", .{l}) else null;
                defer if (detail) |d| self.alloc.free(d);
                const block = try tool_rows.renderCommand(self.alloc, .{
                    .kind = if (result.label != null) .search else .command,
                    .title = if (result.label != null) "Grepy" else result.title orelse fallback.?,
                    .detail = detail orelse "",
                    .command = if (result.label != null) null else result.cmd,
                    .output = output,
                    .outcome = outcome,
                    .exit_code = rc,
                }, cols, pal);
                defer self.alloc.free(block);
                try self.ensureBlankLineBefore();
                try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, block, true, .tool_status);
            }
            for (result.changes) |change| {
                const block = try tool_rows.renderFileChange(self.alloc, change.view(), cols, pal);
                defer self.alloc.free(block);
                try self.ensureBlankLineBefore();
                try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, block, true, .tool_status);
            }
            // El radio que corrió el arnés se ve como la llamada Grepy que es.
            for (result.radius) |note| {
                const detail = try std.fmt.allocPrint(self.alloc, "({s})", .{note.label});
                defer self.alloc.free(detail);
                const block = try tool_rows.renderCommand(self.alloc, .{
                    .kind = .search,
                    .title = "Grepy",
                    .detail = detail,
                    .command = null,
                    .output = note.text,
                    .outcome = .ok,
                    .exit_code = 0,
                }, cols, pal);
                defer self.alloc.free(block);
                try self.ensureBlankLineBefore();
                try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, block, true, .tool_status);
            }
        }
    }

    fn appendCommandBlock(self: *ThriftyApp, block: CommandBlock) !void {
        const max_command_blocks: usize = 256;
        const max_total_block_bytes: usize = 8 * 1024 * 1024;
        const block_bytes = block.cmd.len + block.output.len;
        while (self.command_blocks.items.len >= max_command_blocks or
            (self.command_blocks.items.len > 0 and self.command_blocks_bytes + block_bytes > max_total_block_bytes))
        {
            const oldest = self.command_blocks.orderedRemove(0);
            self.command_blocks_bytes -|= oldest.cmd.len + oldest.output.len;
            self.alloc.free(oldest.cmd);
            self.alloc.free(oldest.output);
            if (self.detail.open) {
                if (self.detail.block > 0) {
                    self.detail.block -= 1;
                } else {
                    self.detail.clearCache(self.alloc);
                }
            }
        }
        try self.command_blocks.append(self.alloc, block);
        self.command_blocks_bytes += block_bytes;
    }

    /// Radio post-edición completo para el visor ctrl+o.
    fn storeRadiusBlock(self: *ThriftyApp, note: RadiusNote) !void {
        const title = try std.fmt.allocPrint(self.alloc, "Grepy({s})", .{note.label});
        errdefer self.alloc.free(title);
        const body = try self.alloc.dupe(u8, note.text);
        errdefer self.alloc.free(body);
        try self.appendCommandBlock(.{ .cmd = title, .output = body, .rc = 0 });
    }

    /// Lista completa de tareas `todo_write` para el visor ctrl+o.
    fn storeTodoBlock(self: *ThriftyApp, items: []const root.todo.Item) !void {
        const title = try root.todo.formatCommandLabel(self.alloc, items);
        errdefer self.alloc.free(title);
        const body = try root.todo.formatDetailBlock(self.alloc, items);
        errdefer self.alloc.free(body);
        try self.appendCommandBlock(.{ .cmd = title, .output = body, .rc = 0 });
    }

    /// Diff completo de un archivo para el visor ctrl+o.
    fn storeDiffBlock(self: *ThriftyApp, change: tool_rows.FileChange) !void {
        const title = try std.fmt.allocPrint(self.alloc, "{s}({s})", .{ change.verb(), change.path });
        errdefer self.alloc.free(title);
        const body = try tool_rows.renderFileChangePlain(self.alloc, change);
        errdefer self.alloc.free(body);
        try self.appendCommandBlock(.{ .cmd = title, .output = body, .rc = 0 });
    }

    /// Título que el modelo le puso al comando (`description` del tool bash).
    fn descriptionOf(action: std.json.Value) ?[]const u8 {
        if (action != .object) return null;
        const d = action.object.get("description") orelse return null;
        if (d != .string) return null;
        const text = std.mem.trim(u8, d.string, " \t\r\n");
        return if (text.len > 0) text else null;
    }

    fn commandOutcome(out: std.json.Value, rc: i64) tool_rows.Outcome {
        if (wasInterrupted(out)) return .interrupted;
        if (out == .object) {
            if (out.object.get("extra")) |extra| {
                if (extra == .object) {
                    if (extra.object.get("exception_type")) |kind| {
                        if (kind == .string and std.mem.eql(u8, kind.string, "TimeoutExpired")) return .timed_out;
                    }
                }
            }
        }
        return if (rc != 0) .failed else .ok;
    }

    fn outputTextOf(out: std.json.Value) []const u8 {
        if (out != .object) return "";
        const o = out.object.get("output") orelse return "";
        return if (o == .string) o.string else "";
    }

    fn outputReturnCodeOf(out: std.json.Value) i64 {
        if (out != .object) return -1;
        const rc = out.object.get("returncode") orelse return -1;
        return if (rc == .integer) rc.integer else -1;
    }

    /// Estilos del pipeline de salida de comandos de fx.
    fn commandOutputStyles() transcript_blocks.Styles {
        return .{
            .system_notice_label_style = ui_render.system_notice_label_style,
            .system_notice_text_style = ui_render.system_notice_text_style,
            .reset_style = ui_render.reset_style,
            .dim_style = ui_render.dim_style,
            .red_style = ui_render.red_style,
        };
    }

    /// Proyección compacta EXACTA de fx para un bloque de comando: gutter
    /// "│", máximo `compact_output_row_limit` (5) filas físicas, hint
    /// "│ … N lines more (ctrl+o to view)" y "│ exit code N". Es la misma
    /// función que usa fx (command_output_runtime).
    fn renderCommandBlock(self: *ThriftyApp, text: []const u8, rc: i64) ![]u8 {
        var block: command_output_runtime.CommandOutputBlock = .{};
        defer block.deinit(self.alloc);
        if (text.len > 0) {
            var it = std.mem.splitScalar(u8, text, '\n');
            var ordinal: usize = 0;
            while (it.next()) |line| : (ordinal += 1) {
                const owned = try self.alloc.dupe(u8, line);
                errdefer self.alloc.free(owned);
                try block.lines.append(self.alloc, .{
                    .stream = .stdout,
                    .text = owned,
                    .record_ordinal = ordinal,
                    // La proyección exige identidad por línea.
                    .entry_id = @intCast(ordinal + 1),
                });
            }
            block.total_lines = block.lines.items.len;
        }
        var projection = try command_output_runtime.renderCompactCommandOutputWithProcessPresentation(
            self.alloc,
            block,
            .{ .styles = commandOutputStyles() },
            self.shell.layout.cols,
            .{ .exit_code = rc },
        );
        defer projection.deinit(self.alloc);
        return try self.alloc.dupe(u8, projection.bytes.items);
    }

    /// Resultado de un comando con la presentación de fx: bloque compacto
    /// (5 filas + hint ctrl+o + exit code) y detalle completo guardado para
    /// el visor ctrl+o. Sustituye el recorte manual 2000 B / 15 líneas.
    /// Guarda el detalle completo del comando (para el visor ctrl+o), sin
    /// pintar nada: la salida y el exit code no invaden el transcript.
    fn storeCommandBlock(self: *ThriftyApp, cmd: []const u8, out: std.json.Value) !void {
        if (out != .object) return;
        const o = out.object.get("output") orelse return;
        if (o != .string) return;
        const cmd_dup = try self.alloc.dupe(u8, cmd);
        errdefer self.alloc.free(cmd_dup);
        const max_detail_block_bytes: usize = 256 * 1024;
        const out_dup: []u8 = if (o.string.len > max_detail_block_bytes)
            @constCast(try root.text_cap.capHeadTail(self.alloc, o.string, max_detail_block_bytes, max_detail_block_bytes / 2))
        else
            try self.alloc.dupe(u8, o.string);
        errdefer self.alloc.free(out_dup);
        try self.appendCommandBlock(.{
            .cmd = cmd_dup,
            .output = out_dup,
            .rc = self.returnCodeOf(out),
        });
    }

    fn liveDetailActive(self: *const ThriftyApp) bool {
        return self.command_pending.load(.acquire) and
            (self.active_parallel_group != null or self.live_command_text.len > 0);
    }

    fn detailBlockCount(self: *const ThriftyApp) usize {
        return self.command_blocks.items.len + @as(usize, if (self.liveDetailActive()) 1 else 0);
    }

    fn closeCommandDetail(self: *ThriftyApp) void {
        self.detail.open = false;
        self.detail.scroll = 0;
        self.detail_just_closed = true;
        self.inline_pending_reconcile = true;
        self.invalidateFrameRowsCache();
    }

    /// ctrl+o: abre/cierra el detalle completo del último comando (el "full
    /// transcript" de fx) o del comando en ejecución `[LIVE]`. Usa la pantalla
    /// alterna temporal, así el scrollback nativo queda intacto al volver.
    fn toggleCommandDetail(self: *ThriftyApp) !void {
        if (self.detail.open) {
            self.closeCommandDetail();
            try self.paintFrame();
            return;
        }
        const total = self.detailBlockCount();
        if (total == 0) return;
        self.detail.deinit(self.alloc);
        self.detail = .{
            .open = true,
            .block = total - 1,
            .scroll = 0,
            .just_opened = true,
        };
        self.invalidateFrameRowsCache();
        try self.paintFrame();
    }

    fn navigateDetailBlock(self: *ThriftyApp, dir: i32) !void {
        const total = self.detailBlockCount();
        if (!self.detail.open or total == 0) return;
        if (dir < 0) {
            if (self.detail.block > 0) self.detail.block -= 1;
        } else {
            if (self.detail.block + 1 < total) self.detail.block += 1;
        }
        self.detail.scroll = 0;
        self.invalidateFrameRowsCache();
        try self.paintFrame();
    }

    fn scrollDetail(self: *ThriftyApp, dir: i32) !void {
        const step: usize = @intCast(@max(@as(u16, 1), self.shell.layout.rows -| 8));
        if (dir < 0) self.detail.scroll -|= step else self.detail.scroll +|= step;
        try self.paintFrame();
    }

    fn readLiveTailOutputAlloc(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) ?[]u8 {
        if (path.len == 0 or max_bytes == 0) return null;
        const io = io_mod.getIo();
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
        defer file.close(io);
        const size = file.length(io) catch return null;
        if (size == 0) return null;
        const read_len: usize = @intCast(@min(size, max_bytes));
        const offset: u64 = size - read_len;
        const buf = alloc.alloc(u8, read_len) catch return null;
        defer alloc.free(buf);
        const got = file.readPositionalAll(io, buf, offset) catch return null;
        if (got == 0) return null;
        var slice = buf[0..got];
        if (offset > 0) {
            if (std.mem.indexOfScalar(u8, slice, '\n')) |nl| {
                slice = slice[nl + 1 ..];
            }
            var sz_buf: [24]u8 = undefined;
            const total_txt = formatByteSizeCompact(&sz_buf, size);
            return std.fmt.allocPrint(alloc, "... ({s} total; showing last tail) ...\n{s}", .{ total_txt, slice }) catch null;
        }
        return alloc.dupe(u8, slice) catch null;
    }

    /// Panel de detalle sobre [1..band_top): encabezado con etiqueta real y
    /// navegación [k/N], salida COMPLETA con el gutter y el dim de fx
    /// (renderFullCommandOutputRecord) y hint de teclas. Soporta el bloque
    /// virtual `[LIVE]` mientras un comando o lote paralelo corre.
    fn paintDetailPanel(self: *ThriftyApp, band_top: u16) !void {
        const layout = self.shell.layout;
        if (band_top <= 4) return;
        const live = self.liveDetailActive();
        const total = self.detailBlockCount();
        if (total == 0) {
            const empty_row = try std.fmt.allocPrint(self.alloc, "{s}● No command details yet{s}", .{ ui_render.dim_style, ui_render.reset_style });
            defer self.alloc.free(empty_row);
            const hint_row = try std.fmt.allocPrint(self.alloc, "{s}ctrl+o / esc close{s}", .{ ui_render.dim_style, ui_render.reset_style });
            defer self.alloc.free(hint_row);
            try self.emitFrameRow(1, empty_row);
            try self.emitFrameRow(band_top - 1, hint_row);
            return;
        }
        if (live and self.detail.block >= self.command_blocks.items.len) {
            try self.paintLiveDetailPanel(band_top, total);
            return;
        }
        const idx = @min(self.detail.block, self.command_blocks.items.len - 1);
        const block = self.command_blocks.items[idx];

        var first_line = block.cmd;
        if (std.mem.indexOfScalar(u8, first_line, '\n')) |nl| first_line = first_line[0..nl];
        const clean_cmd = tool_rows.sanitizeLine(self.alloc, first_line) catch try self.alloc.dupe(u8, first_line);
        defer self.alloc.free(clean_cmd);
        const nl_count = std.mem.count(u8, block.cmd, "\n");

        var head: std.ArrayList(u8) = .empty;
        defer head.deinit(self.alloc);
        try head.appendSlice(self.alloc, ui_render.permission_auto_style);
        try head.appendSlice(self.alloc, "●");
        try head.appendSlice(self.alloc, ui_render.reset_style);

        var verb: []const u8 = "Ran";
        var target: []const u8 = clean_cmd;
        const trim_right: usize = if (std.mem.endsWith(u8, clean_cmd, ")")) 1 else 0;
        if (std.mem.startsWith(u8, clean_cmd, "Update(")) {
            verb = "Update";
            target = clean_cmd["Update(".len..clean_cmd.len -| trim_right];
        } else if (std.mem.startsWith(u8, clean_cmd, "Write(")) {
            verb = "Write";
            target = clean_cmd["Write(".len..clean_cmd.len -| trim_right];
        } else if (std.mem.startsWith(u8, clean_cmd, "Delete(")) {
            verb = "Delete";
            target = clean_cmd["Delete(".len..clean_cmd.len -| trim_right];
        } else if (std.mem.startsWith(u8, clean_cmd, "Grepy(")) {
            verb = "Grepy";
            target = clean_cmd["Grepy(".len..clean_cmd.len -| trim_right];
        }

        try head.appendSlice(self.alloc, " ");
        try head.appendSlice(self.alloc, ui_render.bold_style);
        try head.appendSlice(self.alloc, verb);
        try head.appendSlice(self.alloc, ui_render.reset_style);
        try head.appendSlice(self.alloc, " ");

        var extra_note_buf: [32]u8 = undefined;
        const extra_note: []const u8 = if (nl_count > 0)
            (std.fmt.bufPrint(&extra_note_buf, " (+{d} lines)", .{nl_count}) catch "")
        else
            "";

        var idx_buf: [32]u8 = undefined;
        const idx_note = std.fmt.bufPrint(&idx_buf, "  [{d}/{d}]", .{ idx + 1, total }) catch "";

        const prefix_len = 2 + verb.len + 2;
        const suffix_len = extra_note.len + idx_note.len;
        const avail_cols = layout.cols -| (prefix_len + suffix_len + 2);
        const clipped_target = display_width.prefixByWidth(target, @max(avail_cols, 10));

        try head.appendSlice(self.alloc, ui_render.tag_style);
        try head.appendSlice(self.alloc, clipped_target);
        try head.appendSlice(self.alloc, ui_render.reset_style);
        if (extra_note.len > 0) {
            try head.appendSlice(self.alloc, ui_render.dim_style);
            try head.appendSlice(self.alloc, extra_note);
            try head.appendSlice(self.alloc, ui_render.reset_style);
        }
        if (idx_note.len > 0) {
            try head.appendSlice(self.alloc, ui_render.subtitle_style);
            try head.appendSlice(self.alloc, idx_note);
            try head.appendSlice(self.alloc, ui_render.reset_style);
        }

        try self.emitFrameRow(1, head.items);

        const show_rule = band_top > 5 and layout.cols >= 8;
        if (show_rule) {
            var rule: std.ArrayList(u8) = .empty;
            defer rule.deinit(self.alloc);
            try rule.appendSlice(self.alloc, ui_render.divider_style);
            for (0..layout.cols) |_| try rule.appendSlice(self.alloc, "─");
            try rule.appendSlice(self.alloc, ui_render.reset_style);
            try self.emitFrameRow(2, rule.items);
        }

        if (self.detail.cached_was_live or
            self.detail.cached_rendered == null or
            self.detail.cached_block != idx or
            self.detail.cached_cols != layout.cols)
        {
            self.detail.clearCache(self.alloc);
            const raw_rendered = try command_output_runtime.renderFullCommandOutputRecord(
                self.alloc,
                commandOutputStyles(),
                block.output,
                layout.cols,
            );
            const rendered = if (ui_render.thrifty_theme_active) styled: {
                defer self.alloc.free(raw_rendered);
                break :styled try styleDetailOutput(self.alloc, verb, raw_rendered);
            } else raw_rendered;
            self.detail.cached_rendered = rendered;
            try self.detail.populateLines(self.alloc, rendered);
            self.detail.cached_block = idx;
            self.detail.cached_cols = layout.cols;
            self.detail.cached_was_live = false;
        }

        const line_items = self.detail.cached_lines.items;

        const first_row: u16 = if (show_rule) 3 else 2;
        const last_row: u16 = band_top - 2;
        if (last_row < first_row) return;
        const avail: usize = @intCast(last_row - first_row + 1);
        const max_scroll = line_items.len -| avail;
        if (self.detail.scroll > max_scroll) self.detail.scroll = max_scroll;
        var i: usize = 0;
        while (i < avail and self.detail.scroll + i < line_items.len) : (i += 1) {
            try self.emitFrameRow(first_row + @as(u16, @intCast(i)), line_items[self.detail.scroll + i]);
        }

        var hint: std.ArrayList(u8) = .empty;
        defer hint.deinit(self.alloc);
        const base_hint = "full detail · ctrl+o close · ←/→ block · pgup/pgdn scroll";
        try hint.appendSlice(self.alloc, ui_render.dim_style);
        try hint.appendSlice(self.alloc, base_hint);
        try hint.appendSlice(self.alloc, ui_render.reset_style);
        if (line_items.len > 0) {
            const first_line_no = self.detail.scroll + 1;
            const last_line_no = @min(self.detail.scroll + avail, line_items.len);
            var pos_buf: [40]u8 = undefined;
            const pos_txt = std.fmt.bufPrint(&pos_buf, " · lines {d}-{d}/{d}", .{ first_line_no, last_line_no, line_items.len }) catch "";
            if (pos_txt.len > 0 and display_width.visibleWidth(base_hint) + pos_txt.len <= layout.cols) {
                try hint.appendSlice(self.alloc, ui_render.tag_style);
                try hint.appendSlice(self.alloc, pos_txt);
                try hint.appendSlice(self.alloc, ui_render.reset_style);
            }
        }
        try self.emitFrameRow(band_top - 1, hint.items);
    }

    fn paintLiveDetailPanel(self: *ThriftyApp, band_top: u16, total: usize) !void {
        const layout = self.shell.layout;
        const now_ms = io_mod.milliTimestamp();
        const spin = spinnerGlyph(now_ms);
        const accent = self.activityPulseStyle(now_ms);

        var head_target: []const u8 = "";
        var clean_owned: ?[]u8 = null;
        defer if (clean_owned) |c| self.alloc.free(c);

        var par_buf: [64]u8 = undefined;
        if (self.active_parallel_group) |group| {
            head_target = std.fmt.bufPrint(&par_buf, "{d} commands in parallel ({d}/{d} done)", .{
                group.slots.len,
                group.settledCount(),
                group.slots.len,
            }) catch "parallel batch";
        } else {
            var first_line = self.live_command_text;
            if (std.mem.indexOfScalar(u8, first_line, '\n')) |nl| first_line = first_line[0..nl];
            clean_owned = tool_rows.sanitizeLine(self.alloc, first_line) catch null;
            head_target = clean_owned orelse first_line;
        }

        var head: std.ArrayList(u8) = .empty;
        defer head.deinit(self.alloc);
        try head.appendSlice(self.alloc, accent);
        try head.appendSlice(self.alloc, spin);
        try head.appendSlice(self.alloc, " ");
        try head.appendSlice(self.alloc, ui_render.bold_style);
        try head.appendSlice(self.alloc, "Running");
        try head.appendSlice(self.alloc, ui_render.reset_style);
        try head.appendSlice(self.alloc, " ");

        var idx_buf: [40]u8 = undefined;
        const idx_note = std.fmt.bufPrint(&idx_buf, "  [LIVE {d}/{d}]", .{ total, total }) catch "  [LIVE]";
        const avail_cols = layout.cols -| (" Running ".len + idx_note.len + 3);
        const clipped_target = display_width.prefixByWidth(head_target, @max(avail_cols, 10));
        try head.appendSlice(self.alloc, ui_render.tag_style);
        try head.appendSlice(self.alloc, clipped_target);
        try head.appendSlice(self.alloc, ui_render.reset_style);
        try head.appendSlice(self.alloc, ui_render.subtitle_style);
        try head.appendSlice(self.alloc, idx_note);
        try head.appendSlice(self.alloc, ui_render.reset_style);
        try self.emitFrameRow(1, head.items);

        const show_rule = band_top > 5 and layout.cols >= 8;
        if (show_rule) {
            var rule: std.ArrayList(u8) = .empty;
            defer rule.deinit(self.alloc);
            try rule.appendSlice(self.alloc, ui_render.divider_style);
            for (0..layout.cols) |_| try rule.appendSlice(self.alloc, "─");
            try rule.appendSlice(self.alloc, ui_render.reset_style);
            try self.emitFrameRow(2, rule.items);
        }

        const snap = self.live_command_progress.snapshot();
        const elapsed_s: i64 = if (self.active_parallel_group != null)
            @divTrunc(now_ms, 1000)
        else
            @divTrunc(snap.elapsedMs(now_ms), 1000);
        const full: []const u8 = if (self.detail.cached_was_live and
            self.detail.cached_rendered != null and
            self.detail.cached_block == total - 1 and
            self.detail.cached_cols == layout.cols and
            self.detail.cached_live_bytes == snap.output_bytes and
            self.detail.cached_live_sec == elapsed_s)
            self.detail.cached_rendered.?
        else blk: {
            self.detail.clearCache(self.alloc);
            var raw_doc: std.ArrayList(u8) = .empty;
            defer raw_doc.deinit(self.alloc);

            if (self.active_parallel_group) |group| {
                for (group.slots, 0..) |*slot, sidx| {
                    const st = group.slotVisualStatus(sidx);
                    const ssnap = slot.live_progress.snapshot();
                    var dbuf: [24]u8 = undefined;
                    var bbuf: [24]u8 = undefined;
                    const dur = if (ssnap.started_ms > 0) formatDurationCompact(&dbuf, ssnap.elapsedMs(now_ms)) else "0s";
                    const bytes = formatByteSizeCompact(&bbuf, ssnap.output_bytes);
                    const cmd_label = if (sidx < self.active_parallel_labels.len) self.active_parallel_labels[sidx] else slot.cmd;
                    const child = ssnap.childName();
                    if (child.len > 0) {
                        try raw_doc.print(self.alloc, "[{d}] {s} ({s} · {s} · hijo: {s}) $ {s}\n", .{ sidx + 1, @tagName(st), dur, bytes, child, cmd_label });
                    } else {
                        try raw_doc.print(self.alloc, "[{d}] {s} ({s} · {s}) $ {s}\n", .{ sidx + 1, @tagName(st), dur, bytes, cmd_label });
                    }
                    if (st == .running and ssnap.outPath().len > 0) {
                        if (readLiveTailOutputAlloc(self.alloc, ssnap.outPath(), 16 * 1024)) |tail| {
                            defer self.alloc.free(tail);
                            try raw_doc.appendSlice(self.alloc, tail);
                            if (!std.mem.endsWith(u8, tail, "\n")) try raw_doc.append(self.alloc, '\n');
                        }
                    }
                }
            } else {
                try raw_doc.appendSlice(self.alloc, "$ ");
                try raw_doc.appendSlice(self.alloc, self.live_command_text);
                try raw_doc.appendSlice(self.alloc, "\n\n");
                var stat_buf: [256]u8 = undefined;
                if (formatLiveCommandTelemetry(&stat_buf, snap, now_ms, 240)) |tele| {
                    try raw_doc.print(self.alloc, "[estado] {s} (pid {d})\n\n", .{ tele.text, snap.pid });
                } else if (snap.pid > 0) {
                    try raw_doc.print(self.alloc, "[estado] pid {d} · iniciando...\n\n", .{snap.pid});
                }
                var path_buf: [96]u8 = undefined;
                const live_path: ?[]const u8 = if (snap.active and snap.outPath().len > 0)
                    snap.outPath()
                else
                    root.procrun.copyFirstLivePath(&path_buf);
                if (live_path) |p| {
                    if (readLiveTailOutputAlloc(self.alloc, p, 64 * 1024)) |tail| {
                        defer self.alloc.free(tail);
                        try raw_doc.appendSlice(self.alloc, tail);
                    } else {
                        try raw_doc.appendSlice(self.alloc, "(sin salida en stdout/stderr todavía)");
                    }
                } else {
                    try raw_doc.appendSlice(self.alloc, "(esperando salida...)");
                }
            }

            const rendered = try command_output_runtime.renderFullCommandOutputRecord(
                self.alloc,
                commandOutputStyles(),
                raw_doc.items,
                layout.cols,
            );
            self.detail.cached_rendered = rendered;
            try self.detail.populateLines(self.alloc, rendered);
            self.detail.cached_block = total - 1;
            self.detail.cached_cols = layout.cols;
            self.detail.cached_live_bytes = snap.output_bytes;
            self.detail.cached_live_sec = elapsed_s;
            self.detail.cached_was_live = true;
            break :blk rendered;
        };
        _ = full;

        const line_items = self.detail.cached_lines.items;

        const first_row: u16 = if (show_rule) 3 else 2;
        const last_row: u16 = band_top - 2;
        if (last_row < first_row) return;
        const avail: usize = @intCast(last_row - first_row + 1);
        const max_scroll = line_items.len -| avail;
        if (self.detail.scroll > max_scroll) self.detail.scroll = max_scroll;
        var i: usize = 0;
        while (i < avail and self.detail.scroll + i < line_items.len) : (i += 1) {
            try self.emitFrameRow(first_row + @as(u16, @intCast(i)), line_items[self.detail.scroll + i]);
        }

        var hint: std.ArrayList(u8) = .empty;
        defer hint.deinit(self.alloc);
        const base_hint = "live view · ctrl+o / esc close · ←/→ block · pgup/pgdn scroll";
        try hint.appendSlice(self.alloc, ui_render.dim_style);
        try hint.appendSlice(self.alloc, base_hint);
        try hint.appendSlice(self.alloc, ui_render.reset_style);
        if (line_items.len > 0) {
            const first_line_no = self.detail.scroll + 1;
            const last_line_no = @min(self.detail.scroll + avail, line_items.len);
            var pos_buf: [40]u8 = undefined;
            const pos_txt = std.fmt.bufPrint(&pos_buf, " · lines {d}-{d}/{d}", .{ first_line_no, last_line_no, line_items.len }) catch "";
            if (pos_txt.len > 0 and display_width.visibleWidth(base_hint) + pos_txt.len <= layout.cols) {
                try hint.appendSlice(self.alloc, ui_render.tag_style);
                try hint.appendSlice(self.alloc, pos_txt);
                try hint.appendSlice(self.alloc, ui_render.reset_style);
            }
        }
        try self.emitFrameRow(band_top - 1, hint.items);
    }

    /// Notice de error de API/transporte en rojo. Con la respuesta real del
    /// gateway dice el motivo ("el plan no incluye este modelo (HTTP 426:
    /// Upgrade Required)"); sin señal clara, el status y el mensaje del
    /// proveedor. `ctx` es la ruta del modelo: en una ruta directa un 401
    /// nombra la clave, no al gateway local. La TUI sigue viva.
    fn writeApiErrorNotice(self: *ThriftyApp, err: anyerror, provider_text: []const u8, ctx: root.models.model_registry.ErrorContext) !void {
        const reg = root.models.model_registry;
        const tail: []const u8 = if (reg.isTransientFailure(@errorName(err), provider_text, ctx)) "el turno se cerró; reintenta" else "el turno se cerró";
        self.turn_failed = true;
        try self.writeApiErrorLineWithTail(err, provider_text, ctx, tail, ui_render.red_style, "");
    }

    /// Fila del error de API con la cola y el estilo pedidos (el reintento
    /// automático la pinta en amarillo con «reintento automático N en Ns»).
    fn writeApiErrorLineWithTail(self: *ThriftyApp, err: anyerror, provider_text: []const u8, ctx: root.models.model_registry.ErrorContext, tail: []const u8, style: []const u8, lead: []const u8) !void {
        try self.ensureBlankLineBefore();
        const reg = root.models.model_registry;
        const base = try reg.apiErrorLineWithTail(self.alloc, @errorName(err), provider_text, ctx, tail);
        defer self.alloc.free(base);
        // Aclaración del catálogo (p. ej. "por antigravity está como X-high"),
        // solo cuando el fallo es real, explicado y pasó por el gateway.
        const extra: []const u8 = if (ctx.gateway and reg.explainProviderErrorFor(provider_text, ctx) != null)
            if (reg.find(self.current_model_name)) |e| e.note else ""
        else
            "";
        const row = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}{s}{s}{s}\n", .{
            style,
            lead,
            base,
            if (extra.len > 0) " · " else "",
            extra,
            ui_render.reset_style,
        });
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, row, true, .unknown_raw);
    }

    /// Exit del arnés al agotar el límite de pasos (default.py query():
    /// Recolors wrapped `"│ ..."` detail panel rows semantically while keeping `"│ <text>"` unbroken.
    pub fn styleDetailOutput(alloc: std.mem.Allocator, verb: []const u8, rendered: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);

        var in_diff = std.mem.eql(u8, verb, "Update") or
            std.mem.eql(u8, verb, "Write") or
            std.mem.eql(u8, verb, "Delete");
        var it = std.mem.splitScalar(u8, rendered, '\n');
        var line_idx: usize = 0;
        while (it.next()) |raw_line| : (line_idx += 1) {
            if (line_idx > 0) try out.append(alloc, '\n');
            if (raw_line.len == 0) continue;

            var inner = raw_line;
            if (ui_render.dim_style.len > 0 and std.mem.startsWith(u8, inner, ui_render.dim_style)) {
                inner = inner[ui_render.dim_style.len..];
            }
            if (ui_render.reset_style.len > 0 and std.mem.endsWith(u8, inner, ui_render.reset_style)) {
                inner = inner[0 .. inner.len - ui_render.reset_style.len];
            }
            if (!std.mem.startsWith(u8, inner, "│ ")) {
                try out.appendSlice(alloc, raw_line);
                continue;
            }
            const body = inner["│ ".len..];
            if (std.mem.startsWith(u8, body, "diff --git ") or
                std.mem.startsWith(u8, body, "--- a/") or
                std.mem.startsWith(u8, body, "+++ b/") or
                std.mem.startsWith(u8, body, "@@ "))
            {
                in_diff = true;
            }
            const line_style = detailLineStyle(verb, body, in_diff);
            try out.appendSlice(alloc, line_style);
            try out.appendSlice(alloc, inner);
            if (line_style.len > 0) try out.appendSlice(alloc, ui_render.reset_style);
        }
        return out.toOwnedSlice(alloc);
    }

    fn detailLineStyle(verb: []const u8, body: []const u8, in_diff: bool) []const u8 {
        if (std.mem.startsWith(u8, body, "diff ") or
            std.mem.startsWith(u8, body, "--- ") or
            std.mem.startsWith(u8, body, "+++ ") or
            std.mem.startsWith(u8, body, "index ") or
            std.mem.startsWith(u8, body, "Line endings changed"))
        {
            return ui_render.subtitle_style;
        }
        if (std.mem.startsWith(u8, body, "@@ ")) return ui_render.tag_style;
        if (in_diff) {
            if (std.mem.startsWith(u8, body, "+")) return ui_render.diff_added_style;
            if (std.mem.startsWith(u8, body, "-")) return ui_render.diff_removed_style;
            const is_file_diff = std.mem.eql(u8, verb, "Update") or
                std.mem.eql(u8, verb, "Write") or
                std.mem.eql(u8, verb, "Delete");
            if (is_file_diff) {
                if (numberedDiffMarker(body)) |mark| switch (mark) {
                    '+' => return ui_render.diff_added_style,
                    '-' => return ui_render.diff_removed_style,
                    '.' => return ui_render.tag_style,
                    else => {},
                };
            }
        }
        if (std.mem.startsWith(u8, body, "exit code ") or
            std.mem.startsWith(u8, body, "ERROR") or
            std.mem.startsWith(u8, body, "Error:") or
            std.mem.startsWith(u8, body, "error:") or
            std.mem.indexOf(u8, body, ": error:") != null or
            std.mem.startsWith(u8, body, "FAILED") or
            std.mem.startsWith(u8, body, "panic:") or
            std.mem.startsWith(u8, body, "Traceback "))
        {
            return ui_render.red_style;
        }
        if (std.mem.startsWith(u8, body, "warning:") or
            std.mem.startsWith(u8, body, "WARNING") or
            std.mem.indexOf(u8, body, ": warning:") != null or
            std.mem.startsWith(u8, body, "⚠"))
        {
            return ui_render.warning_style;
        }
        if (std.mem.eql(u8, verb, "Grepy") and
            (std.mem.startsWith(u8, body, "Found ") or std.mem.indexOf(u8, body, ":") != null))
        {
            return if (std.mem.startsWith(u8, body, "Found "))
                ui_render.subtitle_style
            else
                ui_render.system_notice_text_style;
        }
        return ui_render.dim_style;
    }

    fn numberedDiffMarker(body: []const u8) ?u8 {
        // Matches `tool_rows.renderFileChangePlain`: `<spaces><digits> (+|-|⋯)`.
        var i: usize = 0;
        while (i < body.len and body[i] == ' ') : (i += 1) {}
        const digits_start = i;
        while (i < body.len and std.ascii.isDigit(body[i])) : (i += 1) {}
        if (i == digits_start) {
            if (i > 0 and std.mem.startsWith(u8, body[i..], "⋯")) return '.';
            return null;
        }
        if (std.mem.startsWith(u8, body[i..], " +")) return '+';
        if (std.mem.startsWith(u8, body[i..], " -")) return '-';
        return null;
    }

    /// LimitsExceeded). Visible, nunca silencio.
    fn writeLimitsNotice(self: *ThriftyApp) !void {
        self.turn_failed = true;
        try self.ensureBlankLineBefore();
        const prefix: []const u8 = if (ui_render.thrifty_theme_active) "⚠ " else "";
        const row = try std.fmt.allocPrint(self.alloc, "{s}{s}LimitsExceeded — paso máximo alcanzado; el turno se cerró{s}\n", .{
            ui_render.warning_style,
            prefix,
            ui_render.reset_style,
        });
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, row, true, .turn_cancellation);
    }

    fn writeNotice(self: *ThriftyApp, text: []const u8) !void {
        try self.ensureBlankLineBefore();
        const needs_glyph = ui_render.thrifty_theme_active and
            !std.mem.startsWith(u8, text, "✖") and
            !std.mem.startsWith(u8, text, "⚠");
        const prefix: []const u8 = if (needs_glyph) "✖ " else "";
        const row = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}{s}\n", .{ ui_render.red_style, prefix, text, ui_render.reset_style });
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, row, true, .unknown_raw);
    }

    /// Adjunta una imagen capturada: la guarda para el turno y escribe su
    /// placeholder `[Image #N]` en el composer (fx image placeholders).
    fn attachImage(self: *ThriftyApp, captured: *clipboard_image.Captured) !void {
        if (self.attached_images.items.len >= image_attachments.max_libtx_prompt_images) {
            try self.writeNotice("límite de imágenes por turno alcanzado");
            try self.paintFrame();
            return;
        }
        if (captured.bytes.len > image_attachments.max_image_bytes) {
            try self.writeNotice(image_attachments.image_too_large_notice);
            try self.paintFrame();
            return;
        }
        var total_attached_bytes: usize = captured.bytes.len;
        for (self.attached_images.items) |existing| {
            if (existing.inline_data) |d| total_attached_bytes += d.len;
        }
        if (total_attached_bytes > image_attachments.max_libtx_prompt_images_bytes) {
            try self.writeNotice("el tamaño total de imágenes excede el límite del turno (6 MB)");
            try self.paintFrame();
            return;
        }
        const id = image_attachments.allocateImageId(&self.image_counter);
        const media_type = try self.alloc.dupe(u8, captured.media_type);
        const path = try self.alloc.dupe(u8, captured.path);
        const kb = captured.bytes.len / 1024;
        try self.attached_images.append(self.alloc, .{
            .id = id,
            .path = path,
            .media_type = media_type,
            // los bytes pasan a ser propiedad del adjunto
            .inline_data = captured.bytes,
        });
        captured.bytes = &.{};
        // El aviso llega al adjuntar, no después de escribir y enviar el
        // turno completo. La solicitud sigue mostrando el placeholder y el
        // texto; sólo se omite la imagen del request.
        if (!self.modelAcceptsImages()) {
            try self.writeNotice(image_attachments.model_image_capability_unavailable_notice);
        }

        var placeholder_buf: [32]u8 = undefined;
        const placeholder = image_attachments.formatImagePlaceholder(&placeholder_buf, id) catch "[Image]";
        self.text_scalar_state = .{};
        try self.composer.insertionState().insertSlice(self.alloc, placeholder, .clear);
        self.postEditReconcile();
        if (!self.answer_writing) {
            const note = try std.fmt.allocPrint(self.alloc, "imagen adjunta {s} · {s} · {d} KB\n", .{
                placeholder,
                media_type,
                kb,
            });
            defer self.alloc.free(note);
            const styled = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}", .{
                ui_render.dim_style,
                note,
                ui_render.reset_style,
            });
            defer self.alloc.free(styled);
            try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, styled, true, .welcome);
        }
        try self.paintFrame();
    }

    fn captureClipboardImage(self: *ThriftyApp) clipboard_image.CaptureError!clipboard_image.Captured {
        if (self.opts.clipboard_capture) |capture| {
            if (self.opts.clipboard_ctx) |ctx| return capture(ctx, self.alloc);
        }
        return clipboard_image.captureFromClipboard(self.alloc);
    }

    /// `/paste` o Ctrl+V: captura la imagen del portapapeles y la adjunta.
    fn pasteImageFromClipboard(self: *ThriftyApp) !void {
        var captured = self.captureClipboardImage() catch |err| {
            try self.writeNotice(clipboard_image.clipboardErrorNotice(err));
            try self.paintFrame();
            return;
        };
        defer captured.deinit(self.alloc);
        try self.attachImage(&captured);
    }

    /// `/image <ruta>`: adjunta un archivo de imagen del disco.
    fn attachImagePath(self: *ThriftyApp, raw_path: []const u8) !void {
        const path = normalizeImagePath(self.alloc, self.opts.home, raw_path) catch {
            try self.writeNotice("no se pudo normalizar la ruta de la imagen");
            try self.paintFrame();
            return;
        };
        defer self.alloc.free(path);
        var captured = clipboard_image.loadImageFile(self.alloc, path) catch |err| {
            const msg = switch (err) {
                error.ImageTooLarge => image_attachments.image_too_large_notice,
                error.UnsupportedImage => "el archivo no es una imagen soportada (png, jpeg, gif, webp, heic)",
                error.ImageUnreadable => "no se pudo leer el archivo",
                else => image_attachments.image_preparation_failed_notice,
            };
            try self.writeNotice(msg);
            try self.paintFrame();
            return;
        };
        defer captured.deinit(self.alloc);
        try self.attachImage(&captured);
    }

    /// Imágenes cuyos placeholders `[Image #N]` aparecen en el texto enviado.
    fn imagesReferencedByText(self: *ThriftyApp, text: []const u8) ![]const types.ImageAttachment {
        var list: std.ArrayList(types.ImageAttachment) = .empty;
        defer list.deinit(self.alloc);
        for (self.attached_images.items) |image| {
            var buf: [32]u8 = undefined;
            const placeholder = image_attachments.formatImagePlaceholder(&buf, image.id) catch continue;
            if (std.mem.indexOf(u8, text, placeholder) != null) try list.append(self.alloc, image);
        }
        return try list.toOwnedSlice(self.alloc);
    }

    /// El modelo vigente acepta imágenes salvo que el catálogo diga que no.
    fn modelAcceptsImages(self: *const ThriftyApp) bool {
        const caps = self.resolvedModelCapabilities(self.current_model_name);
        return caps.image_input_support != .non_native;
    }

    /// Contenido del mensaje de usuario: texto plano o content-parts con las
    /// imágenes en base64 (formato OpenAI `image_url` con data URL).
    fn buildUserContent(
        self: *ThriftyApp,
        alloc: std.mem.Allocator,
        text: []const u8,
        images: []const types.ImageAttachment,
    ) !std.json.Value {
        const clean_text = try sanitizeToValidUtf8(alloc, text);
        if (images.len == 0) return .{ .string = clean_text };
        var parts = std.json.Array.init(alloc);
        var text_part: std.json.ObjectMap = .empty;
        try text_part.put(alloc, "type", .{ .string = "text" });
        try text_part.put(alloc, "text", .{ .string = clean_text });
        try parts.append(.{ .object = text_part });
        for (images) |image| {
            const bytes = image.inline_data orelse continue;
            const encoded_len = std.base64.standard.Encoder.calcSize(bytes.len);
            const encoded = try self.alloc.alloc(u8, encoded_len);
            defer self.alloc.free(encoded);
            _ = std.base64.standard.Encoder.encode(encoded, bytes);
            const url = try std.fmt.allocPrint(alloc, "data:{s};base64,{s}", .{ image.media_type, encoded });
            var image_obj: std.json.ObjectMap = .empty;
            try image_obj.put(alloc, "url", .{ .string = url });
            var part: std.json.ObjectMap = .empty;
            try part.put(alloc, "type", .{ .string = "image_url" });
            try part.put(alloc, "image_url", .{ .object = image_obj });
            try parts.append(.{ .object = part });
        }
        return .{ .array = parts };
    }

    /// Input que llega MIENTRAS el turno corre: los bytes imprimibles van
    /// al composer (el usuario los ve en vivo como fx), 0x03 cancela el
    /// turno y el enter queda diferido para ejecutarse al terminar.
    pub fn handleTurnInput(self: *ThriftyApp, bytes: []const u8) void {
        return self.handleTurnInputEx(bytes, true);
    }

    fn handleTurnInputEx(self: *ThriftyApp, bytes: []const u8, flush_bare_esc_immediately: bool) void {
        self.turn_input_dirty = true;
        const prev_burst = self.in_delivery_burst;
        self.in_delivery_burst = true;
        defer {
            self.in_delivery_burst = prev_burst;
            self.settlePasteDelivery() catch {};
        }
        // Lo que una sonda vencida soltó llegó antes que esto (ronda 5).
        while (self.takeProbeReleasedByte()) |released| self.feedTurnDecoded(released);
        for (bytes) |byte| self.feedTurnByte(byte);
        if (flush_bare_esc_immediately) {
            var held: [4]u8 = undefined;
            for (self.takeHeldEscapes(&held)) |b| self.feedTurnDecoded(b);
            self.resolveTurnBareEscape();
        }
        // El mensaje que se subió para editar se borró entero: lo siguiente
        // que se escriba es un mensaje nuevo y va al final de la cola.
        if (self.queue_edit_slot != null and self.composer.edit_state.input.items.len == 0) self.queue_edit_slot = null;
    }

    fn feedTurnByte(self: *ThriftyApp, byte: u8) void {
        // La respuesta de la sonda del resize no es una tecla (ver ingestByte).
        self.routeProbeByte(byte, self, feedTurnDecodedThunk) catch {};
    }

    fn feedTurnDecodedThunk(self: *ThriftyApp, byte: u8) anyerror!void {
        self.feedTurnDecoded(byte);
    }

    fn feedTurnDecoded(self: *ThriftyApp, byte: u8) void {
        const ingress = self.decoder.feed(byte, .{
            .now_ms = io_mod.milliTimestamp(),
            .paste_active = self.paste.active(),
            .cancel_pending = false,
        });
        if (ingress.interrupts_pending_text) self.text_scalar_state = .{};
        if (ingress.event) |event| self.routeTurnEvent(event) catch {};
        if (ingress.replay_byte_after_routing) |replay| self.feedTurnDecoded(replay);
    }

    fn routeTurnEvent(self: *ThriftyApp, event: input_action.TerminalInputEvent) anyerror!void {
        switch (event) {
            .paste_byte => |byte| try self.ingestPasteByte(byte),
            .raw => |raw| {
                if (raw.byte == 0x03) return self.turnCtrlC();
                if (try self.queueSelectionByte(raw.byte)) return;
                if (raw.byte == '\r' or raw.byte == '\n') return self.enqueueSteeringFromComposer();
                return self.routeEvent(event);
            },
            .action => |decoded| switch (decoded.action) {
                .escape => {
                    if (self.detail.open) {
                        self.closeCommandDetail();
                        try self.paintFrame();
                    } else if (self.session_picker.open) {
                        try self.closeSessionPicker();
                    } else if (self.filePickerActive()) {
                        self.file_picker.dismissed = true;
                        self.file_picker.results.clearRetainingCapacity();
                        self.text_scalar_state = .{};
                    } else if (self.model_picker.open) {
                        self.closeModelPicker();
                    } else if (self.slashMenuActive()) {
                        self.composer.picker.dismissInlinePicker(.slash);
                        self.text_scalar_state = .{};
                    } else if (self.queue_selected != null) {
                        // Esc sale de la cola igual que cierra un menú: el
                        // turno sigue. El siguiente Esc sí lo corta.
                        self.queue_selected = null;
                    } else {
                        self.requestAbort();
                    }
                },
                .remapped_byte => |byte| {
                    if (byte == 0x03) return self.turnCtrlC();
                    if (try self.queueSelectionByte(byte)) return;
                    if (byte == '\r' or byte == '\n') return self.enqueueSteeringFromComposer();
                    if (escape_parser.controlByteFeatureAction(byte) != null) return;
                    return self.routeEvent(.{
                        .raw = .{ .byte = byte, .composer_shortcut = shortcuts.fromControlByte(byte) },
                    });
                },
                .paste_start => {
                    // Lo pegado va al composer: el foco sale de la cola.
                    self.queue_selected = null;
                    self.paste.begin(
                        .composer,
                        paste_framing.default_input_limits.forOwner(.composer),
                    );
                },
                .toggle_full_transcript => try self.toggleCommandDetail(),
                .toggle_permission_mode,
                .open_all_sessions,
                .open_model_catalog,
                .mouse_wheel,
                .mouse_pointer,
                .ignore,
                => {},
                // ↑ con el composer vacío sube a la cola; dentro de ella, ↑↓
                // eligen y ↓ en el último vuelve al composer.
                .history_up, .cursor_up => {
                    if (!self.queueSelectPrevious()) try self.applyAction(decoded.action);
                },
                .history_down, .cursor_down => {
                    if (!self.queueSelectNext()) try self.applyAction(decoded.action);
                },
                .delete_next => {
                    if (self.queue_selected != null) self.queueDropSelected() else try self.applyAction(decoded.action);
                },
                else => {
                    // Cualquier otra tecla es del composer: el foco vuelve a él.
                    self.queue_selected = null;
                    try self.applyAction(decoded.action);
                },
            },
        }
    }

    // ---------- cola: elegir, editar y quitar lo encolado ----------

    /// Un menú o visor que usa las flechas está abierto: la cola no las toma.
    fn queueKeysTaken(self: *ThriftyApp) bool {
        return self.detail.open or self.session_picker.open or self.filePickerActive() or
            self.model_picker.open or self.slashMenuActive();
    }

    /// ↑ durante el turno. true = la tecla era de la cola.
    fn queueSelectPrevious(self: *ThriftyApp) bool {
        const count = self.steering_queue.items.len;
        if (count == 0 or self.queueKeysTaken()) return false;
        if (self.queue_selected) |index| {
            self.queue_selected = @min(index, count - 1) -| 1;
            return true;
        }
        // Con un borrador en el composer, ↑ sigue siendo del composer.
        if (self.composer.edit_state.input.items.len > 0) return false;
        self.queue_selected = count - 1;
        return true;
    }

    /// ↓ durante el turno. true = la tecla era de la cola.
    fn queueSelectNext(self: *ThriftyApp) bool {
        const index = self.queue_selected orelse return false;
        self.queue_selected = if (index + 1 < self.steering_queue.items.len) index + 1 else null;
        return true;
    }

    /// Una tecla suelta con un mensaje de la cola elegido: Enter lo sube al
    /// composer, Backspace lo quita y cualquier otra devuelve el foco al
    /// composer (y sigue su camino). true = la tecla se consumió aquí.
    fn queueSelectionByte(self: *ThriftyApp, byte: u8) !bool {
        if (self.queue_selected == null) return false;
        if (byte == '\r' or byte == '\n') {
            try self.queueEditSelected();
            return true;
        }
        if (byte == 0x7f or byte == 0x08) {
            self.queueDropSelected();
            return true;
        }
        self.queue_selected = null;
        return false;
    }

    /// El mensaje elegido sale de la cola y sube al composer. Enter lo
    /// devuelve a su lugar; vaciar el composer lo descarta.
    fn queueEditSelected(self: *ThriftyApp) !void {
        const index = self.queue_selected orelse return;
        self.queue_selected = null;
        if (index >= self.steering_queue.items.len) return;
        try self.composer.edit_state.setText(self.alloc, self.steering_queue.items[index]);
        const text = self.steering_queue.orderedRemove(index);
        self.alloc.free(text);
        self.queue_edit_slot = index;
        self.composer.composer_history.resetNavigation(self.alloc);
        self.queueSettle();
    }

    /// Quita de la cola el mensaje elegido; el foco pasa al vecino.
    fn queueDropSelected(self: *ThriftyApp) void {
        const index = self.queue_selected orelse return;
        if (index >= self.steering_queue.items.len) {
            self.queue_selected = null;
            return;
        }
        const text = self.steering_queue.orderedRemove(index);
        self.alloc.free(text);
        if (self.queue_edit_slot) |slot| {
            if (slot > index) self.queue_edit_slot = slot - 1;
        }
        const count = self.steering_queue.items.len;
        self.queue_selected = if (count == 0) null else @min(index, count - 1);
        self.queueSettle();
    }

    /// Estado de la cola coherente con lo que queda en ella. Se llama tras
    /// cada cambio de la cola.
    fn queueSettle(self: *ThriftyApp) void {
        const count = self.steering_queue.items.len;
        self.queue_for_model = self.queueHasModelMessage();
        if (self.queue_selected) |index| {
            if (index >= count) self.queue_selected = if (count == 0) null else count - 1;
        }
        // «Enviar ya» se pidió para lo que había: sin nada para el modelo no
        // queda pendiente para el próximo mensaje.
        if (self.queue_send_now and !self.queue_for_model) self.queue_send_now = false;
    }

    /// La cola entera vuelve al composer, delante del borrador (lo mismo que
    /// hace Esc): un mensaje por párrafo, en su orden.
    fn queueReturnToComposer(self: *ThriftyApp) void {
        self.queue_selected = null;
        self.queue_edit_slot = null;
        self.queue_send_now = false;
        if (self.steering_queue.items.len == 0) return;
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(self.alloc);
        for (self.steering_queue.items, 0..) |msg, i| {
            if (i > 0) joined.appendSlice(self.alloc, "\n\n") catch return;
            joined.appendSlice(self.alloc, msg) catch return;
        }
        const draft = self.composer.edit_state.input.items;
        if (draft.len > 0) {
            joined.appendSlice(self.alloc, "\n\n") catch return;
            joined.appendSlice(self.alloc, draft) catch return;
        }
        self.composer.edit_state.setText(self.alloc, joined.items) catch return;
        for (self.steering_queue.items) |msg| self.alloc.free(msg);
        self.steering_queue.clearRetainingCapacity();
        self.queueSettle();
    }

    /// Cierre del turno: la selección y el «enviar ya» eran de ese turno. Si
    /// el turno no terminó (error, límite), lo encolado no sale solo: cada
    /// mensaje se quemaría contra el mismo fallo.
    fn settleQueueAfterTurn(self: *ThriftyApp) void {
        self.queue_selected = null;
        self.queue_send_now = false;
        const failed = self.turn_failed;
        self.turn_failed = false;
        const count = self.steering_queue.items.len;
        if (!failed or count == 0) return;
        self.queueReturnToComposer();
        const note = std.fmt.allocPrint(
            self.alloc,
            "cola: el turno no terminó · {s} al composer; Enter {s}",
            .{
                if (count == 1) "el mensaje encolado volvió" else "los mensajes encolados volvieron",
                if (count == 1) "lo envía" else "los envía juntos",
            },
        ) catch return;
        defer self.alloc.free(note);
        self.writeInfo(note) catch {};
    }

    /// Mensaje de la cola elegido con ↑ (contratos/tests).
    pub fn queueSelectedForTesting(self: *const ThriftyApp) ?usize {
        return self.queue_selected;
    }

    /// Texto de un mensaje de la cola (contratos/tests).
    pub fn queuedTextForTesting(self: *const ThriftyApp, index: usize) []const u8 {
        return self.steering_queue.items[index];
    }

    /// «Enviar ya» pedido y todavía sin entregar (contratos/tests).
    pub fn queueSendNowForTesting(self: *const ThriftyApp) bool {
        return self.queue_send_now;
    }

    fn turnCtrlC(self: *ThriftyApp) void {
        // El primer Ctrl+C corta el trabajo en vuelo; sólo el segundo (dentro
        // de la ventana) cierra Thrifty. Antes el primero quedaba en un aviso
        // falso y no cancelaba nada.
        const now = io_mod.milliTimestamp();
        const armed_at = self.cancel_armed_at_ms orelse now - 100_000;
        if (!self.cancel_armed) {
            self.cancel_armed = true;
            self.cancel_armed_at_ms = now;
            self.requestAbort();
            const row = std.fmt.allocPrint(
                self.alloc,
                "{s}cancelled · press ctrl+c again to exit Thrifty{s}\n",
                .{ ui_render.dim_style, ui_render.reset_style },
            ) catch return;
            defer self.alloc.free(row);
            self.shell.writeTranscriptClassified(self.alloc, &self.metrics, row, true, .turn_cancellation) catch {};
        } else if (now - armed_at <= 3_000) {
            self.requestAbort();
            self.requestExit();
        } else {
            self.cancel_armed_at_ms = now;
            self.requestAbort();
        }
    }

    fn enqueueSteeringFromComposer(self: *ThriftyApp) anyerror!void {
        if (self.filePickerActive()) return self.insertFileSelection();
        if (self.slashMenuActive()) {
            // Enter con el menú abierto completa el comando. Si ya estaba
            // completo no hay nada que completar: se encola, como en reposo
            // se envía (antes Enter no hacía nada hasta cerrar el menú con Esc).
            const before = try self.alloc.dupe(u8, self.composer.edit_state.input.items);
            defer self.alloc.free(before);
            try self.completeSlashSelection();
            if (!std.mem.eql(u8, before, self.composer.edit_state.input.items)) return;
        }
        if (self.composer.lineContinuationState().replaceBackslashBeforeCursorWithNewline(self.alloc)) return;

        const text = self.composer.edit_state.input.items;
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) {
            // Enter con el composer vacío y algo encolado para el modelo:
            // «enviar ya». Entra en el siguiente paso del turno en curso (y
            // corta la respuesta que el modelo esté generando) en vez de
            // esperar a que el turno termine. Sólo con el composer vacío de
            // verdad: unos espacios se limpian y nada más.
            if (text.len == 0 and self.hasSteeringForModel()) self.queue_send_now = true;
            try self.composer.edit_state.setText(self.alloc, "");
            return;
        }
        if (std.mem.eql(u8, trimmed, "/quit") or std.mem.eql(u8, trimmed, "/exit")) {
            try self.composer.edit_state.setText(self.alloc, "");
            self.requestAbort();
            self.requestExit();
            return;
        }

        var resolved = text;
        var allocated = false;
        defer if (allocated) self.alloc.free(resolved);
        if (trimmed.len > 1 and trimmed[0] == '/') {
            if (command_specs.nthSlashCompletion(self.slash_registry, trimmed, 0)) |completion| {
                resolved = self.alloc.dupe(u8, completion) catch text;
                if (resolved.ptr != text.ptr) allocated = true;
            }
        }
        const owned = try self.alloc.dupe(u8, resolved);
        // Un mensaje que se subió al composer para editarlo vuelve a su
        // lugar; uno nuevo va al final.
        const count = self.steering_queue.items.len;
        const slot = if (self.queue_edit_slot) |edit_slot| @min(edit_slot, count) else count;
        self.queue_edit_slot = null;
        self.steering_queue.insert(self.alloc, slot, owned) catch |err| {
            self.alloc.free(owned);
            return err;
        };
        self.queueSettle();
        try self.composer.edit_state.setText(self.alloc, "");
        self.composer.composer_history.resetNavigation(self.alloc);
    }

    fn resolveTurnBareEscape(self: *ThriftyApp) void {
        if (self.paste.active() or !escape_parser.isBareEscapeStage(self.decoder.stage)) return;
        const ingress = self.decoder.flush(io_mod.milliTimestamp(), 0, false);
        if (ingress.event) |event| self.routeTurnEvent(event) catch {};
        if (ingress.replay_byte_after_routing) |replay| self.feedTurnByte(replay);
    }

    /// Esc (o Ctrl+C confirmado) con el turno en vuelo: corta YA. La bandera
    /// del InterruptBuffer llega al request HTTP (se cancela en vuelo) y al
    /// comando (SIGTERM/SIGKILL al grupo). Lo que estaba en la cola de
    /// steering vuelve al composer, delante del borrador (pi/maka): Esc
    /// significa "para", no "manda lo siguiente".
    fn requestAbort(self: *ThriftyApp) void {
        self.cancel_requested = true;
        self.ib.abort.store(true, .release);
        self.queueReturnToComposer();
    }

    /// Mensajes en la cola de steering (contratos/tests).
    pub fn steeringCountForTesting(self: *const ThriftyApp) usize {
        return self.steering_queue.items.len;
    }

    /// true si llegó Ctrl+C / Esc durante el turno. Con hook inyectado lo
    /// consulta; si no, sondea fd 0 sin bloquear (poll timeout 0) y el
    /// input capturado alimenta handleTurnInputEx (nada se descarta ni bloquea).
    fn pollCancelled(self: *ThriftyApp) bool {
        if (self.cancel_requested) return true;
        const now_ms = io_mod.milliTimestamp();
        self.input_checked_at_ms = now_ms;
        // Resuelve ESC retenidos por las sondas o por el decoder cuando ya venció
        // su ventana de `idle_escape_timeout_ms`, sin dormir 30 ms en el hilo UI.
        if (now_ms - self.probe_byte_at_ms >= idle_escape_timeout_ms) {
            var held: [4]u8 = undefined;
            const escapes = self.takeHeldEscapes(&held);
            if (escapes.len > 0) {
                for (escapes) |b| self.feedTurnDecoded(b);
                self.turn_input_dirty = true;
            }
        }
        if (self.decoder.stage != 0 and !self.paste.active()) {
            const ingress = self.decoder.flush(now_ms, idle_escape_timeout_ms, false);
            if (ingress.event) |event| {
                self.routeTurnEvent(event) catch {};
                self.turn_input_dirty = true;
            }
            if (ingress.replay_byte_after_routing) |replay| {
                self.feedTurnDecoded(replay);
                self.turn_input_dirty = true;
            }
        }
        if (self.hasProbeReleased()) self.handleTurnInputEx("", false);
        if (self.cancel_requested) return true;
        if (self.opts.cancel_hook) |h| {
            if (self.opts.cancel_ctx) |ctx| {
                if (h(ctx)) self.requestAbort();
            }
            return self.cancel_requested;
        }
        var fds = [_]std.posix.pollfd{.{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, 0) catch return false;
        if (n == 0) return self.cancel_requested;
        if ((fds[0].revents & std.posix.POLL.HUP) != 0 and (fds[0].revents & std.posix.POLL.IN) == 0) {
            self.requestAbort();
            self.requestExit();
            return true;
        }
        var buf: [4 * 1024]u8 = undefined;
        while (true) {
            const got = std.posix.read(0, &buf) catch return self.cancel_requested;
            if (got == 0) {
                if ((fds[0].revents & std.posix.POLL.HUP) != 0 or std.c.isatty(0) != 0) {
                    self.requestAbort();
                    self.requestExit();
                    return true;
                }
                return self.cancel_requested;
            }
            self.handleTurnInputEx(buf[0..got], false);
            if (got < buf.len) break;
            const more = std.posix.poll(&fds, 0) catch break;
            if (more == 0) break;
        }
        return self.cancel_requested;
    }

    /// Notice de cancelación con la gramática exacta de fx
    /// (lifecycleTerminalLine .cancelled): "■ Cancelled · What should Thrifty do
    /// differently?" en warning_style, class turn_cancellation.
    fn writeCancellationNotice(self: *ThriftyApp) !void {
        try self.ensureBlankLineBefore();
        const row = try std.fmt.allocPrint(self.alloc, "{s}■ Cancelled · What should Thrifty do differently?{s}\n", .{
            ui_render.warning_style,
            ui_render.reset_style,
        });
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, row, true, .turn_cancellation);
    }

    fn appendTurnAbortedMarker(self: *ThriftyApp) !void {
        if (self.messages.items.len > 0) {
            const last = self.messages.items[self.messages.items.len - 1];
            if (session_history.isUserTurn(last) == false) {
                if (last == .object) {
                    if (last.object.get("extra")) |extra| {
                        if (extra == .object and extra.object.get("interrupt_type") != null) return;
                    }
                }
            }
        }
        const conv_alloc = try self.conversationAlloc();
        var extra: std.json.ObjectMap = .empty;
        try extra.put(conv_alloc, "interrupt_type", .{ .string = "UserInterruption" });
        var marker: std.json.ObjectMap = .empty;
        try marker.put(conv_alloc, "role", .{ .string = "user" });
        try marker.put(conv_alloc, "content", .{ .string = turn_aborted_context });
        try marker.put(conv_alloc, "extra", .{ .object = extra });
        try self.messages.append(self.alloc, .{ .object = marker });
    }

    /// Tokens acumulados (in, out) de toda la conversación: suma de
    /// Totales de tokens de la sesión, tal como el badge del footer los
    /// publica (CONTRATO_CACHE_TOKENS; mecanismo de Maka `usageTokenSplit`,
    /// portado al fork tx de fx):
    ///   - `prompt` es la entrada TOTAL facturada, incluye lo cacheado;
    ///   - `cached` es lo que sirvió el cache, TAL CUAL lo reportó el
    ///     proveedor (sin clampear al prompt);
    ///   - `cache_miss` es el miss declarado, piso de la banda uncached.
    /// Sin campos de cache el badge deja toda la entrada en la banda
    /// uncached, que es lo que el proveedor cobró.
    pub const TokenTotals = struct {
        prompt: u64 = 0,
        completion: u64 = 0,
        cached: u64 = 0,
        cache_miss: u64 = 0,
        /// Escrituras de cache (Claude vía cliproxy, Responses): parte de la
        /// entrada no cacheada que se publica en su propia banda.
        cache_write: u64 = 0,

        /// Entrada fresca sin las escrituras.
        pub fn fresh(self: TokenTotals) u64 {
            return self.uncached() -| self.cache_write;
        }

        pub fn add(self: *TokenTotals, other: TokenTotals) void {
            self.prompt +|= other.prompt;
            self.completion +|= other.completion;
            self.cached +|= other.cached;
            self.cache_miss +|= other.cache_miss;
            self.cache_write +|= other.cache_write;
        }

        /// Entrada fresca publicada: `max(input - cached, cache_miss, 0)`,
        /// igual que Maka (`usageTokenSplit`). El residual cubre a los
        /// proveedores que sólo reportan el cache; el miss queda de piso para
        /// los registros que lo declararon sin total de prompt.
        pub fn uncached(self: TokenTotals) u64 {
            return @max(self.prompt -| self.cached, self.cache_miss);
        }

        /// Porcentaje cacheado de lo publicado: `cached / (cached + uncached)`,
        /// redondeado al alza en el empate medio y, como en DSH, un hit
        /// parcial nunca es 100 (PLAN_PARIDAD_CACHE_DSH T1). Sin entrada no
        /// hay tasa: una tasa sobre nada no es cero, es desconocida (Maka).
        pub fn hitPercent(self: TokenTotals) ?u8 {
            // u64.max + u64.max desborda; u128 deja el porcentaje en rango
            // aunque una sesión vieja traiga contadores saturados.
            const total: u128 = @as(u128, self.cached) + self.uncached();
            if (total == 0) return null;
            const units: u128 = (@as(u128, self.cached) * 200 + total) / (total * 2);
            if (units >= 100 and self.uncached() > 0) return 99;
            return @intCast(@min(units, 100));
        }

        /// Denominador del hit: lo cacheado más lo que no lo fue.
        pub fn inputTotal(self: TokenTotals) u64 {
            return self.cached +| self.uncached();
        }

        /// Texto del hit con el formateador de DSH (sin `%`), o null.
        pub fn hitText(self: TokenTotals, buf: []u8, decimals: cache_meter.Decimals) ?[]const u8 {
            return cache_meter.hitPercentText(buf, @min(self.cached, self.inputTotal()), self.inputTotal(), decimals);
        }
    };

    /// Uso de UN mensaje facturado, o null si no trae ninguna métrica: el
    /// prompt del usuario, las observaciones de bash y el system prompt viajan
    /// sin `extra`. El uso viaja en el mensaje que devolvió la llamada, no en
    /// un rol: en el camino FormatError ese mensaje lleva rol `user`.
    fn usageOf(msg: std.json.Value) ?TokenTotals {
        if (msg != .object) return null;
        const extra = msg.object.get("extra") orelse return null;
        if (extra != .object) return null;
        // Respuesta sin `usage`: sus ceros no son una medición (T7).
        if (extra.object.get("usage_missing")) |flag| {
            if (flag == .bool and flag.bool) return null;
        }
        const has = extra.object.get("prompt_tokens") != null or
            extra.object.get("completion_tokens") != null or
            extra.object.get("cached_tokens") != null or
            extra.object.get("cache_miss_tokens") != null;
        if (!has) return null;
        var out = TokenTotals{};
        if (extra.object.get("prompt_tokens")) |v| {
            if (v == .integer and v.integer > 0) out.prompt = @intCast(v.integer);
        }
        if (extra.object.get("completion_tokens")) |v| {
            if (v == .integer and v.integer > 0) out.completion = @intCast(v.integer);
        }
        if (extra.object.get("cached_tokens")) |v| {
            if (v == .integer and v.integer > 0) out.cached = @intCast(v.integer);
        }
        if (extra.object.get("cache_miss_tokens")) |v| {
            if (v == .integer and v.integer > 0) out.cache_miss = @intCast(v.integer);
        }
        if (extra.object.get("cache_write_tokens")) |v| {
            if (v == .integer and v.integer > 0) out.cache_write = @intCast(v.integer);
        }
        return out;
    }

    /// ¿El mensaje es una llamada facturada? Lleva uso medido, o el
    /// marcador de uso faltante, o un costo explícito.
    fn isBilledCall(msg: std.json.Value) bool {
        if (msg != .object) return false;
        const extra = msg.object.get("extra") orelse return false;
        if (extra != .object) return false;
        for ([_][]const u8{ "prompt_tokens", "completion_tokens", "cached_tokens", "cache_miss_tokens", "usage_missing" }) |key| {
            if (extra.object.get(key) != null) return true;
        }
        if (extra.object.get("cost")) |cost| return cost == .float and cost.float > 0;
        return false;
    }

    fn usageMissing(msg: std.json.Value) bool {
        if (msg != .object) return false;
        const extra = msg.object.get("extra") orelse return false;
        if (extra != .object) return false;
        const flag = extra.object.get("usage_missing") orelse return false;
        return flag == .bool and flag.bool;
    }

    fn auxKind(record: std.json.Value) []const u8 {
        if (record != .object) return "";
        const kind = record.object.get("kind") orelse return "";
        return if (kind == .string) kind.string else "";
    }

    fn extraString(msg: std.json.Value, key: []const u8) []const u8 {
        if (msg != .object) return "";
        const extra = msg.object.get("extra") orelse return "";
        if (extra != .object) return "";
        const v = extra.object.get(key) orelse return "";
        return if (v == .string) v.string else "";
    }

    fn extraFloat(msg: std.json.Value, key: []const u8) ?f64 {
        if (msg != .object) return null;
        const extra = msg.object.get("extra") orelse return null;
        if (extra != .object) return null;
        const v = extra.object.get(key) orelse return null;
        return switch (v) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => null,
        };
    }

    /// Registra una llamada de resumen de compactación: su costo como
    /// siempre (`registerMsgCost`) y además su uso, que antes se perdía y no
    /// entraba al badge, a `/usage` ni a la serie (T5).
    fn registerSummaryCall(self: *ThriftyApp, msg: std.json.Value) void {
        self.registerMsgCost(msg);
        self.recordAux("summary", msg) catch {};
    }

    /// Registra una llamada cortada (Esc o steering) sin inventar tokens:
    /// si el proveedor la cobró no se sabe (T12).
    fn registerAbortedCall(self: *ThriftyApp, reason: []const u8) void {
        const conv_alloc = self.conversationAlloc() catch return;
        var extra: std.json.ObjectMap = .empty;
        extra.put(conv_alloc, "reason", .{ .string = reason }) catch return;
        extra.put(conv_alloc, "timestamp", .{ .float = fsutil.nowF64() }) catch return;
        const model = conv_alloc.dupe(u8, self.current_model_name) catch return;
        extra.put(conv_alloc, "model", .{ .string = model }) catch return;
        self.appendAux("aborted", extra) catch {};
    }

    /// Agrega un registro auxiliar con `extra` ya armado (pasa a ser suyo).
    fn appendAux(self: *ThriftyApp, kind: []const u8, extra: std.json.ObjectMap) !void {
        const conv_alloc = try self.conversationAlloc();
        var record: std.json.ObjectMap = .empty;
        try record.put(conv_alloc, "kind", .{ .string = kind });
        try record.put(conv_alloc, "at", .{ .integer = @intCast(self.messages.items.len) });
        try record.put(conv_alloc, "extra", .{ .object = extra });
        try self.aux_calls.append(self.alloc, .{ .object = record });
        self.aux_dirty = true;
    }

    fn recordAux(self: *ThriftyApp, kind: []const u8, msg: std.json.Value) !void {
        const conv_alloc = try self.conversationAlloc();
        var extra: std.json.ObjectMap = .empty;
        if (msg == .object) {
            if (msg.object.get("extra")) |x| {
                if (x == .object) {
                    var it = x.object.iterator();
                    while (it.next()) |e| {
                        // La respuesta entera y las acciones no hacen falta
                        // para medir; el resto de claves de uso, sí.
                        if (std.mem.eql(u8, e.key_ptr.*, "response") or std.mem.eql(u8, e.key_ptr.*, "actions") or
                            std.mem.eql(u8, e.key_ptr.*, "raw_content")) continue;
                        try extra.put(conv_alloc, try conv_alloc.dupe(u8, e.key_ptr.*), try serialize_mod.deepCopy(conv_alloc, e.value_ptr.*));
                    }
                }
            }
        }
        if (extra.get("timestamp") == null) try extra.put(conv_alloc, "timestamp", .{ .float = fsutil.nowF64() });
        try self.appendAux(kind, extra);
    }

    /// Totales de las llamadas de resumen de la sesión.
    pub fn summaryTokens(self: *const ThriftyApp) struct { totals: TokenTotals, calls: usize } {
        var out = TokenTotals{};
        var calls: usize = 0;
        for (self.aux_calls.items) |record| {
            if (!std.mem.eql(u8, auxKind(record), "summary")) continue;
            calls += 1;
            if (usageOf(record)) |u| out.add(u);
        }
        return .{ .totals = out, .calls = calls };
    }

    pub fn abortedCallCount(self: *const ThriftyApp) usize {
        var n: usize = 0;
        for (self.aux_calls.items) |record| {
            if (std.mem.eql(u8, auxKind(record), "aborted")) n += 1;
        }
        return n;
    }

    /// Llamadas facturadas que llegaron sin `usage`.
    pub fn missingUsageCount(self: *const ThriftyApp) usize {
        var n: usize = 0;
        for (self.messages.items) |m| {
            if (usageMissing(m)) n += 1;
        }
        for (self.aux_calls.items) |record| {
            if (usageMissing(record)) n += 1;
        }
        return n;
    }

    /// Llamadas facturadas reales (mensajes + resúmenes): lo que `/usage`
    /// publica como «N calls» también después de `-c` (T6).
    pub fn billedCallCount(self: *const ThriftyApp) usize {
        var n: usize = 0;
        for (self.messages.items) |m| {
            if (isBilledCall(m)) n += 1;
        }
        for (self.aux_calls.items) |record| {
            if (std.mem.eql(u8, auxKind(record), "summary")) n += 1;
        }
        return n;
    }

    /// Totales de las llamadas del turno en curso (o del último), incluidos
    /// sus resúmenes de compactación.
    pub fn turnTokens(self: *const ThriftyApp) struct { totals: TokenTotals, calls: usize } {
        var out = TokenTotals{};
        var calls: usize = 0;
        const start = @min(self.turn_msg_start, self.messages.items.len);
        for (self.messages.items[start..]) |m| {
            if (!isBilledCall(m)) continue;
            calls += 1;
            if (usageOf(m)) |u| out.add(u);
        }
        const aux_start = @min(self.turn_aux_start, self.aux_calls.items.len);
        for (self.aux_calls.items[aux_start..]) |record| {
            if (!std.mem.eql(u8, auxKind(record), "summary")) continue;
            calls += 1;
            if (usageOf(record)) |u| out.add(u);
        }
        return .{ .totals = out, .calls = calls };
    }

    /// Las llamadas de la sesión en orden, vistas por el medidor de cache
    /// (mensajes y resúmenes intercalados por su posición). `alloc` es dueño.
    pub fn meterCalls(self: *const ThriftyApp, alloc: std.mem.Allocator) ![]cache_meter.Call {
        var out: std.ArrayList(cache_meter.Call) = .empty;
        errdefer out.deinit(alloc);
        const compacted_at: ?usize = if (self.compaction_state.active()) self.compaction_state.messages_at_compaction else null;
        var aux_i: usize = 0;
        var pending_compaction = false;
        for (self.messages.items, 0..) |m, i| {
            while (aux_i < self.aux_calls.items.len) : (aux_i += 1) {
                const record = self.aux_calls.items[aux_i];
                if (auxAt(record) > i) break;
                if (!std.mem.eql(u8, auxKind(record), "summary")) continue;
                if (usageOf(record)) |u| try out.append(alloc, callOf(u, record, true, false));
                pending_compaction = true;
            }
            if (compacted_at) |cut| {
                if (i == cut) pending_compaction = true;
            }
            const u = usageOf(m) orelse continue;
            try out.append(alloc, callOf(u, m, false, pending_compaction));
            pending_compaction = false;
        }
        while (aux_i < self.aux_calls.items.len) : (aux_i += 1) {
            const record = self.aux_calls.items[aux_i];
            if (!std.mem.eql(u8, auxKind(record), "summary")) continue;
            if (usageOf(record)) |u| try out.append(alloc, callOf(u, record, true, false));
        }
        return out.toOwnedSlice(alloc);
    }

    fn auxAt(record: std.json.Value) usize {
        if (record != .object) return 0;
        const v = record.object.get("at") orelse return 0;
        return if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0;
    }

    /// La tarjeta de `/usage`: la banda de cache de la sesión y la de la
    /// ÚLTIMA llamada facturada (el badge sólo promedia la sesión; después de
    /// compactar hace falta ver si ESA petición pegó al cache), la serie, y
    /// lo que el medidor de DSH separa: resúmenes, llamadas sin `usage`,
    /// abortadas, uncached por llamada y las llamadas frías con su motivo.
    pub fn usageCardText(self: *const ThriftyApp, alloc: std.mem.Allocator) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const cum = self.cumulativeTokens();
        const fresh = cum.uncached();
        var in_buf: [16]u8 = undefined;
        var out_buf: [16]u8 = undefined;
        var cached_buf: [16]u8 = undefined;
        var fresh_buf: [16]u8 = undefined;
        var write_buf: [16]u8 = undefined;
        var pct_buf: [64]u8 = undefined;
        var last_prompt_buf: [16]u8 = undefined;
        var last_completion_buf: [16]u8 = undefined;
        var last_cached_buf: [16]u8 = undefined;
        var last_pct_buf: [64]u8 = undefined;

        var cache_line: []const u8 = "";
        if (cum.cached + fresh > 0) {
            const write_seg = if (cum.cache_write > 0)
                try std.fmt.allocPrint(a, " · write {s}", .{ui_render.compactTokenCount(cum.cache_write, &write_buf)})
            else
                "";
            const total_hit_in = cum.cached + fresh;
            const hit_pct = if (total_hit_in > 0) (cum.cached *| 100) / total_hit_in else 0;
            const hit_style: []const u8 = if (hit_pct >= 70)
                ui_render.green_style
            else if (hit_pct >= 35)
                ui_render.warning_style
            else
                ui_render.red_style;
            const filled_blocks: usize = @intCast(@min((hit_pct + 5) / 10, 10));
            var bar_buf: [64]u8 = undefined;
            var bar_len: usize = 0;
            for (0..filled_blocks) |_| {
                const glyph = "█";
                @memcpy(bar_buf[bar_len .. bar_len + glyph.len], glyph);
                bar_len += glyph.len;
            }
            const filled_str = bar_buf[0..bar_len];
            var empty_buf: [64]u8 = undefined;
            var empty_len: usize = 0;
            for (0..(10 - filled_blocks)) |_| {
                const glyph = "░";
                @memcpy(empty_buf[empty_len .. empty_len + glyph.len], glyph);
                empty_len += glyph.len;
            }
            const empty_str = empty_buf[0..empty_len];

            cache_line = try std.fmt.allocPrint(a, "  {s}cached {s} {s} · fresh {s}{s}{s}  {s}{s}{s}{s}{s}\n", .{
                hit_style,
                ui_render.compactTokenCount(cum.cached, &cached_buf),
                pctText(&pct_buf, cum.hitText(pct_buf[32..], .whole)),
                ui_render.compactTokenCount(if (cum.cache_write > 0) cum.fresh() else fresh, &fresh_buf),
                write_seg,
                ui_render.reset_style,
                hit_style,
                filled_str,
                ui_render.dim_style,
                empty_str,
                ui_render.reset_style,
            });
        }

        var last_line: []const u8 = "";
        if (self.lastCallTokens()) |last| {
            last_line = try std.fmt.allocPrint(a, "  {s}last call ↑{s} ↓{s} · cached {s} {s}{s}\n", .{
                ui_render.hint_style,
                ui_render.compactTokenCount(last.prompt, &last_prompt_buf),
                ui_render.compactTokenCount(last.completion, &last_completion_buf),
                ui_render.compactTokenCount(last.cached, &last_cached_buf),
                pctText(&last_pct_buf, last.hitText(last_pct_buf[32..], .whole)),
                ui_render.reset_style,
            });
        }

        // Serie histórica: cuándo empezó a pegar el cache y si se sostuvo.
        // Se deriva del historial, no de una consulta nueva: cero riesgo de
        // prefijo y cero llamadas de más. Las cubetas ponderan por tokens.
        var series_line: []const u8 = "";
        var samples: std.ArrayList(usage_series.Sample) = .empty;
        for (self.messages.items) |m| {
            const u = usageOf(m) orelse continue;
            if (u.inputTotal() == 0) continue;
            try samples.append(a, .{ .cached = @min(u.cached, u.inputTotal()), .total = u.inputTotal() });
        }
        if (samples.items.len > 0) {
            const spark = try usage_series.sparklineWeighted(a, samples.items, usage_series.max_samples_default);
            var first_buf: [64]u8 = undefined;
            var last_buf: [64]u8 = undefined;
            const s0 = samples.items[0];
            const sn = samples.items[samples.items.len - 1];
            const first = pctText(&first_buf, cache_meter.hitPercentText(first_buf[32..], s0.cached, s0.total, .whole));
            const last = pctText(&last_buf, cache_meter.hitPercentText(last_buf[32..], sn.cached, sn.total, .whole));
            series_line = if (std.mem.eql(u8, first, last))
                try std.fmt.allocPrint(a, "  {s}cache hit {s} {s}{s}\n", .{ ui_render.tag_style, spark, first, ui_render.reset_style })
            else
                try std.fmt.allocPrint(a, "  {s}cache hit {s} {s}→{s}{s}\n", .{ ui_render.tag_style, spark, first, last, ui_render.reset_style });
        }

        var extra_lines: std.ArrayList(u8) = .empty;
        const summaries = self.summaryTokens();
        if (summaries.calls > 0) {
            var sp_buf: [16]u8 = undefined;
            var sc_buf: [16]u8 = undefined;
            var spct_buf: [64]u8 = undefined;
            try extra_lines.print(a, "  {s}summary ×{d} · ↑{s} · cached {s} {s}{s}\n", .{
                ui_render.user_card_accent_style,
                summaries.calls,
                ui_render.compactTokenCount(summaries.totals.prompt, &sp_buf),
                ui_render.compactTokenCount(summaries.totals.cached, &sc_buf),
                pctText(&spct_buf, summaries.totals.hitText(spct_buf[32..], .whole)),
                ui_render.reset_style,
            });
        }
        const measured = blk: {
            var n: usize = 0;
            for (self.messages.items) |m| {
                if (usageOf(m) != null) n += 1;
            }
            break :blk n + summaries.calls;
        };
        if (measured > 0 and cum.inputTotal() > 0) {
            var per_buf: [16]u8 = undefined;
            try extra_lines.print(a, "  {s}uncached/call {s}{s}\n", .{
                ui_render.dim_style,
                ui_render.compactTokenCount(cum.uncached() / measured, &per_buf),
                ui_render.reset_style,
            });
        }
        const missing = self.missingUsageCount();
        if (missing > 0) try extra_lines.print(a, "  {s}{d} {s} sin usage (no entran al hit){s}\n", .{
            ui_render.warning_style,
            missing,
            if (missing == 1) "llamada" else "llamadas",
            ui_render.reset_style,
        });
        const aborted = self.abortedCallCount();
        if (aborted > 0) try extra_lines.print(a, "  {s}{d} {s} (Esc/steering, uso desconocido){s}\n", .{
            ui_render.red_style,
            aborted,
            if (aborted == 1) "abortada" else "abortadas",
            ui_render.reset_style,
        });

        // Llamadas frías: las que pagaron casi todo su prompt, con el idle
        // previo y el motivo probable. Las 5 más caras, en orden.
        const calls = try self.meterCalls(a);
        const cold = try cache_meter.coldCalls(a, calls, .{});
        if (cold.len > 0) {
            var order = try a.dupe(cache_meter.Cold, cold);
            std.mem.sort(cache_meter.Cold, order, {}, struct {
                fn more(_: void, x: cache_meter.Cold, y: cache_meter.Cold) bool {
                    return x.call.missed() > y.call.missed();
                }
            }.more);
            const shown = order[0..@min(order.len, 5)];
            std.mem.sort(cache_meter.Cold, shown, {}, struct {
                fn earlier(_: void, x: cache_meter.Cold, y: cache_meter.Cold) bool {
                    return x.index < y.index;
                }
            }.earlier);
            try extra_lines.print(a, "  {s}cold calls {d}:{s}\n", .{ ui_render.warning_style, cold.len, ui_render.reset_style });
            for (shown) |c| {
                var p_buf: [16]u8 = undefined;
                var m_buf: [16]u8 = undefined;
                var h_buf: [64]u8 = undefined;
                var idle_buf: [24]u8 = undefined;
                const idle = if (c.idle_s) |secs|
                    try std.fmt.allocPrint(a, " · idle {s}", .{fmtIdle(&idle_buf, secs)})
                else
                    "";
                try extra_lines.print(a, "    {s}#{d}{s}{s} ↑{s} miss {s} · hit {s}{s} · {s}\n", .{
                    ui_render.warning_style,
                    c.index + 1,
                    ui_render.reset_style,
                    if (c.call.summary) " summary" else "",
                    ui_render.compactTokenCount(c.call.prompt, &p_buf),
                    ui_render.compactTokenCount(c.call.missed(), &m_buf),
                    pctText(&h_buf, cache_meter.hitPercentText(h_buf[32..], c.call.cached, c.call.prompt, .whole)),
                    idle,
                    cache_meter.reasonLabel(c.reason),
                });
            }
        }

        const cost_str = if (self.total_cost > 0)
            try std.fmt.allocPrint(a, "${d:.2}", .{self.total_cost})
        else if (self.usage_turns > 0 and self.total_cost == 0)
            "$ —"
        else
            "$0.00";

        return std.fmt.allocPrint(
            alloc,
            "{s}usage{s}{s} · session metrics{s}\n  {s}{d} calls · {s}{s} · {s}↑{s} ↓{s}{s}\n{s}  {s}arenas {d}/{d} live{s}\n{s}{s}{s}\n",
            .{
                ui_render.subtitle_style,
                ui_render.reset_style,
                ui_render.dim_style,
                ui_render.reset_style,
                ui_render.hint_style,
                self.usage_turns,
                cost_str,
                ui_render.reset_style,
                ui_render.tag_style,
                ui_render.compactTokenCount(cum.prompt, &in_buf),
                ui_render.compactTokenCount(cum.completion, &out_buf),
                ui_render.reset_style,
                cache_line,
                ui_render.dim_style,
                self.liveQueryArenaCount(),
                self.query_arenas_count,
                ui_render.reset_style,
                last_line,
                series_line,
                extra_lines.items,
            },
        );
    }

    /// `75%`, `99.97%` o `-` sin tasa. `digits` vive en el mismo buffer.
    fn pctText(buf: []u8, digits: ?[]const u8) []const u8 {
        const d = digits orelse return "-";
        return std.fmt.bufPrint(buf[0..32], "{s}%", .{d}) catch "-";
    }

    fn fmtIdle(buf: []u8, secs: f64) []const u8 {
        const s: u64 = if (secs > 0) @intFromFloat(secs) else 0;
        if (s >= 3600) return std.fmt.bufPrint(buf, "{d}h{d}m", .{ s / 3600, (s % 3600) / 60 }) catch "?";
        if (s >= 60) return std.fmt.bufPrint(buf, "{d}m", .{s / 60}) catch "?";
        return std.fmt.bufPrint(buf, "{d}s", .{s}) catch "?";
    }

    fn callOf(u: TokenTotals, msg: std.json.Value, summary: bool, after_compaction: bool) cache_meter.Call {
        return .{
            .prompt = u.inputTotal(),
            .cached = @min(u.cached, u.inputTotal()),
            .uncached = u.uncached(),
            .timestamp = extraFloat(msg, "timestamp"),
            .model = extraString(msg, "model"),
            .effort = extraString(msg, "effort"),
            .summary = summary,
            .after_compaction = after_compaction,
        };
    }

    /// Suma `extra.prompt_tokens` / `extra.completion_tokens` /
    /// `extra.cached_tokens` de CADA llamada facturada.
    ///
    /// El uso viaja en el mensaje que devolvió la llamada, no en un rol: en
    /// el camino FormatError ese mensaje lleva rol `user` (el template que se
    /// realimenta al modelo) y `registerMsgCost` ya lo cobra sin mirar el
    /// rol. Filtrar por `assistant` dejaba fuera esas llamadas — que son las
    /// que un turno de reintentos factura de verdad.
    fn computeMessageEdgeSig(items: []const std.json.Value) u64 {
        if (items.len == 0) return 0;
        var h = std.hash.Wyhash.init(0x746f_6b5f_6361_6368);
        const last = items[items.len - 1];
        h.update(std.mem.asBytes(&@backingInt(@as(std.meta.Tag(std.json.Value), last))));
        if (last == .object) {
            const count = last.object.count();
            h.update(std.mem.asBytes(&count));
            if (last.object.get("content")) |c| {
                if (c == .string) {
                    const ptr_val = @intFromPtr(c.string.ptr);
                    h.update(std.mem.asBytes(&ptr_val));
                    h.update(std.mem.asBytes(&c.string.len));
                }
            }
            if (last.object.get("extra")) |ex| {
                if (ex == .object) {
                    const ex_count = ex.object.count();
                    h.update(std.mem.asBytes(&ex_count));
                    if (ex.object.get("prompt_tokens")) |pt| {
                        if (pt == .integer) h.update(std.mem.asBytes(&pt.integer));
                    }
                }
            }
        }
        return h.final();
    }

    fn ensureTokenMetricsCached(self: *ThriftyApp) *const TokenMetricsCache {
        const items = self.messages.items;
        const edge_sig = computeMessageEdgeSig(items);
        const aux_len = self.aux_calls.items.len;
        const cs = &self.compaction_state;
        const c_gen = cs.generations;
        const c_first = cs.first_kept;
        const c_at = cs.messages_at_compaction;
        const c_sum_len = cs.summary.len;
        const c_est = cs.scale.estimated;
        const c_meas = cs.scale.measured;

        if (!self.token_cache.valid or
            self.token_cache.msg_len != items.len or
            self.token_cache.last_msg_hash != edge_sig or
            self.token_cache.aux_len != aux_len or
            self.token_cache.compaction_gen != c_gen or
            self.token_cache.compaction_first_kept != c_first or
            self.token_cache.compaction_at != c_at or
            self.token_cache.summary_len != c_sum_len or
            self.token_cache.scale_est != c_est or
            self.token_cache.scale_meas != c_meas)
        {
            var cum = TokenTotals{};
            for (items) |m| {
                const u = usageOf(m) orelse continue;
                cum.add(u);
            }
            cum.add(self.summaryTokens().totals);

            const ctx_tok = self.computeContextTokensUncached();
            const maybe_meas = self.computeLastContextMeasureUncached();
            const est_tok: u64 = if (maybe_meas) |measure|
                measure.measured +| @as(u64, measure.correction().apply(measure.trailing))
            else if (cs.active()) blk: {
                const kept_from = @min(cs.first_kept, items.len);
                const kept = compaction.budget.estimateMessagesTokens(items[kept_from..]);
                const summary_tokens = compaction.budget.estimateTextTokens(cs.summary);
                break :blk @as(u64, cs.scale.apply(kept +| summary_tokens));
            } else @as(u64, compaction.budget.estimateMessagesTokens(items));

            self.token_cache = .{
                .valid = true,
                .msg_len = items.len,
                .last_msg_hash = edge_sig,
                .aux_len = aux_len,
                .compaction_gen = c_gen,
                .compaction_first_kept = c_first,
                .compaction_at = c_at,
                .summary_len = c_sum_len,
                .scale_est = c_est,
                .scale_meas = c_meas,
                .cumulative = cum,
                .context_tokens = ctx_tok,
                .estimated_context_tokens = est_tok,
                .has_measure = maybe_meas != null,
                .last_measure_val = if (maybe_meas) |mm| mm.measured else 0,
                .last_measure_est_req = if (maybe_meas) |mm| mm.estimated_request else 0,
                .last_measure_trailing = if (maybe_meas) |mm| mm.trailing else 0,
            };
        }
        return &self.token_cache;
    }

    pub fn cumulativeTokens(self: *const ThriftyApp) TokenTotals {
        return @constCast(self).ensureTokenMetricsCached().cumulative;
    }

    /// Porcentaje con gramática de porcentaje o "-" cuando no hay tasa.
    fn percentText(buf: []u8, pct: ?u8) []const u8 {
        const p = pct orelse return "-";
        return std.fmt.bufPrint(buf, "{d}%", .{p}) catch "-";
    }

    /// Uso de la ÚLTIMA llamada facturada, o null si no hubo ninguna. Es la
    /// medición honesta de si el prefijo se reusó: el acumulado de la sesión
    /// promedia turnos fríos y calientes y esconde el efecto de una
    /// compactación.
    pub fn lastCallTokens(self: *const ThriftyApp) ?TokenTotals {
        var i = self.messages.items.len;
        while (i > 0) {
            i -= 1;
            if (usageOf(self.messages.items[i])) |u| return u;
        }
        return null;
    }

    /// Porcentaje de hit de CADA llamada facturada, en orden cronológico.
    ///
    /// Es la tercera vista del cache: el badge promedia la sesión, `last call`
    /// mide la última petición y esta serie muestra la evolución (cuándo empezó
    /// a pegar y si se sostuvo). Una llamada sin tasa publicada
    /// (`hitPercent() == null`, sin entrada) no inventa muestra.
    fn collectHitPercents(self: *const ThriftyApp, out: *std.ArrayList(u8)) !void {
        for (self.messages.items) |m| {
            const u = usageOf(m) orelse continue;
            const pct = u.hitPercent() orelse continue;
            try out.append(self.alloc, pct);
        }
    }

    /// Prompt de la ÚLTIMA llamada facturada: lo que ocupa el contexto AHORA.
    ///
    /// fx: `total_input_tokens = input` (asignación, no suma) — la suma de la
    /// sesión vive en las bandas del badge, la ventana se mide contra la
    /// llamada más reciente. Sumar la sesión aquí inflaba el numerador y lo
    /// hacía crecer sin techo contra un denominador fijo.
    fn computeContextTokensUncached(self: *const ThriftyApp) u64 {
        var i = self.messages.items.len;
        while (i > 0) {
            i -= 1;
            const m = self.messages.items[i];
            if (m != .object) continue;
            const extra = m.object.get("extra") orelse continue;
            if (extra != .object) continue;
            // Sin `usage` no hay medición: se mira la anterior (T7).
            if (usageMissing(m)) continue;
            const v = extra.object.get("prompt_tokens") orelse continue;
            if (v != .integer or v.integer < 0) continue;
            return @intCast(v.integer);
        }
        return 0;
    }

    pub fn contextTokens(self: *const ThriftyApp) u64 {
        return @constCast(self).ensureTokenMetricsCached().context_tokens;
    }

    /// Última medición del proveedor posterior al corte vigente, con la
    /// estimación (caracteres/4) de ese mismo request y de lo agregado después.
    const ContextMeasure = struct {
        measured: u64,
        estimated_request: usize,
        trailing: usize,

        fn correction(self: ContextMeasure) compaction.budget.Correction {
            return .{ .estimated = self.estimated_request, .measured = self.measured };
        }
    };

    fn computeLastContextMeasureUncached(self: *const ThriftyApp) ?ContextMeasure {
        const items = self.messages.items;
        // Lo medido antes de la última compactación describe un request que
        // ya no viaja: la señal válida empieza en el corte.
        const floor: usize = if (self.compaction_state.active())
            @min(self.compaction_state.messages_at_compaction, items.len)
        else
            0;
        var index = items.len;
        while (index > floor) {
            index -= 1;
            const msg = items[index];
            if (msg != .object) continue;
            const extra = msg.object.get("extra") orelse continue;
            if (extra != .object) continue;
            if (usageMissing(msg)) continue;
            const value = extra.object.get("prompt_tokens") orelse continue;
            if (value != .integer or value.integer <= 0) continue;
            const measured: u64 = @intCast(value.integer);
            const trailing = compaction.budget.estimateMessagesTokens(items[index + 1 ..]);
            const estimated_request = if (self.compaction_state.active()) blk: {
                const kept_from = @min(self.compaction_state.first_kept, index + 1);
                const kept = compaction.budget.estimateMessagesTokens(items[kept_from .. index + 1]);
                const summary_tok = compaction.budget.estimateTextTokens(self.compaction_state.summary);
                const head = if (kept_from > 0 and items.len > 0 and std.mem.eql(u8, messageRole(items[0]), "system"))
                    compaction.budget.estimateMessageTokens(items[0])
                else
                    0;
                break :blk head + summary_tok + kept;
            } else compaction.budget.estimateMessagesTokens(items[floor .. index + 1]);
            return .{ .measured = measured, .estimated_request = estimated_request, .trailing = trailing };
        }
        return null;
    }

    fn lastContextMeasure(self: *const ThriftyApp) ?ContextMeasure {
        const c = @constCast(self).ensureTokenMetricsCached();
        if (!c.has_measure) return null;
        return .{
            .measured = c.last_measure_val,
            .estimated_request = c.last_measure_est_req,
            .trailing = c.last_measure_trailing,
        };
    }

    /// Ratio vigente entre lo que cuenta el proveedor y lo que estimamos
    /// (caracteres/4): el de la última medición posterior al corte o, recién
    /// compactado, el que se midió justo antes de cortar. Sin ninguna medición
    /// queda inactivo (1:1).
    pub fn contextCorrection(self: *const ThriftyApp) compaction.budget.Correction {
        if (self.lastContextMeasure()) |measure| return measure.correction();
        return self.compaction_state.scale;
    }

    /// Tokens que se enviarían en la PRÓXIMA petición: lo que el proveedor
    /// contó en la última respuesta más una estimación de la cola, corregida
    /// por el ratio real medido/estimado (fx `Correction`).
    pub fn estimatedContextTokens(self: *const ThriftyApp) u64 {
        return @constCast(self).ensureTokenMetricsCached().estimated_context_tokens;
    }

    /// Límite REAL de contexto que se conoce: el que el usuario fijó a mano
    /// (`MSWEA_CONTEXT_WINDOW`, `model.context_window`) o el que dio el
    /// proveedor al rechazar un request por tamaño. La ventana del catálogo no
    /// cuenta: la regla de compactación no depende del modelo.
    pub fn compactionRealLimit(self: *const ThriftyApp) ?usize {
        var limit: ?usize = null;
        if (self.opts.explicit_context_window) |explicit| {
            if (explicit > 0) limit = explicit;
        }
        if (self.learned_window) |learned| {
            if (learned > 0 and std.mem.eql(u8, self.learned_window_model, self.current_model_name)) {
                limit = if (limit) |known| @min(known, @as(usize, learned)) else learned;
            }
        }
        return limit;
    }

    /// Token en el que arranca la compactación automática: 300K con cualquier
    /// modelo, o el 80% del límite real cuando se conoce.
    pub fn compactionThreshold(self: *const ThriftyApp) usize {
        return compaction.budget.thresholdFor(self.compactionRealLimit());
    }

    /// ¿Toca compactar ANTES de enviar el próximo request?
    pub fn shouldAutoCompact(self: *const ThriftyApp) bool {
        if (self.messages.items.len < 4) return false;
        return self.estimatedContextTokens() > self.compactionThreshold();
    }

    pub fn compactionGenerations(self: *const ThriftyApp) u32 {
        return self.compaction_state.generations;
    }

    /// ¿Este turno ya gastó su recuperación por overflow?
    pub fn overflowRetried(self: *const ThriftyApp) bool {
        return self.overflow_retried;
    }

    /// Evidencia auditable de la última compactación (handles M/T).
    pub fn compactionRecords(self: *const ThriftyApp) []const u8 {
        return self.compaction_state.records;
    }

    /// Resumen vigente (lo que el modelo leerá en lugar del tramo compactado).
    pub fn compactionSummary(self: *const ThriftyApp) []const u8 {
        return self.compaction_state.summary;
    }

    /// `/records [consulta]`: busca en la evidencia de la última compactación
    /// sin releer la conversación.
    fn handleJobsSlashCommand(self: *ThriftyApp, arg: []const u8) !void {
        if (arg.len > 0) {
            if (std.ascii.eqlIgnoreCase(arg, "kill") or std.ascii.eqlIgnoreCase(arg, "stop")) {
                const stopped = root.procrun.stopDetachedJobs(null);
                if (stopped == 0) {
                    try self.writeNotice(ui_messages.jobsNone(ui_messages.classifyLocale(self.opts.ui_locale)));
                } else {
                    const msg = try std.fmt.allocPrint(self.alloc, "jobs: stopped {d} background process group(s)", .{stopped});
                    defer self.alloc.free(msg);
                    try self.writeNotice(msg);
                }
                return;
            }
            const raw_target = if (std.mem.startsWith(u8, arg, "kill ")) std.mem.trim(u8, arg["kill ".len..], " \t") else arg;
            if (std.fmt.parseInt(std.c.pid_t, raw_target, 10)) |pgid| {
                const stopped = root.procrun.stopDetachedJobs(pgid);
                const msg = if (stopped > 0)
                    try std.fmt.allocPrint(self.alloc, "jobs: stopped process group {d}", .{pgid})
                else
                    try std.fmt.allocPrint(self.alloc, "jobs: process group {d} is not active", .{pgid});
                defer self.alloc.free(msg);
                try self.writeNotice(msg);
                return;
            } else |_| {
                try self.writeNotice(ui_messages.jobsUsage(ui_messages.classifyLocale(self.opts.ui_locale)));
                return;
            }
        }
        var list: [root.procrun.max_detached_jobs]root.procrun.DetachedJob = undefined;
        const n = root.procrun.listDetachedJobs(&list);
        if (n == 0) {
            try self.writeNotice(ui_messages.jobsNone(ui_messages.classifyLocale(self.opts.ui_locale)));
            return;
        }
        const now_ms = io_mod.milliTimestamp();
        for (list[0..n]) |job| {
            const elapsed_s: u64 = @intCast(@max(0, @divTrunc(now_ms - job.started_ms, 1000)));
            var dur_buf: [32]u8 = undefined;
            const dur = fmtShortDuration(&dur_buf, elapsed_s);
            const row = try std.fmt.allocPrint(self.alloc, "jobs · pgid {d} ({s}) · {s}", .{ job.pgid, dur, job.label() });
            defer self.alloc.free(row);
            try self.writeNotice(row);
        }
    }

    fn showCompactionRecords(self: *ThriftyApp, query: ?[]const u8) !void {
        if (!self.compaction_state.active()) {
            try self.writeCompactionNotice("records: no hay compactaciones en esta sesión (usa /compact)");
            return;
        }
        if (self.compaction_state.records.len == 0) {
            try self.writeCompactionNotice("records: la última compactación no dejó evidencia");
            return;
        }
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const tmp = arena.allocator();

        const header = if (query) |text|
            try std.fmt.allocPrint(tmp, "records · búsqueda «{s}»", .{text})
        else
            try std.fmt.allocPrint(tmp, "records · compactación ×{d}", .{self.compaction_state.generations});
        try self.writeCompactionNotice(header);
        try self.writeCompactionNotice(try compaction.records.summarize(tmp, self.compaction_state.records));

        const match = try compaction.records.search(
            tmp,
            self.compaction_state.records,
            query orelse "",
            12,
        );
        if (match.lines.len == 0) {
            try self.writeCompactionNotice("records: sin coincidencias");
            return;
        }
        for (match.lines) |line| try self.writeCompactionNotice(line);
        if (match.truncated) try self.writeCompactionNotice("records: hay más líneas; afina la búsqueda");
    }

    fn writeCompactionNotice(self: *ThriftyApp, text: []const u8) !void {
        const is_status = std.mem.startsWith(u8, text, "compact");
        const prefix: []const u8 = if (ui_render.thrifty_theme_active and is_status) "✦ " else "";
        const style = if (ui_render.thrifty_theme_active and is_status) ui_render.subtitle_style else ui_render.dim_style;
        const row = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}{s}\n", .{
            style,
            prefix,
            text,
            ui_render.reset_style,
        });
        defer self.alloc.free(row);
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, row, true, .welcome);
    }

    /// Pasada de compactación automática (la que corre al llegar al umbral).
    /// Devuelve true si el historial ENVIADO cambió. `/compact` entra por
    /// `runCompactionMode(.., .manual)`.
    pub fn runCompaction(
        self: *ThriftyApp,
        model_in: ?root.Model,
        instruction: ?[]const u8,
    ) !bool {
        return self.runCompactionMode(model_in, instruction, .auto);
    }

    /// Una pasada de compactación. La regla (del usuario, no del modelo):
    ///
    /// - `.manual` (`/compact`): trabaja en cualquier tamaño de contexto
    ///   siempre que haya pasos o turnos anteriores; conserva hasta ~20K.
    /// - `.auto`: al rebasar 300K (u 80% del límite real conocido); conserva
    ///   100K (o el 20% de ese límite).
    /// - `.overflow`: el request ya no cupo; recorta al 10% de la ventana y
    ///   acepta cualquier reducción.
    ///
    /// Los presupuestos van en tokens DEL PROVEEDOR y el corte se camina en
    /// la estimación de caracteres/4, así que lo que se conserva se convierte
    /// con el ratio medido antes de planear (y se queda con la menor de las
    /// dos cuentas). Si ningún corte cabe en lo que se conserva, queda el
    /// último paso completo: mientras haya conversación delante del último
    /// paso, la pasada compacta.
    pub fn runCompactionMode(
        self: *ThriftyApp,
        model_in: ?root.Model,
        instruction: ?[]const u8,
        mode: compaction.Mode,
    ) !bool {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const tmp = arena.allocator();

        // Fuera de un turno (/compact o llamada directa), un Esc previo no
        // pertenece a esta pasada, ni un Esc durante /compact debe quedar
        // colgado en reposo para la siguiente.
        if (!self.turn_in_flight) {
            self.cancel_armed = false;
            self.cancel_armed_at_ms = null;
            self.cancel_requested = false;
            self.ib.abort.store(false, .release);
            _ = self.ib.take();
            if (escape_parser.isBareEscapeStage(self.decoder.stage)) self.decoder.reset();
        }
        defer if (!self.turn_in_flight) {
            self.cancel_requested = false;
            self.ib.abort.store(false, .release);
            _ = self.ib.take();
        };

        // Estado visible de la compactación (fx): sin esto el usuario sólo veía
        // "Running" mientras el tramo se resumía. La automática lo abre recién
        // cuando ya eligió un corte: una pasada que no tiene qué recortar no
        // debe dejar ni aviso en el transcript ni «No context to compact.» en
        // el footer de cada paso. Al cerrar una pasada que ya escribió su
        // propio aviso en el transcript, se descarta el estado terminal para
        // no dejar carteles pegados en el footer.
        var op_id: ?compaction_activity.OperationId = null;
        var outcome: compaction_activity.Outcome = .no_op;
        defer if (op_id) |id| {
            const settled_ms = ThriftyApp.nowMillisForTesting();
            self.compaction_progress.settle(id, .{ .outcome = outcome }, settled_ms);
            if (outcome != .succeeded) {
                _ = self.compaction_progress.dismiss(id, self.compaction_progress.snapshot.revision);
            }
        };
        if (mode != .auto) {
            op_id = self.compaction_progress.begin(.manual, null, ThriftyApp.nowMillisForTesting());
            self.compaction_progress.running(op_id.?, .preparation);
            self.paintFrame() catch {};
        }

        // Ocupación ANTES de la pasada, en tokens del proveedor.
        const before: u64 = self.estimatedContextTokens();
        if (compaction.budget.manual_min_context_tokens > 0 and mode == .manual and before <= compaction.budget.manual_min_context_tokens) {
            var ctx_buf: [16]u8 = undefined;
            const manual_floor_label = std.fmt.comptimePrint("{d}K", .{compaction.budget.manual_min_context_tokens / 1000});
            const note = try std.fmt.allocPrint(
                tmp,
                "compactar: el contexto va en {s}; /compact trabaja a partir de {s}",
                .{ activity_status.formatTokenCountCompact(&ctx_buf, before), manual_floor_label },
            );
            try self.writeCompactionNotice(note);
            return false;
        }

        const keep_provider: usize = switch (mode) {
            .manual => compaction.budget.manual_keep_tokens,
            .auto => blk: {
                const limit = self.compactionRealLimit();
                break :blk compaction.budget.keepBudgetFor(limit, compaction.budget.thresholdFor(limit));
            },
            .overflow => blk: {
                const window: usize = self.opts.context_window orelse 0;
                break :blk if (window == 0)
                    compaction.budget.min_keep_tokens
                else
                    @max(window / 10, compaction.budget.min_keep_tokens);
            },
        };
        // El corte se camina en estimados: lo que se conserva pasa a esa
        // escala. Nunca se conserva más que el presupuesto en NINGUNA de las
        // dos: si el proveedor cuenta más que caracteres/4 (Fable 5.2, ×1.9)
        // manda su cuenta; si cuenta menos, manda la estimación, que es la
        // conservadora (y la de siempre).
        const correction = self.contextCorrection();
        const keep = @min(keep_provider, correction.toEstimate(keep_provider));

        // Recompactar siempre avanza: nunca deshace un corte anterior.
        const base: usize = if (self.compaction_state.active()) self.compaction_state.first_kept else 0;
        if (base >= self.messages.items.len) {
            if (mode != .auto) try self.writeCompactionNotice("compactar: no queda historial por delante para resumir");
            return false;
        }
        // La cabeza política (system prompt) no entra en el corte: la vista la
        // reenvía literal, así que no cuenta ni como conservado ni como resumible.
        var start = base;
        while (start < self.messages.items.len and
            std.mem.eql(u8, messageRole(self.messages.items[start]), "system")) start += 1;
        const tail = self.messages.items[start..];

        const maybe_plan: ?compaction.Plan = switch (mode) {
            .manual => compaction.slice.chooseManual(tail, keep),
            .auto => compaction.slice.choose(tail, keep),
            // El proveedor ya dijo que no cabe: se corta aunque la estimación
            // diga que todo entra en el presupuesto.
            .overflow => compaction.slice.plan(tail, keep) orelse
                compaction.slice.planLatestBoundary(tail),
        };
        const plan = maybe_plan orelse {
            // La automática vuelve a intentarlo sola antes del próximo
            // request; un aviso por paso sólo ensuciaba el transcript.
            if (mode == .auto) return false;
            if (mode != .manual and compaction.budget.estimateMessagesTokens(tail) <= keep) {
                try self.writeCompactionNotice("compactar: la conversación que se envía ya cabe en lo que se conserva; nada que resumir");
            } else {
                try self.writeCompactionNotice("compactar: sólo se envía el último paso; no hay nada anterior que resumir");
            }
            return false;
        };
        // Freno de la automática contra pasadas inútiles: un corte que quita
        // menos del 20% (el último paso es casi todo lo enviado) cuesta una
        // llamada de resumen y el cache del proveedor para no bajar nada. Se
        // deja pasar en silencio: con el siguiente paso ya hay qué cortar.
        if (mode == .auto and !compaction.slice.worthCompacting(plan)) return false;

        // Con modelo, el resumen reusa el prefijo literal: si el corte del
        // presupuesto cae donde el cache del proveedor ya no lo tiene y
        // adelantarlo un poco lo arregla, se adelanta.
        var chosen = plan;
        if (model_in != null and mode != .overflow) {
            if (self.cutThatHitsCache(tail, start, plan)) |moved| chosen = moved;
        }
        const first_kept = start + chosen.first_kept;
        const dropped = self.messages.items[base..first_kept];
        const kept_slice = self.messages.items[first_kept..];
        const previous: []const u8 = if (self.compaction_state.active())
            self.compaction_state.summary
        else
            "";

        const todos_md: []const u8 = if (self.todos.len > 0 and !root.todo.countItems(self.todos).allCompleted())
            root.todo.formatDetailBlock(tmp, self.todos) catch ""
        else
            "";
        const active_prompt = compaction.summary.extractActiveTurnPrompt(tmp, dropped, kept_slice) catch "";
        const edited_files = compaction.summary.extractEditedFiles(tmp, dropped) catch &.{};
        const continuity: compaction.summary.ContinuityContext = .{
            .active_user_prompt = active_prompt,
            .todos_markdown = todos_md,
            .edited_files = edited_files,
        };

        // Ya hay un tramo elegido y se está pidiendo el resumen.
        if (op_id == null) op_id = self.compaction_progress.begin(.manual, null, ThriftyApp.nowMillisForTesting());
        self.compaction_progress.running(op_id.?, .summary);
        self.paintFrame() catch {};

        var summary_text: []const u8 = "";
        var ledger_for_records: compaction.Ledger = .{};
        var confirmed_handles: usize = 0;
        var used_model = false;
        var model_reply: ?ModelSummary = null;
        if (model_in) |model| {
            model_reply = self.summarizeWithModel(tmp, model, dropped, previous, instruction, first_kept, continuity) catch null;
        }
        if (self.cancel_requested) {
            outcome = .cancelled;
            try self.writeCompactionNotice("compactar: cancelada (Esc); el historial enviado no cambió");
            return false;
        }
        if (model_reply) |reply| {
            const cleaned = compaction.summary.cleanModelSummary(reply.text);
            if (cleaned.len > 0) {
                ledger_for_records = reply.ledger;
                // Fase 4: todo handle citado debe existir en el tramo.
                const verdict = compaction.lint.check(tmp, cleaned, reply.ledger) catch null;
                if (verdict) |v| {
                    confirmed_handles = v.confirmed;
                    summary_text = try compaction.lint.annotate(tmp, cleaned, v);
                } else {
                    summary_text = cleaned;
                }
                used_model = true;
            }
        }
        if (!used_model) {
            ledger_for_records = try compaction.ledger.build(tmp, dropped, .{});
            // Sin modelo el resumen vigente NO se tira: el digest del tramo
            // nuevo entra debajo (un tramo de puros pasos no dice de qué iba
            // el trabajo).
            summary_text = try compaction.summary.fallbackSummary(tmp, previous, dropped);
        }
        summary_text = try compaction.summary.ensureContinuityInSummary(tmp, summary_text, todos_md);

        const kept_tokens = compaction.budget.estimateMessagesTokens(kept_slice);
        const summary_tokens = compaction.budget.estimateTextTokens(summary_text);
        // Lo que queda viajando, en la misma escala que `before`.
        const after: u64 = @intCast(correction.apply(kept_tokens +| summary_tokens));
        try self.compaction_state.set(
            self.alloc,
            summary_text,
            first_kept,
            before,
            after,
            self.messages.items.len,
        );
        // Lo medido antes del corte ya no describe lo que se envía, pero el
        // ratio proveedor/estimación sí: se conserva hasta la próxima medición.
        self.compaction_state.scale = correction;
        // Evidencia auditable de la pasada (handles M/T), por si hay que
        // revisar qué se resumió.
        const records_text = try compaction.summary.renderLedger(tmp, ledger_for_records, .{}, false);
        try self.compaction_state.setRecords(self.alloc, records_text);
        self.compactConversationArena(first_kept) catch {};

        var before_buf: [16]u8 = undefined;
        var after_buf: [16]u8 = undefined;
        const note = try std.fmt.allocPrint(
            tmp,
            "compactado ×{d} · {s} → {s} tokens · {d} mensajes resumidos ({s}{s})",
            .{
                self.compaction_state.generations,
                activity_status.formatTokenCountCompact(&before_buf, before),
                activity_status.formatTokenCountCompact(&after_buf, after),
                first_kept - base,
                if (used_model) "modelo" else "determinista",
                if (used_model and ledger_for_records.entries.len > 0) blk: {
                    break :blk try std.fmt.allocPrint(tmp, ", {d} handles", .{confirmed_handles});
                } else "",
            },
        );
        try self.writeCompactionNotice(note);
        outcome = .succeeded;
        return true;
    }

    /// ¿Cabe el prefijo reusado en la ventana del modelo, dejando aire para el
    /// resumen de salida? Sin ventana conocida no se arriesga: se manda la
    /// transcripción, que ya respeta su propio presupuesto.
    fn replayFitsWindow(
        self: *const ThriftyApp,
        messages: []const std.json.Value,
        directive: []const u8,
    ) bool {
        const window: usize = self.opts.context_window orelse return false;
        if (window == 0) return false;
        // La ventana está en tokens del proveedor: la estimación se lleva a
        // esa escala (Fable 5.2 cuenta 1.9× los caracteres/4).
        // Se toma la mayor de las dos cuentas: nunca más optimista que antes.
        const estimated = compaction.budget.estimateMessagesTokens(messages) + compaction.budget.estimateTextTokens(directive);
        const used = @max(estimated, self.contextCorrection().apply(estimated));
        const reserve = @max(window / 5, 4_000);
        return used +| reserve <= window;
    }

    /// Presupuesto de entrada (tokens estimados) de la transcripción del
    /// resumen: los 30K de siempre y, con ventana conocida, nunca más de la
    /// mitad de ella en tokens del proveedor (la transcripción ahora usa su
    /// presupuesto entero: en una ventana chica no debe llenarla).
    fn summaryTranscriptBudget(self: *const ThriftyApp) usize {
        const default = compaction.budget.default_summary_input_tokens;
        const window: usize = self.opts.context_window orelse return default;
        if (window == 0) return default;
        const half = self.contextCorrection().toEstimate(window / 2);
        return @max(@min(default, half), 1_000);
    }

    fn executeSummaryRequest(
        self: *ThriftyApp,
        alloc: std.mem.Allocator,
        model: root.Model,
        request: []const std.json.Value,
        one_shot: bool,
    ) ![]const u8 {
        const SummaryWorker = struct {
            m: root.Model,
            req: []const std.json.Value,
            ib_ptr: *root.exceptions.InterruptBuffer,
            /// Request de un solo uso: sin puntos de cache ni tools.
            one_shot: bool = false,
            wake_fd: std.c.fd_t = -1,
            result: ?std.json.Value = null,
            err: ?anyerror = null,
            done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

            fn run(ctx: *@This(), qalloc: std.mem.Allocator) void {
                defer {
                    ctx.done.store(1, .release);
                    std.Io.futexWake(io_mod.getIo(), u32, &ctx.done.raw, 1);
                    if (ctx.wake_fd >= 0) {
                        const one: [1]u8 = .{1};
                        _ = std.c.write(ctx.wake_fd, &one, 1);
                    }
                }
                // Los puntos se apagan en ESTE hilo, que es el que arma el
                // request, y sólo mientras dura. Si reusa el prefijo, sólo lee
                // el `CachedContent` vigente sin crear uno nuevo desechable; si
                // es `one_shot` (transcripción), además omite `tools` para que
                // el modelo no invoque herramientas en vez de resumir.
                if (ctx.one_shot) {
                    root.models.cache_control.setMarkersOff(true);
                    root.models.cache_control.setSummaryNoTools(true);
                } else {
                    root.models.cache_control.setSummaryReuseOnly(true);
                }
                defer {
                    if (ctx.one_shot) {
                        root.models.cache_control.setMarkersOff(false);
                        root.models.cache_control.setSummaryNoTools(false);
                    } else {
                        root.models.cache_control.setSummaryReuseOnly(false);
                    }
                }
                ctx.result = ctx.m.query(qalloc, ctx.req, ctx.ib_ptr) catch |err| {
                    ctx.err = err;
                    return;
                };
            }
        };

        _ = self.ib.take();
        self.ib.reasoning.reset();
        self.ib.content.reset();
        defer {
            self.ib.reasoning.reset();
            self.ib.content.reset();
        }

        var worker: SummaryWorker = .{
            .m = model,
            .req = request,
            .ib_ptr = &self.ib,
            .one_shot = one_shot,
            .wake_fd = self.turn_wake_fds[1],
        };
        if (std.Thread.spawn(.{}, SummaryWorker.run, .{ &worker, alloc })) |th| {
            self.setCurrentActivityAs("Compacting", "summarizing context");
            self.paintFrame() catch {};
            while (worker.done.load(.acquire) == 0) {
                self.turn_input_dirty = false;
                if (self.pollCancelled()) break;
                if (self.turn_input_dirty) {
                    self.turn_input_dirty = false;
                    self.paintFrame() catch {};
                }
                if (worker.done.load(.acquire) != 0) break;
                self.waitTurnWordOrInput(&worker.done, 0, command_repaint_ms);
                if (worker.done.load(.acquire) != 0) break;
                self.paintFrame() catch {};
            }
            th.join();
            self.clearCurrentActivity();
        } else |_| {
            worker.run(alloc);
            self.setCurrentActivityAs("Compacting", "summarizing context");
            self.clearCurrentActivity();
        }

        const maybe_interrupt = self.ib.take();
        if (self.cancel_requested) return "";

        if (worker.err) |err| {
            if (err == error.FormatError) {
                if (maybe_interrupt) |interrupt| {
                    if (interrupt.messages.len > 0) {
                        self.registerSummaryCall(interrupt.messages[0]);
                        if (try summaryAnswerOf(alloc, interrupt.messages[0])) |answer| {
                            return answer;
                        }
                    }
                }
            }
            return "";
        }
        const reply = worker.result orelse return "";
        self.registerSummaryCall(reply);
        if (reply == .object) {
            // Una respuesta con acción NO es un resumen: su texto suele ser
            // preámbulo ("voy a revisar...") y guardarlo perdía la conversación.
            if (root.models.litellm.actionsOf(reply).len == 0) {
                if (reply.object.get("content")) |content| {
                    if (content == .string and content.string.len > 0) {
                        return try alloc.dupe(u8, content.string);
                    }
                }
            } else {
                return "";
            }
        }
        if (try summaryAnswerOf(alloc, reply)) |answer| {
            return answer;
        }
        return "";
    }

    /// Pide el resumen al modelo. El arnés contesta `FormatError` cuando la
    /// respuesta no trae tool calls (protocolo de un paso por turno), así que
    /// el texto se recupera del buffer de interrupción, igual que una
    /// respuesta conversacional normal.
    ///
    /// La petición reusa el PREFIJO literal de la conversación (cabeza del
    /// arnés + tramo que se compacta) y deja la directiva como ÚLTIMO mensaje:
    /// el proveedor sólo cachea prefijos, así que el resumen se paga a precio
    /// de cache-hit y el modelo ve el tramo entero en vez de un recorte. Si el
    /// prefijo no aplica, no cabe o falla ante el proveedor, cae de inmediato a
    /// la transcripción comprimida de un solo mensaje sin herramientas.
    fn summarizeWithModel(
        self: *ThriftyApp,
        alloc: std.mem.Allocator,
        model_in: root.Model,
        dropped: []const std.json.Value,
        previous: []const u8,
        instruction: ?[]const u8,
        first_kept: usize,
        continuity: compaction.summary.ContinuityContext,
    ) !ModelSummary {
        // El resumen va con la MISMA config de llamada que la conversación
        // en proveedores donde el effort particiona el cache (GLM, Claude).
        // Excepción verificada: en Google Gemini `thinking_level` viaja en
        // `generationConfig.thinkingConfig` (fuera de `CachedContent` y del
        // prefijo KV), mientras que resumir con `xhigh`/`high` en Gemini 4
        // Neon consume hasta 65k tokens de razonamiento en silencio (~5–9 min,
        // forzando al usuario a cancelar `/compact` con Esc). Con `"low"` y
        // la misma `prompt_cache_key`, Gemini reusa el `CachedContent` al 100%
        // y entrega el resumen en segundos.
        const model: root.Model = blk: {
            if (root.models.model_registry.isGeminiModelName(self.current_model_name) and
                !std.ascii.eqlIgnoreCase(self.effort.label(), "low") and
                !std.ascii.eqlIgnoreCase(self.effort.label(), "minimal"))
            {
                const caps = self.resolvedModelCapabilities(self.current_model_name);
                if (model_capabilities.reasoningEffortSupported(caps, types.ReasoningEffort.literal("low"))) {
                    if (self.opts.model_factory) |factory| {
                        if (factory.make(factory.ctx, alloc, self.current_model_name, "low")) |low_model| {
                            const pck = model_in.promptCacheKey();
                            if (pck.len > 0) {
                                low_model.setPromptCacheKey(alloc, pck) catch {};
                            }
                            break :blk low_model;
                        } else |_| {}
                    }
                }
            }
            break :blk model_in;
        };

        const pruned = try self.imagePrunedMessages(alloc);
        const replay = try compaction.view.buildReplayPrefix(alloc, pruned, self.compaction_state, first_kept);
        if (self.summaryReplayCanHit(first_kept) and compaction.slice.isReplayPrefixValid(replay)) {
            const replay_ledger = try compaction.ledger.build(alloc, dropped, .{});
            var replay_ctx = continuity;
            replay_ctx.ledger_turns = replay_ledger.turns;
            replay_ctx.ledger_calls = replay_ledger.calls;
            replay_ctx.include_handle_bounds = true;
            const replay_directive = try compaction.summary.buildDirectiveWithContext(alloc, previous, instruction, replay_ctx);
            if (self.replayFitsWindow(replay, replay_directive)) {
                const replay_req = try compaction.summary.appendDirective(alloc, replay, replay_directive);
                const replay_text = try self.executeSummaryRequest(alloc, model, replay_req, false);
                if (self.cancel_requested or compaction.summary.cleanModelSummary(replay_text).len > 0) {
                    return .{ .text = replay_text, .ledger = replay_ledger };
                }
            }
        }

        const directive = try compaction.summary.buildDirectiveWithContext(alloc, previous, instruction, continuity);
        const base_budget = self.summaryTranscriptBudget();
        const directive_tokens = compaction.budget.estimateTextTokens(directive);
        const transcript_budget = if (base_budget > directive_tokens + 1_000)
            base_budget - directive_tokens
        else
            1_000;
        const handled = try compaction.summary.buildFittedHandledTranscript(alloc, dropped, transcript_budget);
        const transcript_req = try compaction.summary.transcriptRequest(alloc, directive, handled.text);
        const transcript_text = try self.executeSummaryRequest(alloc, model, transcript_req, true);
        return .{ .text = transcript_text, .ledger = handled.ledger };
    }

    /// Label de la fila de actividad con la gramática EXACTA de fx
    /// (activity_status.buildTurnLabel): "• Thinking (18m0s) (↑4.3k ↓1.2M)"
    /// — duración humana y tokens compactos. Devuelve el label SIN bullet.
    /// Marca la herramienta en vuelo. El footer es UNA fila: se queda la
    /// primera línea del comando y se recorta.
    fn setCurrentActivity(self: *ThriftyApp, command: []const u8) void {
        self.setCurrentActivityAs("bash", command);
    }

    fn setCurrentActivityAs(self: *ThriftyApp, tool: []const u8, command: []const u8) void {
        self.clearCurrentActivity();
        var line = std.mem.trim(u8, command, " \t\r\n");
        if (std.mem.indexOfScalar(u8, line, '\n')) |newline| line = line[0..newline];
        if (line.len == 0) return;
        const clean = tool_rows.sanitizeLine(self.alloc, line) catch return;
        defer self.alloc.free(clean);
        const clipped = display_width.prefixByWidth(clean, 60);
        const owned = std.fmt.allocPrint(self.alloc, "{s}: {s}", .{ tool, clipped }) catch return;
        self.current_activity = owned;
        self.stream.activity_label = owned;
    }

    /// La fila viva dice lo que el paso hace ("Read the project index").
    fn setCurrentActivityText(self: *ThriftyApp, text: []const u8) void {
        self.clearCurrentActivity();
        var line = std.mem.trim(u8, text, " \t\r\n");
        if (std.mem.indexOfScalar(u8, line, '\n')) |newline| line = line[0..newline];
        if (line.len == 0) return;
        const clean = tool_rows.sanitizeLine(self.alloc, line) catch return;
        defer self.alloc.free(clean);
        const owned = self.alloc.dupe(u8, display_width.prefixByWidth(clean, 60)) catch return;
        self.current_activity = owned;
        self.stream.activity_label = owned;
    }

    fn clearCurrentActivity(self: *ThriftyApp) void {
        if (self.current_activity) |text| self.alloc.free(text);
        self.current_activity = null;
        self.stream.activity_label = null;
    }

    /// Qué está corriendo ahora (contratos y depuración).
    pub fn currentActivity(self: *const ThriftyApp) ?[]const u8 {
        return self.current_activity;
    }

    /// Fija la actividad en curso desde un contrato (el camino real lo hace el
    /// bucle de herramientas justo antes de ejecutar cada comando).
    pub fn setActivityForTesting(self: *ThriftyApp, command: []const u8) void {
        self.setCurrentActivity(command);
    }

    /// Nombre de la fase del turno (thinking/generating/running): lo que el
    /// footer publica como "• Thinking", "• Generating", "• Running".
    pub fn turnPhaseLabel(self: *const ThriftyApp) []const u8 {
        return switch (self.stream.phase) {
            .thinking => "thinking",
            .generating => "generating",
            .running => "running",
            .waiting_for_subagent => "waiting_for_subagent",
        };
    }

    pub fn thinkingLabel(self: *const ThriftyApp, alloc: std.mem.Allocator) ![]u8 {
        var stream = self.stream;
        if (stream.turn_started_ms <= 0) stream.turn_started_ms = io_mod.milliTimestamp();
        const cum = self.cumulativeTokens();
        const turn_in: u64 = @intCast(@max(self.turn_tokens_in, 0));
        const turn_out: u64 = @intCast(@max(self.turn_tokens_out, 0));
        stream.token_progress = .{
            .input_tokens = @intCast(cum.prompt -| turn_in),
            .output_tokens = @intCast(cum.completion -| turn_out),
        };
        var buf: [256]u8 = undefined;
        const full = activity_status.buildTurnLabel(&buf, stream, io_mod.milliTimestamp()) orelse return alloc.dupe(u8, " Thinking");
        if (std.mem.startsWith(u8, full, "•")) {
            return alloc.dupe(u8, full["•".len..]);
        }
        return alloc.dupe(u8, full);
    }

    /// Visibilidad del marcador con el reloj de fx: half-period de 500 ms
    /// anclado al arranque del turno (activityBlinkVisible).
    pub fn thinkingMarkerVisible(self: *const ThriftyApp, now_ms: i64) bool {
        // Con una herramienta en vuelo el marcador se queda fijo: el blink no
        // debe ser la unica senal de vida (y el comando ya dice que hace).
        if (self.stream.activity_label != null) return true;
        return activity_status.activityBlinkVisible(self.stream, now_ms) orelse true;
    }

    /// Filas visibles del composer (fx inputRowLimit: media pantalla).
    pub fn composerWindowRowsForTesting(self: *ThriftyApp) usize {
        return self.footerPlannerInput().input_window.row_count;
    }

    /// Reloj del sistema (contratos: offset determinista del stream).
    pub fn nowMillisForTesting() i64 {
        return io_mod.milliTimestamp();
    }

    /// Duración humana "1h2m3s" (misma gramática de fx writeElapsed).
    fn fmtElapsed(buf: []u8, seconds_in: i64) []const u8 {
        const secs = @mod(seconds_in, 60);
        const total_minutes = @divTrunc(seconds_in, 60);
        const mins = @mod(total_minutes, 60);
        const hours = @divTrunc(total_minutes, 60);
        return std.fmt.bufPrint(buf, "{d}h{d}m{d}s", .{ hours, mins, secs }) catch "";
    }

    /// Hilo del query: deja el mensaje (o el error) en query_result /
    /// query_err y baja query_pending.
    fn runQueryThread(self: *ThriftyApp, m: root.Model, qalloc: std.mem.Allocator) void {
        // Al terminar (respuesta o error) baja la bandera y despierta al
        // bucle principal, que así no espera el resto de su tick.
        defer {
            self.query_pending.store(false, .release);
            _ = self.query_done.fetchAdd(1, .release);
            std.Io.futexWake(io_mod.getIo(), u32, &self.query_done.raw, 1);
            self.wakeTurnWait();
        }
        // El historial se reenvía completo en cada query: solo el mensaje de
        // usuario más reciente conserva sus imágenes para no arrastrar el
        // base64 de todos los turnos anteriores.
        const messages = self.prunedMessagesForQuery(qalloc) catch self.messages.items;
        const res = m.query(qalloc, messages, &self.ib) catch |err| {
            self.query_err = err;
            return;
        };
        self.query_result = res;
    }

    /// Copia del historial donde las imágenes de turnos viejos se sustituyen
    /// por una nota de texto. Sin esto, cada request reenvía el base64 de
    /// TODAS las imágenes de la conversación. Solo el ÚLTIMO mensaje de
    /// usuario puede llevar imágenes: en cuanto llega un turno nuevo, las
    /// anteriores dejan de viajar (el modelo conserva la nota de que existían).
    /// Historial que se envía: poda de imágenes + vista de compactación.
    /// Sin compactación vigente devuelve exactamente lo mismo que antes.
    fn prunedMessagesForQuery(self: *ThriftyApp, alloc: std.mem.Allocator) ![]const std.json.Value {
        const pruned = try self.imagePrunedMessages(alloc);
        return compaction.view.buildQueryView(alloc, pruned, self.compaction_state);
    }

    fn isRealUserPrompt(msg: std.json.Value) bool {
        if (msg != .object) return false;
        const role = msg.object.get("role") orelse return false;
        if (role != .string or !std.mem.eql(u8, role.string, "user")) return false;
        if (msg.object.get("extra")) |extra| {
            if (extra == .object) {
                if (extra.object.get("raw_output") != null) return false;
                if (extra.object.get("interrupt_type") != null) return false;
            }
        }
        const content = msg.object.get("content") orelse return true;
        if (content == .string) {
            if (std.mem.startsWith(u8, content.string, "<user_steering>")) return false;
            if (std.mem.startsWith(u8, content.string, "Tool call error:")) return false;
            if (std.mem.startsWith(u8, content.string, "<tool_call_error>")) return false;
        }
        return true;
    }

    /// Modelos con KV prefix cache (implícito en DeepSeek/Gemini/OpenAI o
    /// explícito en Anthropic): mutar turnos viejos invalida el cache, así
    /// que retenemos imágenes históricas hasta tope por cuantos escalonados.
    fn retainsPrefixImages(self: *const ThriftyApp) bool {
        const caps = self.resolvedModelCapabilities(self.current_model_name);
        return caps.supports_implicit_caching or root.models.isAnthropicModelName(self.current_model_name);
    }

    fn imagePrunedMessages(self: *ThriftyApp, alloc: std.mem.Allocator) ![]const std.json.Value {
        const items = self.messages.items;
        const active_start: usize = if (self.compaction_state.active())
            @min(self.compaction_state.first_kept, items.len)
        else
            0;
        var last_user: ?usize = null;
        var index = items.len;
        while (index > active_start) {
            index -= 1;
            const msg = items[index];
            if (isRealUserPrompt(msg)) {
                last_user = index;
                break;
            }
        }
        const keep = last_user orelse return items;

        var strip_limit: ?usize = null;
        if (self.retainsPrefixImages()) {
            var lengths: std.ArrayList(usize) = .empty;
            var historical_images: usize = 0;
            for (items[active_start..], active_start..) |msg, idx| {
                if (msg != .object) continue;
                const content = msg.object.get("content") orelse continue;
                if (content != .array) continue;
                for (content.array.items) |part| {
                    const img_len = imageUrlPayloadLen(part) orelse continue;
                    try lengths.append(alloc, img_len);
                    if (idx < keep) historical_images += 1;
                }
            }
            if (historical_images == 0) return items;
            const raw_strip = prefixImageOffloadCount(
                lengths.items,
                prefix_image_max_count,
                prefix_image_max_bytes,
                prefix_image_count_quantum,
                prefix_image_byte_quantum,
            );
            const bounded = @min(raw_strip, historical_images);
            if (bounded == 0) return items;
            strip_limit = bounded;
        } else {
            var has_old_images = false;
            for (items[active_start..keep]) |msg| {
                if (msg != .object) continue;
                const content = msg.object.get("content") orelse continue;
                if (contentHasImagePart(content)) {
                    has_old_images = true;
                    break;
                }
            }
            if (!has_old_images) return items;
        }

        const pruned = try alloc.alloc(std.json.Value, items.len);
        var seen_images: usize = 0;
        for (items, 0..) |msg, idx| {
            if (idx >= active_start and idx < keep and msg == .object) {
                if (try stripImageParts(alloc, msg.object, &seen_images, strip_limit)) |stripped| {
                    pruned[idx] = .{ .object = stripped };
                    continue;
                }
            }
            pruned[idx] = msg;
        }
        return pruned;
    }

    /// Contenido textual crudo que el modelo produjo aunque no trajera tool
    /// calls (extra.raw_content, inyectado por litellm para la UX).
    fn rawContentOf(_: *ThriftyApp, msg: std.json.Value) ?[]const u8 {
        if (msg != .object) return null;
        const extra = msg.object.get("extra") orelse return null;
        if (extra != .object) return null;
        const rc = extra.object.get("raw_content") orelse return null;
        if (rc != .string) return null;
        return rc.string;
    }

    fn appendCitationLine(alloc: std.mem.Allocator, out: *std.ArrayList(u8), seen: *std.ArrayList([]const u8), title: []const u8, url: []const u8) !void {
        if (url.len == 0 or seen.items.len >= 8) return;
        for (seen.items) |prev| {
            if (std.mem.eql(u8, prev, url)) return;
        }
        try seen.append(alloc, url);
        if (out.items.len == 0) try out.appendSlice(alloc, "**Sources**\n");
        const clean_title = std.mem.trim(u8, title, " \t\r\n");
        if (clean_title.len > 0) {
            try out.appendSlice(alloc, "- [");
            try out.appendSlice(alloc, clean_title);
            try out.appendSlice(alloc, "](");
            try out.appendSlice(alloc, url);
            try out.appendSlice(alloc, ")\n");
        } else {
            try out.appendSlice(alloc, "- ");
            try out.appendSlice(alloc, url);
            try out.appendSlice(alloc, "\n");
        }
    }

    fn formatGroundingSourcesMarkdown(alloc: std.mem.Allocator, msg: std.json.Value) !?[]u8 {
        if (msg != .object) return null;
        const extra = msg.object.get("extra") orelse return null;
        if (extra != .object) return null;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var seen: std.ArrayList([]const u8) = .empty;
        defer seen.deinit(alloc);

        if (extra.object.get("grounding_metadata")) |gm| {
            if (gm == .object) {
                if (gm.object.get("groundingChunks") orelse gm.object.get("grounding_chunks")) |chunks| {
                    if (chunks == .array) {
                        for (chunks.array.items) |chunk| {
                            if (chunk != .object) continue;
                            const web = chunk.object.get("web") orelse continue;
                            if (web != .object) continue;
                            const uri_v = web.object.get("uri") orelse web.object.get("url") orelse continue;
                            if (uri_v != .string) continue;
                            const title_v = web.object.get("title");
                            const title = if (title_v != null and title_v.? == .string) title_v.?.string else "";
                            try appendCitationLine(alloc, &out, &seen, title, uri_v.string);
                        }
                    }
                }
            }
        }
        if (extra.object.get("annotations")) |ann| {
            if (ann == .array) {
                for (ann.array.items) |item| {
                    if (item != .object) continue;
                    const uc = if (item.object.get("url_citation")) |u| (if (u == .object) u else item) else item;
                    const url_v = uc.object.get("url") orelse uc.object.get("uri") orelse continue;
                    if (url_v != .string) continue;
                    const title_v = uc.object.get("title");
                    const title = if (title_v != null and title_v.? == .string) title_v.?.string else "";
                    try appendCitationLine(alloc, &out, &seen, title, url_v.string);
                }
            }
        }
        if (out.items.len == 0) {
            out.deinit(alloc);
            return null;
        }
        return try out.toOwnedSlice(alloc);
    }

    fn appendAssistant(self: *ThriftyApp, msg: std.json.Value) !void {
        // fx: mientras la respuesta se pinta el turno está "Generating".
        self.stream.phase = .generating;
        defer self.stream.phase = .thinking;
        const content = self.assistantContentOf(msg);
        const sources_md = try formatGroundingSourcesMarkdown(self.alloc, msg);
        defer if (sources_md) |s| self.alloc.free(s);
        if (content.len > 0) {
            try self.renderAssistantMarkdown(content);
            if (sources_md) |s| try self.renderAssistantMarkdown(s);
            try self.writeTurnSummary(msg);
        } else if (sources_md) |s| {
            try self.renderAssistantMarkdown(s);
            try self.writeTurnSummary(msg);
        }
    }

    /// Contenido del assistant por el presentador markdown VERBATIM de fx
    /// (tui/agent/): negritas, bullets, código con tema, tablas.
    ///
    /// El texto renderizado se ENVUELVE antes de escribirlo
    /// (assistant_wrap: el mismo envoltorio de fx) porque el transcript se
    /// emite en modo inline sobre el terminal: sin envolver, el que parte
    /// las líneas es el terminal —a media palabra y sin sangría en las
    /// continuaciones— y la respuesta se ve amontonada. El envoltorio pone
    /// el gutter de 2 columnas, la sangría colgante de las listas y respeta
    /// el ancho real del layout.
    fn renderAssistantMarkdown(self: *ThriftyApp, content: []const u8) !void {
        const terminal_safe = try sanitizeAssistantTerminalText(self.alloc, content);
        defer if (terminal_safe.ptr != content.ptr) self.alloc.free(terminal_safe);
        // Defensa contra mojibake del proveedor (doble codificación UTF-8).
        const body = try repairMojibake(self.alloc, terminal_safe);
        defer if (body.ptr != terminal_safe.ptr) self.alloc.free(body);
        const body_rows = try answer_reflow.renderAnswerRows(
            self.alloc,
            body,
            self.shell.layout.cols,
            self.opts.tool_rows == .detailed,
        );
        defer self.alloc.free(body_rows);
        if (body_rows.len == 0) {
            // Nada que re-envolver: la respuesta anterior tampoco es ya la viva.
            self.answer_reflow_state.clear(self.alloc);
            return;
        }
        // fx separa la respuesta del bloque anterior con una línea en blanco.
        try self.ensureBlankLineBefore();
        // El ancla es el principio de la respuesta (sus filas, tal como van al
        // caché), no el del documento: el reflow solo cambia la respuesta.
        try self.answer_reflow_state.begin(
            self.alloc,
            body,
            body_rows,
            self.shell.layout.cols,
            self.opts.tool_rows == .detailed,
        );
        self.last_answer_writes = 0;
        // Un resize entre dos bloques del pacer no re-envuelve a medias: el
        // reflow pondría la respuesta ENTERA y el pacer seguiría escribiendo
        // el resto al ancho viejo (filas repetidas). Se hace al terminar.
        self.answer_writing = true;
        defer self.answer_writing = false;
        // Pacer de fx: la respuesta se ve llegar, pero SIEMPRE por líneas
        // completas ya envueltas (nunca se parte una secuencia SGR ni una
        // fila visual a medias).
        if (self.replaying) {
            // Al repintar una sesión restaurada no hay streaming: un solo writeTranscript evita O(sesión) clones
            if (body_rows.len > 0 and body_rows[body_rows.len - 1] == '\n') {
                try self.shell.writeTranscript(self.alloc, &self.metrics, body_rows, true);
            } else {
                const joined = try std.mem.concat(self.alloc, u8, &.{ body_rows, "\n" });
                defer self.alloc.free(joined);
                try self.shell.writeTranscript(self.alloc, &self.metrics, joined, true);
            }
            self.last_answer_writes = 1;
            self.refreshAnswerSpan();
        } else {
            var start: usize = 0;
            while (start < body_rows.len) {
                if (self.pollCancelled()) {
                    try self.shell.writeTranscript(self.alloc, &self.metrics, body_rows[start..], true);
                    self.refreshAnswerSpan();
                    break;
                }
                // El pacer es visual, no un mocked sleep obligatorio: con
                // respuestas largas se entregan bloques de hasta 2 KiB / 16
                // filas. Segue viéndose llegar, sin re-pintar el transcript
                // cientos de veces por respuesta.
                var stop = start;
                var lines_in_chunk: usize = 0;
                while (stop < body_rows.len and lines_in_chunk < 16 and stop - start < 2048) {
                    const newline = std.mem.findScalarPos(u8, body_rows, stop, '\n') orelse break;
                    stop = @min(newline + 1, body_rows.len);
                    lines_in_chunk += 1;
                }
                if (stop <= start) stop = body_rows.len;
                try self.shell.writeTranscript(self.alloc, &self.metrics, body_rows[start..stop], true);
                self.refreshAnswerSpan();
                self.last_answer_writes += 1;
                start = stop;
                try self.paintFrame();
                sleepMs(6);
            }
        }
        // La respuesta debe cerrar su línea: sin esto, el siguiente paint
        // concatena el divisor del footer al último renglón de la respuesta.
        if (body_rows.len > 0 and body_rows[body_rows.len - 1] != '\n') {
            try self.shell.writeTranscript(self.alloc, &self.metrics, "\n", true);
            self.last_answer_writes += 1;
        }
        self.refreshAnswerSpan();
        // La respuesta ya está entera: si el ancho cambió mientras llegaba,
        // ahora sí se re-envuelve (el reconcile la repinta al ancho nuevo).
        self.answer_writing = false;
        try self.reflowAnswer();
    }

    fn refreshAnswerSpan(self: *ThriftyApp) void {
        const start = self.answer_reflow_state.start(self.shell.transcript.items) orelse return;
        self.answer_reflow_state.span_len = self.shell.transcript.items.len - start;
    }

    /// Reemplaza, en el caché inline, la respuesta envuelta al ancho viejo por
    /// el mismo markdown envuelto al ancho nuevo. El scrollback ya refloweado
    /// pertenece al terminal; esto arregla la cola que Thrifty repinta.
    fn reflowAnswer(self: *ThriftyApp) !void {
        if (self.answer_writing or !self.answer_reflow_state.active() or
            self.answer_reflow_state.cols == self.shell.layout.cols) return;
        const raw = self.answer_reflow_state.raw orelse return;
        const doc = self.shell.transcript.items;
        const start = self.answer_reflow_state.start(doc) orelse {
            self.answer_reflow_state.clear(self.alloc);
            return;
        };
        const old_end = @min(start + self.answer_reflow_state.span_len, doc.len);
        const replacement = try answer_reflow.renderAnswerRows(
            self.alloc,
            raw,
            self.shell.layout.cols,
            self.answer_reflow_state.detailed,
        );
        defer self.alloc.free(replacement);
        if (replacement.len == 0) {
            self.answer_reflow_state.clear(self.alloc);
            return;
        }
        // La respuesta escrita cerraba su última línea (renderAssistantMarkdown
        // agrega el '\n' si las filas no lo traen): la nueva también, o el
        // resumen del turno quedaría pegado a su último renglón.
        const old_span = doc[start..old_end];
        const close_line = replacement[replacement.len - 1] != '\n' and
            old_span.len > 0 and old_span[old_span.len - 1] == '\n';
        // El terminal sigue mostrando la respuesta vieja (la re-envuelve a su
        // manera): la primera vez desde el último frame inline se guarda tal
        // como está pintada, para que el reconcile cuente con ella qué filas
        // siguen a la vista.
        const painted_end = self.inline_painted_release;
        if (self.inline_painted_answer == null and painted_end > start) {
            self.inline_painted_answer = try self.alloc.dupe(u8, doc[start..@min(painted_end, old_end)]);
            self.inline_painted_answer_at = start;
        }
        const suffix = try self.alloc.dupe(u8, doc[old_end..]);
        defer self.alloc.free(suffix);

        // Solo cambia el tramo de la respuesta: lo de antes (welcome, turnos
        // previos, pasos) y lo de después (resumen, turnos siguientes) quedan.
        self.shell.transcript.shrinkRetainingCapacity(start);
        try self.shell.transcript.appendSlice(self.alloc, replacement);
        if (close_line) try self.shell.transcript.append(self.alloc, '\n');
        try self.shell.transcript.appendSlice(self.alloc, suffix);
        self.shell.replaceable_last_line = false;
        self.shell.transcript_cache_origin_untrimmed = false;
        self.answer_reflow_state.cols = self.shell.layout.cols;
        // El tramo vuelve a ser el de la respuesta sola (antes se medía hasta
        // el final del documento y el resize siguiente se comía el sufijo).
        try self.answer_reflow_state.anchorOn(self.alloc, replacement);
        self.answer_reflow_state.span_len = replacement.len + @intFromBool(close_line);
        // El fin pintado sigue al tramo nuevo (lo de después se corrió).
        const new_len = self.answer_reflow_state.span_len;
        if (painted_end >= old_end) {
            self.inline_painted_release = painted_end - (old_end - start) + new_len;
        } else if (painted_end > start) {
            self.inline_painted_release = start + new_len;
        }
        if (self.inline_painted_answer != null) self.inline_painted_answer_now_len = new_len;

        if (self.inline_doc_emitted > start) {
            self.markDocEmitted(@min(start, self.shell.transcript.items.len));
            self.inline_pending_reconcile = true;
        }
    }

    /// Label completo con bullet para contratos: "• Thinking (Ns) (↑a ↓b)".
    pub fn thinkingLabelForTesting(self: *const ThriftyApp, alloc: std.mem.Allocator) ![]u8 {
        const rest = try self.thinkingLabel(alloc);
        return std.fmt.allocPrint(alloc, "•{s}", .{rest});
    }

    /// Línea resumen del turno al estilo fx: "19s (↑4 ↓310)" en dim,
    /// debajo de la respuesta, con los tokens reportados por el modelo.
    fn writeTurnSummary(self: *ThriftyApp, msg: std.json.Value) !void {
        // La línea suma TODAS las llamadas del turno (antes: solo la última,
        // PLAN_PARIDAD_CACHE_DSH T3). Un turno sin ninguna llamada facturada
        // y un mensaje sin tokens no pintan línea, como siempre.
        const turn = self.turnTokens();
        var t = turn.totals;
        if (turn.calls == 0) {
            if (msg != .object) return;
            const extra = msg.object.get("extra") orelse return;
            if (extra != .object) return;
            if (extra.object.get("prompt_tokens") == null and extra.object.get("completion_tokens") == null) return;
            // Mensaje con uso que todavía no está en el historial: su uso.
            if (usageOf(msg)) |own| t = own;
        }
        const elapsed_f = fsutil.nowF64() - self.turn_started_s;
        const elapsed_s: i64 = @intFromFloat(@max(elapsed_f, 0));
        var eb: [24]u8 = undefined;
        var tb1: [16]u8 = undefined;
        var tb2: [16]u8 = undefined;
        var tb3: [16]u8 = undefined;
        var tb4: [16]u8 = undefined;
        var pb: [64]u8 = undefined;
        const elapsed_txt: []const u8 = if (elapsed_s >= 3600)
            fmtElapsed(&eb, elapsed_s)
        else
            (std.fmt.bufPrint(&eb, "{d}s", .{elapsed_s}) catch "");
        // fx (buildCompletedTurnLabel): el resumen vive en la columna del
        // marcador — dos espacios, alineado con la prosa del assistant. Con
        // cache reportado, como el TurnUsagePanel de DSH: lo nuevo, lo que
        // sirvió el cache con su hit a un decimal y la salida.
        const line = if (t.cached == 0 and t.cache_write == 0)
            try std.fmt.allocPrint(self.alloc, "\x1b[2m  {s} (↑{s} ↓{s})\x1b[0m\n\n", .{
                elapsed_txt,
                activity_status.formatTokenCountCompact(&tb1, t.prompt),
                activity_status.formatTokenCountCompact(&tb2, t.completion),
            })
        else blk: {
            var wb: [40]u8 = undefined;
            const write_seg = if (t.cache_write > 0)
                std.fmt.bufPrint(&wb, " · {s} write", .{activity_status.formatTokenCountCompact(&tb4, t.cache_write)}) catch ""
            else
                "";
            break :blk try std.fmt.allocPrint(self.alloc, "\x1b[2m  {s} (↑{s} new · {s} cached {s}{s} ↓{s})\x1b[0m\n\n", .{
                elapsed_txt,
                activity_status.formatTokenCountCompact(&tb1, t.fresh()),
                activity_status.formatTokenCountCompact(&tb3, t.cached),
                pctText(&pb, t.hitText(pb[32..], .tenths)),
                write_seg,
                activity_status.formatTokenCountCompact(&tb2, t.completion),
            });
        };
        defer self.alloc.free(line);
        // fx deja una línea en blanco entre la respuesta y el resumen.
        try self.ensureBlankLineBefore();
        try self.shell.writeTranscript(self.alloc, &self.metrics, line, true);
    }

    /// Garantiza al menos UNA línea en blanco al final del transcript antes de
    /// escribir el siguiente bloque (fx separa con "\n\n").
    fn ensureBlankLineBefore(self: *ThriftyApp) !void {
        const transcript = self.shell.transcript.items;
        var trailing_newlines: usize = 0;
        while (trailing_newlines < transcript.len and
            transcript[transcript.len - 1 - trailing_newlines] == '\n') : (trailing_newlines += 1)
        {}
        if (trailing_newlines >= 2) return;
        const filler: []const u8 = if (trailing_newlines == 1) "\n" else "\n\n";
        try self.shell.writeTranscript(self.alloc, &self.metrics, filler, true);
    }

    // ---------- frame: footer fx real (composeFooterFrame) ----------

    /// Construye el FooterPlannerInput con el estado real del composer.
    pub fn footerPlannerInput(self: *ThriftyApp) footer_paint_plan.FooterPlannerInput {
        const text = self.composer.edit_state.input.items;
        const source: visual_layout.Source = .{
            .input = text,
            .cursor = self.composer.edit_state.cursor,
            .terminal_cols = self.shell.layout.cols,
        };
        // fx inputRowLimit: el composer puede crecer a media pantalla.
        const row_limit = input_presentation.inputRowLimit(self.shell.layout.content_bottom);
        const resolved = self.composer_layout_cache.resolve(
            self.alloc,
            source,
            self.composer.edit_state.selection_anchor,
            row_limit,
        );
        const summary = resolved.summary;
        const capped = input_presentation.cappedInputRows(summary.total_rows, self.shell.layout.content_bottom, true);
        // La cola (mensajes enviados mientras el turno trabaja) va sobre el
        // composer. fx la reserva en su proyección del footer; aquí el plan se
        // arma a mano y antes se pasaba `banner_active = false`: la cola
        // existía pero nunca se pintaba.
        const ctx = self.renderContext();
        const banner_fit = footer_surface_frame.clampSteeringBannerRows(
            render_input.steeringBannerRows(ctx, self.shell.layout.cols),
            self.shell.layout.rows,
            true,
            1,
            capped.input_extra,
        );
        // En una terminal baja la cola no se come la pantalla: a lo más la
        // mitad de lo que queda sobre el composer, sin contar la fila de
        // actividad del turno (con 12 filas: un mensaje, las teclas y aire).
        const rows_above_composer = self.shell.layout.rows -| (footer_layout.reservedBaseRows(true, 1) +| 1 +| capped.input_extra);
        const banner_rows = @min(banner_fit, @max(@as(u16, 3), (rows_above_composer -| 1) / 2));
        // Banda del picker (fx): /model usa el model menu; el slash menu se
        // reserva cuando el composer empieza con "/" y hay resultados.
        var picker_rows: u16 = 0;
        var picker_kind: input_presentation.PickerKind = .slash;
        if (self.model_picker.open) {
            const budget = picker_presentation.inlinePickerRowBudgetCapped(
                self.shell.layout.rows,
                capped.input_extra,
                banner_rows,
                model_menu_presentation.max_inline_rows,
            );
            picker_rows = model_menu_presentation.menuRowCount(
                self.modelMenuProjection(),
                self.shell.layout.cols,
                budget,
            );
            picker_kind = .models;
        } else if (self.session_picker.open) {
            const budget = picker_presentation.inlinePickerRowBudgetCapped(
                self.shell.layout.rows,
                capped.input_extra,
                banner_rows,
                resume_menu_presentation.max_inline_rows,
            );
            picker_rows = resume_menu_presentation.menuRowCount(
                self.sessionMenuProjection(),
                self.shell.layout.cols,
                budget,
            );
            picker_kind = .sessions;
        } else if (self.filePickerActive()) {
            picker_rows = picker_presentation.filePickerReservedRows(
                self.shell.layout.rows,
                capped.input_extra,
                banner_rows,
            );
            picker_kind = .file;
        } else if (self.slashMenuActive()) {
            const budget: usize = picker_presentation.inlinePickerRowBudget(
                self.shell.layout.rows,
                capped.input_extra,
                banner_rows,
            );
            picker_rows = @intCast(@min(self.slashCompletionCount(), budget));
            picker_kind = .slash;
        }
        return .{
            .active_label = self.turnActivityLabel(),
            .activity_projection = if (self.turnActivityLabel()) |label|
                .{ .turn_thinking = .{
                    .label = label,
                    .tone = if (self.auto_retry_until_ms > 0 or self.ib.retry.attempt.load(.acquire) > 0) .warning else .thinking,
                } }
            else
                .none,
            .ctx = ctx,
            .place_mid_line_active = false,
            .input_extra = capped.input_extra,
            .picker_rows = picker_rows,
            .show_picker = picker_rows > 0,
            .picker_kind = picker_kind,
            .picker_selection_index = switch (picker_kind) {
                .file => self.file_picker.index,
                .models => self.model_picker.index,
                .sessions => self.session_picker.index,
                else => self.composer.picker.slash_completion_index,
            },
            .picker_window_start = switch (picker_kind) {
                .file => self.file_picker.window_start,
                .models => self.model_picker.window_start,
                .sessions => self.session_picker.window_start,
                else => self.composer.picker.slash_completion_window_start,
            },
            .file_picker_items = if (picker_kind == .file) self.file_picker.results.items else &.{},
            .picker_start_col = 1,
            .footer_extra_rows = capped.input_extra +| banner_rows +| (if (picker_rows > 0) picker_rows +| 1 else 0),
            .footer_gap_active = banner_rows > 0,
            .banner_active = banner_rows > 0,
            .banner_rows = banner_rows,
            .total_lines = capped.total_lines,
            .input_display = text,
            .input_cursor = self.composer.edit_state.cursor,
            .input_summary = .{
                .total_rows = @max(summary.total_rows, 1),
                .cursor = summary.cursor,
                .anchor = summary.anchor,
            },
            .input_window = resolved.window,
        };
    }

    /// Label de actividad del turno (footer): el reintento en vuelo gana al
    /// «• Thinking» (politica-reintentos) — un 503 con su espera visible en
    /// vez de un spinner mudo. null si no hay nada que mostrar.
    fn retryActivityLabel(self: *ThriftyApp) ?[]const u8 {
        // Espera del reintento automático del paso: gana a todo, con su
        // cuenta atrás.
        if (self.auto_retry_until_ms > 0) {
            const now_ms: i64 = @intFromFloat(root.fsutil.nowF64() * 1000);
            const left_s: u64 = @intCast(@max(0, self.auto_retry_until_ms - now_ms + 999) / 1000);
            return std.fmt.bufPrint(&self.retry_label_buf, "⚠ reintento automático {d} en {d}s · {s} · Esc cancela", .{
                self.auto_retry_attempt,
                left_s,
                self.auto_retry_cause_buf[0..self.auto_retry_cause_len],
            }) catch null;
        }
        const retry = &self.ib.retry;
        const attempt = retry.attempt.load(.acquire);
        if (self.thinking and attempt > 0) {
            var cause_buf: [32]u8 = undefined;
            const cause: []const u8 = switch (retry.reason.load(.acquire)) {
                .http => std.fmt.bufPrint(&cause_buf, "HTTP {d}", .{retry.status.load(.acquire)}) catch "HTTP",
                .connection => "sin conexión",
                .timeout => "sin respuesta",
                .none => "",
            };
            const until = retry.wait_until_ms.load(.acquire);
            if (until > 0) {
                const now_ms: i64 = @intFromFloat(root.fsutil.nowF64() * 1000);
                const left_s: u64 = @intCast(@max(0, until - now_ms + 999) / 1000);
                return std.fmt.bufPrint(&self.retry_label_buf, "⚠ reintentando {d}/{d} en {d}s · {s}", .{ attempt, retry.max.load(.acquire), left_s, cause }) catch null;
            }
            return std.fmt.bufPrint(&self.retry_label_buf, "⚠ reintentando {d}/{d} · {s}", .{ attempt, retry.max.load(.acquire), cause }) catch null;
        }
        return null;
    }

    fn turnActivityLabel(self: *ThriftyApp) ?[]const u8 {
        if (self.retryActivityLabel()) |label| return label;
        if (self.stream.active) return "• Thinking";
        return null;
    }

    fn grepyIndexingBadge(self: *ThriftyApp) ?[]const u8 {
        const r = grepy_runtime.getCurrent() orelse return null;
        const mask = r.refreshing.load(.acquire);
        if (mask == 0) return null;
        const engine: []const u8 = if (r.isRefreshing(.semble))
            "semble"
        else if (r.isRefreshing(.codegraph))
            "codegraph"
        else if (r.isRefreshing(.cbm))
            "cbm"
        else
            "grepy";
        const spin = spinnerGlyph(io_mod.milliTimestamp());
        return std.fmt.bufPrint(&self.indexing_badge_buf, "{s} indexing {s}", .{ spin, engine }) catch null;
    }

    /// RenderContext mínimo del cascarón (la forma del testContext de fx).
    pub fn renderContext(self: *ThriftyApp) render_input.RenderContext {
        const cum = self.cumulativeTokens();
        const indexing_label = self.grepyIndexingBadge();
        return .{
            .slash_registry = self.slash_registry,
            .stream = self.stream,
            .compaction = self.compaction_progress.snapshot,
            // Thrifty UX (post-entrega 4): mientras el query está en vuelo
            // la bandera nativa de fx proyecta "• Thinking" en el footer
            // (mismo camino que el test "pending prompt projects thinking
            // before the worker stream starts" de render_input).
            .pending_prompt_activity = self.thinking,
            .has_api_key = true,
            .model = self.opts.model_label,
            .permission_mode = if (self.full_access) .yolo else .ask,
            .effort = self.effort,
            .model_supports_effort = true,
            .ctrl_c_pending = self.isCtrlCPending(),
            .now_ms = ThriftyApp.nowMillisForTesting(),
            .model_menu = self.modelMenuProjection(),
            .session_menu = self.sessionMenuProjection(),
            .file_query_active = self.filePickerActive(),
            .file_completions = self.file_picker.results.items,
            .file_completion_has_selection = true,
            .steering_messages = self.steering_queue.items,
            // La cola se ve mientras tenga algo: con el modelo pensando, con
            // un comando corriendo y entre un turno encolado y el siguiente.
            .steering_waits_for_boundary = self.steering_queue.items.len > 0,
            .queue_panel = if (self.steering_queue.items.len > 0) .{
                .delivery = if (self.queue_send_now) .next_step else .task_end,
                .selected = self.queue_selected,
                .can_send_now = !self.queue_send_now and self.hasSteeringForModel(),
                .has_draft = self.composer.edit_state.input.items.len > 0,
                .is_light = ui_render.is_light,
            } else null,
            .todo_panel = if (self.todoPanelVisible()) .{
                .items = self.todos,
                .is_light = ui_render.is_light,
                .truecolor = ui_render.truecolorIsEnabled(),
                .color_enabled = ui_render.colorEnabled(),
            } else null,
            .statusline = .{
                .workspace_label = self.workspace_label,
                .git_branch = self.git_branch,
                // La ventana se mide contra la ÚLTIMA llamada (ocupación
                // actual), no contra la suma de la sesión; y el denominador es
                // el real del modelo, o ninguno (sin inventar 200k).
                // Sin compactar, la última medición es exacta. Tras compactar,
                // esa medición describe un request que ya no viaja: se publica
                // la próxima petición estimada.
                .context_used = if (self.compaction_state.active())
                    self.estimatedContextTokens()
                else
                    self.contextTokens(),
                .context_total = self.opts.context_window,
                // fx: `statusline_context` es preferencia y su default es
                // FALSE (app_lifecycle.zig). El cascarón lo forzaba en true y
                // eso metía la ventana en el statusline, cuyo formato
                // `{d}k/{d}k` lee `1000k` para 1M y `0k` para 800 tokens. El
                // badge ya publica la ventana en gramática compacta
                // (`ctx 16.4k/1M 1%`), así que se respeta el default del fork.
                .context_in_statusline = false,
                // CONTRATO_CACHE_TOKENS: split de Maka. `cached` se publica
                // tal cual lo reportó el proveedor (sin clampear al prompt) y
                // la banda fresca es `max(prompt - cached, miss, 0)`: el
                // residual cubre a quien sólo reporta el cache y el miss
                // declarado queda de piso.
                .cached_tokens = cum.cached,
                // Con escrituras de cache la banda fresca las excluye y van
                // en su propia banda (T4); el denominador del hit no cambia.
                .uncached_tokens = cum.fresh(),
                .cache_write_tokens = cum.cache_write,
                .output_tokens = cum.completion,
                .compaction_count = self.compaction_state.generations,
                .indexing_label = indexing_label,
            },
            .input = &self.composer,
        };
    }

    /// Renderiza el footer con el pipeline REAL de fx (planFooterPaint +
    /// composeFooterFrame). El caller posee el frame devuelto (deinit).
    pub fn renderFooter(self: *ThriftyApp) !footer_viewport.ComposedFooterFrame {
        var planner_input = self.footerPlannerInput();
        // Menú slash de fx: prepareSlashMenu + layout (cabecera y hint
        // incluidos). Se reutiliza el preparado mientras el prefijo no cambie.
        if (planner_input.show_picker and planner_input.picker_kind == .slash) {
            const prefix = input_presentation.slashInputPrefix(
                self.slash_registry,
                self.composer.edit_state.input.items,
            );
            const h = std.hash.Wyhash.hash(0x736c_6173_685f_6d6e, prefix);
            if (!self.slash_cache_valid or self.slash_cache_hash != h or self.slash_cache_len != prefix.len) {
                self.prepared_slash_menu.deinit(self.alloc);
                self.prepared_slash_menu = try picker_presentation.prepareSlashMenu(
                    self.alloc,
                    self.slash_registry,
                    prefix,
                    &.{},
                );
                self.slash_cache_hash = h;
                self.slash_cache_len = prefix.len;
                self.slash_cache_valid = true;
            }
            planner_input.prepared_slash_menu = &self.prepared_slash_menu;
            if (picker_presentation.preparedSlashMenuLayout(
                &self.prepared_slash_menu,
                planner_input.picker_selection_index,
                planner_input.picker_window_start,
                self.shell.layout.rows,
                planner_input.input_extra,
                planner_input.banner_rows,
            )) |layout| {
                planner_input.slash_menu_layout = layout;
                planner_input.picker_rows = layout.row_count;
                planner_input.footer_extra_rows = planner_input.input_extra +| planner_input.banner_rows +| layout.row_count +| 1;
            } else {
                planner_input.show_picker = false;
                planner_input.picker_rows = 0;
                planner_input.footer_extra_rows = planner_input.input_extra +| planner_input.banner_rows;
            }
        } else if (self.slash_cache_valid) {
            self.prepared_slash_menu.deinit(self.alloc);
            self.prepared_slash_menu = .{};
            self.slash_cache_valid = false;
        }
        const frame_plan = footer_paint_plan.planFooterPaint(&self.shell, planner_input);
        return footer_paint_plan.composeFooterFrame(self.alloc, &self.shell, planner_input, frame_plan.paint);
    }

    // ---------- frame: composición con filas absolutas (fx frame_layout) ----------

    fn isProcessActive(self: *const ThriftyApp) bool {
        return self.stream.active or
            self.thinking or
            self.current_activity != null or
            self.compactionActive() or
            self.auto_retry_until_ms > 0 or
            self.command_pending.load(.acquire) or
            self.active_parallel_group != null;
    }

    fn baseTerminalTitle(self: *const ThriftyApp, buf: *[256]u8) []const u8 {
        if (self.session_title) |t| {
            if (t.len > 0) return t;
        }
        if (self.workspace_label.len > 0) {
            return std.fmt.bufPrint(buf, "thrifty · {s}", .{self.workspace_label}) catch self.workspace_label;
        }
        return "thrifty";
    }

    /// Emite los indicadores de ventana/pestaña del terminal (OSC 9;4 barra
    /// superior, OSC 7501 estado de programa y OSC 2 título con círculo
    /// animado mientras un proceso está activo). En reposo sin cambios no
    /// escribe bytes.
    fn syncTerminalActivityChrome(self: *ThriftyApp, now_ms: i64) !void {
        const desired_state: ui_render.TerminalProgressState = if (!self.isProcessActive())
            .idle
        else if (self.awaiting_approval)
            .blocked
        else
            .working;

        const state_changed = desired_state != self.last_chrome_state;
        const keepalive_due = desired_state == .working and blk: {
            const last_sent = self.last_osc94_sent_ms orelse break :blk true;
            break :blk now_ms - last_sent >= osc94_keepalive_ms;
        };
        if (state_changed or keepalive_due) {
            const osc94 = switch (desired_state) {
                .idle => ui_render.osc_progress_clear,
                .working => ui_render.osc_progress_indeterminate,
                .blocked => ui_render.osc_progress_paused,
            };
            try self.emitRawBoth(osc94);
            self.last_osc94_sent_ms = if (desired_state == .idle) null else now_ms;
        }
        if (state_changed) {
            const osc7501 = switch (desired_state) {
                .idle => ui_render.osc_program_status_idle,
                .working => ui_render.osc_program_status_working,
                .blocked => ui_render.osc_program_status_blocked,
            };
            try self.emitRawBoth(osc7501);
            self.last_chrome_state = desired_state;
        }

        var base_buf: [256]u8 = undefined;
        const base_title = self.baseTerminalTitle(&base_buf);
        const prefix: []const u8 = if (desired_state == .working)
            ui_render.titleSpinnerGlyph(now_ms)
        else
            "";
        var title_osc_buf: [ui_render.terminal_title_max_osc_bytes]u8 = undefined;
        const title_osc = ui_render.formatTerminalTitleOsc(prefix, base_title, &title_osc_buf);
        const last_title = self.last_chrome_title_buf[0..self.last_chrome_title_len];
        if (title_osc.len > 0 and !std.mem.eql(u8, title_osc, last_title)) {
            try self.emitRawBoth(title_osc);
            @memcpy(self.last_chrome_title_buf[0..title_osc.len], title_osc);
            self.last_chrome_title_len = title_osc.len;
        }
    }

    pub fn syncTerminalChromeAtForTesting(self: *ThriftyApp, now_ms: i64) !void {
        self.frame_delta.clearRetainingCapacity();
        try self.syncTerminalActivityChrome(now_ms);
    }

    /// Arma el frame con GEOMETRÍA ABSOLUTA, como el pipeline de fx: la
    /// banda del transcript (filas 1..N, anclada abajo), la fila de
    /// actividad "• Thinking" y la banda del footer en las filas que el plan
    /// fx les asigna. Cada fila se posiciona con CUP — el terminal nunca
    /// scrollea por el frame — y el cursor del composer queda en su fila.
    fn paintFrame(self: *ThriftyApp) !void {
        self.probeAndApplyTerminalSize();
        self.idle_sig.valid = false;
        return self.paintFrameAssumedProbed();
    }

    fn paintFrameAssumedProbed(self: *ThriftyApp) !void {
        if (self.resizeHold()) return;
        if (self.terminal_too_small or self.shell.layout.rows <= 4) {
            try self.paintTooSmall();
            return;
        }
        self.too_small_shown = false;
        // El label del turno lee tokens del turno en cada frame: sin esto el
        // reloj avanza pero "(up ... down ...)" se queda en cero.
        self.syncStreamProgress();
        self.frame_delta.clearRetainingCapacity();
        self.frame_seq += 1;
        // Visor de detalle: entra/sale de la pantalla alterna (fx full
        // transcript). Al salir, ?1049l restaura el scrollback y el
        // reconcile re-asienta la franja inline.
        if (self.detail_just_closed) {
            self.detail_just_closed = false;
            try self.emitRawBoth("\x1b[?1049l");
            exit_guard.noteAltScreen(false);
        }
        if (self.detail.open and self.detail.just_opened) {
            self.detail.just_opened = false;
            try self.emitRawBoth("\x1b[?1049h\x1b[2J\x1b[H");
            exit_guard.noteAltScreen(true);
            self.invalidateFrameRowsCache();
            self.inline_pending_reconcile = true;
        }
        const layout = self.shell.layout;
        if (self.inline_owned_top == 0) {
            const seed: u16 = if (self.opts.start_row > 0)
                @min(self.opts.start_row, layout.rows)
            else
                layout.rows;
            self.inline_owned_top = seed;
            self.inline_doc_edge = seed;
        }
        // Invariante de cada frame: el borde vivo nunca queda bajo el tope de
        // la banda (las filas libres están entre ambos, nunca al revés).
        if (self.inline_doc_edge == 0 or self.inline_doc_edge > self.inline_owned_top) {
            self.inline_doc_edge = self.inline_owned_top;
        }
        var footer = try self.renderFooter();
        defer footer.deinit(self.alloc);
        // Banda del footer (filas LOCALES del plan fx) y fila de actividad.
        var footer_max: u16 = 0;
        var top_local: u16 = layout.rows;
        for (footer.rows.items) |r| {
            footer_max = @max(footer_max, r.row);
            top_local = @min(top_local, r.row);
        }
        footer_max = @max(footer_max, footer.cursor.row);
        const footer_h: u16 = if (footer.rows.items.len > 0)
            footer_max - top_local + 1
        else
            0;
        // La fila de actividad vive todo el turno, no solo mientras se
        // espera al modelo: durante un comando dice "Running · bash: ...".
        const thinking_on = (self.stream.active or self.thinking or self.current_activity != null or self.compactionActive() or self.auto_retry_until_ms > 0) and layout.rows > 1;
        var band_h: u16 = footer_h + @as(u16, if (thinking_on) 1 else 0);

        const overlay = self.detail.open;

        // Documento: líneas completas liberables + cola parcial del streaming.
        try self.keepInlineDocInBounds();
        const doc = self.shell.transcript.items;
        const release_up_to = docReleaseBoundary(doc);
        const partial = doc[release_up_to..];
        const partial_rows: u32 = if (overlay) 0 else @min(docVisualRows(partial, layout.cols), @as(u32, layout.rows));

        // Vista previa del razonamiento o actividad en vivo (workers / tail de comando)
        // debajo de la fila de estado, solo si cabe en la pantalla.
        if (!self.command_pending.load(.acquire) or self.active_parallel_group != null) {
            self.live_tail_peak = 0;
        }
        var preview_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer preview_arena.deinit();
        const preview_rows: []const []const u8 = if (thinking_on and self.thinking and !overlay and self.auto_retry_until_ms == 0 and self.ib.retry.attempt.load(.acquire) == 0 and !self.compactionActive())
            try self.thinkingPreviewRows(preview_arena.allocator(), layout, @as(u32, band_h) + partial_rows)
        else if (thinking_on and !overlay and self.auto_retry_until_ms == 0 and self.ib.retry.attempt.load(.acquire) == 0 and !self.compactionActive() and (self.active_parallel_group != null or self.command_pending.load(.acquire)))
            try self.liveActivityRows(preview_arena.allocator(), layout, @as(u32, band_h) + partial_rows)
        else
            &.{};
        band_h += @intCast(preview_rows.len);

        // Aire entre el documento y "• Thinking": una fila en blanco propia
        // de la franja, salvo que lo de arriba ya sea una línea en blanco o
        // la pantalla no tenga sitio.
        const thinking_gap: u16 = if (thinking_on and !overlay and
            thinkingNeedsGap(doc[0..release_up_to], partial) and
            @as(u32, band_h) + 1 + partial_rows <= layout.rows) 1 else 0;
        band_h += thinking_gap;

        // Pantalla diminuta: la franja propia nunca excede la pantalla.
        if (!overlay and @as(u32, band_h) + partial_rows > layout.rows) {
            band_h = @intCast(@as(u32, layout.rows) - partial_rows);
        }

        // Geometría a la que va la franja, medida desde el borde vivo del
        // documento: con filas libres (una banda asentada que encogió) el
        // tope de la banda sigue abajo y un tick en reposo no escribe nada.
        const want_now = inlineBandWant(self.inline_doc_edge, partial_rows, band_h);
        const target_bottom: u32 = if (self.inline_seated or want_now > layout.rows) layout.rows else want_now;
        const target_top: u32 = target_bottom + 1 - partial_rows - @as(u32, band_h);
        const doc_content_tick = !overlay and (self.inline_pending_reconcile or
            !self.inline_ever_painted or
            self.inline_doc_emitted < release_up_to or
            self.inline_partial_len != partial.len);
        const band_shifted = !overlay and (self.inline_prev_band_bottom != target_bottom or
            self.inline_owned_top != target_top);
        const pure_unseated_resize = !doc_content_tick and band_shifted and
            !self.inline_seated and want_now <= layout.rows and
            target_top == self.inline_owned_top and partial.len == 0;
        const doc_tick = doc_content_tick or (band_shifted and !pure_unseated_resize);

        var band_bottom: u32 = undefined;
        var band_top: u32 = undefined;
        if (overlay) {
            band_bottom = layout.rows;
            band_top = band_bottom - @as(u32, band_h) + 1;
            try self.paintDetailPanel(@intCast(band_top));
        } else {
            if (self.inline_pending_reconcile) {
                try self.emitInlineReconcile(release_up_to, partial_rows, band_h);
            } else if (doc_tick) {
                try self.emitInlineAppend(release_up_to);
            }

            // Asiento: la franja sigue el borde vivo del documento; al
            // desbordar, los newlines scrollean el tope del documento hacia
            // el scrollback y la banda queda anclada al borde inferior (fx:
            // release). Se mide desde el borde vivo: las filas libres que dejó
            // una encogida se ocupan antes de scrollear nada.
            const old_top = self.inline_owned_top;
            const want = inlineBandWant(self.inline_doc_edge, partial_rows, band_h);
            if (want > layout.rows) {
                try self.seatOwnedBand(want - layout.rows);
                self.inline_seated = true;
            }
            band_bottom = if (self.inline_seated) layout.rows else want;
            if (band_bottom > layout.rows) band_bottom = layout.rows;
            band_top = band_bottom + 1 - partial_rows - @as(u32, band_h);
            if (self.inline_seated and band_top > old_top) {
                // La banda asentada encoge: las filas que suelta quedan LIBRES
                // entre la fila de actividad y el footer y el documento las
                // llena antes de scrollear (antes la siguiente línea se
                // escribía bajo ellas y quedaban en blanco para siempre). El
                // ED 0J del append ya las dejó en blanco, así que este DL no
                // mueve nada visible: es el borrado que fija tui-retoques y
                // nunca toca filas del documento (arranca en el borde vivo).
                const from: u32 = @max(old_top, self.inline_doc_edge);
                if (band_top > from) {
                    var delete_head: [24]u8 = undefined;
                    const cup_delete = std.fmt.bufPrint(&delete_head, "\x1b[{d};1H", .{from}) catch "";
                    if (cup_delete.len > 0) {
                        try self.emitRawBoth(cup_delete);
                        var released: u32 = 0;
                        while (released < band_top - from) : (released += 1) {
                            try self.emitRawBoth("\x1b[M");
                        }
                    }
                }
            }
            self.inline_owned_top = @intCast(band_top);
        }

        // Lo que sigue al documento (cola parcial, aire, actividad y vista
        // previa) arranca en su borde vivo; el footer, en el fondo de la
        // banda. Entre ambos quedan las filas libres de una encogida.
        const flow_top: u32 = if (overlay) band_top else self.inline_doc_edge;

        // Cola parcial del streaming: fila propia con wrap nativo (fx
        // transcriptRowBytes is_partial_tail) — se repinta entera hasta que
        // su '\n' la libera al documento.
        if (partial.len > 0 and !overlay) {
            var phead: [24]u8 = undefined;
            const pcup = try std.fmt.bufPrint(&phead, "\x1b[{d};1H", .{flow_top});
            try self.emitRawBoth(pcup);
            try self.emitRawBoth("\x1b[?7h");
            try self.emitRawBoth(partial);
            try self.emitRawBoth("\x1b[?7l");
        }
        if (thinking_on and !overlay) {
            if (thinking_gap > 0) try self.emitFrameRow(@intCast(flow_top + partial_rows), "");
            var trow: std.ArrayList(u8) = .empty;
            defer trow.deinit(self.alloc);
            try self.thinkingRowText(&trow);
            const thinking_row = flow_top + partial_rows + thinking_gap;
            try self.emitFrameRow(@intCast(thinking_row), trow.items);
            for (preview_rows, 0..) |text, k| {
                try self.emitFrameRow(@intCast(thinking_row + 1 + k), text);
            }
        }
        const footer_offset: i32 = @as(i32, @intCast(band_bottom)) - @as(i32, footer_max);
        for (footer.rows.items) |r| {
            const abs: u16 = @intCast(@max(1, @as(i32, r.row) + footer_offset));
            try self.emitFrameRow(abs, r.text.items);
        }
        // Solo el tick de banda (sin documento) necesita limpiar filas que la
        // franja dejó libres (p.ej. al encoger el composer).
        if (!doc_tick) try self.clearStaleFrameRows();
        if (self.pending_turn_bell) {
            self.pending_turn_bell = false;
            try self.appendFrameLog("\x07");
            try self.frame_delta.appendSlice(self.alloc, "\x07");
        }
        try self.syncTerminalActivityChrome(io_mod.milliTimestamp());
        // Cursor del composer en fila/col absolutas, visible (fx termina cada
        // frame posicionando el cursor del composer). Al DELTA solo va el
        // cursor cuando hubo filas o el cursor cambió: un tick en reposo no
        // escribe NADA al terminal (sin tráfico, sin flicker).
        const cursor_row_abs: u16 = @intCast(@max(1, @as(i32, footer.cursor.row) + footer_offset));
        var cup: [24]u8 = undefined;
        const cup_bytes = try std.fmt.bufPrint(&cup, "\x1b[{d};{d}H", .{ cursor_row_abs, footer.cursor.col });
        const show_bytes: []const u8 = if (footer.cursor_visible) "\x1b[?25h" else "\x1b[?25l";
        const rows_dirty = self.frame_delta.items.len > 0;
        const cursor_moved = cursor_row_abs != self.last_cursor_row or
            footer.cursor.col != self.last_cursor_col or
            footer.cursor_visible != self.last_cursor_visible;
        try self.appendFrameLog(cup_bytes);
        try self.appendFrameLog(show_bytes);
        if (rows_dirty or cursor_moved) {
            try self.frame_delta.appendSlice(self.alloc, cup_bytes);
            try self.frame_delta.appendSlice(self.alloc, show_bytes);
            self.last_cursor_row = cursor_row_abs;
            self.last_cursor_col = footer.cursor.col;
            self.last_cursor_visible = footer.cursor_visible;
        }

        self.inline_partial_len = partial.len;
        self.inline_prev_band_bottom = band_bottom;
        self.inline_ever_painted = true;
        if (!overlay) {
            self.inline_pending_reconcile = false;
            self.inline_clear_scrollback = false;
            self.inline_painted_rows = layout.rows;
            self.inline_painted_cols = layout.cols;
            self.inline_painted_band_bottom = @intCast(band_bottom);
            self.inline_painted_cursor_row = cursor_row_abs;
            self.inline_painted_cursor_col = footer.cursor.col;
            self.inline_painted_release = release_up_to;
            self.dropPaintedAnswer();
        }

        // Borde de la franja para el handler de señales fatales: una muerte
        // externa la borra como prepareInlineExit (desde el borde vivo: la
        // fila de actividad puede estar sobre el tope de la banda).
        exit_guard.noteBandTop(self.inline_doc_edge);
        if (self.opts.record_frame_log and self.frame.items.len > frame_log_cap * 2) {
            const excess = self.frame.items.len - frame_log_cap;
            std.mem.copyForwards(u8, self.frame.items[0..frame_log_cap], self.frame.items[excess..]);
            self.frame.items.len = frame_log_cap;
        }
        if (self.frame_delta.items.len > 0) self.last_frame_out_ms = io_mod.milliTimestamp();
        if (self.opts.frame_sink) |sink| sink.write(sink.ctx, self.frame_delta.items);
    }

    /// Pantalla de 4 filas o menos: el aviso, una sola vez por episodio, en
    /// la fila del cursor (la del caret, que el terminal lleva consigo al
    /// encoger) con CR + EL 2: ni CUP ni ED, así que nada del documento se
    /// borra para pintarlo. Antes era un ED 2 que ni siquiera llegaba al
    /// terminal (quedaba en el delta sin enviarse) y que en tmux e iTerm2
    /// habría subido la pantalla al historial (F5).
    fn paintTooSmall(self: *ThriftyApp) !void {
        if (self.too_small_shown) return;
        self.too_small_shown = true;
        self.frame_delta.clearRetainingCapacity();
        const msg = "Terminal too small (min 5 rows)";
        const cols: usize = self.shell.layout.cols;
        try self.emitRawBoth("\r\x1b[2K");
        try self.emitRawBoth(msg[0..@min(msg.len, cols)]);
        self.inline_painted_cursor_col = @intCast(@min(msg.len + 1, @max(cols, 1)));
        if (self.opts.frame_sink) |sink| sink.write(sink.ctx, self.frame_delta.items);
    }

    /// Filas de vista previa ya estilizadas ("  │ " + texto tenue en
    /// cursiva): la cola del razonamiento, sin pasar de `maxRows` ni de lo
    /// que queda libre en la pantalla (`used` = franja + cola parcial). No
    /// encoge mientras se piensa: rellena hasta el alto ya pintado.
    fn liveActivityRows(self: *ThriftyApp, alloc: std.mem.Allocator, layout: types.Layout, used: u32) ![]const []const u8 {
        const room: usize = @as(usize, layout.rows) -| used;
        if (room == 0 or layout.cols < 24) return &.{};
        if (self.active_parallel_group) |group| {
            return self.parallelWorkerRows(alloc, group, layout.cols, room);
        }
        if (self.command_pending.load(.acquire)) {
            return self.singleCommandTailRows(alloc, layout.cols, room);
        }
        return &.{};
    }

    pub const LiveTelemetryTone = enum {
        normal,
        working_silent,
        stalled,
    };

    pub const LiveTelemetryLine = struct {
        text: []const u8,
        tone: LiveTelemetryTone,
    };

    pub fn formatDurationCompact(buf: []u8, ms: i64) []const u8 {
        const secs_total: i64 = @divTrunc(@max(ms, 0), 1000);
        const secs = @mod(secs_total, 60);
        const total_minutes = @divTrunc(secs_total, 60);
        const mins = @mod(total_minutes, 60);
        const hours = @divTrunc(total_minutes, 60);
        if (hours > 0) return std.fmt.bufPrint(buf, "{d}h{d}m{d}s", .{ hours, mins, secs }) catch "";
        if (mins > 0) return std.fmt.bufPrint(buf, "{d}m{d}s", .{ mins, secs }) catch "";
        return std.fmt.bufPrint(buf, "{d}s", .{secs}) catch "";
    }

    pub fn formatByteSizeCompact(buf: []u8, bytes: u64) []const u8 {
        if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "0 B";
        if (bytes < 1024 * 1024) {
            const tenths = (bytes * 10 + 512) / 1024;
            if (tenths % 10 == 0 or tenths >= 1000) return std.fmt.bufPrint(buf, "{d} KB", .{tenths / 10}) catch "1 KB";
            return std.fmt.bufPrint(buf, "{d}.{d} KB", .{ tenths / 10, tenths % 10 }) catch "1 KB";
        }
        const tenths = (bytes * 10 + (512 * 1024)) / (1024 * 1024);
        if (tenths % 10 == 0 or tenths >= 1000) return std.fmt.bufPrint(buf, "{d} MB", .{tenths / 10}) catch "1 MB";
        return std.fmt.bufPrint(buf, "{d}.{d} MB", .{ tenths / 10, tenths % 10 }) catch "1 MB";
    }

    pub fn formatCpuCompact(buf: []u8, cpu_ns: u64) []const u8 {
        const tenths_s = cpu_ns / 100_000_000;
        if (tenths_s < 600) {
            return std.fmt.bufPrint(buf, "{d}.{d}s", .{ tenths_s / 10, tenths_s % 10 }) catch "0.0s";
        }
        const mins = tenths_s / 600;
        const secs = (tenths_s % 600) / 10;
        return std.fmt.bufPrint(buf, "{d}m{d}s", .{ mins, secs }) catch "1m0s";
    }

    pub fn formatLiveCommandTelemetry(
        buf: []u8,
        snap: root.procrun.LiveSnapshot,
        now_ms: i64,
        max_cols: usize,
    ) ?LiveTelemetryLine {
        if (!snap.active or max_cols < 20) return null;
        const elapsed_ms = snap.elapsedMs(now_ms);
        if (elapsed_ms < 1000) return null;
        const silent_ms = snap.silentMs(now_ms);
        const cpu_recent = snap.cpuActiveRecently(now_ms, 15_000);

        var dur_b: [24]u8 = undefined;
        var sil_b: [24]u8 = undefined;
        var cpu_b: [24]u8 = undefined;
        var cpu_age_b: [24]u8 = undefined;
        var bytes_b: [24]u8 = undefined;

        const dur = formatDurationCompact(&dur_b, elapsed_ms);
        const sil = formatDurationCompact(&sil_b, silent_ms);
        const bytes_txt = formatByteSizeCompact(&bytes_b, snap.output_bytes);
        const child = snap.childName();

        var tone: LiveTelemetryTone = .normal;
        var state_buf: [128]u8 = undefined;
        const state_txt: []const u8 = if (silent_ms < 3_000) blk: {
            tone = .normal;
            break :blk if (snap.output_bytes > 0) "recibiendo salida" else "ejecutando";
        } else if (cpu_recent) blk: {
            tone = .working_silent;
            const cpu_txt = formatCpuCompact(&cpu_b, snap.cpu_ns);
            const cpu_age_ms = if (snap.last_cpu_ms > snap.started_ms) @max(0, now_ms - snap.last_cpu_ms) else 0;
            if (cpu_age_ms < 2000) {
                break :blk std.fmt.bufPrint(&state_buf, "trabajando (CPU {s} activa) · sin salida {s}", .{ cpu_txt, sil }) catch "trabajando sin salida";
            }
            const age_txt = formatDurationCompact(&cpu_age_b, cpu_age_ms);
            break :blk std.fmt.bufPrint(&state_buf, "trabajando (CPU {s}, hace {s}) · sin salida {s}", .{ cpu_txt, age_txt, sil }) catch "trabajando sin salida";
        } else if (silent_ms >= 15_000) blk: {
            tone = .stalled;
            if (max_cols >= 84) {
                break :blk std.fmt.bufPrint(&state_buf, "sin salida ni CPU hace {s} (esperando I/O o bloqueado)", .{sil}) catch "sin salida ni CPU";
            }
            break :blk std.fmt.bufPrint(&state_buf, "sin salida ni CPU {s}", .{sil}) catch "sin salida ni CPU";
        } else blk: {
            tone = .normal;
            break :blk std.fmt.bufPrint(&state_buf, "sin salida {s}", .{sil}) catch "sin salida";
        };

        var w: std.Io.Writer = .fixed(buf);
        w.print("cmd {s}", .{dur}) catch return null;
        if (child.len > 0) {
            w.print(" · hijo: {s}", .{child}) catch {};
        }
        w.print(" · {s}", .{state_txt}) catch {};
        if (snap.output_bytes > 0 or silent_ms >= 3_000) {
            w.print(" · {s}", .{bytes_txt}) catch {};
        }
        const hint_suffix = " · ctrl+o ver";
        if (display_width.visibleWidth(w.buffered()) + hint_suffix.len + 2 <= max_cols) {
            w.writeAll(hint_suffix) catch {};
        }
        const clipped = display_width.prefixByWidth(w.buffered(), max_cols);
        if (clipped.len == 0) return null;
        return .{ .text = clipped, .tone = tone };
    }

    fn formatParallelSlotMeta(
        buf: []u8,
        snap: root.procrun.LiveSnapshot,
        now_ms: i64,
    ) ?struct { text: []const u8, tone: LiveTelemetryTone } {
        if (!snap.active) return null;
        const elapsed_ms = snap.elapsedMs(now_ms);
        if (elapsed_ms < 1000) return null;
        const silent_ms = snap.silentMs(now_ms);
        const cpu_recent = snap.cpuActiveRecently(now_ms, 15_000);

        var dur_b: [24]u8 = undefined;
        var sil_b: [24]u8 = undefined;
        var bytes_b: [24]u8 = undefined;
        var cpu_b: [24]u8 = undefined;
        const dur = formatDurationCompact(&dur_b, elapsed_ms);
        const sil = formatDurationCompact(&sil_b, silent_ms);
        const bytes_txt = formatByteSizeCompact(&bytes_b, snap.output_bytes);
        const child = snap.childName();

        var w: std.Io.Writer = .fixed(buf);
        var tone: LiveTelemetryTone = .normal;
        w.print("({s}", .{dur}) catch return null;
        if (child.len > 0) {
            w.print(" · {s}", .{child}) catch {};
        }
        if (silent_ms >= 15_000 and !cpu_recent) {
            tone = .stalled;
            w.print(" · ⚠ sin salida/CPU {s}", .{sil}) catch {};
        } else if (silent_ms >= 5_000 and cpu_recent) {
            tone = .working_silent;
            w.print(" · CPU {s} · sin salida {s}", .{ formatCpuCompact(&cpu_b, snap.cpu_ns), sil }) catch {};
        } else if (snap.output_bytes > 0) {
            w.print(" · {s}", .{bytes_txt}) catch {};
        }
        w.writeAll(")") catch {};
        return .{ .text = w.buffered(), .tone = tone };
    }

    fn parallelWorkerRows(
        self: *const ThriftyApp,
        alloc: std.mem.Allocator,
        group: *parallel_execution.Group,
        cols: u16,
        room: usize,
    ) ![]const []const u8 {
        const total = group.slots.len;
        if (total == 0) return &.{};
        const limit = @min(@min(@as(usize, 4), room), total);
        if (limit == 0) return &.{};

        var order: std.ArrayList(usize) = .empty;
        const priorities = [_]parallel_execution.SlotVisualStatus{ .running, .failed, .completed, .pending, .cancelled };
        for (priorities) |want| {
            for (0..total) |idx| {
                if (order.items.len >= limit) break;
                if (group.slotVisualStatus(idx) == want) try order.append(alloc, idx);
            }
        }
        if (order.items.len == 0) return &.{};

        const now_ms = io_mod.milliTimestamp();
        const spin = spinnerGlyph(now_ms);
        const accent = self.activityPulseStyle(now_ms);
        const max_label_cols = @as(usize, cols) -| 6;
        const out = try alloc.alloc([]const u8, order.items.len);
        for (order.items, 0..) |idx, k| {
            const st = group.slotVisualStatus(idx);
            const raw_cmd = if (idx < self.active_parallel_labels.len) self.active_parallel_labels[idx] else group.slots[idx].cmd;
            var first = std.mem.trim(u8, raw_cmd, " \t\r\n");
            if (std.mem.indexOfScalar(u8, first, '\n')) |nl| first = first[0..nl];
            const clean = tool_rows.sanitizeLine(alloc, first) catch "";
            var meta_buf: [128]u8 = undefined;
            const meta = if (st == .running)
                formatParallelSlotMeta(&meta_buf, group.slots[idx].live_progress.snapshot(), now_ms)
            else
                null;
            const meta_w = if (meta) |m| display_width.visibleWidth(m.text) + 1 else 0;
            const cmd_budget = if (meta != null and max_label_cols > meta_w + 10) max_label_cols - meta_w else max_label_cols;
            const clipped = display_width.prefixByWidth(clean, @max(cmd_budget, 6));
            const icon_style: []const u8 = switch (st) {
                .running => accent,
                .completed => ui_render.green_style,
                .failed => ui_render.red_style,
                .pending, .cancelled => ui_render.dim_style,
            };
            const icon: []const u8 = switch (st) {
                .running => spin,
                .completed => "✔",
                .failed => "✖",
                .pending, .cancelled => "◦",
            };
            const text_style: []const u8 = switch (st) {
                .running => ui_render.hint_style,
                .failed => ui_render.red_style,
                .completed, .pending, .cancelled => ui_render.dim_style,
            };
            if (meta) |m| {
                const clipped_w = display_width.visibleWidth(clipped);
                if (clipped_w + meta_w <= max_label_cols) {
                    const meta_style: []const u8 = switch (m.tone) {
                        .stalled => ui_render.warning_style,
                        .working_silent => ui_render.permission_auto_style,
                        .normal => ui_render.dim_style,
                    };
                    out[k] = try std.fmt.allocPrint(alloc, "  {s}{s}{s} {s}{s}{s} {s}{s}{s}", .{
                        icon_style,
                        icon,
                        ui_render.reset_style,
                        text_style,
                        clipped,
                        ui_render.reset_style,
                        meta_style,
                        m.text,
                        ui_render.reset_style,
                    });
                    continue;
                }
            }
            out[k] = try std.fmt.allocPrint(alloc, "  {s}{s}{s} {s}{s}{s}", .{
                icon_style,
                icon,
                ui_render.reset_style,
                text_style,
                clipped,
                ui_render.reset_style,
            });
        }
        return out;
    }

    /// Extracts up to `limit` non-empty sanitized tail lines in chronological order, honoring `\r` overwrites.
    pub fn extractRecentTailLines(
        alloc: std.mem.Allocator,
        chunk: []const u8,
        max_cols: usize,
        limit: usize,
    ) ![]const []const u8 {
        if (limit == 0 or chunk.len == 0) return &.{};
        var collected: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (collected.items) |row| alloc.free(row);
            collected.deinit(alloc);
        }
        var it = std.mem.splitBackwardsScalar(u8, chunk, '\n');
        while (it.next()) |raw_line| {
            if (collected.items.len >= limit) break;
            // Con '\r' (curl/zig/cargo), mostrar el tramo más reciente de la línea.
            const tail = if (std.mem.lastIndexOfScalar(u8, raw_line, '\r')) |cr| raw_line[cr + 1 ..] else raw_line;
            const trimmed = std.mem.trim(u8, tail, " \t");
            if (trimmed.len == 0) continue;
            const clean = tool_rows.sanitizeLine(alloc, trimmed) catch continue;
            const clipped = display_width.prefixByWidth(clean, max_cols);
            if (clipped.len == 0) {
                alloc.free(clean);
                continue;
            }
            if (clipped.len == clean.len) {
                try collected.append(alloc, clean);
            } else {
                defer alloc.free(clean);
                try collected.append(alloc, try alloc.dupe(u8, clipped));
            }
        }
        std.mem.reverse([]const u8, collected.items);
        return collected.toOwnedSlice(alloc);
    }

    fn singleCommandTailRows(self: *ThriftyApp, alloc: std.mem.Allocator, cols: u16, room: usize) ![]const []const u8 {
        const limit = @min(@as(usize, 4), room);
        if (limit == 0) return &.{};

        const now_ms = io_mod.milliTimestamp();
        const snap = self.live_command_progress.snapshot();
        const max_cols = @max(@as(usize, cols) -| 7, 8);
        var tele_buf: [256]u8 = undefined;
        const telemetry = formatLiveCommandTelemetry(&tele_buf, snap, now_ms, max_cols);
        const tail_limit = if (telemetry != null) limit -| 1 else @min(@as(usize, 3), limit);

        var path_buf: [96]u8 = undefined;
        var lines: []const []const u8 = &.{};
        if (tail_limit > 0) {
            var mem_tail_buf: [2048]u8 = undefined;
            if (self.live_command_progress.copyTail(&mem_tail_buf)) |mem_tail| {
                if (mem_tail.len > 0) {
                    lines = try extractRecentTailLines(alloc, mem_tail, @max(@as(usize, cols) -| 5, 8), tail_limit);
                }
            } else {
                const maybe_path: ?[]const u8 = if (snap.active and snap.outPath().len > 0)
                    snap.outPath()
                else
                    root.procrun.copyFirstLivePath(&path_buf);
                if (maybe_path) |path| {
                    const io = io_mod.getIo();
                    if (std.Io.Dir.cwd().openFile(io, path, .{})) |file| {
                        defer file.close(io);
                        const size = file.length(io) catch 0;
                        if (size > 0) {
                            var raw_buf: [2048]u8 = undefined;
                            const read_len: usize = @intCast(@min(size, raw_buf.len));
                            const offset: u64 = size - read_len;
                            const got = file.readPositionalAll(io, raw_buf[0..read_len], offset) catch 0;
                            if (got > 0) {
                                lines = try extractRecentTailLines(alloc, raw_buf[0..got], @max(@as(usize, cols) -| 5, 8), tail_limit);
                            }
                        }
                    } else |_| {}
                }
            }
        }
        defer if (lines.len > 0) {
            for (lines) |l| alloc.free(l);
            alloc.free(lines);
        };
        const wanted = lines.len + @as(usize, if (telemetry != null) 1 else 0);
        if (wanted == 0 and self.live_tail_peak == 0) return &.{};
        const n = @min(limit, @max(wanted, self.live_tail_peak));
        self.live_tail_peak = @intCast(n);
        if (n == 0) return &.{};
        const out = try alloc.alloc([]const u8, n);
        var row_idx: usize = 0;
        if (telemetry) |tele| {
            const lead_style: []const u8 = switch (tele.tone) {
                .stalled => ui_render.warning_style,
                .working_silent => ui_render.permission_auto_style,
                .normal => ui_render.dim_style,
            };
            const body_style: []const u8 = switch (tele.tone) {
                .stalled => ui_render.warning_style,
                .working_silent => ui_render.hint_style,
                .normal => ui_render.dim_style,
            };
            const badge: []const u8 = switch (tele.tone) {
                .stalled => "⚠ ",
                .working_silent => "↻ ",
                .normal => "⏱ ",
            };
            out[0] = try std.fmt.allocPrint(alloc, "  {s}│{s} {s}{s}{s}{s}{s}", .{
                ui_render.user_card_accent_style,
                ui_render.reset_style,
                lead_style,
                badge,
                body_style,
                tele.text,
                ui_render.reset_style,
            });
            row_idx = 1;
        }
        while (row_idx < n) : (row_idx += 1) {
            const line_idx = if (telemetry != null) row_idx - 1 else row_idx;
            const text = if (line_idx < lines.len) lines[line_idx] else "";
            out[row_idx] = try std.fmt.allocPrint(alloc, "  {s}│{s} {s}{s}{s}", .{
                ui_render.user_card_accent_style,
                ui_render.reset_style,
                ui_render.dim_style,
                text,
                ui_render.reset_style,
            });
        }
        return out;
    }

    fn compactionActive(self: *const ThriftyApp) bool {
        const op = self.compaction_progress.snapshot.operation orelse return false;
        return op.active();
    }

    fn thinkingPreviewRows(self: *ThriftyApp, alloc: std.mem.Allocator, layout: types.Layout, used: u32) ![]const []const u8 {
        if (!self.show_thinking) return &.{};
        const room: usize = (@as(usize, layout.rows) -| used);
        const limit = @min(thinking_preview.maxRows(layout.rows, layout.cols), room);
        if (limit == 0) return &.{};
        var snap_buf: [root.exceptions.ReasoningTap.capacity]u8 = undefined;
        const streaming_content = self.ib.content.hasData();
        const snap = if (streaming_content) self.ib.content.snapshot(&snap_buf) else self.ib.reasoning.snapshot(&snap_buf);
        const width = @as(usize, layout.cols) -| thinking_preview_gutter_cols - 1;
        const text_rows = try thinking_preview.tailRows(alloc, snap.text, snap.truncated, width, limit);
        const n = @min(limit, @max(text_rows.len, self.thinking_preview_peak));
        self.thinking_preview_peak = @intCast(n);
        const out = try alloc.alloc([]const u8, n);
        for (out, 0..) |*row, k| {
            const text = if (k < text_rows.len) text_rows[k] else "";
            if (streaming_content) {
                row.* = try std.fmt.allocPrint(alloc, "  {s}│{s} {s}{s}", .{
                    ui_render.permission_auto_style,
                    ui_render.reset_style,
                    text,
                    ui_render.reset_style,
                });
            } else {
                row.* = try std.fmt.allocPrint(alloc, "  {s}│{s} {s}\x1b[3m{s}{s}", .{
                    ui_render.user_card_accent_style,
                    ui_render.reset_style,
                    ui_render.dim_style,
                    text,
                    ui_render.reset_style,
                });
            }
        }
        return out;
    }

    fn spinnerGlyph(now_ms: i64) []const u8 {
        const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
        const step: usize = @intCast(@mod(@divFloor(@max(now_ms, 0), 80), frames.len));
        return frames[step];
    }

    fn activityPulseStyle(self: *const ThriftyApp, now_ms: i64) []const u8 {
        if (!ui_render.thrifty_theme_active) return ui_render.permission_auto_style;
        const dark_thinking = [_][]const u8{
            "\x1b[38;5;81m",
            "\x1b[38;5;117m",
            "\x1b[38;5;123m",
            "\x1b[38;5;141m",
            "\x1b[38;5;147m",
            "\x1b[38;5;117m",
        };
        const light_thinking = [_][]const u8{
            "\x1b[38;5;31m",
            "\x1b[38;5;37m",
            "\x1b[38;5;97m",
            "\x1b[38;5;31m",
        };
        const dark_running = [_][]const u8{
            "\x1b[38;5;81m",
            "\x1b[38;5;117m",
            "\x1b[38;5;159m",
            "\x1b[38;5;117m",
        };
        const dark_generating = [_][]const u8{
            "\x1b[38;5;78m",
            "\x1b[38;5;114m",
            "\x1b[38;5;121m",
            "\x1b[38;5;114m",
        };
        const step_raw: usize = @intCast(@divFloor(@max(now_ms, 0), 160));
        if (ui_render.is_light) return light_thinking[step_raw % light_thinking.len];
        return switch (self.stream.phase) {
            .generating => dark_generating[step_raw % dark_generating.len],
            .running => dark_running[step_raw % dark_running.len],
            .thinking, .waiting_for_subagent => dark_thinking[step_raw % dark_thinking.len],
        };
    }

    fn elapsedSuffixIndex(label: []const u8) ?usize {
        if (std.mem.indexOf(u8, label, " (↑")) |tok| return tok;
        const open = std.mem.lastIndexOf(u8, label, " (") orelse return null;
        if (!std.mem.endsWith(u8, label, ")") or open + 3 > label.len) return null;
        if (!std.ascii.isDigit(label[open + 2])) return null;
        return open;
    }

    fn appendOrbitalPulse(self: *ThriftyApp, buf: *std.ArrayList(u8), now_ms: i64, accent: []const u8) !void {
        if (!ui_render.thrifty_theme_active) return;
        const step: usize = @intCast(@mod(@divFloor(@max(now_ms, 0), 160), 4));
        try buf.appendSlice(self.alloc, "  ");
        var i: usize = 0;
        while (i < 3) : (i += 1) {
            const active_idx: usize = if (step < 3) step else 1;
            if (i == active_idx) {
                try buf.appendSlice(self.alloc, accent);
                try buf.appendSlice(self.alloc, "•");
                try buf.appendSlice(self.alloc, ui_render.reset_style);
            } else {
                try buf.appendSlice(self.alloc, ui_render.dim_style);
                try buf.appendSlice(self.alloc, "·");
                try buf.appendSlice(self.alloc, ui_render.reset_style);
            }
        }
    }

    /// Fila de actividad animada: mantiene el formato compacto de fx ("• Thinking",
    /// tokens y duración en dim), sincroniza reintentos/compactación y añade
    /// spinner Braille + pulso visual en los repintados vivos.
    fn thinkingRowText(self: *ThriftyApp, buf: *std.ArrayList(u8)) !void {
        const now_ms = io_mod.milliTimestamp();
        const cols: usize = @max(@as(usize, self.shell.layout.cols), 1);

        if (self.retryActivityLabel()) |retry_label| {
            const spin = spinnerGlyph(now_ms);
            try buf.appendSlice(self.alloc, ui_render.warning_style);
            try buf.appendSlice(self.alloc, spin);
            try buf.appendSlice(self.alloc, " ");
            const body_budget = cols -| 2;
            const clipped = display_width.prefixByWidth(retry_label, body_budget);
            try buf.appendSlice(self.alloc, clipped);
            try buf.appendSlice(self.alloc, ui_render.reset_style);
            var used = 2 + display_width.visibleWidth(clipped);
            if (std.mem.indexOf(u8, retry_label, "Esc cancela") == null and used + 19 <= cols) {
                try buf.appendSlice(self.alloc, ui_render.dim_style);
                try buf.appendSlice(self.alloc, " · esc to interrupt");
                try buf.appendSlice(self.alloc, ui_render.reset_style);
                used += 19;
            }
            if (cols >= 68 and used + 5 <= cols) {
                try self.appendOrbitalPulse(buf, now_ms, ui_render.warning_style);
            }
            return;
        }

        if (self.compactionActive()) {
            const op = self.compaction_progress.snapshot.operation.?;
            const accent = ui_render.user_card_accent_style;
            try buf.appendSlice(self.alloc, accent);
            try buf.appendSlice(self.alloc, spinnerGlyph(now_ms));
            try buf.appendSlice(self.alloc, " Compacting");
            try buf.appendSlice(self.alloc, ui_render.reset_style);
            var used: usize = " Compacting".len + 1;
            const stage_detail: []const u8 = switch (op.phase) {
                .preparing => "scanning context",
                .running => |stage| switch (stage) {
                    .preparation => "selecting history window",
                    .summary => "summarizing context",
                    .publication => "saving compacted state",
                },
                .stopping => "finishing",
                .terminal => "",
            };
            if (stage_detail.len > 0 and used + 4 <= cols) {
                const detail = display_width.prefixByWidth(stage_detail, cols -| (used + 3));
                try buf.appendSlice(self.alloc, ui_render.dim_style);
                try buf.appendSlice(self.alloc, " · ");
                try buf.appendSlice(self.alloc, ui_render.hint_style);
                try buf.appendSlice(self.alloc, detail);
                try buf.appendSlice(self.alloc, ui_render.reset_style);
                used += 3 + display_width.visibleWidth(detail);
            }
            const elapsed_s = @divTrunc(now_ms -| op.started_at_ms, 1000);
            if (elapsed_s >= 1) {
                var ebuf: [24]u8 = undefined;
                const mins = @divTrunc(elapsed_s, 60);
                const secs = @mod(elapsed_s, 60);
                const esuf = if (mins > 0)
                    std.fmt.bufPrint(&ebuf, " ({d}m{d}s)", .{ mins, secs }) catch ""
                else
                    std.fmt.bufPrint(&ebuf, " ({d}s)", .{secs}) catch "";
                if (esuf.len > 0 and used + esuf.len <= cols) {
                    try buf.appendSlice(self.alloc, ui_render.dim_style);
                    try buf.appendSlice(self.alloc, esuf);
                    try buf.appendSlice(self.alloc, ui_render.reset_style);
                    used += display_width.visibleWidth(esuf);
                }
            }
            if (cols >= 45 and used + 19 <= cols) {
                try buf.appendSlice(self.alloc, ui_render.dim_style);
                try buf.appendSlice(self.alloc, " · esc to interrupt");
                try buf.appendSlice(self.alloc, ui_render.reset_style);
                used += 19;
            }
            if (cols >= 68 and used + 5 <= cols) {
                try self.appendOrbitalPulse(buf, now_ms, accent);
            }
            return;
        }

        const label = try self.thinkingLabel(self.alloc);
        defer self.alloc.free(label);

        const is_static_probe = self.stream.turn_started_ms == 0 and self.current_activity == null;
        if (is_static_probe) {
            if (self.thinkingMarkerVisible(now_ms)) {
                try buf.appendSlice(self.alloc, ui_render.permission_auto_style);
                try buf.appendSlice(self.alloc, "•");
                try buf.appendSlice(self.alloc, ui_render.reset_style);
            } else {
                try buf.appendSlice(self.alloc, " ");
            }
            try buf.appendSlice(self.alloc, ui_render.permission_auto_style);
            if (elapsedSuffixIndex(label)) |tok| {
                try buf.appendSlice(self.alloc, label[0..tok]);
                try buf.appendSlice(self.alloc, ui_render.dim_style);
                try buf.appendSlice(self.alloc, label[tok..]);
                try buf.appendSlice(self.alloc, ui_render.reset_style);
            } else {
                try buf.appendSlice(self.alloc, label);
                try buf.appendSlice(self.alloc, ui_render.reset_style);
            }
            if (cols >= 45) {
                try buf.appendSlice(self.alloc, ui_render.dim_style);
                try buf.appendSlice(self.alloc, " · esc to interrupt");
                try buf.appendSlice(self.alloc, ui_render.reset_style);
            }
            return;
        }

        const accent = self.activityPulseStyle(now_ms);
        const marker = spinnerGlyph(now_ms);
        try buf.appendSlice(self.alloc, accent);
        try buf.appendSlice(self.alloc, marker);
        try buf.appendSlice(self.alloc, ui_render.reset_style);

        const split_idx = elapsedSuffixIndex(label);
        const head = if (split_idx) |idx| label[0..idx] else label;
        const meta = if (split_idx) |idx| label[idx..] else "";
        const meta_w = display_width.visibleWidth(meta);
        var used: usize = 1;

        if (std.mem.indexOf(u8, head, " · ")) |sep| {
            const phase_part = head[0..sep];
            const detail_part = head[sep + " · ".len ..];
            try buf.appendSlice(self.alloc, accent);
            try buf.appendSlice(self.alloc, phase_part);
            try buf.appendSlice(self.alloc, ui_render.reset_style);
            used += display_width.visibleWidth(phase_part);

            if (used + 3 < cols) {
                const detail_budget = cols -| (used + 3 + @min(meta_w, cols / 3));
                const clipped_detail = display_width.prefixByWidth(detail_part, @max(detail_budget, 4));
                if (clipped_detail.len > 0 and used + 3 + display_width.visibleWidth(clipped_detail) <= cols) {
                    try buf.appendSlice(self.alloc, ui_render.dim_style);
                    try buf.appendSlice(self.alloc, " · ");
                    try buf.appendSlice(self.alloc, ui_render.hint_style);
                    try buf.appendSlice(self.alloc, clipped_detail);
                    try buf.appendSlice(self.alloc, ui_render.reset_style);
                    used += 3 + display_width.visibleWidth(clipped_detail);
                }
            }
        } else {
            const phase_clipped = display_width.prefixByWidth(head, cols -| used);
            try buf.appendSlice(self.alloc, accent);
            try buf.appendSlice(self.alloc, phase_clipped);
            try buf.appendSlice(self.alloc, ui_render.reset_style);
            used += display_width.visibleWidth(phase_clipped);
        }

        if (meta.len > 0 and used + meta_w <= cols) {
            try buf.appendSlice(self.alloc, ui_render.dim_style);
            try buf.appendSlice(self.alloc, meta);
            try buf.appendSlice(self.alloc, ui_render.reset_style);
            used += meta_w;
        }
        if (cols >= 45 and used + 19 <= cols) {
            try buf.appendSlice(self.alloc, ui_render.dim_style);
            try buf.appendSlice(self.alloc, " · esc to interrupt");
            try buf.appendSlice(self.alloc, ui_render.reset_style);
            used += 19;
        }
        if (cols >= 68 and used + 5 <= cols) {
            try self.appendOrbitalPulse(buf, now_ms, accent);
        }
    }

    /// Registra bytes en `self.frame` solo cuando `record_frame_log` está activo.
    fn appendFrameLog(self: *ThriftyApp, bytes: []const u8) !void {
        if (self.opts.record_frame_log) try self.frame.appendSlice(self.alloc, bytes);
    }

    /// Bytes que van al frame COMPLETO (contratos) y al delta del terminal.
    fn emitRawBoth(self: *ThriftyApp, bytes: []const u8) !void {
        try self.appendFrameLog(bytes);
        try self.frame_delta.appendSlice(self.alloc, bytes);
    }

    /// Emite una fila absoluta (CUP + EL 2K + texto). El frame completo
    /// siempre la lleva; el delta del terminal solo si cambio (anti-flicker,
    /// la funcion del shadow grid de fx).
    fn emitFrameRow(self: *ThriftyApp, row: u16, text: []const u8) !void {
        var slot: ?*FrameRowCache = null;
        for (self.frame_rows_cache.items) |*c| {
            if (c.row == row) {
                slot = c;
                break;
            }
        }
        var changed = true;
        if (slot) |c| {
            c.last_seq = self.frame_seq;
            if (std.mem.eql(u8, c.text, text)) {
                changed = false;
            }
        }
        var head: [24]u8 = undefined;
        const head_bytes = try std.fmt.bufPrint(&head, "\x1b[{d};1H\x1b[2K", .{row});
        try self.appendFrameLog(head_bytes);
        try self.appendFrameLog(text);
        if (changed) {
            const owned = try self.alloc.dupe(u8, text);
            errdefer self.alloc.free(owned);
            try self.frame_delta.appendSlice(self.alloc, head_bytes);
            try self.frame_delta.appendSlice(self.alloc, text);
            if (slot) |c| {
                self.alloc.free(c.text);
                c.text = owned;
            } else {
                try self.frame_rows_cache.append(
                    self.alloc,
                    .{ .row = row, .text = owned, .last_seq = self.frame_seq },
                );
            }
        }
    }

    /// Borra las filas que tuvieron contenido en el frame previo y ya no.
    fn clearStaleFrameRows(self: *ThriftyApp) !void {
        const layout = self.shell.layout;
        var i: usize = 0;
        while (i < self.frame_rows_cache.items.len) {
            const c = &self.frame_rows_cache.items[i];
            if (c.last_seq == self.frame_seq) {
                i += 1;
                continue;
            }
            if (c.text.len > 0 and c.row <= layout.rows) {
                var head: [24]u8 = undefined;
                try self.frame_delta.appendSlice(
                    self.alloc,
                    try std.fmt.bufPrint(&head, "\x1b[{d};1H\x1b[2K", .{c.row}),
                );
            }
            self.alloc.free(c.text);
            _ = self.frame_rows_cache.orderedRemove(i);
        }
    }

    /// Append del documento (fx: el transcript se imprime al buffer
    /// PRIMARIO). Borra la franja propia previa desde el borde vivo del
    /// documento (CUP + ED 0J: filas libres incluidas), escribe ahí las
    /// líneas completas nuevas — el terminal scrollea lo que no cabe hacia el
    /// scrollback nativo — y deja el cursor en la fila siguiente del
    /// documento. La cola parcial vieja se borra con la franja y la línea
    /// completa se re-emite una sola vez (sin duplicar).
    fn emitInlineAppend(self: *ThriftyApp, release_up_to: usize) !void {
        if (self.inline_ever_painted) {
            var head: [24]u8 = undefined;
            const erase = try std.fmt.bufPrint(&head, "\x1b[{d};1H\x1b[0J", .{self.inline_doc_edge});
            try self.emitRawBoth(erase);
        } else {
            // Primer frame: el cursor puede estar en cualquier columna del
            // prompt del shell; CR lo normaliza a la columna 1.
            try self.emitRawBoth("\r");
        }
        self.invalidateFrameRowsCache();
        const doc = self.shell.transcript.items;
        const released = doc[@min(self.inline_doc_emitted, release_up_to)..release_up_to];
        if (released.len > 0) {
            // El cuerpo usa el wrap nativo del terminal (la medición visual
            // ya contó esas filas envueltas).
            try self.emitRawBoth("\x1b[?7h");
            try self.emitRawBoth(released);
            try self.emitRawBoth("\x1b[?7l");
            const advanced = docVisualRows(released, self.shell.layout.cols);
            const next: u32 = @as(u32, self.inline_doc_edge) + advanced;
            self.inline_doc_edge = @intCast(@min(next, self.shell.layout.rows));
        }
        self.markDocEmitted(release_up_to);
    }

    /// Liberado hasta `at`: guarda el ancla (los bytes justo antes de `at`)
    /// y el largo del documento que vio este frame.
    fn markDocEmitted(self: *ThriftyApp, at: usize) void {
        const doc = self.shell.transcript.items;
        const n = @min(at, self.inline_doc_anchor.len);
        @memcpy(self.inline_doc_anchor[0..n], doc[at - n .. at]);
        self.inline_doc_anchor_len = n;
        self.inline_doc_emitted = at;
        self.inline_doc_len_seen = doc.len;
    }

    /// `shell.transcript` es un caché con tope (`max_transcript_bytes`) que
    /// el shell recorta POR DELANTE, y `inline_doc_emitted` es un offset
    /// absoluto en él. Sin esto una sesión larga pasaba el tope: el offset
    /// quedaba corrido (el wire retomaba a media línea, con escapes ANSI
    /// partidos) y luego `doc[emitted..release]` terminaba en panic.
    ///
    /// Compacta lo ya liberado antes de que el shell lo recorte: con el
    /// documento por debajo de la mitad del tope, las escrituras entre dos
    /// frames tienen medio tope de margen. Si aun así el shell recortó (una
    /// escritura más grande que ese margen), el ancla ya no coincide, el
    /// offset no significa nada y el frame reconcilia desde un borde de
    /// línea.
    fn keepInlineDocInBounds(self: *ThriftyApp) !void {
        const doc = self.shell.transcript.items;
        const at = self.inline_doc_emitted;
        const n = self.inline_doc_anchor_len;
        const aligned = at <= doc.len and n <= at and doc.len >= self.inline_doc_len_seen and
            std.mem.eql(u8, doc[at - n .. at], self.inline_doc_anchor[0..n]);
        if (!aligned) {
            self.inline_doc_emitted = 0;
            self.inline_doc_anchor_len = 0;
            self.inline_doc_len_seen = 0;
            self.inline_pending_reconcile = true;
            return;
        }
        const cap = self.shell.max_transcript_bytes;
        if (doc.len <= cap / 2) return;
        // Solo lo liberado: `at` cae justo después de un '\n', así que el
        // corte (que avanza hasta el siguiente '\n') nunca pasa de `at`.
        const keep = @max(cap / 4, doc.len - at + 1);
        if (keep >= doc.len) return;
        self.shell.transcript_cache_origin_untrimmed = false;
        const before_len = doc.len;
        _ = try transcript_store.appendCappedWithinCapacity(
            &self.shell.transcript,
            self.alloc,
            "",
            keep,
            &self.shell.replaceable_last_line,
            &self.shell.replaceable_start,
        );
        const trimmed = before_len - self.shell.transcript.items.len;
        self.markDocEmitted(at - trimmed);
        // Lo pintado se corre con el recorte (si la respuesta pintada se
        // recortó, ya no se puede medir con ella).
        self.inline_painted_release -|= trimmed;
        if (self.inline_painted_answer != null) {
            if (self.inline_painted_answer_at >= trimmed) {
                self.inline_painted_answer_at -= trimmed;
            } else {
                self.dropPaintedAnswer();
            }
        }
    }

    fn dropPaintedAnswer(self: *ThriftyApp) void {
        if (self.inline_painted_answer) |old| self.alloc.free(old);
        self.inline_painted_answer = null;
        self.inline_painted_answer_at = 0;
        self.inline_painted_answer_now_len = 0;
    }

    /// Reconstrucción completa (resize, cierre de ctrl+o, ctrl+l, fg y
    /// /clear): limpia la pantalla visible y repinta el documento que el
    /// terminal todavía muestra (lo de más arriba ya vive en su scrollback,
    /// refloweado por el terminal).
    ///
    /// Qué repintar se decide por POSICIÓN en el documento: el modelo del
    /// terminal (resize_model) dice cuántas filas quedan sobre la banda y a
    /// qué ancho las muestra, y se cuentan sobre el documento tal como está
    /// pintado (la respuesta vieja si un cambio de ancho la re-envolvió)
    /// hasta encontrar la primera línea a la vista. Se repinta desde esa
    /// línea con el documento de ahora; si quedó cortada por el borde de
    /// arriba se repinta entera (repetir unas filas antes que perderlas).
    /// Lo que hay sobre el documento (el shell de antes de la sesión que el
    /// terminal bajó del historial) o lo que no cabe sobre la franja nueva
    /// sube al historial con saltos de línea ANTES de borrar.
    ///
    /// Con la banda asentada y documento por encima de lo repintado, la
    /// banda sigue asentada al fondo: las filas que el documento no llena
    /// quedan libres entre ambos (antes el footer flotaba hasta el siguiente
    /// prompt).
    fn emitInlineReconcile(self: *ThriftyApp, release_up_to: usize, partial_rows: u32, band_h: u16) !void {
        const layout = self.shell.layout;
        const capacity: u32 = @as(u32, layout.rows) - partial_rows - @as(u32, band_h);
        const doc = self.shell.transcript.items[0..release_up_to];
        var from: usize = 0;
        var push: u32 = 0;
        if (self.inline_clear_scrollback) {
            const tail = try self.docTailForCapacity(doc, capacity);
            from = doc.len - tail.bytes.len;
            // ED 3 vacía el historial: no queda nada del shell que el
            // terminal pueda bajar.
            self.history_cleared = true;
        } else {
            const plan = try self.planInlineReconcile(release_up_to, capacity);
            from = plan.from;
            push = plan.push;
        }
        if (push > 0) {
            // Desde home, salto a salto hasta la última fila y de ahí al
            // historial: las filas de arriba suben en orden. No se pinta
            // nada en el camino (ni el fondo de la pantalla).
            try self.emitRawBoth("\x1b[H");
            var i: u32 = 0;
            while (i < @as(u32, layout.rows) - 1 + push) : (i += 1) try self.emitRawBoth("\n");
        }
        if (self.inline_clear_scrollback) {
            // /clear: pantalla Y scrollback. ED 2 empuja al historial y ED 3
            // lo vacía entero, empujado incluido.
            try self.emitRawBoth("\x1b[2J\x1b[3J\x1b[H");
        } else {
            // Solo lo visible, con ED 0 desde home. ED 2 aquí era un bug:
            // Terminal.app (y kitty) mueven la pantalla entera al scrollback,
            // así que cada resize dejaba la cola duplicada y las filas vacías
            // de la ventana en el historial. ED 0 borra sin empujar
            // (verificado leyendo el history de Terminal.app).
            //
            // tmux (scroll-on-clear, encendido por defecto) trata un ED 0 con
            // el cursor en (1,1) como «borrar la pantalla» y empuja al
            // historial todas sus filas usadas: filas libres, separador,
            // composer, barra de estado y una segunda copia de la cola. Por
            // eso la pantalla se vacía antes SIN pasar por (1,1) — ED 0 desde
            // la fila 2 y EL 2 en la 1 — y el ED 0 desde home llega con la
            // pantalla ya vacía: tmux no encuentra fila usada que empujar
            // (verificado con capture-pane en tmux 3.7c) y en los demás
            // terminales no cambia nada. SGR 0 antes: nada se borra con fondo.
            try self.emitRawBoth("\x1b[0m\x1b[2;1H\x1b[J\x1b[H\x1b[2K\x1b[H\x1b[J");
        }
        self.invalidateFrameRowsCache();
        const replay = doc[from..];
        if (replay.len > 0) {
            try self.emitRawBoth("\x1b[?7h");
            try self.emitRawBoth(replay);
            try self.emitRawBoth("\x1b[?7l");
        }
        const tail_rows = docVisualRows(replay, layout.cols);
        self.markDocEmitted(release_up_to);
        self.dropPaintedAnswer();
        const edge: u32 = @min(1 + tail_rows, @as(u32, layout.rows));
        self.inline_doc_edge = @intCast(edge);
        // Asentada con filas libres solo si no son más que las del documento
        // sobre ellas: al encoger, todos los terminales suben al historial
        // las filas de ARRIBA (tmux tras comerse dos bajo el cursor), así que
        // con un hueco mayor que el documento a la vista un encogido subiría
        // filas libres en blanco (un hueco en el historial). Con la banda
        // pegada al documento el blanco queda DEBAJO, donde todos lo quitan
        // primero (p. ej. Ghostty al crecer agrega filas en blanco abajo).
        const free = capacity -| tail_rows;
        const keep_seated = self.inline_seated and from > 0 and !self.inline_clear_scrollback and free <= tail_rows;
        if (tail_rows <= capacity and (tail_rows == capacity or keep_seated)) {
            // La banda al fondo; entre el documento y ella, las filas libres
            // que el documento llena antes de scrollear.
            self.inline_seated = true;
            self.inline_owned_top = @intCast(@as(u32, layout.rows) + 1 - partial_rows - @as(u32, band_h));
        } else {
            // Documento corto (la banda lo sigue) o más largo que la franja
            // (el asiento del frame lo scrollea al historial).
            self.inline_seated = false;
            self.inline_owned_top = @intCast(edge);
        }
        // Lo que movió el terminal ya está repintado.
        self.resetResizeBookkeeping();
    }

    /// Consulta del tamaño de la grilla del terminal (ver resize_grid): CPR
    /// en la columna 1 de la última fila y en la esquina (999;999, que el
    /// terminal recorta): dos respuestas de la misma fila, la primera en la
    /// columna 1, que ninguna tecla produce.
    const resize_grid_query = "\x1b7\x1b[999;1H\x1b[6n\x1b[999;999H\x1b[6n\x1b8";

    const ResizeProbeState = enum {
        /// Nada en vuelo ni medido.
        idle,
        /// La consulta salió y se espera la respuesta.
        awaiting,
        /// Hay medida para el tamaño actual.
        measured,
        /// La sonda venció sin respuesta: el reconcile usa el modelo.
        unavailable,
    };

    const ReconcilePlan = struct {
        /// Offset (en el documento de ahora) de la primera línea a repintar.
        from: usize,
        /// Filas a subir al historial antes de borrar.
        push: u32,
    };

    /// Terminal para el modelo del resize.
    fn resizeKind(self: *const ThriftyApp) resize_model.Kind {
        return if (self.opts.tmux) .tmux else self.opts.terminal;
    }

    /// Qué repintar en el reconcile (ver emitInlineReconcile). Con dos
    /// candidatos (terminal desconocido) toma lo más conservador de ambos:
    /// la primera línea más arriba y el empuje más grande.
    fn planInlineReconcile(self: *ThriftyApp, release_up_to: usize, capacity: u32) !ReconcilePlan {
        const doc = self.shell.transcript.items;
        const painted_end = @min(self.inline_painted_release, release_up_to);
        // El documento liberado tal como el terminal lo tiene pintado.
        var painted: std.ArrayList(u8) = .empty;
        defer painted.deinit(self.alloc);
        var answer: ?struct { at: usize, old: []const u8, now_len: usize } = null;
        if (self.inline_painted_answer) |old| {
            const at = self.inline_painted_answer_at;
            const now_len = self.inline_painted_answer_now_len;
            if (at + now_len <= doc.len and at <= painted_end) answer = .{ .at = at, .old = old, .now_len = now_len };
        }
        if (answer) |a| {
            try painted.appendSlice(self.alloc, doc[0..a.at]);
            try painted.appendSlice(self.alloc, a.old);
            if (painted_end > a.at + a.now_len) try painted.appendSlice(self.alloc, doc[a.at + a.now_len .. painted_end]);
        } else {
            try painted.appendSlice(self.alloc, doc[0..painted_end]);
        }

        const layout = self.shell.layout;
        const painted_partial = doc[@min(painted_end, doc.len)..@min(painted_end + self.inline_partial_len, doc.len)];
        const under_ctx: UnderCtx = .{ .app = self, .partial = painted_partial };
        const change: resize_model.Change = .{
            .old_rows = if (self.inline_painted_rows > 0) self.inline_painted_rows else layout.rows,
            .old_cols = if (self.inline_painted_cols > 0) self.inline_painted_cols else layout.cols,
            .new_rows = layout.rows,
            .new_cols = layout.cols,
            .edge = self.inline_doc_edge,
            .cursor_row = self.inline_painted_cursor_row,
            .cursor_col = if (self.inline_painted_cursor_col > 0) self.inline_painted_cursor_col else 1,
            .last_text_row = self.lastPaintedTextRow(),
        };
        const under: resize_model.Under = .{ .ctx = &under_ctx, .call = UnderCtx.call };
        // Con el cursor medido (ronda 4) las filas sobre la banda se cuentan.
        // Sin medida (el terminal no contestó, o no cuadra con lo pintado),
        // el binario suma al modelo del terminal nombrado el par
        // conservador (re-envolvió o no, comió bajo el caret o no) y toma lo
        // más conservador de todos (ronda 5, R2): el nombre puede no ser el
        // de quien mueve la grilla (un multiplexor que no contesta XTVERSION
        // dentro de iTerm2) y un modelo exacto equivocado borra filas; de
        // más, solo se repiten. El del terminal se queda porque cubre lo que
        // el par no (iTerm2 baja filas del historial al ENCOGER una sesión
        // corta). Los contratos de la ronda 3 (sin sonda) siguen con el
        // modelo de su terminal solo.
        var measured = false;
        var cands: [4]?resize_model.Candidate = .{ null, null, null, null };
        // La medida no vale si es justo la fila donde el último frame del
        // turno dejó el cursor y ese frame pudo caer sobre la grilla ya
        // cambiada (resize_frames_unsure): no se sabe si el cursor lo movió
        // el terminal con su línea o lo puso el frame (Za del arnés: tmux
        // bajó 6 filas del historial al crecer, el frame siguiente devolvió
        // el cursor a su fila de antes y el reconcile «medido» se las comía;
        // al encoger, el frame lo deja en la última fila). Sin medida, el
        // modelo conservador: repetir, nunca perder. Si la medida difiere, el
        // terminal movió el cursor después del último frame y vale.
        const frame_landed = blk: {
            if (!self.resize_frames_unsure) break :blk false;
            const m = self.resize_measured orelse break :blk false;
            break :blk m.row == @min(self.inline_painted_cursor_row, layout.rows);
        };
        if (self.resize_probe_state == .measured and !frame_landed) {
            if (self.resize_measured) |m| {
                const mc = resize_model.measuredCandidates(self.resizeKind(), change, m, under);
                if (mc[0] != null or mc[1] != null) {
                    cands[0] = mc[0];
                    cands[1] = mc[1];
                    measured = true;
                }
            }
        }
        if (!measured) {
            const own = resize_model.candidates(self.resizeKind(), change, under);
            cands[0] = own[0];
            cands[1] = own[1];
            if (self.opts.resize_measure and self.resizeKind() != .unknown) {
                const pair = resize_model.candidates(.unknown, change, under);
                cands[2] = pair[0];
                cands[3] = pair[1];
            }
        }
        // Sin medida, una ráfaga (más de un tamaño desde el último frame, o
        // uno que volvió al de antes), la pantalla de 4 filas o un resize
        // con el visor abierto dejan la geometría incierta: el terminal pudo
        // comerse las filas bajo el caret y bajar otras tantas del historial
        // en el medio. Se cuenta con esas filas de más (repetir antes que
        // perder): lo que no cabe sobre la banda nueva sube al historial
        // antes de borrar (si sobraban, quedan dos veces; si faltaban, el
        // borrado se las comía).
        // Solo donde encoger se come filas bajo el caret (tmux, y lo
        // desconocido por las dudas): iTerm2 y Ghostty no las borran (un ida
        // y vuelta en iTerm2 deja la pantalla igual; Ghostty las sube al
        // historial y contarlas de más subiría la banda).
        const eats_below = switch (self.resizeKind()) {
            .tmux, .unknown, .apple_terminal => true,
            .iterm2, .ghostty => false,
        };
        const uncertain = eats_below and !measured and (self.resize_seen > 1 or self.resize_too_small_seen or self.resize_during_overlay);
        const extra: u32 = if (uncertain) blk: {
            const narrow = if (self.resize_min_cols > 0) @min(self.resize_min_cols, layout.cols) else layout.cols;
            const caret = self.inline_painted_cursor_row;
            const bottom = change.old_rows;
            break :blk if (bottom > caret) under.call(under.ctx, bottom, narrow) -| under.call(under.ctx, caret, narrow) else 0;
        } else 0;
        var plan: ?ReconcilePlan = null;
        for (cands) |maybe| {
            const cand = maybe orelse continue;
            const above = cand.above + extra;
            const walk = walkBackRows(painted.items, @min(above, capacity), cand.view_cols);
            var push = above -| walk.rows;
            // Sin medida, lo que hay sobre el documento (el shell que el
            // terminal bajó al crecer una sesión corta) no pasa de lo que el
            // arranque subió al historial: con el historial casi vacío el
            // terminal baja menos de lo que el modelo supone y el empuje
            // subía la banda, blancos y una copia de la conversación (F6).
            if (!measured and walk.start == 0) {
                if (self.opts.launch_history_rows) |cap| push = @min(push, if (self.history_cleared) 0 else cap);
            }
            const from = if (answer) |a| blk: {
                if (walk.start <= a.at) break :blk walk.start;
                if (walk.start >= a.at + a.old.len) break :blk walk.start - a.old.len + a.now_len;
                break :blk a.at + mapAnswerOffset(a.old, walk.start - a.at, doc[a.at .. a.at + a.now_len]);
            } else walk.start;
            if (plan) |*p| {
                p.from = @min(p.from, from);
                p.push = @max(p.push, push);
            } else plan = .{ .from = from, .push = push };
        }
        const out = plan orelse ReconcilePlan{ .from = release_up_to, .push = 0 };
        var from = @min(out.from, release_up_to);
        // Sin medida el replay puede empezar antes de la primera fila a la
        // vista (repite unas filas que ya están en el historial). Si empieza
        // en una línea en blanco, la junta con el historial puede quedar
        // «blanco, blanco» (un hueco en el historial: Zdm del arnés, un
        // arrastre mientras llega la respuesta): una fila más atrás, el
        // replay empieza con texto. Repetir una fila más antes que el hueco.
        // Solo tras un resize del binario (con sonda): en un ctrl+l, o sin
        // sonda, la geometría es la pintada y el replay es exacto (contrato
        // tui-resize-terminales: ctrl+l con filas libres no repite filas).
        if (!measured and self.opts.resize_measure and self.resize_seen > 0 and
            from > 0 and from < doc.len and blankLine(lineFrom(doc, from)))
        {
            if (prevLineStart(doc, from)) |prev| from = prev;
        }
        return .{ .from = from, .push = out.push };
    }

    /// `resize_model.Under` de la app: las filas pintadas desde el borde
    /// vivo hasta la fila `n` del último frame inline, al ancho `cols`.
    const UnderCtx = struct {
        app: *const ThriftyApp,
        partial: []const u8,

        fn call(ctx: *const anyopaque, n: u32, cols: u16) u32 {
            const self: *const UnderCtx = @ptrCast(@alignCast(ctx));
            return self.app.rowsFromEdge(self.partial, n, cols);
        }
    };

    /// Filas que ocupan al ancho `cols` las filas pintadas desde el borde
    /// vivo hasta la fila `n` (cola parcial, actividad, filas libres y
    /// footer; una fila en blanco cuenta 1): lo que el terminal re-envuelve
    /// bajo el documento.
    fn rowsFromEdge(self: *const ThriftyApp, partial: []const u8, n: u32, cols: u16) u32 {
        const edge: u32 = self.inline_doc_edge;
        if (edge == 0) return 0;
        const old_cols = self.inline_painted_cols;
        var under: u32 = 0;
        const partial_rows_old: u32 = docVisualRows(partial, old_cols);
        if (partial_rows_old > 0) under += docVisualRows(partial, cols);
        var r: u32 = edge + partial_rows_old;
        while (r <= n) : (r += 1) {
            under += paintedRowRows(self.cachedFrameRow(@intCast(r)), old_cols, cols);
        }
        return under;
    }

    /// Última fila del último frame con algo escrito (0 = ninguna): la barra
    /// de estado al fondo de la banda, normalmente.
    fn lastPaintedTextRow(self: *const ThriftyApp) u16 {
        var last: u16 = 0;
        for (self.frame_rows_cache.items) |c| {
            if (c.row > last and paintedExtent(c.text) > 0) last = c.row;
        }
        return last;
    }

    /// Texto que el último frame pintó en `row` ("" si ninguno).
    fn cachedFrameRow(self: *const ThriftyApp, row: u16) []const u8 {
        for (self.frame_rows_cache.items) |c| {
            if (c.row == row) return c.text;
        }
        return "";
    }

    /// Newlines de asiento (fx: release de filas propias): scrollean k filas
    /// del documento hacia arriba para que la franja propia caiga en el
    /// borde inferior de la pantalla; las filas que salen quedan en el
    /// scrollback nativo. `k` se mide desde el borde vivo, así que solo salen
    /// filas del documento (nunca filas libres en blanco).
    fn seatOwnedBand(self: *ThriftyApp, k: u32) !void {
        var head: [16]u8 = undefined;
        const cup = try std.fmt.bufPrint(&head, "\x1b[{d};1H", .{self.shell.layout.rows});
        try self.emitRawBoth(cup);
        var i: u32 = 0;
        while (i < k) : (i += 1) try self.emitRawBoth("\n");
        const edge: u32 = self.inline_doc_edge;
        self.inline_doc_edge = if (edge > k) @intCast(edge - k) else 1;
    }

    const DocTail = struct { bytes: []const u8, rows: u32 };

    /// Cola del documento (líneas completas) que cabe en capacity filas
    /// visuales — el replay del reconcile; lo que no cabe ya vive en el
    /// scrollback del terminal.
    fn docTailForCapacity(self: *ThriftyApp, doc: []const u8, capacity: u32) !DocTail {
        const cols = self.shell.layout.cols;
        var starts: std.ArrayList(usize) = .empty;
        defer starts.deinit(self.alloc);
        var offset: usize = 0;
        {
            var it = std.mem.splitScalar(u8, doc, '\n');
            while (it.next()) |line| {
                try starts.append(self.alloc, offset);
                offset += line.len + 1;
            }
        }
        var total_lines = starts.items.len;
        // Cola tras el \n final: no es una línea.
        if (total_lines > 0 and starts.items[total_lines - 1] >= doc.len) total_lines -= 1;
        if (total_lines == 0) return .{ .bytes = "", .rows = 0 };
        var used: u32 = 0;
        var start_line: usize = total_lines;
        var idx: usize = total_lines;
        while (idx > 0) {
            idx -= 1;
            const line = trimOneNl(transcriptLineAt(doc, starts.items, idx, total_lines));
            const v: u32 = transcript_blocks.visualRowsForLine(line, cols);
            if (used + v > capacity) break;
            used += v;
            start_line = idx;
        }
        if (start_line >= total_lines) return .{ .bytes = "", .rows = 0 };
        return .{ .bytes = doc[starts.items[start_line]..], .rows = used };
    }

    /// Re-resuelve la geometría tras un cambio de tamaño del terminal (fx:
    /// resize_runtime): layout nuevo + reconcile completo (el terminal
    /// refloweó su scrollback; la ventana visible se reconstruye).
    pub fn applyTerminalSize(self: *ThriftyApp, rows: u16, cols: u16) !void {
        self.noteResizeObserved(rows, cols);
        if (rows <= 4) {
            self.terminal_too_small = true;
            self.shell.layout.rows = rows;
            self.shell.layout.cols = cols;
            self.opts.rows = rows;
            self.opts.cols = cols;
            self.inline_pending_reconcile = true;
            return;
        }
        self.terminal_too_small = false;
        self.shell.layout = try terminal_mod.layoutFromSize(rows, cols, 4);
        self.opts.rows = rows;
        self.opts.cols = cols;
        try self.reflowAnswer();
        self.inline_pending_reconcile = true;
    }

    pub fn probeAndApplyTerminalSize(self: *ThriftyApp) void {
        if (self.opts.size_probe) |probe| {
            const signaled = if (probe.signaled) |f| f(probe.ctx) else false;
            if (probe.read(probe.ctx)) |next| {
                if (next.rows != self.shell.layout.rows or next.cols != self.shell.layout.cols or (self.terminal_too_small and next.rows > 4)) {
                    self.applyTerminalSize(next.rows, next.cols) catch {};
                } else if (signaled) {
                    self.noteResizeSignal();
                }
            }
        }
    }

    /// Llegó un SIGWINCH y el tamaño es el de antes: una ráfaga que volvió
    /// al tamaño de antes entre dos lecturas. tmux igual se comió las filas
    /// bajo el caret al encoger y bajó otras del historial al crecer: se
    /// mide como cualquier resize (y sin medida, la geometría es incierta).
    pub fn noteResizeSignal(self: *ThriftyApp) void {
        if (!self.inline_ever_painted or !self.resizeSettles()) return;
        self.noteResizeObserved(self.shell.layout.rows, self.shell.layout.cols);
        self.resize_seen +|= 1;
        self.inline_pending_reconcile = true;
    }

    /// El resize espera a asentarse o se mide (el binario; los contratos de
    /// antes reconcilian al instante).
    fn resizeSettles(self: *const ThriftyApp) bool {
        return self.opts.resize_settle_ms > 0 or self.opts.resize_measure;
    }

    /// Un tamaño visto: cuenta para la ráfaga, reinicia la espera y deja sin
    /// valor la medida de antes (era de otro tamaño).
    fn noteResizeObserved(self: *ThriftyApp, rows: u16, cols: u16) void {
        self.resize_seen +|= 1;
        // Solo a mitad de turno se pinta sin que nada cambie en pantalla por
        // el usuario (reloj, vista previa, salida de un comando).
        if (self.turn_in_flight and io_mod.milliTimestamp() - self.last_frame_out_ms < resize_frame_race_ms) self.resize_frames_unsure = true;
        self.resize_min_cols = if (self.resize_min_cols == 0) cols else @min(self.resize_min_cols, cols);
        self.resize_min_rows = if (self.resize_min_rows == 0) rows else @min(self.resize_min_rows, rows);
        if (rows <= 4) self.resize_too_small_seen = true;
        if (self.detail.open) self.resize_during_overlay = true;
        if (self.opts.resize_settle_ms > 0) {
            self.resize_settle_at_ms = io_mod.milliTimestamp() + @as(i64, self.opts.resize_settle_ms);
        }
        switch (self.resize_probe_state) {
            .awaiting => self.resize_probe_stale = true,
            .measured, .unavailable => {
                self.resize_probe_state = .idle;
                self.resize_measured = null;
            },
            .idle => {},
        }
    }

    /// Mientras el tamaño no se asienta y, con la sonda, hasta tener la
    /// medida (o vencer), no se pinta nada: cada frame supone una geometría
    /// y, escrito a medio arrastre, el terminal lo aplicaba sobre otra
    /// (F1). Devuelve true si este frame no se pinta.
    fn resizeHold(self: *ThriftyApp) bool {
        if (!self.resizeSettles()) return false;
        const now = io_mod.milliTimestamp();
        // El plazo de la sonda corre con lo que el lector alcanzó a mirar:
        // una respuesta que llegó y nadie leyó todavía no la vence (R2). Con
        // un tope, por si nadie lee.
        const probe_now = if (now - self.probe_begun_ms >= resize_probe_cap_ms) now else @min(now, self.input_checked_at_ms);
        // La respuesta del tamaño de la grilla que no llegó a tiempo: se
        // sigue esperando lo que dura la ventana tardía del caret (así una
        // respuesta tardía se traga entera); después lo retenido son trozos
        // de ella, salvo un ESC solo, que es del usuario.
        if (self.resize_grid.active and probe_now >= self.resize_grid.deadline_ms) {
            if (!self.resize_grid.late) {
                self.resize_grid.late = true;
                self.resize_grid.deadline_ms = probe_now + cursor_probe.response_idle_timeout_ms;
            } else self.expireGridReply();
        }
        switch (self.resize_probe.poll(probe_now)) {
            .probe_timed_out => {
                if (self.resize_probe_state == .awaiting) {
                    self.resize_probe_state = if (self.resize_probe_stale) .idle else .unavailable;
                    self.resize_probe_stale = false;
                }
            },
            .none, .late_window_expired => {},
        }
        if (self.resize_seen == 0) return false;
        if (self.resize_settle_at_ms > 0 and now < self.resize_settle_at_ms) return true;
        if (!self.opts.resize_measure) return false;
        // A 4 filas no se mide (el aviso no necesita geometría) y con el
        // visor abierto el cursor está en la pantalla alterna.
        if (self.terminal_too_small or self.shell.layout.rows <= 4 or self.detail.open or self.resize_during_overlay) return false;
        switch (self.resize_probe_state) {
            .idle => {
                if (!self.resize_probe.canBegin() or self.shell.layout.cols < cursor_probe.confirmation_tag_column) {
                    self.resize_probe_state = .unavailable;
                    return false;
                }
                self.resize_probe.begin(.ansi_tagged, now + cursor_probe.response_idle_timeout_ms) catch {
                    self.resize_probe_state = .unavailable;
                    return false;
                };
                self.resize_probe_state = .awaiting;
                self.probe_begun_ms = now;
                self.resize_grid = .{ .active = true, .deadline_ms = now + cursor_probe.response_idle_timeout_ms };
                self.resize_grid_rows = 0;
                self.resize_grid_cols = 0;
                self.resize_probe_stale = false;
                self.resize_probe_rows = self.shell.layout.rows;
                self.resize_probe_cols = self.shell.layout.cols;
                // Solo las consultas (nada visible cambia): el tamaño de la
                // grilla (columna 1 de la última fila y la esquina 999;999,
                // que el terminal recorta a su última fila y columna) y el
                // caret (columnas 1 y 2 de SU fila); cada una guarda el
                // cursor y lo devuelve.
                if (self.opts.frame_sink) |sink| {
                    sink.write(sink.ctx, resize_grid_query);
                    sink.write(sink.ctx, cursor_probe.queryBytes(.ansi_tagged));
                }
                return true;
            },
            .awaiting => return true,
            .measured, .unavailable => return false,
        }
    }

    /// La respuesta de la sonda: vale solo para el tamaño al que se mandó y
    /// si la grilla del terminal mide lo que dice el tamaño.
    fn noteResizeMeasurement(self: *ThriftyApp, pos: cursor_probe.Position) void {
        if (self.resize_probe_state != .awaiting) return;
        if (self.resize_probe_stale or self.shell.layout.rows != self.resize_probe_rows or
            self.shell.layout.cols != self.resize_probe_cols)
        {
            self.resize_probe_state = .idle;
            self.resize_probe_stale = false;
            return;
        }
        if (self.resize_grid_rows != self.shell.layout.rows or self.resize_grid_cols != self.shell.layout.cols) {
            // tmux todavía no avisó el tamaño de su grilla: se espera al
            // aviso (o a que el tamaño quede así un rato) y se vuelve a medir.
            self.resize_grid_mismatches +|= 1;
            self.resize_probe_state = if (self.resize_grid_mismatches >= 8) .unavailable else .idle;
            const wait: i64 = if (self.opts.resize_settle_ms > 0) self.opts.resize_settle_ms else 0;
            self.resize_settle_at_ms = io_mod.milliTimestamp() + wait;
            return;
        }
        self.resize_grid_mismatches = 0;
        self.resize_measured = .{ .row = pos.row, .col = pos.col, .min_rows = self.resize_min_rows };
        self.resize_probe_state = .measured;
    }

    /// Lo que pasó desde el último reconcile ya está repintado.
    fn resetResizeBookkeeping(self: *ThriftyApp) void {
        self.resize_seen = 0;
        self.resize_min_cols = 0;
        self.resize_min_rows = 0;
        self.resize_too_small_seen = false;
        self.resize_during_overlay = false;
        self.resize_settle_at_ms = 0;
        self.resize_measured = null;
        self.resize_grid_mismatches = 0;
        self.resize_frames_unsure = false;
        if (self.resize_probe_state != .awaiting) self.resize_probe_state = .idle;
    }

    /// Bytes de entrada que llegan con la sonda del resize en vuelo: la
    /// respuesta del terminal se queda aquí (es protocolo, no teclas) y el
    /// resto sigue. Devuelve lo que sigue en `out` (lo que la sonda retuvo
    /// y soltó al vencer va primero).
    fn filterTerminalReplies(self: *ThriftyApp, bytes: []const u8, out: []u8) []const u8 {
        var n: usize = 0;
        while (self.takeProbeReleasedByte()) |b| {
            if (n < out.len) {
                out[n] = b;
                n += 1;
            }
        }
        var sink: ByteSink = .{ .out = out, .n = n };
        for (bytes) |byte| self.routeProbeByte(byte, &sink, ByteSink.push) catch {};
        // Fin de la lectura: un ESC solo retenido por la sonda es un Esc.
        var held: [4]u8 = undefined;
        for (self.takeHeldEscapes(&held)) |b| sink.push(b) catch {};
        return out[0..sink.n];
    }

    const ByteSink = struct {
        out: []u8,
        n: usize,

        fn push(self: *ByteSink, byte: u8) anyerror!void {
            if (self.n < self.out.len) {
                self.out[self.n] = byte;
                self.n += 1;
            }
        }
    };

    /// Fuera del event loop (el aviso de aprobación): si el tamaño cambió o
    /// hay un resize esperando, el frame lo atiende (asentar, medir y
    /// repintar). Antes nada se repintaba hasta contestar (F4).
    fn pumpResize(self: *ThriftyApp) void {
        self.probeAndApplyTerminalSize();
        if (self.resize_seen > 0 or self.inline_pending_reconcile or self.resize_probe.interceptsInput() or self.resize_grid.active) {
            self.paintFrame() catch {};
        }
    }

    fn invalidateFrameRowsCache(self: *ThriftyApp) void {
        for (self.frame_rows_cache.items) |*c| self.alloc.free(c.text);
        self.frame_rows_cache.clearRetainingCapacity();
    }

    /// Arena dedicada para un query del modelo (fix race §8).
    fn takeQueryArena(self: *ThriftyApp) !*std.heap.ArenaAllocator {
        self.query_arenas_count += 1;
        const qa = try self.alloc.create(std.heap.ArenaAllocator);
        errdefer self.alloc.destroy(qa);
        qa.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        try self.query_arenas.append(self.alloc, qa);
        return qa;
    }

    /// Queries ejecutados con arena propia (contrato de aislamiento §8).
    pub fn queryArenaCount(self: *const ThriftyApp) usize {
        return self.query_arenas_count;
    }

    /// Arenas de query/comando vivas ahora mismo (contrato arenas-por-query).
    pub fn liveQueryArenaCount(self: *const ThriftyApp) usize {
        return self.query_arenas.items.len;
    }

    pub fn releaseQueryArenas(self: *ThriftyApp) void {
        for (self.query_arenas.items) |qa| {
            qa.deinit();
            self.alloc.destroy(qa);
        }
        self.query_arenas.clearRetainingCapacity();
    }

    fn conversationAlloc(self: *ThriftyApp) !std.mem.Allocator {
        if (self.conv_arena) |ca| return ca.allocator();
        const ca = try self.alloc.create(std.heap.ArenaAllocator);
        ca.* = std.heap.ArenaAllocator.init(self.alloc);
        self.conv_arena = ca;
        return ca.allocator();
    }

    fn resetConversationArena(self: *ThriftyApp) void {
        if (self.conv_arena) |ca| {
            ca.deinit();
            self.alloc.destroy(ca);
            self.conv_arena = null;
        }
    }

    fn stepAlloc(self: *ThriftyApp) !std.mem.Allocator {
        if (self.step_arena) |sa| return sa.allocator();
        return self.conversationAlloc();
    }

    fn resetStepArena(self: *ThriftyApp) void {
        if (self.step_arena) |sa| {
            sa.deinit();
            self.alloc.destroy(sa);
            self.step_arena = null;
        }
    }

    /// Reemplaza `conv_arena` por una arena limpia conservando en ella solo:
    /// - los mensajes activos (`first_kept..` + system prompt),
    /// - un stub ligero de uso (`role` + `extra.{cost, *_tokens, timestamp, model}`)
    ///   para los mensajes ya compactados `[0..first_kept)`, de modo que
    ///   `cumulativeTokens()`, `/usage` y los índices `first_kept`/`messages_at_compaction`
    ///   sigan siendo idénticos mientras los cuerpos grandes viejos se devuelven al SO,
    /// - y `aux_calls`.
    /// Requiere que los mensajes `[0..first_kept)` ya estén persistidos en SQLite
    /// (o que el historial esté desactivado) para no perder cuerpos aún no guardados.
    fn compactConversationArena(self: *ThriftyApp, first_kept: usize) !void {
        if (self.history != null and self.session_persisted < first_kept) return;
        const fresh = try self.alloc.create(std.heap.ArenaAllocator);
        fresh.* = std.heap.ArenaAllocator.init(self.alloc);
        errdefer {
            fresh.deinit();
            self.alloc.destroy(fresh);
        }
        const dst = fresh.allocator();

        for (self.messages.items, 0..) |*slot, i| {
            const m = slot.*;
            if (i == 0 and std.mem.eql(u8, messageRole(m), "system")) continue;
            if (i >= first_kept) {
                slot.* = try serialize_mod.deepCopy(dst, m);
                continue;
            }
            // Mensaje compactado: conservar solo rol y métricas de uso/costo.
            var stub: std.json.ObjectMap = .empty;
            const role = try dst.dupe(u8, messageRole(m));
            try stub.put(dst, "role", .{ .string = role });
            if (m == .object) {
                if (m.object.get("extra")) |ex| {
                    if (ex == .object) {
                        var extra_stub: std.json.ObjectMap = .empty;
                        for ([_][]const u8{
                            "prompt_tokens",
                            "completion_tokens",
                            "cached_tokens",
                            "cache_miss_tokens",
                            "cache_write_tokens",
                            "usage_missing",
                            "cost",
                            "timestamp",
                            "model",
                            "effort",
                        }) |k| {
                            if (ex.object.get(k)) |v| {
                                try extra_stub.put(dst, k, try serialize_mod.deepCopy(dst, v));
                            }
                        }
                        if (extra_stub.count() > 0) {
                            try stub.put(dst, "extra", .{ .object = extra_stub });
                        }
                    }
                }
            }
            slot.* = .{ .object = stub };
        }

        for (self.aux_calls.items) |*record| {
            record.* = try serialize_mod.deepCopy(dst, record.*);
        }

        self.resetConversationArena();
        self.conv_arena = fresh;
    }

    fn releaseQueryArena(self: *ThriftyApp, arena: *std.heap.ArenaAllocator) void {
        for (self.query_arenas.items, 0..) |candidate, index| {
            if (candidate != arena) continue;
            _ = self.query_arenas.orderedRemove(index);
            break;
        }
        arena.deinit();
        self.alloc.destroy(arena);
    }

    fn stabilizeInterruptMessages(self: *ThriftyApp, interrupt: root.exceptions.Interrupt) !void {
        if (interrupt.messages.len == 0) return;
        const conv_alloc = try self.conversationAlloc();
        const stable = try conv_alloc.alloc(std.json.Value, interrupt.messages.len);
        for (interrupt.messages, 0..) |message, index| {
            stable[index] = try serialize_mod.deepCopy(conv_alloc, message);
        }
        self.ib.set(.{ .err = interrupt.err, .messages = stable });
    }

    /// Salida inline (fx finishLeavingInteractiveMode + eraseCurrentFrame):
    /// borra la franja propia (ED 0J desde el borde vivo del documento) y
    /// deja el cursor en la columna 1 de ese borde — el shell (o el aviso de
    /// la sesión) retoma pegado a la conversación, que permanece en el
    /// scrollback nativo, sin filas en blanco de más.
    ///
    /// El binario escribe la restauración de modos ANTES de llamar aquí: su
    /// `?6l` (DECOM) lleva el cursor a home en tmux, xterm y Ghostty, y
    /// escrita después dejaba el aviso y el prompt del shell encima del
    /// transcript visible. El salto CR LF se da desde la última fila del
    /// documento: no borra ni scrollea nada y deja el cursor en el borde.
    pub fn prepareInlineExit(self: *ThriftyApp) void {
        self.frame_delta.clearRetainingCapacity();
        // Si el visor de detalle está abierto, primero se sale de la
        // pantalla alterna (el terminal restaura el scrollback).
        if (self.detail.open) {
            self.detail.open = false;
            self.frame_delta.appendSlice(self.alloc, "\x1b[?1049l") catch {};
            self.appendFrameLog("\x1b[?1049l") catch {};
            exit_guard.noteAltScreen(false);
        }
        const chrome_clear = ui_render.osc_progress_clear ++
            ui_render.osc_program_status_clear ++
            ui_render.osc_title_clear;
        self.frame_delta.appendSlice(self.alloc, chrome_clear) catch {};
        self.appendFrameLog(chrome_clear) catch {};
        self.last_chrome_state = .idle;
        self.last_chrome_title_len = 0;
        self.last_osc94_sent_ms = null;
        var head: [40]u8 = undefined;
        // Desde el borde vivo del documento: la fila de actividad y las filas
        // libres de una encogida también son de la franja.
        const top = if (self.inline_doc_edge > 0) self.inline_doc_edge else self.inline_owned_top;
        const bytes: []const u8 = if (top > 1)
            std.fmt.bufPrint(&head, "\x1b[{d};1H\r\n\x1b[0J", .{top - 1}) catch return
        else if (top == 1)
            "\x1b[1;1H\x1b[0J"
        else
            "\r\n";
        self.frame_delta.appendSlice(self.alloc, bytes) catch return;
        self.appendFrameLog(bytes) catch {};
        if (self.opts.frame_sink) |sink| sink.write(sink.ctx, self.frame_delta.items);
    }

    /// Antes de salir (ronda 5, R3): un resize que todavía no se repintó se
    /// asienta, se mide y se repinta, y recién entonces `prepareInlineExit`
    /// borra la banda desde el borde del documento. /quit apretado ~20 ms
    /// después de agrandar borraba desde el borde VIEJO (el terminal ya había
    /// bajado filas del historial: se perdían las últimas de la
    /// conversación) y al achicar dejaba filas de la banda en el historial.
    /// El binario lo llama antes de la restauración de modos; lo que se lee
    /// mientras tanto son las respuestas de la sonda (las teclas se tiran:
    /// la sesión ya termina). Con el visor abierto no se mide.
    pub fn settleResizeBeforeExit(self: *ThriftyApp) void {
        if (!self.inline_ever_painted or !self.resizeSettles() or self.detail.open) return;
        const started = io_mod.milliTimestamp();
        while (io_mod.milliTimestamp() - started < exit_resize_wait_ms) {
            self.probeAndApplyTerminalSize();
            if (!self.resizePending()) return;
            self.paintFrame() catch return;
            if (!self.resizePending()) return;
            self.readProbeRepliesForExit();
        }
    }

    /// Un resize visto y todavía sin repintar (asentándose o midiéndose). A
    /// 4 filas no hay nada que repintar (solo el aviso).
    fn resizePending(self: *const ThriftyApp) bool {
        if (self.terminal_too_small or self.shell.layout.rows <= 4) return false;
        return self.resize_seen > 0 or self.resize_probe_state == .awaiting;
    }

    /// Lo que llegó por la entrada durante la espera de la salida: solo
    /// cuentan las respuestas de la sonda. Los contratos leen con su hook.
    fn readProbeRepliesForExit(self: *ThriftyApp) void {
        self.input_checked_at_ms = io_mod.milliTimestamp();
        if (self.opts.cancel_hook) |h| {
            if (self.opts.cancel_ctx) |ctx| _ = h(ctx);
            sleepMs(5);
            return;
        }
        var fds = [_]std.posix.pollfd{.{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, 10) catch return;
        if (n == 0) return;
        var buf: [256]u8 = undefined;
        const got = std.posix.read(0, &buf) catch return;
        var keys_buf: [512]u8 = undefined;
        _ = self.filterTerminalReplies(buf[0..got], &keys_buf);
    }

    /// Fila donde `prepareInlineExit` deja el cursor (el borde vivo del
    /// documento; 0 antes del primer frame).
    pub fn inlineExitRow(self: *const ThriftyApp) u16 {
        return if (self.inline_doc_edge > 0) self.inline_doc_edge else self.inline_owned_top;
    }

    /// La sonda del resize vence ya (un terminal que no contesta), como si
    /// hubiera pasado su plazo (contratos tui-resize-medido).
    pub fn expireResizeProbeForTesting(self: *ThriftyApp) void {
        if (self.resize_probe_state != .awaiting) return;
        if (self.resize_grid.active) self.expireGridReply();
        _ = self.resize_probe.expire(io_mod.milliTimestamp());
        self.resize_probe_state = if (self.resize_probe_stale) .idle else .unavailable;
        self.resize_probe_stale = false;
    }

    /// La consulta de la sonda salió y se espera la respuesta.
    pub fn resizeProbePendingForTesting(self: *const ThriftyApp) bool {
        return self.resize_probe_state == .awaiting;
    }

    /// Fila superior de la franja propia (contratos del modelo inline).
    pub fn inlineOwnedTopForTesting(self: *const ThriftyApp) u16 {
        return self.inline_owned_top;
    }

    /// Borde vivo del documento: fila de la próxima línea liberada
    /// (contratos de tui-banda-borde-vivo).
    pub fn inlineDocEdgeForTesting(self: *const ThriftyApp) u16 {
        return self.inline_doc_edge;
    }

    /// Bytes del documento ya liberados al terminal (contratos inline).
    pub fn inlineDocEmittedForTesting(self: *const ThriftyApp) usize {
        return self.inline_doc_emitted;
    }

    pub fn lastAnswerWritesForTesting(self: *const ThriftyApp) usize {
        return self.last_answer_writes;
    }

    /// Wire incremental del último tick (contratos inline: anti-flicker).
    pub fn lastDeltaBytesForTesting(self: *const ThriftyApp) []const u8 {
        return self.frame_delta.items;
    }

    fn currentIdleSignature(self: *ThriftyApp) IdleFrameSignature {
        const input = self.composer.edit_state.input.items;
        const transcript = self.shell.transcript.items;
        const rt = grepy_runtime.getCurrent();
        const grepy_mask: u8 = if (rt) |r| r.refreshing.load(.acquire) else 0;
        const file_active = self.filePickerActive();
        const slash_active = !file_active and !self.model_picker.open and !self.session_picker.open and self.slashMenuActive();
        return .{
            .valid = true,
            .rows = self.shell.layout.rows,
            .cols = self.shell.layout.cols,
            .input_hash = std.hash.Wyhash.hash(0x6964_6c65_696e_7031, input),
            .input_len = input.len,
            .cursor = self.composer.edit_state.cursor,
            .anchor = self.composer.edit_state.selection_anchor,
            .transcript_len = transcript.len,
            .transcript_ptr = if (transcript.len > 0) @intFromPtr(transcript.ptr) else 0,
            .msg_len = self.messages.items.len,
            .aux_len = self.aux_calls.items.len,
            .compaction_gen = self.compaction_state.generations,
            .steering_len = self.steering_queue.items.len,
            .queue_selected = self.queue_selected,
            .queue_send_now = self.queue_send_now,
            .todos_len = self.todos.len,
            .detail_open = self.detail.open,
            .detail_block = self.detail.block,
            .detail_scroll = self.detail.scroll,
            .model_open = self.model_picker.open,
            .model_index = self.model_picker.index,
            .model_provider = self.model_picker.provider_index,
            .model_stage = self.model_picker.stage,
            .session_open = self.session_picker.open,
            .session_index = self.session_picker.index,
            .session_scope = self.session_picker.scope,
            .file_active = file_active,
            .file_index = self.file_picker.index,
            .file_results_len = self.file_picker.results.items.len,
            .slash_active = slash_active,
            .slash_index = self.composer.picker.slash_completion_index,
            .ctrl_c_pending = self.isCtrlCPending(),
            .grepy_refreshing = grepy_mask,
            .full_access = self.full_access,
            .effort = self.effort,
            .model_ptr = if (self.opts.model_label.len > 0) @intFromPtr(self.opts.model_label.ptr) else 0,
            .model_len = self.opts.model_label.len,
            .is_light = ui_render.is_light,
        };
    }

    fn canSkipIdlePaint(self: *ThriftyApp, sig: IdleFrameSignature) bool {
        if (self.opts.record_frame_log) return false;
        if (!self.inline_ever_painted or !self.idle_sig.valid) return false;
        if (self.isProcessActive()) return false;
        if (self.inline_pending_reconcile or self.inline_clear_scrollback or self.detail_just_closed or self.pending_turn_bell) return false;
        if (self.resize_seen > 0 or self.resize_probe_state != .idle or self.resize_grid.active or self.resize_probe.interceptsInput()) return false;
        if (self.session_picker.open) return false;
        if (sig.grepy_refreshing != 0) return false;
        return std.meta.eql(self.idle_sig, sig);
    }

    fn commitFrame(ctx: *anyopaque) anyerror!void {
        const self: *ThriftyApp = @ptrCast(@alignCast(ctx));
        // El event loop acaba de leer todo lo que había (ver
        // input_checked_at_ms).
        const now_ms = io_mod.milliTimestamp();
        self.input_checked_at_ms = now_ms;
        // Un ESC que la sonda del resize retiene solo, sin nada detrás en el
        // tiempo de un Esc, es del usuario (ronda 5): al decoder, ya
        // resuelto (esperó lo mismo que el decoder habría esperado).
        if (now_ms - self.probe_byte_at_ms >= idle_escape_timeout_ms) {
            var held: [4]u8 = undefined;
            const escapes = self.takeHeldEscapes(&held);
            if (escapes.len > 0) {
                for (escapes) |b| try self.ingestDecoded(b);
                if (!self.paste.active()) {
                    const ingress = self.decoder.flush(now_ms, 0, false);
                    if (ingress.event) |event| try self.routeEvent(event);
                    if (ingress.replay_byte_after_routing) |replay| try self.ingestByte(replay);
                }
            }
        }
        // ESC desnudo: el decoder aguarda un timeout para distinguirlo de una
        // secuencia CSI/SS3 (fx escape timeout). El tick del frame lo resuelve
        // — sin esto, "esc close" del menú slash nunca llegaría.
        if (self.decoder.stage != 0) {
            const ingress = self.decoder.flush(io_mod.milliTimestamp(), idle_escape_timeout_ms, self.paste.active());
            if (ingress.event) |event| try self.routeEvent(event);
            if (ingress.replay_byte_after_routing) |replay| try self.ingestByte(replay);
        }
        // Al terminar el turno, la cola se envía en orden: un mensaje por
        // turno. Los demás siguen a la vista mientras ese turno trabaja.
        if (!self.thinking and self.steering_queue.items.len > 0) {
            const first = self.steering_queue.orderedRemove(0);
            defer self.alloc.free(first);
            self.queue_selected = null;
            if (self.queue_edit_slot) |slot| self.queue_edit_slot = slot -| 1;
            self.queueSettle();
            self.submitText(first) catch {};
        }
        if (self.file_index_job != null and self.filePickerQuery() != null) {
            self.drainFileIndexJob(false);
            if (self.file_index_job == null) self.refreshFileResults();
        }
        // Sondeamos el tamaño una única vez aquí antes de comprobar si el frame
        // ocioso puede omitirse; `paintFrameInternal` no vuelve a repetirlo.
        self.probeAndApplyTerminalSize();
        const sig = self.currentIdleSignature();
        if (self.canSkipIdlePaint(sig)) {
            self.frame_delta.clearRetainingCapacity();
            return;
        }
        try self.paintFrameAssumedProbed();
        if (!self.isProcessActive() and !self.inline_pending_reconcile and self.resize_seen == 0 and self.resize_probe_state == .idle) {
            self.idle_sig = self.currentIdleSignature();
        } else {
            self.idle_sig.valid = false;
        }
    }

    fn collectFacts(ctx: *anyopaque) anyerror!void {
        _ = ctx;
    }

    /// Lo que la sonda del resize retuvo y soltó al vencer vuelve a la
    /// entrada antes que lo nuevo.
    fn nextCollectedByte(ctx: *anyopaque) ?u8 {
        const self: *ThriftyApp = @ptrCast(@alignCast(ctx));
        const byte = self.takeProbeReleasedByte() orelse return null;
        // Ya pasó por la sonda: ingestByte lo manda directo al decoder.
        self.probe_released_in_flight = true;
        return byte;
    }

    fn settleEpoch(ctx: *anyopaque) anyerror!void {
        const self: *ThriftyApp = @ptrCast(@alignCast(ctx));
        self.in_delivery_burst = false;
        try self.settlePasteDelivery();
    }
};
