//! Registro slash de Thrifty: SOLO los comandos que esta TUI atiende.
//!
//! El menú de `/` usaba el registro de fx completo (builtins/commands.zig,
//! 40 comandos) y casi todos contestaban "todavía no está cableado"; /quit
//! entre ellos, porque solo /exit tenía rama. Cada entrada de aquí tiene su
//! rama en ThriftyApp.submitText, y /help se genera de esta misma tabla:
//! menú, ayuda y despacho no pueden separarse sin que un contrato falle.
//!
//! `kind` es metadato del menú de fx; los comandos propios de Thrifty
//! (/records, /verbose, /tools, /theme) reusan el kind más cercano. El
//! registro de fx queda intacto (espejo verbatim).
const command_specs = @import("command_specs.zig");
const mod_registry = @import("../mods/registry.zig");

const SlashSpec = command_specs.SlashSpec;

pub const slash_arg_completions = [_]mod_registry.ArgumentCompletion{
    .{ .full = "/theme light", .description = "switch to light color theme" },
    .{ .full = "/theme dark", .description = "switch to dark color theme" },
    .{ .full = "/theme auto", .description = "match terminal background" },
    .{ .full = "/effort auto", .description = "model default reasoning effort" },
    .{ .full = "/effort low", .description = "fast answers with minimal reasoning" },
    .{ .full = "/effort medium", .description = "balanced reasoning depth" },
    .{ .full = "/effort high", .description = "maximum reasoning depth" },
    .{ .full = "/verbose on", .description = "show intermediate model reasoning" },
    .{ .full = "/verbose off", .description = "hide intermediate model reasoning" },
    .{ .full = "/tools on", .description = "show tool activity blocks" },
    .{ .full = "/tools off", .description = "hide tool activity blocks" },
    .{ .full = "/thinking on", .description = "stream live thinking preview" },
    .{ .full = "/thinking off", .description = "hide live thinking preview" },
    .{ .full = "/yolo on", .description = "run all commands without confirmation" },
    .{ .full = "/yolo off", .description = "require confirmation for destructive commands" },
    .{ .full = "/jobs kill", .description = "stop all background processes started in this session" },
};

pub const slash_specs = [_]SlashSpec{
    .{ .kind = .help, .command = "/help", .help_entry = "/help", .completion_description = "show this list", .presentation_category = .general, .show_in_welcome = true },
    .{ .kind = .clear_screen, .command = "/clear", .help_entry = "/clear", .completion_description = "clear conversation and transcript", .presentation_category = .general, .show_in_welcome = true },
    .{ .kind = .new_session, .command = "/new", .help_entry = "/new", .completion_description = "start a new session (the current one stays saved)", .presentation_category = .session, .show_in_welcome = true },
    .{ .kind = .resume_session, .command = "/resume", .help_entry = "/resume [id|n]", .completion_description = "restore a saved session (Tab: every directory)", .presentation_category = .session, .has_args = true, .accepts_payload = true },
    .{ .kind = .rename_session, .command = "/rename", .help_entry = "/rename <título>", .completion_description = "name this session for /resume", .presentation_category = .session, .has_args = true, .accepts_payload = true },
    .{ .kind = .compact, .command = "/compact", .help_entry = "/compact [guía]", .completion_description = "summarize old turns into a fresh window", .presentation_category = .session, .has_args = true, .accepts_payload = true },
    .{ .kind = .compact, .command = "/records", .help_entry = "/records [texto]", .completion_description = "search what the last compaction summarized", .presentation_category = .session, .has_args = true, .accepts_payload = true },
    .{ .kind = .undo, .command = "/revert", .help_entry = "/revert", .completion_description = "undo the file edits of the last turn", .presentation_category = .session },
    .{ .kind = .settings, .command = "/jobs", .help_entry = "/jobs [kill|<pgid>]", .completion_description = "list or stop background processes from this session", .presentation_category = .session, .has_args = true, .accepts_payload = true },
    .{ .kind = .usage, .command = "/usage", .help_entry = "/usage", .completion_description = "session cost, tokens and cache hit", .presentation_category = .account },
    .{ .kind = .model, .command = "/model", .help_entry = "/model <id-or-query>", .completion_description = "choose what model to use", .presentation_category = .model, .has_args = true, .accepts_payload = true },
    .{ .kind = .effort, .command = "/effort", .help_entry = "/effort [auto|low|medium|high]", .completion_description = "choose how hard the model reasons", .presentation_category = .model, .has_args = true, .accepts_payload = true },
    .{ .kind = .image, .command = "/image", .aliases = &.{"/img"}, .help_entry = "/image <ruta> (/img)", .completion_description = "attach an image by path", .presentation_category = .media, .has_args = true, .accepts_payload = true },
    .{ .kind = .paste, .command = "/paste", .help_entry = "/paste", .completion_description = "attach an image from the clipboard", .presentation_category = .media },
    .{ .kind = .settings, .command = "/verbose", .help_entry = "/verbose [on|off]", .completion_description = "show the model's intermediate reasoning", .presentation_category = .appearance, .has_args = true, .accepts_payload = true },
    .{ .kind = .settings, .command = "/tools", .help_entry = "/tools [on|off]", .completion_description = "show or hide tool activity", .presentation_category = .appearance, .has_args = true, .accepts_payload = true },
    .{ .kind = .settings, .command = "/thinking", .help_entry = "/thinking [on|off]", .completion_description = "show the model's reasoning live while it thinks", .presentation_category = .appearance, .has_args = true, .accepts_payload = true },
    .{ .kind = .settings, .command = "/yolo", .help_entry = "/yolo [on|off]", .completion_description = "full access: run every command without confirmation", .presentation_category = .appearance, .has_args = true, .accepts_payload = true },
    .{ .kind = .settings, .command = "/theme", .help_entry = "/theme light|dark", .completion_description = "switch color theme", .presentation_category = .appearance, .has_args = true, .accepts_payload = true },
    .{ .kind = .quit, .command = "/quit", .aliases = &.{"/exit"}, .help_entry = "/quit (/exit)", .completion_description = "end the session", .presentation_category = .general, .show_in_welcome = true },
};

pub const slash_registry = command_specs.SlashRegistry{
    .commands = slash_specs[0..],
    .arguments = slash_arg_completions[0..],
    .builtin_arg_completions = false,
};
