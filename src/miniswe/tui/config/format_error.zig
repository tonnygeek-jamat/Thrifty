//! Format error de la TUI: lo que el modelo recibe tras una respuesta vacía,
//! una tool call malformada o el veto de Grepy.
//!
//! El `format_error_template` del YAML es el de mini-swe-agent: «Every
//! response needs at least one bash tool call… echo COMPLETE_TASK». Sirve al
//! flujo batch, donde cada respuesta TIENE que traer una tool call. En la TUI
//! choca con el system prompt («A reply without tool calls ends your turn»)
//! y, como entra al historial como mensaje `user`, viajaba en todos los
//! requests siguientes hasta compactar. En el veto, un mismo mensaje decía
//! «usa Grepy» y «usa bash».
//!
//! `agent.tui_format_error_template` en el YAML lo reemplaza. El YAML del
//! usuario sustituye al builtin completo, por eso el de fábrica vive aquí y
//! no en mini.yaml (igual que `system_prompt.zig`). El flujo batch (mini,
//! mini-extra, swebench) no lo lee: sigue con el del YAML.
const std = @import("std");
const models = @import("../../models.zig");

/// Mismas variables que el template batch: `error`, `actions`,
/// `has_tool_calls` y, si el proveedor lo mandó, `finish_reason`. La rama
/// vacía no usa {{ error }}: así no arrastra el texto fijo del parser
/// («Every response MUST include at least one tool call»).
pub const default_template =
    \\{%- if finish_reason is defined and (finish_reason == "length" or finish_reason == "MAX_TOKENS" or finish_reason == "max_tokens" or (finish_reason == "tool_calls" and not has_tool_calls)) -%}
    \\Your previous reply was cut off by the output token limit (finish_reason={{ finish_reason }}). Reply again more concisely: call a tool if you still need one, or give your final answer as plain text.
    \\{%- elif finish_reason is defined and (finish_reason == "MALFORMED_FUNCTION_CALL" or finish_reason == "malformed_function_call") -%}
    \\Your previous tool call was malformed (finish_reason={{ finish_reason }}). Emit valid JSON matching one of the provided tool schemas, or answer the user directly in plain text.
    \\{%- elif has_tool_calls -%}
    \\Your tool call could not be run:
    \\
    \\<error>
    \\{{ error }}
    \\</error>
    \\
    \\Fix the call and try again. Arguments must be valid JSON for one of the provided tools.
    \\{%- else -%}
    \\Your previous reply was empty. Either call a tool to continue, or answer the user in plain text; a reply without tool calls ends your turn.
    \\{%- endif -%}
;

/// El template efectivo: el del YAML si lo hay, si no el de fábrica.
pub fn resolve(custom: ?[]const u8) []const u8 {
    return custom orelse default_template;
}

/// Instala `tpl` en los modelos que parsean tool calls con estas variables
/// (chat-completions, Responses API y los proveedores con tools). Los
/// textbased y los deterministas tienen su propio protocolo: no se tocan.
pub fn apply(model: models.Model, tpl: []const u8) void {
    switch (model) {
        .litellm => |m| m.opts.format_error_template = tpl,
        .litellm_response => |m| m.opts.format_error_template = tpl,
        .provider => |m| if (m.spec.default_action_regex == null) {
            m.opts.format_error_template = tpl;
        },
        else => {},
    }
}
