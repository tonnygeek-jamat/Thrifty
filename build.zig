const std = @import("std");

/// Cada contrato es un archivo de tests que importa módulos de `src/` que
/// TODAVÍA NO EXISTEN. Por eso `zig build` falla completo al inicio y se va
/// desbloqueando contrato por contrato a medida que se implementan los módulos.
const Kind = enum { unit, integration, e2e };

const Contract = struct {
    name: []const u8,
    path: []const u8,
    kind: Kind,
};

const contracts = [_]Contract{
    // ---- unit ----
    .{ .name = "serialize", .path = "tests/unit/serialize_test.zig", .kind = .unit },
    .{ .name = "yaml", .path = "tests/unit/yaml_test.zig", .kind = .unit },
    .{ .name = "template", .path = "tests/unit/template_test.zig", .kind = .unit },
    .{ .name = "jinja-subset", .path = "tests/unit/jinja_subset_test.zig", .kind = .unit },
    .{ .name = "usage-series", .path = "tests/unit/usage_series_test.zig", .kind = .unit },
    .{ .name = "grepy", .path = "tests/unit/grepy_test.zig", .kind = .unit },
    .{ .name = "exceptions", .path = "tests/unit/exceptions_test.zig", .kind = .unit },
    .{ .name = "message", .path = "tests/unit/message_test.zig", .kind = .unit },
    .{ .name = "config", .path = "tests/unit/config_test.zig", .kind = .unit },
    .{ .name = "root", .path = "tests/unit/root_test.zig", .kind = .unit },
    .{ .name = "log", .path = "tests/unit/log_test.zig", .kind = .unit },
    .{ .name = "local-env", .path = "tests/unit/local_env_test.zig", .kind = .unit },
    .{ .name = "docker-env", .path = "tests/unit/docker_env_test.zig", .kind = .unit },
    .{ .name = "singularity-env", .path = "tests/unit/singularity_env_test.zig", .kind = .unit },
    .{ .name = "env-registry", .path = "tests/unit/env_registry_test.zig", .kind = .unit },
    .{ .name = "actions-text", .path = "tests/unit/actions_text_test.zig", .kind = .unit },
    .{ .name = "actions-toolcall", .path = "tests/unit/actions_toolcall_test.zig", .kind = .unit },
    .{ .name = "actions-toolcall-response", .path = "tests/unit/actions_toolcall_response_test.zig", .kind = .unit },
    .{ .name = "content-string", .path = "tests/unit/content_string_test.zig", .kind = .unit },
    .{ .name = "multimodal", .path = "tests/unit/multimodal_test.zig", .kind = .unit },
    .{ .name = "cache-control", .path = "tests/unit/cache_control_test.zig", .kind = .unit },
    .{ .name = "anthropic-utils", .path = "tests/unit/anthropic_utils_test.zig", .kind = .unit },
    .{ .name = "retry", .path = "tests/unit/retry_test.zig", .kind = .unit },
    .{ .name = "model-registry", .path = "tests/unit/model_registry_test.zig", .kind = .unit },
    .{ .name = "deterministic-model", .path = "tests/unit/deterministic_model_test.zig", .kind = .unit },
    .{ .name = "litellm-model", .path = "tests/unit/litellm_model_test.zig", .kind = .unit },
    .{ .name = "litellm-response-model", .path = "tests/unit/litellm_response_model_test.zig", .kind = .unit },
    .{ .name = "textbased-models", .path = "tests/unit/textbased_models_test.zig", .kind = .unit },
    .{ .name = "providers", .path = "tests/unit/providers_test.zig", .kind = .unit },
    .{ .name = "roulette-model", .path = "tests/unit/roulette_model_test.zig", .kind = .unit },
    .{ .name = "agent-default", .path = "tests/unit/agent_default_test.zig", .kind = .unit },
    .{ .name = "agent-interactive", .path = "tests/unit/agent_interactive_test.zig", .kind = .unit },
    .{ .name = "agent-registry", .path = "tests/unit/agent_registry_test.zig", .kind = .unit },
    .{ .name = "batch-progress", .path = "tests/unit/batch_progress_test.zig", .kind = .unit },
    .{ .name = "swebench", .path = "tests/unit/swebench_test.zig", .kind = .unit },
    .{ .name = "swebench-single", .path = "tests/unit/swebench_single_test.zig", .kind = .unit },
    .{ .name = "programbench", .path = "tests/unit/programbench_test.zig", .kind = .unit },
    .{ .name = "inspector", .path = "tests/unit/inspector_test.zig", .kind = .unit },
    .{ .name = "mini-extra-config", .path = "tests/unit/mini_extra_config_test.zig", .kind = .unit },
    // ---- tui (cascaron fx alojando Thrifty) ----
    .{ .name = "httpclient", .path = "tests/unit/httpclient_test.zig", .kind = .unit },
    .{ .name = "proxy-http", .path = "tests/unit/proxy_http_test.zig", .kind = .unit },
    .{ .name = "dataset", .path = "tests/unit/dataset_test.zig", .kind = .unit },
    .{ .name = "litellm-transport", .path = "tests/unit/litellm_transport_test.zig", .kind = .unit },
    .{ .name = "query-arena-release", .path = "tests/unit/query_arena_release_test.zig", .kind = .unit },
    .{ .name = "swebench-batch", .path = "tests/unit/swebench_batch_test.zig", .kind = .unit },
    .{ .name = "swebench-single-flow", .path = "tests/unit/swebench_single_flow_test.zig", .kind = .unit },
    .{ .name = "programbench-flow", .path = "tests/unit/programbench_flow_test.zig", .kind = .unit },
    .{ .name = "inspector-cli", .path = "tests/unit/inspector_cli_test.zig", .kind = .unit },
    .{ .name = "bubblewrap-env", .path = "tests/unit/bubblewrap_env_test.zig", .kind = .unit },
    .{ .name = "tui-shell", .path = "tests/unit/tui_shell_test.zig", .kind = .unit },
    .{ .name = "tui-picker-gitignore", .path = "tests/unit/tui_picker_gitignore_test.zig", .kind = .unit },
    .{ .name = "tui-revert", .path = "tests/unit/tui_revert_test.zig", .kind = .unit },
    .{ .name = "tui-answer-reflow", .path = "tests/unit/tui_answer_reflow_test.zig", .kind = .unit },
    .{ .name = "tui-composer-turno", .path = "tests/unit/tui_composer_turno_test.zig", .kind = .unit },
    .{ .name = "tui-job-control-tmux", .path = "tests/unit/tui_job_control_tmux_test.zig", .kind = .unit },
    .{ .name = "tui-input", .path = "tests/unit/tui_input_test.zig", .kind = .unit },
    .{ .name = "tui-render", .path = "tests/unit/tui_render_test.zig", .kind = .unit },
    .{ .name = "tui-hosting", .path = "tests/unit/tui_hosting_test.zig", .kind = .unit },
    // carcasa fx (PLAN_CARCASA C1+)
    .{ .name = "tui-vt", .path = "tests/unit/tui_vt_test.zig", .kind = .unit },
    .{ .name = "tui-styles", .path = "tests/unit/tui_styles_test.zig", .kind = .unit },
    .{ .name = "tui-composer", .path = "tests/unit/tui_composer_test.zig", .kind = .unit },
    .{ .name = "tui-app-bridge", .path = "tests/unit/tui_app_bridge_test.zig", .kind = .unit },
    // CONTRATO_CACHE_TOKENS: token split cached/uncached/out del footer
    .{ .name = "usage-tokens", .path = "tests/unit/usage_tokens_test.zig", .kind = .unit },
    .{ .name = "usage-cache", .path = "tests/unit/usage_cache_test.zig", .kind = .unit },
    .{ .name = "usage-rango", .path = "tests/unit/usage_rango_test.zig", .kind = .unit },
    .{ .name = "json-profundo", .path = "tests/unit/json_profundo_test.zig", .kind = .unit },
    .{ .name = "error-json-toolcall", .path = "tests/unit/error_json_toolcall_test.zig", .kind = .unit },
    .{ .name = "tui-ux-parity", .path = "tests/unit/tui_ux_parity_test.zig", .kind = .unit },
    // Esc corta en vuelo (HTTP, proceso, turno) y steering en el boundary
    .{ .name = "turn-abort", .path = "tests/unit/turn_abort_test.zig", .kind = .unit },
    .{ .name = "tui-interrupt", .path = "tests/unit/tui_interrupt_test.zig", .kind = .unit },
    // presentación detallada: ⏺ título / ⎿ comando / vista previa / diffs
    .{ .name = "tui-tool-rows", .path = "tests/unit/tui_tool_rows_test.zig", .kind = .unit },
    // system prompt de la TUI (charla vs trabajo) y uso del grafo de Grepy
    .{ .name = "tui-system-prompt", .path = "tests/unit/tui_system_prompt_test.zig", .kind = .unit },
    .{ .name = "grepy-graph", .path = "tests/unit/grepy_graph_test.zig", .kind = .unit },
    // Grepy v2: comandos válidos por motor, ruteo, veto parcial (PLAN_GREPY_INDEXACION)
    .{ .name = "grepy-commands", .path = "tests/unit/grepy_commands_test.zig", .kind = .unit },
    .{ .name = "grepy-shape", .path = "tests/unit/grepy_shape_test.zig", .kind = .unit },
    .{ .name = "grepy-read", .path = "tests/unit/grepy_read_test.zig", .kind = .unit },
    .{ .name = "grepy-query", .path = "tests/unit/grepy_query_test.zig", .kind = .unit },
    // AIDER (MSWEA_AIDER): ideas de aider adaptadas, bajo una bandera
    .{ .name = "aider-edit-check", .path = "tests/unit/aider_edit_check_test.zig", .kind = .unit },
    .{ .name = "aider-mentions", .path = "tests/unit/aider_mentions_test.zig", .kind = .unit },
    .{ .name = "aider-analysis-only", .path = "tests/unit/aider_analysis_only_test.zig", .kind = .unit },
    .{ .name = "aider-conventions", .path = "tests/unit/aider_conventions_test.zig", .kind = .unit },
    .{ .name = "grepy-radius", .path = "tests/unit/grepy_radius_test.zig", .kind = .unit },
    .{ .name = "grepy-lifecycle", .path = "tests/unit/grepy_lifecycle_test.zig", .kind = .unit },
    // radio obligatorio (codegraph impact) tras editar una definición
    .{ .name = "edit-radius", .path = "tests/unit/edit_radius_test.zig", .kind = .unit },
    .{ .name = "session-history", .path = "tests/unit/session_history_test.zig", .kind = .unit },
    .{ .name = "session-prune", .path = "tests/unit/session_prune_test.zig", .kind = .unit },
    .{ .name = "tui-model-filter", .path = "tests/unit/tui_model_filter_test.zig", .kind = .unit },
    .{ .name = "cache-hit-review", .path = "tests/unit/cache_hit_review_test.zig", .kind = .unit },
    .{ .name = "tui-geometry", .path = "tests/unit/tui_geometry_test.zig", .kind = .unit },
    // el documento inline pasa el tope de bytes del transcript sin panic
    .{ .name = "tui-doc-cap", .path = "tests/unit/tui_doc_cap_test.zig", .kind = .unit },
    // menú slash solo con lo cableado (/quit), aire sobre Thinking, robot
    .{ .name = "tui-retoques", .path = "tests/unit/tui_retoques_test.zig", .kind = .unit },
    // --yolo / /yolo: full access, ningún comando pide confirmación
    .{ .name = "tui-yolo", .path = "tests/unit/tui_yolo_test.zig", .kind = .unit },
    .{ .name = "tui-thinking", .path = "tests/unit/tui_thinking_test.zig", .kind = .unit },
    // banda asentada que encoge: el documento llena las filas libres, sin huecos
    .{ .name = "tui-banda-borde-vivo", .path = "tests/unit/tui_banda_borde_vivo_test.zig", .kind = .unit },
    // el reconcile y el resize no ensucian ni recortan el historial (tmux incluido)
    .{ .name = "tui-historial-limpio", .path = "tests/unit/tui_historial_limpio_test.zig", .kind = .unit },
    // al salir, el aviso y el shell retoman pegados a la conversación
    .{ .name = "tui-salida-borde", .path = "tests/unit/tui_salida_borde_test.zig", .kind = .unit },
    // cada terminal (tmux, iTerm2, Ghostty, desconocido) en el reconcile de un resize
    .{ .name = "tui-resize-terminales", .path = "tests/unit/tui_resize_terminales_test.zig", .kind = .unit },
    // ronda 4: el reconcile mide el cursor tras el resize (ráfagas, historial corto, 4 filas, tablas)
    .{ .name = "tui-resize-medido", .path = "tests/unit/tui_resize_medido_test.zig", .kind = .unit },
    // ronda 5: las teclas con ESC llegan igual con la sonda del resize en vuelo (Esc cancela el turno)
    .{ .name = "tui-resize-teclas", .path = "tests/unit/tui_resize_teclas_test.zig", .kind = .unit },
    // ronda 5: un frame que cae sobre la grilla de tmux antes del aviso del tamaño no engaña a la medida
    .{ .name = "tui-resize-aviso-tarde", .path = "tests/unit/tui_resize_aviso_tarde_test.zig", .kind = .unit },
    .{ .name = "tui-multitask", .path = "tests/unit/tui_multitask_test.zig", .kind = .unit },
    // sin esperas fijas entre la respuesta del modelo y el resto del turno
    .{ .name = "tui-latency", .path = "tests/unit/tui_latency_test.zig", .kind = .unit },
    // Respuesta del asistente: tablas en caja ajustadas al ancho y paleta
    .{ .name = "answer-render", .path = "tests/unit/answer_render_test.zig", .kind = .unit },
    // tarjeta de aprobación de comandos: marco, resaltado y ancho
    .{ .name = "approval-card", .path = "tests/unit/approval_card_test.zig", .kind = .unit },
    // UTF-8: tojson sin bytes inválidos ni panic, salida saneada, plantillas
    // en code points y repairMojibake con texto truncado (lote utf8-plantillas)
    .{ .name = "fix-utf8-plantillas", .path = "tests/unit/fix_utf8_plantillas_test.zig", .kind = .unit },
    .{ .name = "build-e2e-inputs", .path = "tests/unit/build_e2e_inputs_test.zig", .kind = .unit },
    // PLAN_PARIDAD_CACHE_DSH §5 B1: Esc/steering/plazo con el cuerpo a medias
    .{ .name = "stream-abort", .path = "tests/unit/stream_abort_test.zig", .kind = .unit },
    // PLAN_PARIDAD_CACHE_DSH fases A/B/D: medidor de cache honesto
    .{ .name = "cache-meter", .path = "tests/unit/cache_meter_test.zig", .kind = .unit },
    .{ .name = "src-inline", .path = "src/miniswe/inline_tests_root.zig", .kind = .unit },
    .{ .name = "src-inline-roots", .path = "tests/unit/src_inline_roots_test.zig", .kind = .unit },
    .{ .name = "tui-teclas-kitty", .path = "tests/unit/tui_teclas_kitty_test.zig", .kind = .unit },
    .{ .name = "turn-aborted-marker", .path = "tests/unit/turn_aborted_marker_test.zig", .kind = .unit },
    // compactación de contexto: /compact + auto-compact por presupuesto
    .{ .name = "compaction", .path = "tests/unit/compaction_test.zig", .kind = .unit },
    // compactación y cache del proveedor: cuándo el resumen puede leerse del cache
    .{ .name = "compaction-cache", .path = "tests/unit/compaction_cache_test.zig", .kind = .unit },
    .{ .name = "prompt-queue", .path = "tests/unit/prompt_queue_test.zig", .kind = .unit },
    // búsqueda: picker @ (índice de archivos) y /records (evidencia M/T)
    .{ .name = "search-records", .path = "tests/unit/search_records_test.zig", .kind = .unit },
    // auditoría terminal-salida: restauración al salir, señales, crash y arranque
    .{ .name = "fix-terminal-salida", .path = "tests/unit/fix_terminal_salida_test.zig", .kind = .unit },
    // auditoría modelos-http: 200 que no es objeto, plazo HTTP, errores por ruta
    .{ .name = "fix-modelos-http", .path = "tests/unit/fix_modelos_http_test.zig", .kind = .unit },
    // reintentos persistentes: plazo HTTP por inactividad + reintento automático del paso
    .{ .name = "http-idle-timeout", .path = "tests/unit/http_idle_timeout_test.zig", .kind = .unit },
    .{ .name = "tui-auto-retry", .path = "tests/unit/tui_auto_retry_test.zig", .kind = .unit },
    .{ .name = "todo-write", .path = "tests/unit/todo_write_test.zig", .kind = .unit },
    // tests in-file del arnés TUI portado (raíz src/miniswe/tui/, PLAN_TUI §4)
    .{ .name = "tui-harness", .path = "src/miniswe/tui/harness_tests.zig", .kind = .unit },
    // suite del TranscriptRuntime en módulo propio (límites de tiempo realistas)
    .{ .name = "tui-runtime-tests", .path = "src/miniswe/tui/runtime_tests_root.zig", .kind = .unit },
    // ---- integration ----
    .{ .name = "agent-local-run", .path = "tests/integration/agent_local_run_test.zig", .kind = .integration },
    .{ .name = "agent-toolcall-run", .path = "tests/integration/agent_toolcall_run_test.zig", .kind = .integration },
    .{ .name = "agent-response-api-run", .path = "tests/integration/agent_response_api_run_test.zig", .kind = .integration },
    .{ .name = "hello-world", .path = "tests/integration/hello_world_test.zig", .kind = .integration },
    .{ .name = "config-resolution", .path = "tests/integration/config_resolution_test.zig", .kind = .integration },
    .{ .name = "cli-config", .path = "tests/integration/cli_config_test.zig", .kind = .integration },
    .{ .name = "tui-boot", .path = "tests/integration/tui_boot_test.zig", .kind = .integration },
    .{ .name = "usage-cache", .path = "tests/integration/usage_cache_test.zig", .kind = .integration },
    .{ .name = "usage-rango", .path = "tests/integration/usage_rango_test.zig", .kind = .integration },
    .{ .name = "json-profundo", .path = "tests/integration/json_profundo_test.zig", .kind = .integration },
    .{ .name = "jinja-subset", .path = "tests/integration/jinja_subset_test.zig", .kind = .integration },
    .{ .name = "error-json-toolcall", .path = "tests/integration/error_json_toolcall_test.zig", .kind = .integration },
    .{ .name = "proxy-http", .path = "tests/integration/proxy_http_test.zig", .kind = .integration },
    .{ .name = "compaction-app", .path = "tests/integration/compaction_app_test.zig", .kind = .integration },
    .{ .name = "compaction-cache", .path = "tests/integration/compaction_cache_test.zig", .kind = .integration },
    .{ .name = "prompt-queue", .path = "tests/integration/prompt_queue_test.zig", .kind = .integration },
    // Esc, steering y pasos detallados con transporte HTTP y bash reales
    .{ .name = "tui-live-steps", .path = "tests/integration/tui_live_steps_test.zig", .kind = .integration },
    .{ .name = "tui-composer-turno", .path = "tests/integration/tui_composer_turno_test.zig", .kind = .integration },
    .{ .name = "tui-picker-gitignore", .path = "tests/integration/tui_picker_gitignore_test.zig", .kind = .integration },
    .{ .name = "tui-revert", .path = "tests/integration/tui_revert_test.zig", .kind = .integration },
    .{ .name = "query-arena-release", .path = "tests/integration/query_arena_release_test.zig", .kind = .integration },
    .{ .name = "tui-answer-reflow", .path = "tests/integration/tui_answer_reflow_test.zig", .kind = .integration },
    // prompt de la TUI y grafo de Grepy con transporte HTTP y shell reales
    .{ .name = "tui-system-prompt", .path = "tests/integration/tui_system_prompt_test.zig", .kind = .integration },
    // radio obligatorio tras editar una firma, con transporte y shell reales
    .{ .name = "edit-radius", .path = "tests/integration/edit_radius_test.zig", .kind = .integration },
    // Grepy v2: post-proceso (shaping, cross-check, brg, frescura) y veto parcial
    .{ .name = "grepy-v2", .path = "tests/integration/grepy_v2_test.zig", .kind = .integration },
    .{ .name = "grepy-eval-sync", .path = "tests/integration/grepy_eval_sync_test.zig", .kind = .integration },
    .{ .name = "grepy-read", .path = "tests/integration/grepy_read_test.zig", .kind = .integration },
    // AIDER (MSWEA_AIDER) con transporte HTTP y shell reales
    .{ .name = "aider", .path = "tests/integration/aider_test.zig", .kind = .integration },
    .{ .name = "session-resume", .path = "tests/integration/session_resume_test.zig", .kind = .integration },
    .{ .name = "session-prune", .path = "tests/integration/session_prune_test.zig", .kind = .integration },
    .{ .name = "tui-model-filter", .path = "tests/integration/tui_model_filter_test.zig", .kind = .integration },
    .{ .name = "cache-call-config", .path = "tests/integration/cache_call_config_test.zig", .kind = .integration },
    .{ .name = "tui-doc-cap", .path = "tests/integration/tui_doc_cap_test.zig", .kind = .integration },
    .{ .name = "tui-retoques", .path = "tests/integration/tui_retoques_test.zig", .kind = .integration },
    .{ .name = "tui-yolo", .path = "tests/integration/tui_yolo_test.zig", .kind = .integration },
    .{ .name = "tui-thinking", .path = "tests/integration/tui_thinking_test.zig", .kind = .integration },
    // la conversación llega al scrollback sin huecos de la banda (VT con scrollback)
    .{ .name = "tui-banda-sin-huecos", .path = "tests/integration/tui_banda_sin_huecos_test.zig", .kind = .integration },
    // turnos reales: reconcile, resizes, salida y Ctrl-Z con el historial de tmux limpio
    .{ .name = "tui-historial-limpio", .path = "tests/integration/tui_historial_limpio_test.zig", .kind = .integration },
    // turnos reales en tmux, iTerm2, Ghostty y un terminal desconocido: reconciles y resizes
    .{ .name = "tui-resize-terminales", .path = "tests/integration/tui_resize_terminales_test.zig", .kind = .integration },
    // ronda 4: turnos reales medidos: historial corto, ráfagas, tabla y 4 filas
    .{ .name = "tui-resize-medido", .path = "tests/integration/tui_resize_medido_test.zig", .kind = .integration },
    .{ .name = "tui-multitask", .path = "tests/integration/tui_multitask_test.zig", .kind = .integration },
    .{ .name = "tui-latency", .path = "tests/integration/tui_latency_test.zig", .kind = .integration },
    .{ .name = "answer-render", .path = "tests/integration/answer_render_test.zig", .kind = .integration },
    .{ .name = "approval-card", .path = "tests/integration/approval_card_test.zig", .kind = .integration },
    .{ .name = "fix-utf8-plantillas", .path = "tests/integration/fix_utf8_plantillas_test.zig", .kind = .integration },
    .{ .name = "tui-teclas-kitty", .path = "tests/integration/tui_teclas_kitty_test.zig", .kind = .integration },
    .{ .name = "fix-terminal-salida", .path = "tests/integration/fix_terminal_salida_test.zig", .kind = .integration },
    .{ .name = "tui-job-control-tmux", .path = "tests/integration/tui_job_control_tmux_test.zig", .kind = .integration },
    // auditoría modelos-http con ThriftyApp y transporte HTTP real
    .{ .name = "fix-modelos-http", .path = "tests/integration/fix_modelos_http_test.zig", .kind = .integration },
    .{ .name = "stream-abort", .path = "tests/integration/stream_abort_test.zig", .kind = .integration },
    .{ .name = "cache-meter", .path = "tests/integration/cache_meter_test.zig", .kind = .integration },
    .{ .name = "tui-auto-retry", .path = "tests/integration/tui_auto_retry_test.zig", .kind = .integration },
    .{ .name = "todo-write", .path = "tests/integration/todo_write_test.zig", .kind = .integration },
    // ---- e2e ----
    .{ .name = "mini-cli", .path = "tests/e2e/mini_cli_test.zig", .kind = .e2e },
    .{ .name = "exit-statuses", .path = "tests/e2e/exit_statuses_test.zig", .kind = .e2e },
    .{ .name = "mini-extra-cli", .path = "tests/e2e/mini_extra_cli_test.zig", .kind = .e2e },
    .{ .name = "binaries", .path = "tests/e2e/binaries_test.zig", .kind = .e2e },
    .{ .name = "tui-cli", .path = "tests/e2e/tui_cli_test.zig", .kind = .e2e },
    .{ .name = "tui-grepy-default", .path = "tests/e2e/tui_grepy_default_test.zig", .kind = .e2e },
    .{ .name = "usage-cache", .path = "tests/e2e/tui_usage_cache_test.zig", .kind = .e2e },
    .{ .name = "usage-rango", .path = "tests/e2e/tui_usage_rango_test.zig", .kind = .e2e },
    .{ .name = "json-profundo", .path = "tests/e2e/json_profundo_test.zig", .kind = .e2e },
    .{ .name = "jinja-subset", .path = "tests/e2e/jinja_subset_test.zig", .kind = .e2e },
    .{ .name = "error-json-toolcall", .path = "tests/e2e/error_json_toolcall_test.zig", .kind = .e2e },
    .{ .name = "proxy-http", .path = "tests/e2e/proxy_http_test.zig", .kind = .e2e },
    .{ .name = "compact", .path = "tests/e2e/tui_compact_test.zig", .kind = .e2e },
    .{ .name = "compaction-cache", .path = "tests/e2e/tui_compaction_cache_test.zig", .kind = .e2e },
    .{ .name = "prompt-queue", .path = "tests/e2e/tui_prompt_queue_test.zig", .kind = .e2e },
    // pasos detallados y Esc en el binario real (PTY)
    .{ .name = "tui-live-steps", .path = "tests/e2e/tui_live_steps_test.zig", .kind = .e2e },
    .{ .name = "tui-composer-turno", .path = "tests/e2e/tui_composer_turno_test.zig", .kind = .e2e },
    .{ .name = "tui-picker-gitignore", .path = "tests/e2e/tui_picker_gitignore_test.zig", .kind = .e2e },
    .{ .name = "tui-revert", .path = "tests/e2e/tui_revert_test.zig", .kind = .e2e },
    .{ .name = "query-arena-release", .path = "tests/e2e/query_arena_release_test.zig", .kind = .e2e },
    .{ .name = "tui-answer-reflow", .path = "tests/e2e/tui_answer_reflow_test.zig", .kind = .e2e },
    // el system prompt que manda el binario con un mini.yaml propio
    .{ .name = "tui-system-prompt", .path = "tests/e2e/tui_system_prompt_test.zig", .kind = .e2e },
    // radio obligatorio con el binario y el codegraph reales (PTY)
    .{ .name = "edit-radius", .path = "tests/e2e/edit_radius_test.zig", .kind = .e2e },
    .{ .name = "grepy-read", .path = "tests/e2e/grepy_read_test.zig", .kind = .e2e },
    // AIDER en el binario real (PTY + servidor falso + zig real)
    .{ .name = "aider", .path = "tests/e2e/aider_test.zig", .kind = .e2e },
    // arranque de Grepy sin bloquear, refresco de fondo y Zig (PTY + fakes)
    .{ .name = "grepy-lifecycle", .path = "tests/e2e/grepy_lifecycle_test.zig", .kind = .e2e },
    .{ .name = "tui-sessions", .path = "tests/e2e/tui_sessions_test.zig", .kind = .e2e },
    .{ .name = "session-prune", .path = "tests/e2e/session_prune_test.zig", .kind = .e2e },
    .{ .name = "tui-model-filter", .path = "tests/e2e/tui_model_filter_test.zig", .kind = .e2e },
    .{ .name = "tui-doc-cap", .path = "tests/e2e/tui_doc_cap_test.zig", .kind = .e2e },
    .{ .name = "tui-retoques", .path = "tests/e2e/tui_retoques_test.zig", .kind = .e2e },
    .{ .name = "tui-yolo", .path = "tests/e2e/tui_yolo_test.zig", .kind = .e2e },
    .{ .name = "tui-thinking", .path = "tests/e2e/tui_thinking_test.zig", .kind = .e2e },
    // el binario no deja filas en blanco cuando la banda asentada encoge
    .{ .name = "tui-banda-sin-huecos", .path = "tests/e2e/tui_banda_sin_huecos_test.zig", .kind = .e2e },
    // el binario dentro de un tmux real: historial limpio tras reconcile/resize y salida pegada
    .{ .name = "tui-historial-tmux", .path = "tests/e2e/tui_historial_tmux_test.zig", .kind = .e2e },
    // /quit y Ctrl+C: el aviso de la sesión cae pegado a la conversación (VT con ?6l)
    .{ .name = "tui-salida-borde", .path = "tests/e2e/tui_salida_borde_test.zig", .kind = .e2e },
    // TERM_PROGRAM elige el modelo de resize (iTerm2, Ghostty, desconocido) en el binario
    .{ .name = "tui-resize-terminales", .path = "tests/e2e/tui_resize_terminales_test.zig", .kind = .e2e },
    // ronda 4: el binario mide cada resize y se identifica por XTVERSION (ráfagas, 4 filas, aprobación)
    .{ .name = "tui-resize-medido", .path = "tests/e2e/tui_resize_medido_test.zig", .kind = .e2e },
    // ronda 4: ráfagas de resize-window en un tmux de verdad, con y sin TMUX
    .{ .name = "tui-resize-rafaga-tmux", .path = "tests/e2e/tui_resize_rafaga_tmux_test.zig", .kind = .e2e },
    // ronda 5: Esc 0/50/100 ms tras un resize a mitad de turno cancela (y rechaza en la aprobación)
    .{ .name = "tui-resize-esc", .path = "tests/e2e/tui_resize_esc_test.zig", .kind = .e2e },
    // ronda 5: resizes a mitad de turno medidos (el terminal nombrado no es el que mueve la grilla) y /quit tras un resize
    .{ .name = "tui-resize-turno", .path = "tests/e2e/tui_resize_turno_test.zig", .kind = .e2e },
    // ronda 5: visor de ctrl+o, tabla y arrastre en un tmux de verdad: repetir, nunca perder
    .{ .name = "tui-resize-repite-tmux", .path = "tests/e2e/tui_resize_repite_tmux_test.zig", .kind = .e2e },
    .{ .name = "tui-multitask", .path = "tests/e2e/tui_multitask_test.zig", .kind = .e2e },
    .{ .name = "tui-latency", .path = "tests/e2e/tui_latency_test.zig", .kind = .e2e },
    .{ .name = "answer-render", .path = "tests/e2e/answer_render_test.zig", .kind = .e2e },
    .{ .name = "approval-card", .path = "tests/e2e/tui_approval_card_test.zig", .kind = .e2e },
    .{ .name = "fix-utf8-plantillas", .path = "tests/e2e/fix_utf8_plantillas_test.zig", .kind = .e2e },
    .{ .name = "tui-teclas-kitty", .path = "tests/e2e/tui_teclas_kitty_test.zig", .kind = .e2e },
    .{ .name = "fix-terminal-salida", .path = "tests/e2e/fix_terminal_salida_test.zig", .kind = .e2e },
    .{ .name = "tui-job-control-tmux", .path = "tests/e2e/tui_job_control_tmux_test.zig", .kind = .e2e },
    // auditoría modelos-http en el binario real (PTY + servidor falso)
    .{ .name = "fix-modelos-http", .path = "tests/e2e/fix_modelos_http_test.zig", .kind = .e2e },
    .{ .name = "stream-abort", .path = "tests/e2e/stream_abort_test.zig", .kind = .e2e },
    .{ .name = "cache-meter", .path = "tests/e2e/cache_meter_test.zig", .kind = .e2e },
    .{ .name = "tui-sin-limites", .path = "tests/e2e/tui_sin_limites_test.zig", .kind = .e2e },
};

const ExeSpec = struct {
    name: []const u8,
    src: []const u8,
};

const exes = [_]ExeSpec{
    .{ .name = "mini", .src = "src/bin/mini.zig" },
    .{ .name = "mini-extra", .src = "src/bin/mini_extra.zig" },
    .{ .name = "mini-hello-world", .src = "src/bin/hello_world.zig" },
    // cascaron TUI fx (contrato e2e:tui-cli)
    .{ .name = "mini-tui", .src = "src/bin/mini_tui.zig" },
};

const AliasSpec = struct {
    name: []const u8,
    target_idx: usize,
};

const aliases = [_]AliasSpec{
    // alias de pyproject.toml [project.scripts]: mini-swe-agent = mini
    .{ .name = "mini-swe-agent", .target_idx = 0 },
    // alias de pyproject.toml: mini-e = mini-extra
    .{ .name = "mini-e", .target_idx = 1 },
};

fn createMinisweModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: ?bool,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/miniswe.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    // El arnés TUI usa std.heap.c_allocator (debug_trace verbatim) y los
    // extern "c" de PTY/termios: libc va linkiada en todos los módulos.
    mod.link_libc = true;
    return mod;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Modo de optimización de los BINARIOS (los contratos siguen en Debug,
    // salvo tui-runtime-tests que fuerza ReleaseSafe). `-Doptimize=ReleaseSafe`
    // produce el binario de producción; sin flag, Debug como antes.
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols from binaries");
    const test_step = b.step("test", "Ejecuta TODOS los contratos (unit + integration + e2e)");
    const unit_step = b.step("test:unit", "Contratos unitarios");
    const integration_step = b.step("test:integration", "Contratos de integración");
    const e2e_step = b.step("test:e2e", "Contratos end-to-end (requieren binarios compilados)");
    const contracts_step = b.step("contracts", "Compilar+correr todos los contratos (paso default)");
    const check_step = b.step("check", "Compila binarios sin ejecutar pruebas ni instalar");
    const fmt_step = b.step("fmt", "Verifica formato de src/ y build.zig");
    b.default_step = contracts_step;
    contracts_step.dependOn(test_step);

    fmt_step.dependOn(&b.addFmt(.{ .paths = &.{ b.path("src"), b.path("build.zig") }, .check = true }).step);

    // Módulo raíz del clon. Los contratos importan `miniswe` como módulo
    // explícito para que build.zig siga siendo la única firma de superficie.
    const miniswe_mod = createMinisweModule(b, target, optimize, strip);
    const miniswe_release_mod = createMinisweModule(b, target, .ReleaseSafe, strip);

    // Helpers compartidos de los tests (módulo aparte para poder importarlo
    // desde todos los contratos sin salirnos del path del módulo).
    const helpers_mod = b.createModule(.{
        .root_source_file = b.path("tests/helpers.zig"),
        .target = target,
        .optimize = optimize,
    });
    helpers_mod.link_libc = true;

    // VT con scrollback de los contratos de la banda inline: lo que el
    // terminal mostraría, scrollback incluido (el Grid de fx no lo modela).
    const vt_mod = b.createModule(.{
        .root_source_file = b.path("tests/vt_scrollback.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Binarios del clon. No existen todavía -> `zig build` truena hasta que
    // la implementación los provea.
    var artifacts: [exes.len]*std.Build.Step.Compile = undefined;
    var install_steps: [exes.len + aliases.len]*std.Build.Step = undefined;

    for (exes, 0..) |spec, i| {
        const exe_mod = b.createModule(.{
            .root_source_file = b.path(spec.src),
            .target = target,
            .optimize = optimize,
            .strip = strip,
        });
        exe_mod.addImport("miniswe", miniswe_mod);
        exe_mod.link_libc = true;
        // Historial de sesiones (/resume, -r, -c): la libsqlite3 del sistema
        // (macOS la trae; en Linux es libsqlite3-dev). Va en cada artefacto
        // porque el módulo miniswe no fija target.
        exe_mod.linkSystemLibrary("sqlite3", .{});
        const exe = b.addExecutable(.{
            .name = spec.name,
            .root_module = exe_mod,
        });
        check_step.dependOn(&exe.step);
        const install = b.addInstallArtifact(exe, .{});
        const exe_step = b.step(b.fmt("install:{s}", .{spec.name}), b.fmt("Instala el binario {s}", .{spec.name}));
        exe_step.dependOn(&install.step);
        b.getInstallStep().dependOn(&install.step);
        artifacts[i] = exe;
        install_steps[i] = &install.step;
    }

    for (aliases, 0..) |alias, i| {
        const install = b.addInstallBinFile(artifacts[alias.target_idx].getEmittedBin(), alias.name);
        const exe_step = b.step(b.fmt("install:{s}", .{alias.name}), b.fmt("Instala el alias {s}", .{alias.name}));
        exe_step.dependOn(&install.step);
        b.getInstallStep().dependOn(&install.step);
        install_steps[exes.len + i] = &install.step;
    }

    // Binario diario del dueño (decisión de producto #6): siempre
    // ReleaseSafe, con destino propio. Los e2e siguen usando zig-out/bin y
    // nunca reemplazan el binario instalado para uso interactivo.
    const thrifty_mod = b.createModule(.{
        .root_source_file = b.path("src/bin/mini_tui.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .strip = strip,
    });
    thrifty_mod.addImport("miniswe", miniswe_release_mod);
    thrifty_mod.link_libc = true;
    thrifty_mod.linkSystemLibrary("sqlite3", .{});
    const thrifty_exe = b.addExecutable(.{
        .name = "thrifty",
        .root_module = thrifty_mod,
    });
    check_step.dependOn(&thrifty_exe.step);
    const install_thrifty = b.addInstallArtifact(thrifty_exe, .{
        .dest_dir = .{ .override = .{ .custom = "thrifty/bin" } },
    });
    const thrifty_step = b.step("install:thrifty", "Instala el binario diario en zig-out/thrifty/bin (ReleaseSafe)");
    thrifty_step.dependOn(&install_thrifty.step);
    b.getInstallStep().dependOn(&install_thrifty.step);

    for (contracts) |c| {
        const is_release_test = std.mem.eql(u8, c.name, "tui-runtime-tests");
        const t_mod = b.createModule(.{
            .root_source_file = b.path(c.path),
            .target = target,
        });
        t_mod.addImport("miniswe", if (is_release_test) miniswe_release_mod else miniswe_mod);
        t_mod.addImport("test_helpers", helpers_mod);
        t_mod.addImport("test_vt", vt_mod);
        t_mod.link_libc = true;
        t_mod.linkSystemLibrary("sqlite3", .{});

        // La suite del TranscriptRuntime (fx) trae un test de poda de 50k
        // detalles con límite de tiempo (<1s) pensado para código optimizado;
        // en debug, bajo carga sostenida del host, cruza el segundo y el
        // contrato flaquetea sin que nada cambie. ReleaseSafe conserva todos
        // los checks de seguridad: mismas aserciones, mismo contrato.
        if (is_release_test) {
            t_mod.optimize = .ReleaseSafe;
        }
        const t = b.addTest(.{
            .root_module = t_mod,
        });

        const run = b.addRunArtifact(t);
        // El contrato de multitask comprueba que lo que deja un grupo
        // paralelo no apunte a la arena ya liberada de su hilo: con la
        // memoria liberada sobrescrita (macOS MallocScribble, glibc
        // MALLOC_PERTURB_) un uso tras liberar se ve como 'U' en el texto.
        if (std.mem.eql(u8, c.name, "tui-multitask") and c.kind == .unit) {
            run.setEnvironmentVariable("MallocScribble", "1");
            run.setEnvironmentVariable("MALLOC_PERTURB_", "85");
        }

        // Paso individual: `zig build unit:serialize`, etc.
        const own = b.step(
            b.fmt("{s}:{s}", .{ @tagName(c.kind), c.name }),
            b.fmt("Contrato {s}:{s} ({s})", .{ @tagName(c.kind), c.name, c.path }),
        );
        own.dependOn(&run.step);

        switch (c.kind) {
            .unit => unit_step.dependOn(&run.step),
            .integration => integration_step.dependOn(&run.step),
            .e2e => {
                // Los e2e ejecutan los binarios instalados por ruta fija.
                // dependOn sólo ordena la instalación; addFileInput mete cada
                // binario en el hash del run, para que tocar src/bin/*.zig
                // invalide la caché aunque el archivo de test no cambie.
                for (install_steps) |step| run.step.dependOn(step);
                for (artifacts) |exe| run.addFileInput(exe.getEmittedBin());
                e2e_step.dependOn(&run.step);
            },
        }
        test_step.dependOn(&run.step);
    }
}
