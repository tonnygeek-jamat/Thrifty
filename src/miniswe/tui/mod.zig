//! Superficie pública plana del cascarón TUI de fx portado a Thrifty
//! (PLAN_CARCASA). Cada nombre apunta al módulo del árbol espejo; el
//! agregador evita que los consumidores escarben en el layout de
//! directorios. `app` (ThriftyApp, C6) es el módulo nuevo de Thrifty que
//! une el arnés propio con la carcasa; el resto es el cascarón portado
//! verbatim/tallado de fx.
pub const event_loop = @import("event_loop.zig");
pub const shell_runtime = @import("shell_runtime.zig");
pub const terminal = @import("terminal/terminal.zig");
/// Restauración del terminal al salir (normal, error de arranque, señal o
/// crash): lo que Thrifty agrega sobre las secuencias verbatim de fx.
pub const exit_guard = @import("terminal/exit_guard.zig");
/// Sonda CPR del arranque inline (fila viva y teclas a reinyectar).
pub const startup_probe = @import("terminal/startup_probe.zig");
/// Modelos de resize por terminal (tmux, iTerm2, Ghostty, desconocido).
pub const resize_model = @import("terminal/resize_model.zig");
/// SIGWINCH: marca de resize para la sonda de tamaño del binario (ronda 4).
pub const resize_signal = @import("terminal/resize_signal.zig");
pub const vt = @import("terminal/engine.zig");
pub const input_action = @import("input/input_action.zig");
pub const escape_parser = @import("input/escape_parser.zig");
pub const shortcuts = @import("input/shortcuts.zig");
pub const terminal_action_decoder = @import("input/terminal_action_decoder.zig");
pub const paste_framing = @import("input/paste_framing.zig");
pub const composer = @import("input/runtime.zig");
pub const picker = @import("input/picker_state.zig");
pub const registered_entities = @import("input/registered_entities.zig");
pub const row_text = @import("footer/row_text.zig");
pub const terminal_diff = @import("render_engine/terminal_diff.zig");
pub const theme = @import("theme.zig");
pub const app = @import("app.zig");
pub const render = @import("render.zig");
pub const usage_series = @import("usage_series.zig");
/// Medidor de cache honesto (formateador de hit de DSH, llamadas frías,
/// particiones de effort): PLAN_PARIDAD_CACHE_DSH fase B.
pub const cache_meter = @import("cache_meter.zig");
/// Etiquetas de actividad del turno (gramática de fx).
pub const activity_status = @import("output/activity_status.zig");
/// Compactación de contexto (`/compact` y la automática por presupuesto).
pub const compaction = @import("compaction/root.zig");
/// Índice y búsqueda del picker `@`.
pub const file_search = @import("workspace/file_search.zig");
/// Walk determinista del workspace, respetando los .gitignore internos.
pub const workspace_walk = @import("workspace/workspace_walk.zig");
pub const workspace_ignore = @import("workspace/ignore.zig");
pub const wildmatch = @import("workspace/wildmatch.zig");
/// Presentación detallada de herramientas (⏺ título, ⎿ comando, diffs).
pub const tool_rows = @import("output/tool_rows.zig");
/// Tarjeta con la que se pide aprobar un comando (marco, resaltado, ancho).
pub const approval_card = @import("output/approval_card.zig");
/// Panel de la cola: mensajes enviados mientras el turno trabaja.
pub const queue_panel = @import("footer/queue_panel.zig");
/// Panel vivo de tareas (`todo_write`) sobre el composer.
pub const todo_panel = @import("footer/todo_panel.zig");
/// Vista previa del razonamiento en vivo bajo «• Thinking».
pub const thinking_preview = @import("output/thinking_preview.zig");
/// Multitask: qué acciones corren en grupo y el ejecutor del grupo.
pub const parallel_execution = @import("execution/parallel_execution.zig");
/// Ancho visible de texto en la terminal (columnas).
pub const display_width = @import("shared/display_width.zig");
/// Qué archivos cambió un comando de bash (foto antes/después).
pub const edit_watch = @import("execution/edit_watch.zig");
/// Diario de ediciones por turno para `/revert`.
pub const undo_journal = @import("execution/undo_journal.zig");
/// Radio obligatorio (codegraph impact) tras editar una definición.
pub const edit_radius = @import("execution/edit_radius.zig");
/// System prompt de la TUI (charla vs trabajo, entorno, cierre del turno).
pub const system_prompt = @import("config/system_prompt.zig");
/// Re-flow de la respuesta al ancho vigente.
pub const answer_reflow = @import("assistant/answer_reflow.zig");
/// Tablas de la respuesta en caja, ajustadas al ancho de la terminal.
pub const table_layout = @import("assistant/table_layout.zig");
/// Espaciado entre bloques del markdown de la respuesta (antes del render).
pub const block_spacing = @import("assistant/block_spacing.zig");
/// Colores de la respuesta (encabezados, marcadores, citas, código, tablas).
pub const answer_palette = @import("assistant/answer_palette.zig");
/// Tema de Thrifty: el de fx con color en código en línea, tareas y sintaxis.
pub const thrifty_theme = @import("shared/thrifty_theme.zig");
/// Captura y validación de imágenes para /paste y /image.
pub const clipboard_image = @import("images/clipboard_image.zig");
pub const image_attachments = @import("images/image_attachments.zig");
/// Format error de la TUI (respuesta vacía, tool call malformada, veto).
pub const format_error = @import("config/format_error.zig");
/// Historial de sesiones en SQLite (id corto, guardado paso a paso, /resume).
pub const session_history = @import("session/session_history.zig");
/// Listado de sesiones para la terminal (`thrifty sessions`).
pub const session_list = @import("session/session_list.zig");
/// Registro y completado de comandos slash (fx) y la tabla de Thrifty: lo
/// que el menú de `/` ofrece y /help lista.
pub const slash_commands = struct {
    pub const command_specs = @import("slash_commands/command_specs.zig");
    pub const thrifty_commands = @import("slash_commands/thrifty_commands.zig");
};
