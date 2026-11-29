//! Motor tipo litellm: protocolo OpenAI chat-completions con Transport
//! inyectable, tabla de costos, reintentos y parseo de acciones.
const std = @import("std");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;
const template = @import("../template.zig");
const fsutil = @import("../fsutil.zig");
const serialize_mod = @import("../serialize.zig");
const exceptions = @import("../exceptions.zig");
const actions_toolcall = @import("actions_toolcall.zig");
const grepy_runtime = @import("../grepy_runtime.zig");
const actions_text = @import("actions_text.zig");
const anthropic_utils = @import("anthropic_utils.zig");
const cache_control = @import("cache_control.zig");
const model_registry = @import("model_registry.zig");
const provider_routes = @import("provider_routes.zig");
const vertex_auth = @import("vertex_auth.zig");
const gemini_cache = @import("gemini_cache.zig");
const usage_tokens = @import("usage_tokens.zig");
const retry_mod = @import("retry.zig");
const response_guard = @import("response_guard.zig");
const error_text = @import("error_text.zig");
const utf8safe = @import("../utf8safe.zig");
const models_mod = @import("../models.zig");
const httpclient = @import("../httpclient.zig");
const sse_stream = @import("sse_stream.zig");

pub const DEFAULT_FORMAT_ERROR_TEMPLATE = "{{ error }}";
pub const DEFAULT_OBSERVATION_TEMPLATE = "{% if output.exception_info %}<exception>{{output.exception_info}}</exception>\n{% endif %}<returncode>{{output.returncode}}</returncode>\n<output>\n{{output.output}}</output>";

// ---------- transporte ----------

pub const Header = httpclient.Header;

pub const Request = struct {
    method: std.http.Method = .POST,
    url: []const u8,
    headers: []const Header = &.{},
    body: []const u8,
    /// Abort del usuario (InterruptBuffer.abort): el transporte real corta
    /// el request en vuelo y runTransport no reintenta.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Plazo de INACTIVIDAD del request en segundos (0 = sin plazo): tanto
    /// tiempo sin recibir un solo byte. Un streaming que sigue mandando
    /// razonamiento no vence. Vencido, el transporte real devuelve
    /// error.HttpTimeout («sin respuesta en Ns»).
    timeout_s: u32 = 0,
    /// Tope TOTAL del request en segundos (0 = sin tope), por si un stream
    /// vivo nunca termina. Vencido, el transporte real devuelve
    /// error.HttpDeadlineExceeded.
    total_timeout_s: u32 = 0,
    /// Reintento en vuelo (InterruptBuffer.retry): el bucle de reintentos
    /// publica aquí el estado que el footer pinta (politica-reintentos).
    retry: ?*exceptions.RetryStatus = null,
    /// Request en streaming (vista previa del «Thinking»): el transporte real
    /// publica aquí cada delta de razonamiento en cuanto llega.
    reasoning: ?*exceptions.ReasoningTap = null,
    content: ?*exceptions.ReasoningTap = null,
    /// El transporte real reusa la conexión del request anterior (pool
    /// keep-alive del proceso, como fx): sin TCP, TLS ni CAs otra vez.
    keep_alive: bool = false,
};

pub const Response = struct {
    status: u16,
    body: []const u8,
    /// Retry-After (s) que mandó el servidor con un 429/503, si lo mandó.
    retry_after_s: ?u32 = null,
};

pub const Transport = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, req: Request) anyerror!Response,
};

var default_ctx: u8 = 0;

/// Cuerpo SSE → deltas de razonamiento al tap, en cuanto llegan.
const LiveReasoning = struct {
    tap: *exceptions.ReasoningTap,
    content_tap: ?*exceptions.ReasoningTap = null,
    assembler: sse_stream.Assembler,
    feed_err: ?anyerror = null,

    fn push(ctx: *anyopaque, text: []const u8) void {
        const self: *LiveReasoning = @ptrCast(@alignCast(ctx));
        self.tap.append(text);
    }

    fn pushContent(ctx: *anyopaque, text: []const u8) void {
        const self: *LiveReasoning = @ptrCast(@alignCast(ctx));
        if (self.content_tap) |ct| ct.append(text);
    }

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *LiveReasoning = @ptrCast(@alignCast(ctx));
        if (self.feed_err != null) return;
        // Alimenta la vista previa al instante y evita reparsear en decodeResponse si no falló.
        self.assembler.feed(bytes) catch |err| {
            self.feed_err = err;
        };
    }
};

/// Transporte real: HTTP(S) via std.http.Client (TLS con CAs del sistema).
fn realCall(_: *anyopaque, alloc: std.mem.Allocator, req: Request) anyerror!Response {
    const extra = try alloc.alloc(httpclient.Header, req.headers.len);
    for (req.headers, 0..) |h, i| extra[i] = .{ .name = h.name, .value = h.value };
    var live: LiveReasoning = undefined;
    var sink: ?httpclient.BodySink = null;
    if (req.reasoning) |tap| {
        // Cada intento empieza de cero: un reintento no arrastra el
        // razonamiento ni el contenido parcial del intento que falló.
        tap.reset();
        if (req.content) |ct| ct.reset();
        live = .{ .tap = tap, .content_tap = req.content, .assembler = undefined };
        live.assembler = sse_stream.Assembler.init(alloc, .{
            .ctx = &live,
            .push = LiveReasoning.push,
            .push_content = LiveReasoning.pushContent,
        });
        sink = .{ .ctx = &live, .write = LiveReasoning.write };
    }
    const opts: httpclient.Options = .{
        .headers = extra,
        .cancel = req.cancel,
        .idle_timeout_seconds = req.timeout_s,
        .timeout_seconds = req.total_timeout_s,
        .body_sink = sink,
        .keep_alive = req.keep_alive,
    };
    const res = (switch (req.method) {
        .POST => httpclient.post(alloc, req.url, req.body, opts),
        .PATCH => httpclient.patch(alloc, req.url, req.body, opts),
        .DELETE => httpclient.delete(alloc, req.url, opts),
        .GET => httpclient.get(alloc, req.url, opts),
        else => httpclient.post(alloc, req.url, req.body, opts),
    }) catch |err| return switch (err) {
        // Inactividad = «sin respuesta en Ns» (el error de siempre); el
        // plazo total de httpclient es el tope de seguridad.
        error.HttpIdleTimeout => error.HttpTimeout,
        error.HttpTimeout => error.HttpDeadlineExceeded,
        else => err,
    };
    if (req.reasoning != null) {
        if (live.feed_err) |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
        } else if (res.status == 200 and sse_stream.looksLikeSse(res.body)) {
            const assembled = try live.assembler.finish();
            const body_json = try template.tojson(alloc, assembled);
            return .{ .status = res.status, .body = body_json, .retry_after_s = res.retry_after_s };
        }
    }
    return .{ .status = res.status, .body = res.body, .retry_after_s = res.retry_after_s };
}

/// Plazo de INACTIVIDAD por defecto de un request al modelo: 600 s sin
/// recibir un solo byte. Antes era un plazo total y cortaba respuestas
/// válidas en streaming: Opus con esfuerzo max genera 50k tokens de
/// razonamiento en ~8 min y el siguiente paso pasaba de 600 s (sesión
/// j58y71hh, 2026-11-08: dos cortes seguidos y el turno muerto toda la
/// noche).
pub const default_http_timeout_s: u32 = 600;

/// Vertex AI no manda un byte mientras razona: Neon en `xhigh` tardó 546 s
/// en silencio con un problema difícil (medido 2026-11-24, 65 536 tokens de
/// razonamiento). Con 600 s el siguiente se cortaría y se reintentaría
/// pagando dos veces. Solo cuando nadie fijó el plazo (model_kwargs.timeout o
/// THRIFTY_HTTP_TIMEOUT).
pub const vertex_http_timeout_s: u32 = 1200;

/// Tope TOTAL por defecto de un request (1 h): solo para un stream vivo que
/// nunca termina; una respuesta legítima no se acerca.
pub const default_http_total_timeout_s: u32 = 3600;

/// Tope total del request: env THRIFTY_HTTP_TOTAL_TIMEOUT (0 = sin tope) >
/// 3600 s. Un valor inválido cae al default.
pub fn resolveHttpTotalTimeout(env: *const EnvMap) u32 {
    if (env.get("THRIFTY_HTTP_TOTAL_TIMEOUT")) |v| {
        if (std.fmt.parseInt(u32, std.mem.trim(u8, v, " \t"), 10)) |n| return n else |_| {}
    }
    return default_http_total_timeout_s;
}

/// Plazo de inactividad del request: `model_kwargs.timeout` (segundos, > 0)
/// > env THRIFTY_HTTP_TIMEOUT (0 = sin plazo) > 600 s.
pub fn resolveHttpTimeout(model_kwargs: Value, env: *const EnvMap) u32 {
    if (model_kwargs == .object) {
        if (model_kwargs.object.get("timeout")) |t| {
            const secs: f64 = switch (t) {
                .integer => |i| @floatFromInt(i),
                .float => |f| f,
                else => 0,
            };
            if (secs > 0) return @intFromFloat(@min(@ceil(secs), @as(f64, std.math.maxInt(u32))));
        }
    }
    if (env.get("THRIFTY_HTTP_TIMEOUT")) |v| {
        if (std.fmt.parseInt(u32, std.mem.trim(u8, v, " \t"), 10)) |n| return n else |_| {}
    }
    return default_http_timeout_s;
}

/// Timeouts que aguanta un query antes de rendirse con error.TimeoutError:
/// el primero se reintenta con el backoff normal, el segundo cierra el turno.
pub const max_timeouts_per_query: u32 = 2;

/// Tope del Retry-After que se respeta (politica-reintentos): si el servidor
/// pide esperar más que esto, el turno corta ya con RateLimitError en vez de
/// dejar el «Thinking» clavado minutos.
pub const max_retry_after_s: u32 = 120;

/// Intentos de CONEXIÓN antes de rendirse (el mínimo con la política de
/// reintentos manda): un ConnectionRefused no se arregla con backoff largo.
pub const connection_attempt_cap: u32 = 3;

/// Códigos de «cuota agotada» de z.ai: el 429 que los trae es definitivo
/// (reintentar recarga la misma respuesta). Verificados en la documentación
/// de z.ai; 1309/1310 quedan fuera hasta confirmarlos.
pub const zai_quota_codes = [_][]const u8{ "1113", "1308" };

/// `error.code` del cuerpo (string o entero) cuando es uno de los códigos de
/// cuota agotada, o null. Escaneo acotado sin allocator: el cuerpo ya se
/// guarda completo en el provider_error.
pub fn quotaExhaustedCode(body: []const u8) ?[]const u8 {
    const keys = [_][]const u8{ "\"code\"", "\"type\"" };
    for (keys) |key| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, body, from, key)) |at| {
            from = at + key.len;
            var i = from;
            while (i < body.len and (body[i] == ' ' or body[i] == '\n' or body[i] == '\r' or body[i] == '\t')) : (i += 1) {}
            if (i >= body.len or body[i] != ':') continue;
            i += 1;
            while (i < body.len and (body[i] == ' ' or body[i] == '\n' or body[i] == '\r' or body[i] == '\t')) : (i += 1) {}
            var value: []const u8 = "";
            if (i < body.len and body[i] == '"') {
                const start = i + 1;
                var end = start;
                while (end < body.len and body[end] != '"') : (end += 1) {}
                if (end >= body.len) continue;
                value = body[start..end];
            } else if (i < body.len and body[i] >= '0' and body[i] <= '9') {
                const start = i;
                while (i < body.len and body[i] >= '0' and body[i] <= '9') : (i += 1) {}
                value = body[start..i];
            } else continue;
            for (zai_quota_codes) |code| {
                if (std.mem.eql(u8, value, code)) return code;
            }
        }
    }
    return null;
}

/// ¿El error de transporte es una URL inválida (scheme, host, puerto)?
/// Reintentar no ayuda: cada intento falla igual en el parseo.
pub fn isInvalidUrlError(err: anyerror) bool {
    return switch (err) {
        error.UnsupportedUriScheme,
        error.UriMissingHost,
        error.InvalidHostName,
        error.NameTooLong,
        error.UnexpectedCharacter,
        error.InvalidFormat,
        error.InvalidPort,
        => true,
        else => false,
    };
}

/// Publica el reintento en el RetryStatus del InterruptBuffer (lo lee el
/// footer: «⚠ reintentando n/max en Ns · motivo»). Compartido con el bucle
/// de LitellmResponseModel.
pub fn publishRetryShared(r: ?*exceptions.RetryStatus, attempt: u64, max_attempts: u32, wait_s: f64, status: u16, reason: exceptions.RetryReason) void {
    const st = r orelse return;
    const now_ms: i64 = @intFromFloat(fsutil.nowF64() * 1000);
    const until: i64 = now_ms + @as(i64, @intFromFloat(wait_s * 1000));
    st.publish(@intCast(attempt), max_attempts, until, status, reason);
}

/// Tras el sleep la espera ya no está en curso (el label no cuenta atrás
/// mientras el request reintenta).
pub fn sleptRetryShared(r: ?*exceptions.RetryStatus) void {
    if (r) |st| st.wait_until_ms.store(0, .release);
}

/// Texto de error de un plazo vencido (lastProviderErrorText).
pub fn timeoutErrorText(alloc: std.mem.Allocator, seconds: u32) ![]const u8 {
    return std.fmt.allocPrint(alloc, timeout_error_fmt, .{seconds});
}

pub fn isZaiQuotaExhausted(body: []const u8) bool {
    return quotaExhaustedCode(body) != null or
        std.mem.indexOf(u8, body, "insufficient_quota") != null;
}

/// Formato de timeoutErrorText, para escribirlo directo en el Slot del modelo.
pub const timeout_error_fmt = "Timeout: sin respuesta en {d}s";

/// Texto del tope total vencido (error.HttpDeadlineExceeded).
pub const deadline_error_fmt = "Timeout: la respuesta superó el plazo total de {d}s";

/// ¿El error del transporte es un plazo vencido (inactividad o tope total)?
/// Los dos se tratan igual en los bucles de reintento.
pub fn isTransportTimeout(err: anyerror) bool {
    return err == error.HttpTimeout or err == error.HttpDeadlineExceeded;
}

/// Escribe en `slot` el texto del plazo que venció.
pub fn printTimeoutText(slot: anytype, err: anyerror, req: Request) void {
    if (err == error.HttpDeadlineExceeded) {
        slot.print(deadline_error_fmt, .{req.total_timeout_s});
    } else {
        slot.print(timeout_error_fmt, .{req.timeout_s});
    }
}

/// Capacidades de los textos de error de los modelos HTTP (error_text.Slot):
/// el cuerpo del proveedor se trunca a lo que quepa.
pub const ProviderErrorSlot = error_text.Slot(4096);
pub const CostErrorSlot = error_text.Slot(512);

pub fn defaultTransport() Transport {
    return .{ .ctx = &default_ctx, .call = realCall };
}

pub const SleepFn = *const fn (ctx: ?*anyopaque, seconds: f64) void;

fn realSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    if (!(seconds > 0)) return;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const max_ns: f64 = @floatFromInt(std.math.maxInt(i64));
    const ns: i64 = @intFromFloat(@min(seconds * @as(f64, std.time.ns_per_s), max_ns));
    std.Io.sleep(threaded.io(), std.Io.Duration.fromNanoseconds(ns), .awake) catch {};
}

pub const Runtime = struct {
    transport: Transport,
    sleep_fn: SleepFn = realSleep,
    sleep_ctx: ?*anyopaque = null,

    /// Espera de backoff que el abort interrumpe: con el sleep real se
    /// duerme en rebanadas de 100 ms mirando la bandera (un backoff de un
    /// minuto ya no retiene el Esc). Los sleeps inyectados (tests) se
    /// respetan tal cual.
    pub fn waitRetry(self: *const Runtime, seconds: f64, cancel: ?*const std.atomic.Value(bool)) void {
        if (self.sleep_fn != realSleep) return self.sleep_fn(self.sleep_ctx, seconds);
        // Jitter de ±20% solo en esperas reales para evitar reintentos sincronizados.
        const unit = @as(f64, @floatFromInt(fsutil.randomU32())) / @as(f64, @floatFromInt(std.math.maxInt(u32)));
        var left = seconds * (0.8 + 0.4 * unit);
        const flag = cancel orelse return self.sleep_fn(self.sleep_ctx, left);
        while (left > 0 and !flag.load(.acquire)) {
            const step = @min(left, 0.1);
            self.sleep_fn(self.sleep_ctx, step);
            left -= step;
        }
    }
};

pub fn defaultRuntime() Runtime {
    return .{ .transport = defaultTransport() };
}

// ---------- errores ----------

pub const ApiError = enum {
    unsupported_params_error,
    authentication_error,
    permission_denied_error,
    not_found_error,
    timeout_error,
    context_window_exceeded_error,
    rate_limit_error,
    internal_server_error,
    api_connection_error,
    /// 4xx no listado (402, 405, 409, 422…): el request es inválido y
    /// reintentarlo repite el mismo fallo (politica-reintentos).
    bad_request_error,
    /// 3xx: el endpoint se movió; sin seguirlo aquí es definitivo.
    redirect_error,
};

pub fn classifyHttpError(status: u16) ApiError {
    return switch (status) {
        400 => .unsupported_params_error,
        401 => .authentication_error,
        403 => .permission_denied_error,
        // 426 Upgrade Required: el plan no incluye el modelo. Definitivo,
        // como 403; reintentarlo solo retrasa ~4 min el error real.
        426 => .permission_denied_error,
        404 => .not_found_error,
        408 => .timeout_error,
        413 => .context_window_exceeded_error,
        429 => .rate_limit_error,
        // Antes todo lo no listado caía en internal_server_error (reintentable):
        // un 422 o un 302 se reintentaban 10 veces con espera. Python reintenta
        // 402/422; aquí seguimos la línea ya tomada con 400 y 426 (arriba).
        else => if (status >= 300 and status < 400)
            .redirect_error
        else if (status >= 400 and status < 500)
            .bad_request_error
        else
            .internal_server_error,
    };
}

pub fn isAbortError(e: ApiError) bool {
    return switch (e) {
        .unsupported_params_error, .not_found_error, .permission_denied_error, .context_window_exceeded_error, .authentication_error, .bad_request_error, .redirect_error => true,
        else => false,
    };
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        for (needle, 0..) |ch, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(ch)) {
                matched = false;
                break;
            }
        }
        if (matched) return i;
    }
    return null;
}

/// ¿El cuerpo del error habla del TAMAÑO DEL CONTEXTO? Casi ningún proveedor
/// usa 413: OpenAI y los compatibles devuelven 400 con
/// `context_length_exceeded`, Anthropic `prompt is too long`, GLM
/// `maximum context length`. Reconocerlo permite compactar y reintentar en vez
/// de abortar el turno con un error opaco.
pub fn bodyMentionsContextOverflow(body: []const u8) bool {
    const needles = [_][]const u8{
        "context_length_exceeded",
        "context length",
        "context window",
        "maximum context",
        "too many tokens",
        "prompt is too long",
        "prompt too long",
        "input is too long",
        "exceeds the maximum",
        "max_model_len",
        "context_overflow",
    };
    for (needles) |needle| {
        if (indexOfIgnoreCase(body, needle) != null) return true;
    }
    return false;
}

test "overflow: reconoce el cuerpo de un 400 por tamaño de contexto" {
    try std.testing.expect(bodyMentionsContextOverflow("{\"error\":{\"code\":\"context_length_exceeded\"}}"));
    try std.testing.expect(bodyMentionsContextOverflow("This model's maximum context length is 131072 tokens"));
    try std.testing.expect(bodyMentionsContextOverflow("prompt is too long: 210000 tokens > 200000 maximum"));
    try std.testing.expect(bodyMentionsContextOverflow("{\"error\":{\"code\":\"1261\",\"message\":\"Prompt too long\"}}"));
    try std.testing.expect(bodyMentionsContextOverflow("Maximum Context Length Exceeded"));
    try std.testing.expect(!bodyMentionsContextOverflow("{\"error\":{\"message\":\"invalid api key\"}}"));
    try std.testing.expect(!bodyMentionsContextOverflow(""));
}

pub fn apiErrorToZig(e: ApiError) anyerror {
    return switch (e) {
        .unsupported_params_error => error.UnsupportedParamsError,
        .authentication_error => error.AuthenticationError,
        .permission_denied_error => error.PermissionDeniedError,
        .not_found_error => error.NotFoundError,
        .timeout_error => error.TimeoutError,
        .context_window_exceeded_error => error.ContextWindowExceededError,
        .rate_limit_error => error.RateLimitError,
        .internal_server_error => error.InternalServerError,
        .api_connection_error => error.ApiConnectionError,
        .bad_request_error => error.BadRequestError,
        .redirect_error => error.UnexpectedRedirectError,
    };
}

// ---------- urls / headers ----------

/// Nombre de modelo sin el prefijo de provider CONOCIDO ("zai/glm-5.3" ->
/// "glm-5.3"); los nombres con slash que no son un provider reconocido se
/// devuelven tal cual (p.ej. "del/env/model").
/// Params que litellm consume a nivel de cliente (upstream no los reenvia a la API).
/// ¿Este request va en streaming? Solo con la UI mirando (vista previa del
/// «Thinking») y sin `model_kwargs.stream` explícito: el yaml manda.
fn streamTapFor(ib: *const exceptions.InterruptBuffer, model_kwargs: Value, unsupported: bool) ?*exceptions.ReasoningTap {
    if (unsupported or !ib.reasoning.isListening()) return null;
    if (model_kwargs == .object and model_kwargs.object.get("stream") != null) return null;
    return @constCast(&ib.reasoning);
}

/// `stream: true` + `stream_options.include_usage` (sin él OpenAI no manda
/// el uso del turno en streaming).
fn putStreamParams(alloc: std.mem.Allocator, body: *std.json.ObjectMap) !void {
    try body.put(alloc, "stream", .{ .bool = true });
    var opts: std.json.ObjectMap = .empty;
    try opts.put(alloc, "include_usage", .{ .bool = true });
    try body.put(alloc, "stream_options", .{ .object = opts });
}

/// Respuesta SSE → el JSON de `chat.completion` de siempre; un JSON pasa
/// tal cual (servidor que ignora `stream`).
fn decodeResponse(alloc: std.mem.Allocator, response: Response) !Response {
    if (!sse_stream.looksLikeSse(response.body)) return response;
    var out = response;
    out.body = try sse_stream.assembleBody(alloc, response.body);
    return out;
}

fn isDeepSeekThinkingOffValue(val: []const u8) bool {
    return std.ascii.eqlIgnoreCase(val, "off") or
        std.ascii.eqlIgnoreCase(val, "none") or
        std.ascii.eqlIgnoreCase(val, "disabled");
}

pub fn isLitellmInternalParam(name: []const u8) bool {
    const internal = [_][]const u8{ "drop_params", "api_base", "api_key", "base_url", "custom_llm_provider", "num_retries", "max_retries", "timeout" };
    for (internal) |p| {
        if (std.mem.eql(u8, name, p)) return true;
    }
    return false;
}

fn modelKwargsString(kwargs: Value, keys: []const []const u8) ?[]const u8 {
    if (kwargs != .object) return null;
    for (keys) |key| {
        const value = kwargs.object.get(key) orelse continue;
        if (value == .string and value.string.len > 0) return value.string;
    }
    return null;
}

/// `parallel_tool_calls` del request (fx model_capabilities, tri-estado):
/// null = no viaja. Los modelos ya devuelven varias tool calls por respuesta
/// sin pedirlo (OpenAI y OpenRouter lo traen en true; GLM y Claude lo hacen
/// solos) y hay rutas que rechazan el campo, así que, como fx
/// (vercel_model_policy), solo xAI lo recibe y solo con multitask.
/// `model_kwargs.parallel_tool_calls` pisa esto en cualquier modelo.
pub fn parallelToolCallsFor(model_name: []const u8, multitask: bool) ?bool {
    if (!multitask) return null;
    if (std.mem.startsWith(u8, model_name, "xai/") or std.mem.startsWith(u8, model_name, "x-ai/")) return true;
    return null;
}

pub fn apiModelName(model_name: []const u8) []const u8 {
    // Vertex AI exige `<publisher>/<modelo>`: `vertex/gemini-4-neon` viaja
    // como `google/gemini-4-neon` (el «google/» ya está en el propio id).
    if (std.mem.startsWith(u8, model_name, vertex_prefix)) {
        return vertexApiModelName(model_name);
    }
    const known = [_][]const u8{ "zai/", "anthropic/", "openrouter/", "openai/", "openai-", "azure/", "gemini/", "google/", "mistral/", "groq/", "deepseek/", "moonshotai/", "xai/", "portkey/", "requesty/", "cliproxy/" };
    for (known) |prefix| {
        if (std.mem.startsWith(u8, model_name, prefix)) {
            return model_name[prefix.len..];
        }
    }
    return model_name;
}

const vertex_prefix = "vertex/";

/// `vertex/gemini-4-neon` → `google/gemini-4-neon`; `vertex/<pub>/<m>` pasa
/// tal cual (`vertex/google/gemini-3-flash`: así se pide un id de Vertex que
/// no está en el catálogo). Los literales viven en el binario: el slice no
/// caduca aunque el nombre del modelo sí.
fn vertexApiModelName(model_name: []const u8) []const u8 {
    const rest = model_name[vertex_prefix.len..];
    if (std.mem.indexOfScalar(u8, rest, '/') != null) return rest;
    for (model_registry.entries) |entry| {
        if (entry.route == .vertex and std.ascii.eqlIgnoreCase(entry.id, model_name)) {
            return vertexWireNames.get(entry.id) orelse rest;
        }
    }
    return rest;
}

/// `google/<modelo>` de cada entrada `vertex/<modelo>` del catálogo, armado
/// en comptime.
const vertexWireNames = blk: {
    var kvs: []const struct { []const u8, []const u8 } = &.{};
    for (model_registry.entries) |entry| {
        if (entry.route != .vertex) continue;
        kvs = kvs ++ .{.{ entry.id, "google/" ++ entry.id[vertex_prefix.len..] }};
    }
    break :blk std.StaticStringMap([]const u8).initComptime(kvs);
};

/// Persiste el split de tokens del turno en `msg.extra` (CONTRATO_CACHE_TOKENS):
/// `prompt_tokens` es la entrada TOTAL (incluye lo servido por cache),
/// `cached_tokens` lo que sirvió el cache y `cache_miss_tokens` el miss que el
/// proveedor declaró (piso del residual, regla de Maka). Sin estos campos el
/// badge del footer no puede separar las bandas y publica `cached 0 0%`.
pub fn putUsageTokens(alloc: std.mem.Allocator, extra: *std.json.ObjectMap, usage: ?Value) !void {
    // Respuesta sin `usage`: los ceros de siempre (la línea del turno no
    // cambia) pero marcados, para que el medidor no los tome como una
    // llamada medida ni el segmento ctx caiga a 0 (PLAN_PARIDAD_CACHE_DSH T7).
    const present = if (usage) |u| u == .object else false;
    if (!present) try extra.put(alloc, "usage_missing", .{ .bool = true });
    const t = usage_tokens.normalize(usage);
    try extra.put(alloc, "prompt_tokens", .{ .integer = std.math.cast(i64, t.prompt) orelse std.math.maxInt(i64) });
    try extra.put(alloc, "completion_tokens", .{ .integer = std.math.cast(i64, t.completion) orelse std.math.maxInt(i64) });
    try extra.put(alloc, "cached_tokens", .{ .integer = std.math.cast(i64, t.cached) orelse std.math.maxInt(i64) });
    try extra.put(alloc, "cache_miss_tokens", .{ .integer = std.math.cast(i64, t.cache_miss) orelse std.math.maxInt(i64) });
    try extra.put(alloc, "cache_write_tokens", .{ .integer = std.math.cast(i64, t.cache_write) orelse std.math.maxInt(i64) });
}

/// Modelo y effort con que salió la llamada: el medidor separa un cambio de
/// modelo o de effort (cache frío por diseño) de una expiración o de una
/// falla del proveedor (PLAN_PARIDAD_CACHE_DSH T14/fase A). No viaja: la
/// API recibe los mensajes sin `extra`.
fn putCallMeta(alloc: std.mem.Allocator, extra: *std.json.ObjectMap, model_name: []const u8, model_kwargs: Value) !void {
    try extra.put(alloc, "model", .{ .string = model_name });
    try extra.put(alloc, "effort", .{ .string = modelKwargsString(model_kwargs, &.{"reasoning_effort"}) orelse "auto" });
}

fn firstGroundingMetadata(parsed: Value, first: Value, message: Value) ?Value {
    for ([_]Value{ first, parsed, message }) |obj| {
        if (obj != .object) continue;
        if (obj.object.get("grounding_metadata") orelse obj.object.get("groundingMetadata")) |gm| {
            if (gm != .null) return gm;
        }
    }
    return null;
}

fn putGroundingExtra(alloc: std.mem.Allocator, extra: *std.json.ObjectMap, parsed: Value, first: Value, message: Value) !void {
    if (message == .object) {
        if (message.object.get("annotations")) |ann| {
            if (ann == .array and ann.array.items.len > 0) {
                try extra.put(alloc, "annotations", ann);
            }
        }
    }
    if (firstGroundingMetadata(parsed, first, message)) |gm| {
        try extra.put(alloc, "grounding_metadata", gm);
    }
}

pub fn providerBaseUrl(model_name: []const u8, env: *EnvMap) []const u8 {
    return provider_routes.resolve(model_name, env).base;
}

pub fn chatCompletionsUrl(alloc: std.mem.Allocator, base: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, base, "/");
    return std.fmt.allocPrint(alloc, "{s}/chat/completions", .{trimmed});
}

/// Texto de un fallo de conexión. Si la URL habría pasado por un proxy del
/// entorno, se dice explícitamente: el request salió directo porque Thrifty
/// todavía no implementa túneles CONNECT.
pub fn connectionFailureText(alloc: std.mem.Allocator, err: anyerror, url: []const u8, env: *const EnvMap) ![]const u8 {
    const hit = httpclient.proxyFor(url, env) orelse
        return std.fmt.allocPrint(alloc, "Request failed: {any}", .{err});
    return std.fmt.allocPrint(alloc, "Request failed: {any} · {s} is set but Thrifty does not use proxies yet: the request went direct.", .{ err, hit.var_name });
}

pub fn authHeaders(alloc: std.mem.Allocator, model_name: []const u8, env: *EnvMap) ![]const Header {
    var out: std.ArrayList(Header) = .empty;
    const r = provider_routes.resolve(model_name, env);
    switch (r.auth) {
        .none => {},
        .bearer => {
            if (r.key.len > 0) {
                const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{r.key});
                try out.append(alloc, .{ .name = "authorization", .value = val });
            }
        },
        .x_api_key => {
            // Ruta Anthropic: x-api-key + versión, como siempre.
            if (r.key.len > 0) {
                try out.append(alloc, .{ .name = "x-api-key", .value = r.key });
            }
            try out.append(alloc, .{ .name = "anthropic-version", .value = "2023-06-01" });
        },
        .google_oauth => {
            // Vertex AI: access token del service account (cacheado ~1 h).
            // Sin él el request sale sin cabecera y Vertex responde 401,
            // que se explica con el motivo real (vertexAuthFailureText).
            if (vertex_auth.accessToken(alloc, env)) |token| {
                const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{token});
                try out.append(alloc, .{ .name = "authorization", .value = val });
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        },
    }
    return out.items;
}

/// Motivo del último fallo al obtener el token de Vertex ("" si no hubo).
pub fn vertexAuthFailureText(buf: []u8) []const u8 {
    return vertex_auth.lastError(buf);
}

/// Vertex AI: el esfuerzo viaja como `thinking_level` nativo de Gemini
/// (`extra_body.google.thinking_config`), no como `reasoning_effort`. El
/// campo OpenAI de Vertex solo admite minimal|low|medium|high|max: rechaza
/// `xhigh` (el nivel tope OFICIAL de Neon) y su `max` no es un nivel de
/// Gemini 4. Los dos campos juntos dan 400, así que reasoning_effort se quita.
/// Copia cada nivel del objeto: el extra_body de model_kwargs no se muta.
pub fn vertexThinkingLevel(alloc: std.mem.Allocator, body: *std.json.ObjectMap) !void {
    const effort = body.get("reasoning_effort") orelse return;
    _ = body.orderedRemove("reasoning_effort");
    if (effort != .string or effort.string.len == 0) return;
    var level = effort.string;
    // `extra` es el nombre que usa el catálogo de CLIProxy para xhigh.
    if (std.ascii.eqlIgnoreCase(level, "extra")) level = "xhigh";
    const lowered = try std.ascii.allocLowerString(alloc, level);

    var extra_body = try shallowObject(alloc, body.get("extra_body"));
    var google = try shallowObject(alloc, extra_body.get("google"));
    var thinking = try shallowObject(alloc, google.get("thinking_config"));
    try thinking.put(alloc, "thinking_level", .{ .string = lowered });
    try google.put(alloc, "thinking_config", .{ .object = thinking });
    try extra_body.put(alloc, "google", .{ .object = google });
    try body.put(alloc, "extra_body", .{ .object = extra_body });
}

fn shallowObject(alloc: std.mem.Allocator, v: ?Value) !std.json.ObjectMap {
    var out: std.json.ObjectMap = .empty;
    const src = v orelse return out;
    if (src != .object) return out;
    var it = src.object.iterator();
    while (it.next()) |e| try out.put(alloc, e.key_ptr.*, e.value_ptr.*);
    return out;
}

pub fn putGoogleCachedContent(alloc: std.mem.Allocator, body: *std.json.ObjectMap, cache_name: []const u8) !void {
    var extra_body = try shallowObject(alloc, body.get("extra_body"));
    var google = try shallowObject(alloc, extra_body.get("google"));
    try google.put(alloc, "cached_content", .{ .string = cache_name });
    try extra_body.put(alloc, "google", .{ .object = google });
    try body.put(alloc, "extra_body", .{ .object = extra_body });
}

fn bridgeGeminiCacheCall(
    ctx: *anyopaque,
    alloc: std.mem.Allocator,
    method: std.http.Method,
    url: []const u8,
    headers: []const gemini_cache.Header,
    body: []const u8,
    cancel: ?*const std.atomic.Value(bool),
    timeout_s: u32,
) anyerror!gemini_cache.HttpResponse {
    const t: *const Transport = @ptrCast(@alignCast(ctx));
    const hdrs = try alloc.alloc(Header, headers.len);
    for (headers, 0..) |h, i| hdrs[i] = .{ .name = h.name, .value = h.value };
    const resp = try t.call(t.ctx, alloc, .{
        .method = method,
        .url = url,
        .headers = hdrs,
        .body = body,
        .cancel = cancel,
        .timeout_s = timeout_s,
        .total_timeout_s = timeout_s *| 2,
        .keep_alive = method == .POST,
    });
    return .{ .status = resp.status, .body = resp.body, .retry_after_s = resp.retry_after_s };
}

/// Ruta Vertex sin token (JSON ilegible, clave rota, Google caído): se corta
/// ANTES de mandar la conversación sin autorización, con el motivo real en
/// vez del 401 genérico de Vertex. Con VERTEX_API_BASE (proxy propio) no se
/// exige token.
pub fn vertexAuthCut(provider_error: *ProviderErrorSlot, r: provider_routes.Resolved, auth: []const Header) ?anyerror {
    if (r.auth != .google_oauth or r.base_overridden) return null;
    for (auth) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) return null;
    }
    var buf: [512]u8 = undefined;
    const why = vertex_auth.lastError(&buf);
    provider_error.print("Vertex AI sin token OAuth: {s}", .{if (why.len > 0) why else "no se pudo obtener"});
    return error.AuthenticationError;
}

/// La variable existe y no está vacía.
pub fn envNonEmpty(env: *const EnvMap, key: []const u8) bool {
    const v = env.get(key) orelse return false;
    return v.len > 0;
}

/// Corte antes de enviar (ruteo-proveedor-y-clave): un prefijo sin ruta en
/// esta clase o una clave que falta no merecen esperar 10 reintentos de un
/// 401 que ya se sabe. Escribe el motivo en el provider_error del modelo.
/// Devuelve el error con el que el query debe cortar, o null si la ruta está
/// completa.
pub fn routeCutError(provider_error: *ProviderErrorSlot, model_name: []const u8, env: *const EnvMap) ?anyerror {
    const r = provider_routes.resolve(model_name, env);
    switch (r.kind) {
        .unroutable => {
            provider_error.print("sin ruta para '{s}' en la clase litellm: usa la model_class de ese proveedor o openai/{s} con OPENAI_API_BASE", .{ r.prefix, model_name[r.prefix.len..] });
            return error.UnroutableModel;
        },
        else => {},
    }
    if (r.require_key and !r.base_overridden and r.key.len == 0) {
        if (r.kind == .catalog_vertex) {
            provider_error.print("falta VERTEX_CREDENTIALS (o GOOGLE_APPLICATION_CREDENTIALS) con el service account JSON para Vertex AI", .{});
        } else {
            provider_error.print("falta {s} para {s}", .{ r.key_env, r.label });
        }
        return error.MissingApiKey;
    }
    if (r.kind == .catalog_vertex and r.base.len == 0) {
        var buf: [512]u8 = undefined;
        provider_error.print("Vertex AI sin proyecto: el service account {s} no se pudo leer o no trae project_id (define VERTEX_PROJECT_ID) {s}", .{ r.key, vertex_auth.lastError(&buf) });
        return error.MissingApiKey;
    }
    return null;
}

/// Contexto para explicar un fallo del proveedor: la ruta (gateway local o
/// directa) y la clave que authHeaders manda para este modelo (misma tabla:
/// provider_routes.resolve). Un 401 de z.ai nombra GLM_API_KEY, no al gateway
/// local que esa ruta no usa.
pub fn errorContextFor(model_name: []const u8, env: *const EnvMap) model_registry.ErrorContext {
    const r = provider_routes.resolve(model_name, env);
    // El fallback OpenAI y el prefijo openai/ nombran el endpoint real cuando
    // OPENAI_API_BASE re-apunta la ruta (como siempre).
    const label = if (std.mem.eql(u8, r.key_env, "OPENAI_API_KEY") and r.kind != .catalog_cliproxy)
        (if (env.get("OPENAI_API_BASE") != null) "el endpoint de OPENAI_API_BASE" else "OpenAI")
    else
        r.label;
    return .{
        .gateway = r.kind == .catalog_cliproxy,
        .provider_label = label,
        .key_env = r.key_env,
        .key_present = r.key.len > 0,
    };
}

// ---------- tabla de costos ----------

pub const CostEntry = struct {
    input_cost_per_token: f64,
    output_cost_per_token: f64,
    /// Precio de una lectura de cache; null usa el precio de input fresco.
    /// Nunca subestimamos el costo cuando la tabla no declara el descuento.
    cache_input_cost_per_token: ?f64 = null,
};

var cost_mutex: std.Io.Mutex = .init;
var cost_map: std.StringHashMapUnmanaged(CostEntry) = .empty;

pub fn registerCosts(alloc: std.mem.Allocator, src: []const u8) !void {
    const smp = std.heap.smp_allocator;
    const parsed = try std.json.parseFromSliceLeaky(Value, alloc, src, .{});
    if (parsed != .array) return error.InvalidRegistry;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    cost_mutex.lockUncancelable(io);
    defer cost_mutex.unlock(io);
    for (parsed.array.items) |item| {
        if (item != .object) continue;
        const name = item.object.get("model_name") orelse continue;
        if (name != .string) continue;
        const in_tok = item.object.get("input_cost_per_token") orelse continue;
        const out_tok = item.object.get("output_cost_per_token") orelse continue;
        const entry: CostEntry = .{
            .input_cost_per_token = num(in_tok),
            .output_cost_per_token = num(out_tok),
            .cache_input_cost_per_token = if (item.object.get("cache_input_cost_per_token")) |cached| num(cached) else null,
        };
        const gop = try cost_map.getOrPut(smp, name.string);
        if (!gop.found_existing) {
            errdefer _ = cost_map.remove(name.string);
            gop.key_ptr.* = try smp.dupe(u8, name.string);
        }
        gop.value_ptr.* = entry;
    }
}

pub fn tokenCost(entry: CostEntry, tokens: usage_tokens.Tokens) f64 {
    const uncached: f64 = @floatFromInt(tokens.uncached());
    const cached: f64 = @floatFromInt(tokens.cached);
    const completion: f64 = @floatFromInt(tokens.completion);
    const cached_price = entry.cache_input_cost_per_token orelse entry.input_cost_per_token;
    return uncached * entry.input_cost_per_token +
        cached * cached_price +
        completion * entry.output_cost_per_token;
}

fn num(v: Value) f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}

pub fn registeredCostFor(name: []const u8) ?CostEntry {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    cost_mutex.lockUncancelable(io);
    defer cost_mutex.unlock(io);
    return cost_map.get(name);
}

pub fn clearRegisteredCostsForTests() void {
    const smp = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    cost_mutex.lockUncancelable(io);
    defer cost_mutex.unlock(io);
    var it = cost_map.keyIterator();
    while (it.next()) |key| smp.free(key.*);
    cost_map.clearRetainingCapacity();
}

pub fn loadRegistryFile(alloc: std.mem.Allocator, path: []const u8) !void {
    const src = try fsutil.readFileAlloc(alloc, path);
    try registerCosts(alloc, src);
}

// ---------- helpers ----------

pub fn strOf(v: ?Value) []const u8 {
    if (v) |x| {
        if (x == .string) return x.string;
    }
    return "";
}

pub fn floatOf(v: ?Value) ?f64 {
    if (v) |x| {
        return switch (x) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => null,
        };
    }
    return null;
}

pub fn intOf(v: ?Value) ?i64 {
    if (v) |x| {
        return switch (x) {
            .integer => |i| i,
            // lossyCast satura fuera de rango y convierte NaN/inf en 0. Un
            // contador absurdo del proveedor no puede tumbar la TUI.
            .float => |f| std.math.lossyCast(i64, f),
            else => null,
        };
    }
    return null;
}

fn errNameToError(name: []const u8) anyerror {
    if (std.mem.eql(u8, name, "FormatError")) return error.FormatError;
    if (std.mem.eql(u8, name, "Submitted")) return error.Submitted;
    if (std.mem.eql(u8, name, "LimitsExceeded")) return error.LimitsExceeded;
    if (std.mem.eql(u8, name, "TimeExceeded")) return error.TimeExceeded;
    if (std.mem.eql(u8, name, "UserInterruption")) return error.UserInterruption;
    if (std.mem.eql(u8, name, "UserNewTask")) return error.UserNewTask;
    if (std.mem.eql(u8, name, "UserRejection")) return error.UserRejection;
    if (std.mem.eql(u8, name, "RepeatedFormatError")) return error.RepeatedFormatError;
    return error.UnknownModelError;
}

// ---------- LitellmModel ----------

pub const Options = struct {
    model_name: []const u8 = "",
    model_kwargs: Value = .{ .object = std.json.ObjectMap.empty },
    cost_tracking: []const u8 = "",
    litellm_model_registry: ?[]const u8 = null,
    set_cache_control: ?[]const u8 = null,
    /// Identidad estable de la sesión para el gateway local: cliproxy ata la
    /// afinidad de credencial por `prompt_cache_key`, y esa misma clave hace
    /// que el prompt cache del proveedor pegue entre turnos.
    prompt_cache_key: []const u8 = "",
    format_error_template: []const u8 = DEFAULT_FORMAT_ERROR_TEMPLATE,
    observation_template: []const u8 = DEFAULT_OBSERVATION_TEMPLATE,
    multimodal_regex: []const u8 = "",
    /// Buscador expuesto al modelo (MSWEA_SEARCH_TOOL). Con `bash` el arnes
    /// manda UN tool, como siempre; con `grepy` manda bash + Grepy.
    search_tool: ?SearchTool = null,
    /// bash con `description` opcional (la TUI lo pinta como título del
    /// paso). También se enciende con THRIFTY_DESCRIBE_COMMANDS=1; apagado,
    /// el tool es el BASH_TOOL de siempre.
    describe_commands: bool = false,
    /// Expone la herramienta nativa `edit_file` además de bash/Grepy.
    edit_tool: bool = false,
    /// Expone la herramienta nativa `todo_write` para organizar subtareas.
    todo_tool: bool = false,
    /// Multitask de la TUI: el request pide llamadas paralelas solo donde el
    /// proveedor lo necesita (`parallelToolCallsFor`). Apagado, el body es el
    /// de siempre. Los CLIs batch no lo encienden.
    multitask: bool = false,
    /// Reenviar el `reasoning_content` de los turnos del assistant
    /// (default, como DSH y como pide z.ai para agentes). En false no viaja:
    /// en GLM el razonamiento reenviado se cobra entero y apagarlo baja el
    /// uncached entre 29 y 37% (PLAN_PARIDAD_CACHE_DSH fase C1). Es una
    /// palanca de costo, no de hit%, y en DeepSeek rompe el cache: no
    /// apagarlo ahí. Cambiarlo a media sesión cuesta una llamada fría.
    replay_reasoning: bool = true,
};

/// Que buscador ve el modelo. El default mantiene el arnes de un solo tool.
pub const SearchTool = enum { bash, grepy };

fn envFlagOff(value: ?[]const u8) bool {
    const v = value orelse return false;
    return std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "off") or std.ascii.eqlIgnoreCase(v, "false");
}

fn envFlagOn(value: ?[]const u8) bool {
    const v = value orelse return false;
    return std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "on") or std.ascii.eqlIgnoreCase(v, "true");
}

/// Los requests al modelo reusan la conexión (pool keep-alive, como fx)
/// salvo `THRIFTY_HTTP_KEEPALIVE=0` (u off/false): ≈85 ms menos por llamada
/// contra open.bigmodel.cn.
pub fn keepAliveFrom(env: *const EnvMap) bool {
    return !envFlagOff(env.get("THRIFTY_HTTP_KEEPALIVE"));
}

pub fn parseSearchTool(s: []const u8) SearchTool {
    if (std.mem.eql(u8, s, "grepy")) return .grepy;
    return .bash;
}

const AUTH_HINT = " You can permanently set your API key with \x60mini-extra config set KEY VALUE\x60.";

pub const LitellmModel = struct {
    opts: Options,
    env: EnvMap,
    runtime: Runtime,
    /// Textos del último error, en memoria del propio modelo: el slice del
    /// allocator del query quedaba colgando cuando la compactación liberaba
    /// su arena. Se limpian al empezar cada request.
    cost_error: CostErrorSlot = .{},
    auth_error: ProviderErrorSlot = .{},
    provider_error: ProviderErrorSlot = .{},
    /// Plazo de inactividad de cada request (resolveHttpTimeout, fijado en init).
    timeout_s: u32 = default_http_timeout_s,
    /// Tope total de cada request (resolveHttpTotalTimeout, fijado en init).
    total_timeout_s: u32 = default_http_total_timeout_s,
    /// El proveedor rechazó el streaming y el mismo request sin él salió
    /// bien: este modelo ya no lo pide (la vista previa queda en «Thinking»).
    stream_unsupported: bool = false,
    /// El proxy rechazó `{"type": "web_search"}` junto a function tools: no
    /// se vuelve a inyectar en este modelo durante la sesión.
    web_search_unsupported: bool = false,

    pub fn init(alloc: std.mem.Allocator, opts: Options, env: ?*const EnvMap, runtime: Runtime) !*LitellmModel {
        const self = try alloc.create(LitellmModel);
        const env_copy = if (env) |e| try e.clone(alloc) else EnvMap.init(alloc);
        self.* = .{
            .opts = .{
                .model_name = try alloc.dupe(u8, opts.model_name),
                .model_kwargs = try serialize_mod.deepCopy(alloc, opts.model_kwargs),
                .cost_tracking = if (opts.cost_tracking.len > 0)
                    try alloc.dupe(u8, opts.cost_tracking)
                else if (env_copy.get("MSWEA_COST_TRACKING")) |ct|
                    try alloc.dupe(u8, ct)
                else
                    "strict",
                .litellm_model_registry = if (opts.litellm_model_registry) |r| try alloc.dupe(u8, r) else null,
                .set_cache_control = if (opts.set_cache_control) |s| try alloc.dupe(u8, s) else null,
                .prompt_cache_key = if (opts.prompt_cache_key.len > 0)
                    try alloc.dupe(u8, opts.prompt_cache_key)
                else if (env_copy.get("THRIFTY_CACHE_SESSION")) |key|
                    try alloc.dupe(u8, key)
                else
                    "",
                .format_error_template = try alloc.dupe(u8, opts.format_error_template),
                .observation_template = try alloc.dupe(u8, opts.observation_template),
                .multimodal_regex = try alloc.dupe(u8, opts.multimodal_regex),
                // La bandera viaja por env (MSWEA_SEARCH_TOOL) y el opt la
                // puede fijar en codigo; con "bash" todo queda como siempre.
                // Sin opt explicito manda la bandera; por defecto, Grepy.
                .search_tool = opts.search_tool orelse parseSearchTool(env_copy.get("MSWEA_SEARCH_TOOL") orelse "grepy"),
                .describe_commands = opts.describe_commands or envFlagOn(env_copy.get("THRIFTY_DESCRIBE_COMMANDS")),
                .edit_tool = (opts.edit_tool or envFlagOn(env_copy.get("THRIFTY_EDIT_TOOL"))) and !envFlagOff(env_copy.get("MSWEA_EDIT_TOOL")),
                .todo_tool = (opts.todo_tool or envFlagOn(env_copy.get("THRIFTY_TODO_TOOL"))) and !envFlagOff(env_copy.get("MSWEA_TODO_TOOL")),
                .multitask = opts.multitask,
                .replay_reasoning = opts.replay_reasoning,
            },
            .env = env_copy,
            .runtime = runtime,
        };
        self.timeout_s = resolveHttpTimeout(self.opts.model_kwargs, &self.env);
        if (self.timeout_s == default_http_timeout_s and
            provider_routes.resolve(self.opts.model_name, &self.env).kind == .catalog_vertex)
        {
            self.timeout_s = vertex_http_timeout_s;
        }
        self.total_timeout_s = resolveHttpTotalTimeout(&self.env);
        // litellm_model.py:61-62: registro de costos en el init
        if (self.opts.litellm_model_registry) |reg| {
            loadRegistryFile(alloc, reg) catch {};
        } else if (env_copy.get("LITELLM_MODEL_REGISTRY_PATH")) |reg| {
            loadRegistryFile(alloc, reg) catch {};
        }
        return self;
    }

    fn costTrackingStrict(self: *const LitellmModel) bool {
        return !std.mem.eql(u8, self.opts.cost_tracking, "ignore_errors");
    }

    pub fn lastCostError(self: *const LitellmModel) []const u8 {
        return self.cost_error.get();
    }

    pub fn lastAuthErrorText(self: *const LitellmModel) []const u8 {
        return self.auth_error.get();
    }

    pub fn lastProviderErrorText(self: *const LitellmModel) []const u8 {
        return self.provider_error.get();
    }

    /// mensajes sin extra + thinking reordenado + cache control
    pub fn prepareMessagesForApi(self: *const LitellmModel, alloc: std.mem.Allocator, messages: []const Value) ![]Value {
        var cleaned: std.ArrayList(Value) = .empty;
        const replay = self.opts.replay_reasoning and !envFlagOff(self.env.get("THRIFTY_REPLAY_REASONING"));
        for (messages) |m| {
            if (m != .object) continue;
            var copy = try serialize_mod.deepCopy(alloc, m);
            if (copy.object.getPtr("extra") != null) _ = copy.object.orderedRemove("extra");
            if (!replay) {
                if (copy.object.getPtr("reasoning_content") != null) _ = copy.object.orderedRemove("reasoning_content");
                if (copy.object.getPtr("reasoning") != null) _ = copy.object.orderedRemove("reasoning");
            }
            try cleaned.append(alloc, copy);
        }
        var out: []Value = cleaned.items;
        out = try anthropic_utils.reorderAnthropicThinkingBlocks(alloc, out);
        if (self.opts.set_cache_control) |mode| {
            const m = cache_control.parseMode(mode) catch null;
            if (m != null) {
                // THRIFTY_CACHE_TTL=1h pide el TTL extendido (opt-in: falta
                // verificarlo en vivo por cliproxy).
                const ttl: ?[]const u8 = if (self.env.get("THRIFTY_CACHE_TTL")) |v| (if (std.mem.eql(u8, v, "1h")) "1h" else null) else null;
                out = try cache_control.setCacheControlTtl(alloc, out, m, ttl);
            }
        }
        for (out) |*message| try utf8safe.sanitizeValue(alloc, message);
        return out;
    }

    /// costo por tokens desde la tabla de registro
    pub fn calculateCost(self: *const LitellmModel, alloc: std.mem.Allocator, response: Value) !f64 {
        _ = alloc;
        const usage = if (response == .object) response.object.get("usage") else null;
        const entry = registeredCostFor(self.opts.model_name) orelse {
            @constCast(self).cost_error.print(
                "Error calculating cost for model {s}: model not in cost registry, perhaps it's not registered?",
                .{self.opts.model_name},
            );
            if (self.costTrackingStrict()) return error.CostCalculationError;
            return 0;
        };
        return tokenCost(entry, usage_tokens.normalize(usage));
    }

    fn waitRetry(self: *LitellmModel, seconds: f64, cancel: ?*const std.atomic.Value(bool)) void {
        self.runtime.waitRetry(seconds, cancel);
    }

    /// Cada query empieza sin el error del anterior: un 503 ya recuperado no
    /// puede explicar un SyntaxError de otro turno.
    pub fn clearErrors(self: *LitellmModel) void {
        self.provider_error.clear();
        self.auth_error.clear();
        self.cost_error.clear();
    }

    pub fn runTransport(self: *LitellmModel, alloc: std.mem.Allocator, req: Request) anyerror!Response {
        // Se limpia al ENTRAR (no al tener éxito): el motivo de un reintento
        // recuperado sigue legible tras esta llamada y nunca explica la
        // siguiente.
        self.provider_error.clear();
        self.auth_error.clear();
        defer if (req.retry) |r| r.clear();
        var state = retry_mod.RetryState{ .policy = retry_mod.policyFromEnv(&self.env) };
        if (self.opts.model_kwargs == .object) {
            const retries = self.opts.model_kwargs.object.get("num_retries") orelse
                self.opts.model_kwargs.object.get("max_retries");
            if (retries) |value| {
                if (value == .integer and value.integer >= 0) {
                    state.policy.stop_after_attempt = @intCast(value.integer);
                }
            }
        }
        var timeouts: u32 = 0;
        var connection_failures: u32 = 0;
        while (true) {
            // Abort del usuario: ni el primer intento ni un reintento más.
            if (req.cancel) |c| if (c.load(.acquire)) return error.Aborted;
            if (self.runtime.transport.call(self.runtime.transport.ctx, alloc, req)) |resp| {
                if (resp.status == 200) return resp;
                // 400 es ambiguo: casi todos los proveedores lo usan para el
                // desbordamiento de contexto en vez del 413 estándar. Sin esta
                // lectura, el turno muere en vez de compactar y reintentar.
                const api_err = if (resp.status == 400 and bodyMentionsContextOverflow(resp.body))
                    ApiError.context_window_exceeded_error
                else
                    classifyHttpError(resp.status);
                // El 429 guarda su cuerpo como cualquier status: el literal
                // «Rate limit exceeded» tiraba el mensaje real del proveedor
                // (la cuota agotada de z.ai llegaba sin código).
                const safe_body = try utf8safe.sanitizeDupe(alloc, resp.body);
                defer alloc.free(safe_body);
                self.provider_error.print("HTTP {d}: {s}", .{ resp.status, safe_body });
                // Cuota agotada de z.ai (1113/1308 o insufficient_quota): el 429
                // que la trae es definitivo; reintentar recarga la misma respuesta.
                if (resp.status == 429 and isZaiQuotaExhausted(resp.body)) {
                    return error.RateLimitError;
                }
                if (isAbortError(api_err)) {
                    if (api_err == .authentication_error) {
                        self.auth_error.setWithSuffix("Authentication failed: ", safe_body, "." ++ AUTH_HINT);
                        // Vertex AI: un 401 con token en memoria (revocado o
                        // vencido antes de lo declarado) no se repite; el
                        // siguiente request pide uno nuevo.
                        if (provider_routes.resolve(self.opts.model_name, &self.env).kind == .catalog_vertex) {
                            vertex_auth.invalidate();
                        }
                    }
                    return apiErrorToZig(api_err);
                }
                const d = state.recordError(apiErrorToZig(api_err), struct {
                    fn f(_: anyerror) bool {
                        return false;
                    }
                }.f);
                switch (d) {
                    .abort => |e| return e,
                    .give_up => |e| return e,
                    .retry_wait_s => |w| {
                        var wait = w;
                        // Retry-After del 429/503/529: se respeta si es razonable;
                        // si pide más del tope, el turno corta ya.
                        if ((resp.status == 429 or resp.status == 503 or resp.status == 529) and resp.retry_after_s != null) {
                            const ra = resp.retry_after_s.?;
                            if (ra > max_retry_after_s) {
                                self.provider_error.print("HTTP {d} (Retry-After {d}s): {s}", .{ resp.status, ra, safe_body });
                                return error.RateLimitError;
                            }
                            wait = @max(wait, @as(f64, @floatFromInt(ra)));
                        }
                        publishRetryShared(req.retry, state.attempt, state.policy.stop_after_attempt, wait, resp.status, .http);
                        self.waitRetry(wait, req.cancel);
                        sleptRetryShared(req.retry);
                    },
                }
            } else |err| {
                if (err == error.Aborted) return error.Aborted;
                if (req.cancel) |c| if (c.load(.acquire)) return error.Aborted;
                // Plazo vencido (inactividad o tope total): un reintento como
                // mucho aquí; la TUI reintenta el paso después con su propio
                // backoff (reintento automático).
                if (isTransportTimeout(err)) {
                    timeouts += 1;
                    printTimeoutText(&self.provider_error, err, req);
                    if (timeouts >= max_timeouts_per_query) return error.TimeoutError;
                    const d = state.recordError(error.TimeoutError, struct {
                        fn f(_: anyerror) bool {
                            return false;
                        }
                    }.f);
                    switch (d) {
                        .abort => |e| return e,
                        .give_up => |e| return e,
                        .retry_wait_s => |w| {
                            publishRetryShared(req.retry, state.attempt, state.policy.stop_after_attempt, w, 0, .timeout);
                            self.waitRetry(w, req.cancel);
                            sleptRetryShared(req.retry);
                        },
                    }
                    continue;
                }
                // URL inválida: cada reintento fallaría igual en el parseo.
                if (isInvalidUrlError(err)) {
                    self.provider_error.print("URL inválida {s}: {any}", .{ req.url, err });
                    return error.ApiConnectionError;
                }
                // Conexión: tope propio (mínimo con la política); un
                // ConnectionRefused no se arregla con backoff largo.
                connection_failures += 1;
                self.provider_error.print("{s}", .{try connectionFailureText(alloc, err, req.url, &self.env)});
                if (connection_failures >= connection_attempt_cap) return error.ApiConnectionError;
                const d = state.recordError(error.ApiConnectionError, struct {
                    fn f(_: anyerror) bool {
                        return false;
                    }
                }.f);
                switch (d) {
                    .abort => |e| return e,
                    .give_up => |e| return e,
                    .retry_wait_s => |w| {
                        publishRetryShared(req.retry, state.attempt, state.policy.stop_after_attempt, w, 0, .connection);
                        self.waitRetry(w, req.cancel);
                        sleptRetryShared(req.retry);
                    },
                }
            }
        }
    }

    /// Envía el chat-completions; en streaming arma la respuesta SSE y, si el
    /// proveedor rechaza el streaming (400/4xx), repite el MISMO request sin
    /// él. Solo si ese reintento sale bien se deja de pedir streaming.
    fn sendChat(self: *LitellmModel, alloc: std.mem.Allocator, body: *std.json.ObjectMap, req_in: Request, tap: ?*exceptions.ReasoningTap) !Response {
        var req = req_in;
        if (tap) |t| {
            try putStreamParams(alloc, body);
            req.reasoning = t;
        }
        req.body = try template.tojson(alloc, .{ .object = body.* });
        if (tap == null) return decodeResponse(alloc, try self.runTransport(alloc, req));
        const streamed = self.runTransport(alloc, req) catch |err| {
            if (err != error.UnsupportedParamsError and err != error.BadRequestError) return err;
            _ = body.orderedRemove("stream");
            _ = body.orderedRemove("stream_options");
            req.reasoning = null;
            req.content = null;
            req.body = try template.tojson(alloc, .{ .object = body.* });
            const plain = try self.runTransport(alloc, req);
            self.stream_unsupported = true;
            return decodeResponse(alloc, plain);
        };
        return decodeResponse(alloc, streamed);
    }

    pub fn query(self: *LitellmModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        self.clearErrors();
        const custom_base = modelKwargsString(self.opts.model_kwargs, &.{ "api_base", "base_url" });
        const custom_key = modelKwargsString(self.opts.model_kwargs, &.{"api_key"});
        // Corte antes de enviar: prefijo sin ruta en esta clase o clave que
        // falta (ruteo-proveedor-y-clave). Sin transporte.
        if (custom_base == null and custom_key == null) {
            if (routeCutError(&self.provider_error, self.opts.model_name, &self.env)) |e| return e;
        }
        const prepared = try self.prepareMessagesForApi(alloc, messages);
        var body: std.json.ObjectMap = .empty;
        try body.put(alloc, "model", .{ .string = apiModelName(self.opts.model_name) });
        var msgs_arr = std.json.Array.init(alloc);
        for (prepared) |m| try msgs_arr.append(m);
        try body.put(alloc, "messages", .{ .array = msgs_arr });
        const resolved_route = provider_routes.resolve(self.opts.model_name, &self.env);
        const is_cliproxy = provider_routes.isCliproxy(resolved_route, custom_base, &self.env);
        // Gateway local (cliproxy): afinidad de sesión + clave de prompt cache.
        // Sin esto cada turno puede caer en una credencial distinta y el cache
        // del proveedor nunca pega (la config de cliproxy ata por
        // `prompt_cache_key` cuando no hay cabecera de sesión explícita).
        if (self.opts.prompt_cache_key.len > 0 and is_cliproxy) {
            try body.put(alloc, "prompt_cache_key", .{ .string = self.opts.prompt_cache_key });
            var meta: std.json.ObjectMap = .empty;
            try meta.put(alloc, "session_id", .{ .string = self.opts.prompt_cache_key });
            try body.put(alloc, "metadata", .{ .object = meta });
        }
        const summary_no_tools = cache_control.isSummaryNoTools();
        const summary_reuse_only = cache_control.isSummaryReuseOnly();
        const add_native_web_search = !summary_no_tools and
            is_cliproxy and
            !self.web_search_unsupported and
            !envFlagOff(self.env.get("THRIFTY_NATIVE_WEB_SEARCH")) and
            model_registry.supportsNativeWebSearch(self.opts.model_name);
        if (!summary_no_tools) {
            var tools = std.json.Array.init(alloc);
            try tools.append(if (self.opts.describe_commands)
                try actions_toolcall.bashToolDescribed(alloc)
            else
                try actions_toolcall.bashTool(alloc));
            if (self.opts.search_tool == .grepy) {
                try tools.append(try actions_toolcall.grepyTool(alloc));
            }
            if (self.opts.edit_tool) {
                try tools.append(try actions_toolcall.editFileTool(alloc));
            }
            if (self.opts.todo_tool) {
                try tools.append(try actions_toolcall.todoWriteTool(alloc));
            }
            if (add_native_web_search) {
                try tools.append(try actions_toolcall.webSearchTool(alloc));
            }
            try body.put(alloc, "tools", .{ .array = tools });
            if (parallelToolCallsFor(self.opts.model_name, self.opts.multitask)) |parallel| {
                try body.put(alloc, "parallel_tool_calls", .{ .bool = parallel });
            }
        }
        if (self.opts.model_kwargs == .object) {
            const has_explicit_thinking = self.opts.model_kwargs.object.get("thinking") != null;
            var it = self.opts.model_kwargs.object.iterator();
            while (it.next()) |e| {
                if (isLitellmInternalParam(e.key_ptr.*)) continue;
                if ((summary_no_tools or summary_reuse_only) and std.mem.eql(u8, e.key_ptr.*, "tool_choice")) continue;
                var val = e.value_ptr.*;
                // El catálogo de CLIProxy usa `extra`, mientras que el endpoint
                // directo OpenAI-compat de Google documenta `xhigh`.
                if (!is_cliproxy and
                    model_registry.isGeminiModelName(self.opts.model_name) and
                    std.mem.eql(u8, e.key_ptr.*, "reasoning_effort") and
                    val == .string and
                    std.ascii.eqlIgnoreCase(val.string, "extra"))
                {
                    val = .{ .string = "xhigh" };
                } else if (model_registry.isDeepSeekModelName(self.opts.model_name) and
                    std.mem.eql(u8, e.key_ptr.*, "reasoning_effort") and
                    val == .string and
                    isDeepSeekThinkingOffValue(val.string))
                {
                    if (!has_explicit_thinking) {
                        var thinking: std.json.ObjectMap = .empty;
                        try thinking.put(alloc, "type", .{ .string = "disabled" });
                        try body.put(alloc, "thinking", .{ .object = thinking });
                    }
                    continue;
                }
                try body.put(alloc, e.key_ptr.*, val);
            }
        }
        if (resolved_route.kind == .catalog_vertex) try vertexThinkingLevel(alloc, &body);
        const base = custom_base orelse providerBaseUrl(self.opts.model_name, &self.env);
        const url = try chatCompletionsUrl(alloc, base);
        var auth = try authHeaders(alloc, self.opts.model_name, &self.env);
        if (custom_key == null) {
            if (vertexAuthCut(&self.provider_error, resolved_route, auth)) |e| return e;
        }
        if (custom_key) |key| {
            var custom_auth: std.ArrayList(Header) = .empty;
            switch (resolved_route.auth) {
                .x_api_key => {
                    try custom_auth.append(alloc, .{ .name = "x-api-key", .value = try alloc.dupe(u8, key) });
                    try custom_auth.append(alloc, .{ .name = "anthropic-version", .value = "2023-06-01" });
                },
                .none, .bearer, .google_oauth => {
                    const bearer = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
                    try custom_auth.append(alloc, .{ .name = "authorization", .value = bearer });
                },
            }
            auth = custom_auth.items;
        }
        // CLIProxy descarta `prompt_cache_key` del body al traducir OpenAI →
        // Gemini antes del selector de credenciales; `Session-Id` en cabecera
        // sobrevive a todas las capas del proxy (afinidad de cuenta + replay
        // de firmas de razonamiento desde la llamada #1).
        if (is_cliproxy and self.opts.prompt_cache_key.len > 0) {
            var has_session_hdr = false;
            for (auth) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "session-id") or std.ascii.eqlIgnoreCase(h.name, "x-session-id")) {
                    has_session_hdr = true;
                    break;
                }
            }
            if (!has_session_hdr) {
                var merged_auth: std.ArrayList(Header) = .empty;
                try merged_auth.appendSlice(alloc, auth);
                try merged_auth.append(alloc, .{ .name = "Session-Id", .value = self.opts.prompt_cache_key });
                auth = merged_auth.items;
            }
        }

        // Context caching explícito de Google (`cachedContents`) para rutas
        // directas (`vertex/*` y `gemini/*`): fija el prefijo estable con TTL
        // renovable y reenvía en `messages` sólo el sufijo nuevo. Si el
        // proveedor rechaza `cached_content` (400/403/404), se borra y se
        // reintenta el request completo en transparente.
        const saved_messages = body.get("messages");
        const saved_tools = body.get("tools");
        const saved_tool_choice = body.get("tool_choice");
        const saved_extra_body = body.get("extra_body");
        var active_gemini_lease: ?gemini_cache.Lease = null;
        if (try gemini_cache.resolveEndpoint(
            alloc,
            resolved_route.kind == .catalog_vertex,
            self.opts.model_name,
            apiModelName(self.opts.model_name),
            base,
            &self.env,
        )) |cache_ep| {
            const cache_auth = try gemini_cache.buildCacheAuthHeaders(
                alloc,
                cache_ep.kind,
                auth,
                custom_key orelse resolved_route.key,
            );
            active_gemini_lease = try gemini_cache.acquireForQuery(
                alloc,
                self.opts.prompt_cache_key,
                cache_ep,
                saved_tools,
                prepared,
                cache_auth,
                self.geminiCacheTransport(),
                &ib.abort,
                &self.env,
            );
            if (active_gemini_lease) |lease| {
                var suffix_msgs = std.json.Array.init(alloc);
                for (prepared[lease.split_idx..]) |m| try suffix_msgs.append(m);
                try body.put(alloc, "messages", .{ .array = suffix_msgs });
                // Google prohíbe mandar `tools`/`tool_config`/`systemInstruction`
                // en el request cuando se referencia `cached_content`.
                _ = body.orderedRemove("tools");
                _ = body.orderedRemove("tool_choice");
                try putGoogleCachedContent(alloc, &body, lease.cache_name);
            }
        }

        const req = Request{ .url = url, .headers = auth, .body = "", .cancel = &ib.abort, .timeout_s = self.timeout_s, .total_timeout_s = self.total_timeout_s, .retry = @constCast(&ib.retry), .content = @constCast(&ib.content), .keep_alive = keepAliveFrom(&self.env) };
        const tap = streamTapFor(ib, self.opts.model_kwargs, self.stream_unsupported);

        const response = self.sendChat(alloc, &body, req, tap) catch |err| blk: {
            if (active_gemini_lease) |lease| {
                if (err == error.BadRequestError or err == error.NotFoundError or err == error.PermissionDeniedError or err == error.UnsupportedParamsError) {
                    gemini_cache.invalidateScope(alloc, self.opts.prompt_cache_key, lease.cache_name, true, self.geminiCacheTransport());
                    if (saved_messages) |sm| try body.put(alloc, "messages", sm);
                    if (saved_tools) |st| try body.put(alloc, "tools", st);
                    if (saved_tool_choice) |stc| try body.put(alloc, "tool_choice", stc);
                    if (saved_extra_body) |seb| {
                        try body.put(alloc, "extra_body", seb);
                    } else {
                        _ = body.orderedRemove("extra_body");
                    }
                    break :blk try self.sendChat(alloc, &body, req, streamTapFor(ib, self.opts.model_kwargs, self.stream_unsupported));
                }
            }
            if (!add_native_web_search or (err != error.BadRequestError and err != error.UnsupportedParamsError)) {
                return err;
            }
            if (body.getPtr("tools")) |tp| {
                if (tp.* == .array and tp.array.items.len > 0) {
                    var filtered = std.json.Array.init(alloc);
                    for (tp.array.items) |t_item| {
                        const t_kind = if (t_item == .object) t_item.object.get("type") else null;
                        if (t_kind != null and t_kind.? == .string and std.mem.eql(u8, t_kind.?.string, "web_search")) continue;
                        try filtered.append(t_item);
                    }
                    tp.* = .{ .array = filtered };
                }
            }
            const retried = try self.sendChat(alloc, &body, req, streamTapFor(ib, self.opts.model_kwargs, self.stream_unsupported));
            self.web_search_unsupported = true;
            break :blk retried;
        };

        // debug: volcar el response crudo si la env lo pide
        if (self.env.get("MSWEA_DEBUG_RESPONSE_FILE")) |dbg_path| {
            const fsutil_dbg = @import("../fsutil.zig");
            fsutil_dbg.writeFile(alloc, dbg_path, response.body) catch {};
        }

        // Un 200 cuyo JSON no es objeto ([], null, "x") es un error del
        // proveedor, no un panic: se cierra el turno con el cuerpo a la vista.
        const parsed = response_guard.parseObject(alloc, response.body) catch |e| {
            if (try response_guard.parseErrorText(alloc, response.body, e)) |text| self.provider_error.set(text);
            return e;
        };
        if (parsed.object.get("error")) |err_v| {
            if (err_v != .null and parsed.object.get("choices") == null) {
                const safe_body = try utf8safe.sanitizeDupe(alloc, response.body);
                defer alloc.free(safe_body);
                self.provider_error.print("HTTP 200: {s}", .{safe_body});
                if (isZaiQuotaExhausted(response.body)) return error.RateLimitError;
                return error.InternalServerError;
            }
        }
        const cost = try self.calculateCost(alloc, parsed);
        try models_mod.globalStats().add(alloc, cost);

        const choices = parsed.object.get("choices") orelse Value{ .array = std.json.Array.init(alloc) };
        const first = if (choices == .array and choices.array.items.len > 0) choices.array.items[0] else Value{ .object = std.json.ObjectMap.empty };
        const message = if (first == .object) first.object.get("message") orelse Value{ .object = std.json.ObjectMap.empty } else Value{ .object = std.json.ObjectMap.empty };
        const finish_reason = strOf(if (first == .object) first.object.get("finish_reason") else null);
        var kwargs: std.json.ObjectMap = .empty;
        if (finish_reason.len > 0) {
            try kwargs.put(alloc, "finish_reason", .{ .string = finish_reason });
        }
        var calls: []const Value = &.{};
        if (message == .object) {
            if (message.object.get("tool_calls")) |tc| {
                if (tc == .array) calls = tc.array.items;
            }
        }
        // Con un runtime de Grepy (la TUI), los comandos salen con lo que el
        // proyecto tiene listo ahora (motor de concept, raíz, shaping) y el
        // veto conoce la raíz para sus exenciones.
        const grepy_rt: ?*grepy_runtime.Runtime = if (self.opts.search_tool == .grepy) grepy_runtime.getCurrent() else null;
        const parsed_actions = try actions_toolcall.parseToolcallActionsWith(alloc, calls, self.opts.format_error_template, if (kwargs.count() > 0) Value{ .object = kwargs } else null, .{
            .forbid_bash_search = self.opts.search_tool == .grepy,
            .grepy = if (grepy_rt) |r| r.buildOptions() else null,
            .project_root = if (grepy_rt) |r| r.root else "",
            // Solo la TUI (con runtime) atiende acciones `rejected`.
            .partial_veto = grepy_rt != null,
            .allow_edit_file = self.opts.edit_tool,
            .allow_todo_write = self.opts.todo_tool,
        });
        const has_explicit_reasoning = if (message == .object) blk: {
            const rc = message.object.get("reasoning_content") orelse message.object.get("reasoning");
            break :blk rc != null and rc.? == .string and rc.?.string.len > 0;
        } else false;
        var normalized_content: ?Value = if (message == .object) message.object.get("content") else null;
        var split_thought: ?[]const u8 = null;
        if (!has_explicit_reasoning) {
            if (normalized_content) |c| {
                if (c == .string) {
                    const split = sse_stream.splitLeadingThoughtTag(c.string);
                    split_thought = split.thought;
                    if (split.thought != null or split.content.ptr != c.string.ptr) {
                        normalized_content = .{ .string = split.content };
                    }
                }
            }
        }
        switch (parsed_actions) {
            .format_error => |fe| {
                var fe_obj = fe.object;
                var extra = if (fe_obj.get("extra")) |x| x.object else std.json.ObjectMap.empty;
                try extra.put(alloc, "cost", .{ .float = cost });
                try extra.put(alloc, "response", parsed);
                // Thrifty UX (PLAN_CARCASA post-entrega 4): conservar el
                // contenido textual crudo cuando el modelo responde sin
                // tool calls, y los tokens del turno, para que la carcasa
                // muestre la respuesta real en vez del template de error.
                // Aditivo: el contrato del formato no cambia.
                if (normalized_content) |c| {
                    if (c == .string) try extra.put(alloc, "raw_content", c);
                }
                if (split_thought) |t| {
                    try extra.put(alloc, "reasoning_content", .{ .string = t });
                } else if (message == .object) {
                    if (message.object.get("reasoning_content") orelse message.object.get("reasoning")) |rc| {
                        if (rc == .string and rc.string.len > 0) try extra.put(alloc, "reasoning_content", rc);
                    }
                }
                if (message == .object) {
                    if (message.object.get("extra_content")) |ec| try extra.put(alloc, "extra_content", ec);
                    if (message.object.get("thought_signature")) |ts| try extra.put(alloc, "thought_signature", ts);
                }
                try putGroundingExtra(alloc, &extra, parsed, first, message);
                const usage_fe = if (parsed == .object) parsed.object.get("usage") else null;
                try putUsageTokens(alloc, &extra, usage_fe);
                // El cierre conversacional sale de aquí: sin la hora no se
                // podía separar una expiración del cache de otra pérdida
                // (PLAN_PARIDAD_CACHE_DSH T13).
                try extra.put(alloc, "timestamp", .{ .float = fsutil.nowF64() });
                try putCallMeta(alloc, &extra, self.opts.model_name, self.opts.model_kwargs);
                try fe_obj.put(alloc, "extra", .{ .object = extra });
                const msgs = try alloc.alloc(Value, 1);
                msgs[0] = .{ .object = fe_obj };
                ib.set(.{ .err = error.FormatError, .messages = msgs });
                return error.FormatError;
            },
            .actions => |acts| {
                var extra: std.json.ObjectMap = .empty;
                var arr = std.json.Array.init(alloc);
                for (acts) |ac| try arr.append(ac);
                try extra.put(alloc, "actions", .{ .array = arr });
                try extra.put(alloc, "cost", .{ .float = cost });
                try extra.put(alloc, "response", parsed);
                try putGroundingExtra(alloc, &extra, parsed, first, message);
                try extra.put(alloc, "timestamp", .{ .float = fsutil.nowF64() });
                // Thrifty UX (post-entrega 4): tokens del turno para la
                // línea resumen "Ns (↑a ↓b)" del transcript.
                const usage_ok = if (parsed == .object) parsed.object.get("usage") else null;
                try putUsageTokens(alloc, &extra, usage_ok);
                try putCallMeta(alloc, &extra, self.opts.model_name, self.opts.model_kwargs);
                var out: std.json.ObjectMap = .empty;
                try out.put(alloc, "role", .{ .string = "assistant" });
                if (normalized_content) |c| try out.put(alloc, "content", c);
                if (message == .object) {
                    if (message.object.get("tool_calls")) |tc| try out.put(alloc, "tool_calls", tc);
                    if (message.object.get("reasoning_content")) |rc| {
                        try out.put(alloc, "reasoning_content", rc);
                    } else if (split_thought) |t| {
                        try out.put(alloc, "reasoning_content", .{ .string = t });
                    }
                    if (message.object.get("reasoning")) |r| try out.put(alloc, "reasoning", r);
                    if (message.object.get("extra_content")) |ec| try out.put(alloc, "extra_content", ec);
                    if (message.object.get("thought_signature")) |ts| try out.put(alloc, "thought_signature", ts);
                } else if (split_thought) |t| {
                    try out.put(alloc, "reasoning_content", .{ .string = t });
                }
                try out.put(alloc, "extra", .{ .object = extra });
                return .{ .object = out };
            },
        }
    }

    pub fn formatObservationMessages(self: *const LitellmModel, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) ![]Value {
        return actions_toolcall.formatToolcallObservationMessages(alloc, actionsOf(message), outputs, templateOverride(template_vars) orelse self.opts.observation_template, template_vars, self.opts.multimodal_regex);
    }

    pub fn getTemplateVars(self: *const LitellmModel, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "model_name", .{ .string = self.opts.model_name });
        try vars.put(alloc, "model_kwargs", self.opts.model_kwargs);
        try vars.put(alloc, "cost_tracking", .{ .string = self.opts.cost_tracking });
        try vars.put(alloc, "format_error_template", .{ .string = self.opts.format_error_template });
        try vars.put(alloc, "observation_template", .{ .string = self.opts.observation_template });
        try vars.put(alloc, "multimodal_regex", .{ .string = self.opts.multimodal_regex });
        return .{ .object = vars };
    }

    pub fn serialize(self: *const LitellmModel, alloc: std.mem.Allocator) !Value {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = self.opts.model_name });
        try model.put(alloc, "model_kwargs", self.opts.model_kwargs);
        try model.put(alloc, "cost_tracking", .{ .string = self.opts.cost_tracking });
        if (self.opts.set_cache_control) |s| {
            try model.put(alloc, "set_cache_control", .{ .string = s });
        }
        if (self.opts.litellm_model_registry) |r| {
            try model.put(alloc, "litellm_model_registry", .{ .string = r });
        }
        return modelType(alloc, "minisweagent.models.litellm_model.LitellmModel", model);
    }

    pub fn geminiCacheTransport(self: *const LitellmModel) gemini_cache.HttpTransport {
        return .{
            .ctx = @constCast(&self.runtime.transport),
            .call = bridgeGeminiCacheCall,
            .direct_http = self.runtime.transport.call == realCall,
        };
    }

    /// TTL explícito vigente si el modelo mantiene un `CachedContent` activo
    /// en Google o si pidió `THRIFTY_CACHE_TTL=1h` con marcadores `cache_control`.
    pub fn activeCacheExpirySeconds(self: *const LitellmModel) ?f64 {
        if (model_registry.isGeminiModelName(self.opts.model_name)) {
            if (gemini_cache.activeExpirySecondsForScope(self.opts.prompt_cache_key)) |ttl| return ttl;
        }
        if (self.opts.set_cache_control != null) {
            if (self.env.get("THRIFTY_CACHE_TTL")) |v| {
                if (std.mem.eql(u8, v, "1h")) return 3600;
            }
        }
        return null;
    }

    pub fn releaseExplicitCache(self: *const LitellmModel, alloc: std.mem.Allocator, force: bool) void {
        if (!force and gemini_cache.keepCacheOnExit(&self.env)) return;
        gemini_cache.invalidateScope(alloc, self.opts.prompt_cache_key, null, true, self.geminiCacheTransport());
    }

    pub fn interface(self: *LitellmModel) models_mod.Model {
        return .{ .litellm = self };
    }
};

pub fn actionsOf(message: Value) []const Value {
    if (message == .object) {
        if (message.object.get("extra")) |extra| {
            if (extra == .object) {
                if (extra.object.get("actions")) |acts| {
                    if (acts == .array) return acts.array.items;
                }
            }
        }
    }
    return &.{};
}

pub fn modelType(alloc: std.mem.Allocator, type_name: []const u8, model: std.json.ObjectMap) !Value {
    var config: std.json.ObjectMap = .empty;
    try config.put(alloc, "model_type", .{ .string = type_name });
    try config.put(alloc, "model", .{ .object = model });
    var info: std.json.ObjectMap = .empty;
    try info.put(alloc, "config", .{ .object = config });
    var root: std.json.ObjectMap = .empty;
    try root.put(alloc, "info", .{ .object = info });
    return .{ .object = root };
}

// ---------- LitellmTextbasedModel ----------

pub const TEXTBASED_DEFAULT_ACTION_REGEX = "```mswea_bash_command\\s*\\n(.*?)\\n```";

pub const TextbasedOptions = struct {
    model_name: []const u8 = "",
    model_kwargs: Value = .{ .object = std.json.ObjectMap.empty },
    cost_tracking: []const u8 = "",
    litellm_model_registry: ?[]const u8 = null,
    set_cache_control: ?[]const u8 = null,
    action_regex: []const u8 = TEXTBASED_DEFAULT_ACTION_REGEX,
    format_error_template: []const u8 = actions_text.DEFAULT_FORMAT_ERROR_TEMPLATE,
    observation_template: []const u8 = DEFAULT_OBSERVATION_TEMPLATE,
    multimodal_regex: []const u8 = "",
};

pub const LitellmTextbasedModel = struct {
    inner: *LitellmModel,
    action_regex: []const u8,

    pub const Options = TextbasedOptions;

    pub fn init(alloc: std.mem.Allocator, opts: TextbasedOptions, env: ?*const EnvMap, runtime: Runtime) !*LitellmTextbasedModel {
        const self = try alloc.create(LitellmTextbasedModel);
        const inner = try LitellmModel.init(alloc, .{
            .model_name = opts.model_name,
            .model_kwargs = opts.model_kwargs,
            .cost_tracking = opts.cost_tracking,
            .litellm_model_registry = opts.litellm_model_registry,
            .set_cache_control = opts.set_cache_control,
            .format_error_template = opts.format_error_template,
            .observation_template = opts.observation_template,
            .multimodal_regex = opts.multimodal_regex,
        }, env, runtime);
        self.* = .{ .inner = inner, .action_regex = try alloc.dupe(u8, opts.action_regex) };
        return self;
    }

    pub fn query(self: *LitellmTextbasedModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        self.inner.clearErrors();
        if (routeCutError(&self.inner.provider_error, self.inner.opts.model_name, &self.inner.env)) |e| return e;
        const prepared = try self.inner.prepareMessagesForApi(alloc, messages);
        var body: std.json.ObjectMap = .empty;
        try body.put(alloc, "model", .{ .string = apiModelName(self.inner.opts.model_name) });
        var msgs_arr = std.json.Array.init(alloc);
        for (prepared) |m| try msgs_arr.append(m);
        try body.put(alloc, "messages", .{ .array = msgs_arr });
        // DELTA textbased: SIN tools
        if (self.inner.opts.model_kwargs == .object) {
            var it = self.inner.opts.model_kwargs.object.iterator();
            while (it.next()) |e| {
                if (isLitellmInternalParam(e.key_ptr.*)) continue;
                try body.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
        }
        if (provider_routes.resolve(self.inner.opts.model_name, &self.inner.env).kind == .catalog_vertex) {
            try vertexThinkingLevel(alloc, &body);
        }
        const base = providerBaseUrl(self.inner.opts.model_name, &self.inner.env);
        const url = try chatCompletionsUrl(alloc, base);
        const auth = try authHeaders(alloc, self.inner.opts.model_name, &self.inner.env);
        if (vertexAuthCut(&self.inner.provider_error, provider_routes.resolve(self.inner.opts.model_name, &self.inner.env), auth)) |e| return e;
        const req = Request{ .url = url, .headers = auth, .body = "", .cancel = &ib.abort, .timeout_s = self.inner.timeout_s, .total_timeout_s = self.inner.total_timeout_s, .retry = @constCast(&ib.retry), .keep_alive = keepAliveFrom(&self.inner.env) };
        const tap = streamTapFor(ib, self.inner.opts.model_kwargs, self.inner.stream_unsupported);

        const response = try self.inner.sendChat(alloc, &body, req, tap);

        const parsed = response_guard.parseObject(alloc, response.body) catch |e| {
            if (try response_guard.parseErrorText(alloc, response.body, e)) |text| self.inner.provider_error.set(text);
            return e;
        };
        if (parsed.object.get("error")) |err_v| {
            if (err_v != .null and parsed.object.get("choices") == null) {
                const safe_body = try utf8safe.sanitizeDupe(alloc, response.body);
                defer alloc.free(safe_body);
                self.inner.provider_error.print("HTTP 200: {s}", .{safe_body});
                if (isZaiQuotaExhausted(response.body)) return error.RateLimitError;
                return error.InternalServerError;
            }
        }
        const cost = try self.inner.calculateCost(alloc, parsed);
        try models_mod.globalStats().add(alloc, cost);

        const choices = parsed.object.get("choices") orelse Value{ .array = std.json.Array.init(alloc) };
        const first = if (choices == .array and choices.array.items.len > 0) choices.array.items[0] else Value{ .object = std.json.ObjectMap.empty };
        const message = if (first == .object) first.object.get("message") orelse Value{ .object = std.json.ObjectMap.empty } else Value{ .object = std.json.ObjectMap.empty };
        const content = strOf(if (message == .object) message.object.get("content") else null);
        const finish_reason = strOf(if (first == .object) first.object.get("finish_reason") else null);
        var kwargs: std.json.ObjectMap = .empty;
        if (finish_reason.len > 0) {
            try kwargs.put(alloc, "finish_reason", .{ .string = finish_reason });
        }
        const parsed_actions = try actions_text.parseRegexActions(
            alloc,
            content,
            self.action_regex,
            self.inner.opts.format_error_template,
            if (kwargs.count() > 0) Value{ .object = kwargs } else null,
        );
        switch (parsed_actions) {
            .format_error => |fe| {
                var fe_obj = fe.object;
                var extra = if (fe_obj.get("extra")) |x| x.object else std.json.ObjectMap.empty;
                try extra.put(alloc, "cost", .{ .float = cost });
                try extra.put(alloc, "response", parsed);
                try fe_obj.put(alloc, "extra", .{ .object = extra });
                const msgs = try alloc.alloc(Value, 1);
                msgs[0] = .{ .object = fe_obj };
                ib.set(.{ .err = error.FormatError, .messages = msgs });
                return error.FormatError;
            },
            .actions => |acts| {
                var extra: std.json.ObjectMap = .empty;
                var arr = std.json.Array.init(alloc);
                for (acts) |ac| try arr.append(ac);
                try extra.put(alloc, "actions", .{ .array = arr });
                try extra.put(alloc, "cost", .{ .float = cost });
                try extra.put(alloc, "response", parsed);
                try extra.put(alloc, "timestamp", .{ .float = fsutil.nowF64() });
                var out: std.json.ObjectMap = .empty;
                try out.put(alloc, "role", .{ .string = "assistant" });
                try out.put(alloc, "content", .{ .string = try alloc.dupe(u8, content) });
                try out.put(alloc, "extra", .{ .object = extra });
                return .{ .object = out };
            },
        }
    }

    pub fn formatObservationMessages(self: *const LitellmTextbasedModel, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) ![]Value {
        _ = message;
        return actions_text.formatObservationMessages(alloc, outputs, templateOverride(template_vars) orelse self.inner.opts.observation_template, template_vars, self.inner.opts.multimodal_regex);
    }

    pub fn getTemplateVars(self: *const LitellmTextbasedModel, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "model_name", .{ .string = self.inner.opts.model_name });
        try vars.put(alloc, "model_kwargs", self.inner.opts.model_kwargs);
        try vars.put(alloc, "action_regex", .{ .string = self.action_regex });
        try vars.put(alloc, "format_error_template", .{ .string = self.inner.opts.format_error_template });
        return .{ .object = vars };
    }

    pub fn serialize(self: *const LitellmTextbasedModel, alloc: std.mem.Allocator) !Value {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = self.inner.opts.model_name });
        try model.put(alloc, "model_kwargs", self.inner.opts.model_kwargs);
        try model.put(alloc, "action_regex", .{ .string = self.action_regex });
        try model.put(alloc, "format_error_template", .{ .string = self.inner.opts.format_error_template });
        return modelType(alloc, "minisweagent.models.litellm_textbased_model.LitellmTextbasedModel", model);
    }

    pub fn interface(self: *LitellmTextbasedModel) models_mod.Model {
        return .{ .litellm_textbased = self };
    }
};

/// Si template_vars trae observation_template (el agente lo inyecta desde el
/// config fuente), ese template pisa al del propio modelo.
pub fn templateOverride(template_vars: ?std.json.Value) ?[]const u8 {
    if (template_vars) |v| {
        if (v == .object) {
            if (v.object.get("observation_template")) |t| {
                if (t == .string) return t.string;
            }
        }
    }
    return null;
}

test "vertex: Neon/Carbon salen a Vertex con google/<id>, token OAuth y esfuerzo que Vertex acepta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    vertex_auth.invalidate();
    defer vertex_auth.invalidate();

    // Google token endpoint falso: el JWT se firma con la clave del test.
    const FakeToken = struct {
        var calls: usize = 0;
        fn post(_: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!httpclient.Response {
            calls += 1;
            return .{ .status = 200, .body = "{\"access_token\":\"ya29.test\",\"expires_in\":3599}" };
        }
    };
    const saved = vertex_auth.token_post;
    vertex_auth.token_post = FakeToken.post;
    defer vertex_auth.token_post = saved;

    const Fake = struct {
        var last_url: [512]u8 = undefined;
        var last_url_len: usize = 0;
        var last_body: [16384]u8 = undefined;
        var last_body_len: usize = 0;
        var last_auth: [128]u8 = undefined;
        var last_auth_len: usize = 0;
        fn call(_: *anyopaque, _: std.mem.Allocator, req: Request) anyerror!Response {
            last_url_len = @min(req.url.len, last_url.len);
            @memcpy(last_url[0..last_url_len], req.url[0..last_url_len]);
            last_body_len = @min(req.body.len, last_body.len);
            @memcpy(last_body[0..last_body_len], req.body[0..last_body_len]);
            last_auth_len = 0;
            for (req.headers) |h| {
                if (std.mem.eql(u8, h.name, "authorization")) {
                    last_auth_len = @min(h.value.len, last_auth.len);
                    @memcpy(last_auth[0..last_auth_len], h.value[0..last_auth_len]);
                }
            }
            return .{ .status = 200, .body =
            \\{"choices":[{"index":0,"finish_reason":"tool_calls","message":{"role":"assistant","content":null,
            \\ "tool_calls":[{"id":"c1","type":"function","extra_content":{"google":{"thought_signature":"sig"}},
            \\   "function":{"name":"bash","arguments":"{\"command\":\"echo hi\"}"}}]}}],
            \\ "usage":{"prompt_tokens":3,"completion_tokens":2}}
            };
        }
    };
    var ctx: u8 = 0;
    const runtime: Runtime = .{ .transport = .{ .ctx = &ctx, .call = Fake.call } };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pem = @embedFile("vertex_auth.zig");
    // La clave desechable de vertex_auth.zig, reconstruida desde sus líneas.
    var key_buf: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, pem, '\n');
    var in_key = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " ");
        if (!std.mem.startsWith(u8, line, "\\\\")) continue;
        const body = line[2..];
        if (std.mem.eql(u8, body, "-----BEGIN PRIVATE KEY-----")) in_key = true;
        if (in_key) {
            try key_buf.appendSlice(a, body);
            try key_buf.append(a, '\n');
        }
        if (std.mem.eql(u8, body, "-----END PRIVATE KEY-----")) break;
    }
    const sa_json = try std.json.Stringify.valueAlloc(a, .{
        .type = "service_account",
        .project_id = "proj-test",
        .private_key = key_buf.items,
        .client_email = "bot@proj-test.iam.gserviceaccount.com",
        .token_uri = "https://oauth2.example/token",
    }, .{});
    const sa_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/sa.json", .{tmp.sub_path[0..]});
    try fsutil.writeFile(a, sa_path, sa_json);

    var env = EnvMap.init(a);
    try env.put("VERTEX_CREDENTIALS", sa_path);
    const kwargs = try std.json.parseFromSliceLeaky(Value, a, "{\"reasoning_effort\":\"xhigh\"}", .{});
    const m = try LitellmModel.init(a, .{
        .model_name = "vertex/gemini-4-neon",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
        .model_kwargs = kwargs,
    }, &env, runtime);
    var ib = exceptions.InterruptBuffer{};
    _ = try m.query(a, &.{}, &ib);

    try std.testing.expectEqualStrings(
        "https://aiplatform.googleapis.com/v1/projects/proj-test/locations/global/endpoints/openapi/chat/completions",
        Fake.last_url[0..Fake.last_url_len],
    );
    const body = Fake.last_body[0..Fake.last_body_len];
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\": \"google/gemini-4-neon\"") != null);
    // `xhigh` (nivel oficial de Neon) viaja como thinking_level nativo y sin
    // reasoning_effort: el campo OpenAI de Vertex lo rechaza.
    try std.testing.expect(std.mem.indexOf(u8, body, "\"extra_body\": {\"google\": {\"thinking_config\": {\"thinking_level\": \"xhigh\"}}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "reasoning_effort") == null);
    // Sin web_search nativo ni prompt_cache_key de CLIProxy.
    try std.testing.expect(std.mem.indexOf(u8, body, "web_search") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "prompt_cache_key") == null);
    try std.testing.expectEqualStrings("Bearer ya29.test", Fake.last_auth[0..Fake.last_auth_len]);
    try std.testing.expectEqual(vertex_http_timeout_s, m.timeout_s);

    // Carbon reutiliza el token en memoria (un solo intercambio).
    const m2 = try LitellmModel.init(a, .{ .model_name = "vertex/gemini-4-carbon", .cost_tracking = "ignore_errors", .search_tool = .bash }, &env, runtime);
    _ = try m2.query(a, &.{}, &ib);
    try std.testing.expect(std.mem.indexOf(u8, Fake.last_body[0..Fake.last_body_len], "\"model\": \"google/gemini-4-carbon\"") != null);
    try std.testing.expectEqual(@as(usize, 1), FakeToken.calls);

    // El mismo modelo por CLIProxy: gateway local, id del gateway, sin token.
    const m3 = try LitellmModel.init(a, .{ .model_name = "cliproxy/gemini-4-neon-xhigh", .cost_tracking = "ignore_errors", .search_tool = .bash }, &env, runtime);
    _ = try m3.query(a, &.{}, &ib);
    try std.testing.expectEqualStrings(model_registry.cliproxy_default_base ++ "/chat/completions", Fake.last_url[0..Fake.last_url_len]);
    try std.testing.expect(std.mem.indexOf(u8, Fake.last_body[0..Fake.last_body_len], "\"model\": \"gemini-4-neon-xhigh\"") != null);
    try std.testing.expectEqual(@as(usize, 0), Fake.last_auth_len);
    try std.testing.expectEqual(default_http_timeout_s, m3.timeout_s);
}

test "vertex: thinking_level respeta el extra_body de la config sin mutarlo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try std.json.parseFromSliceLeaky(Value, a, "{\"extra_body\":{\"google\":{\"thinking_config\":{\"include_thoughts\":true}},\"other\":1}}", .{});
    var body: std.json.ObjectMap = .empty;
    try body.put(a, "extra_body", cfg.object.get("extra_body").?);
    try body.put(a, "reasoning_effort", .{ .string = "High" });
    try vertexThinkingLevel(a, &body);
    try std.testing.expect(body.get("reasoning_effort") == null);
    const tc = body.get("extra_body").?.object.get("google").?.object.get("thinking_config").?.object;
    try std.testing.expectEqualStrings("high", tc.get("thinking_level").?.string);
    try std.testing.expect(tc.get("include_thoughts").?.bool);
    try std.testing.expect(body.get("extra_body").?.object.get("other") != null);
    // La config original sigue sin thinking_level.
    const orig = cfg.object.get("extra_body").?.object.get("google").?.object.get("thinking_config").?.object;
    try std.testing.expect(orig.get("thinking_level") == null);

    // Sin esfuerzo (auto): el body no cambia y Vertex usa el default del modelo.
    var plain: std.json.ObjectMap = .empty;
    try plain.put(a, "model", .{ .string = "google/gemini-4-carbon" });
    try vertexThinkingLevel(a, &plain);
    try std.testing.expect(plain.get("extra_body") == null);

    // Catálogo: niveles oficiales, sin `max` ni `minimal`.
    const neon = model_registry.find("vertex/gemini-4-neon").?;
    const carbon = model_registry.find("vertex/gemini-4-carbon").?;
    try std.testing.expectEqual(@as(usize, 4), neon.efforts.len);
    try std.testing.expectEqualStrings("xhigh", neon.efforts[3]);
    try std.testing.expectEqual(@as(usize, 3), carbon.efforts.len);
    try std.testing.expectEqualStrings("high", carbon.efforts[2]);
}

test "vertex: sin service account se corta antes de enviar, con el motivo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Never = struct {
        fn call(_: *anyopaque, _: std.mem.Allocator, _: Request) anyerror!Response {
            return error.TestUnexpectedRequest;
        }
    };
    var ctx: u8 = 0;
    var env = EnvMap.init(a);
    const m = try LitellmModel.init(a, .{ .model_name = "vertex/gemini-4-neon", .cost_tracking = "ignore_errors", .search_tool = .bash }, &env, .{ .transport = .{ .ctx = &ctx, .call = Never.call } });
    var ib = exceptions.InterruptBuffer{};
    try std.testing.expectError(error.MissingApiKey, m.query(a, &.{}, &ib));
    try std.testing.expect(std.mem.indexOf(u8, m.lastProviderErrorText(), "VERTEX_CREDENTIALS") != null);

    // JSON ilegible: corte con el motivo, tampoco sale nada.
    vertex_auth.invalidate();
    try env.put("VERTEX_CREDENTIALS", "/no/existe/sa.json");
    try env.put("VERTEX_PROJECT_ID", "p");
    const m2 = try LitellmModel.init(a, .{ .model_name = "vertex/gemini-4-carbon", .cost_tracking = "ignore_errors", .search_tool = .bash }, &env, .{ .transport = .{ .ctx = &ctx, .call = Never.call } });
    try std.testing.expectError(error.AuthenticationError, m2.query(a, &.{}, &ib));
    try std.testing.expect(std.mem.indexOf(u8, m2.lastProviderErrorText(), "/no/existe/sa.json") != null);
}

test "gemini cache explícito: crea CachedContent, reusa entre efforts, borra al escalonar y degrada en 404" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    gemini_cache.resetForTests();
    defer gemini_cache.resetForTests();

    const Mock = struct {
        var post_cache_calls: usize = 0;
        var delete_calls: usize = 0;
        var chat_calls: usize = 0;
        var fail_next_cached_chat: bool = false;
        var fail_first_too_small: bool = false;
        var last_chat_body: [32768]u8 = undefined;
        var last_chat_len: usize = 0;
        var last_delete_url: [256]u8 = undefined;
        var last_delete_len: usize = 0;
        var last_cache_api_key: [64]u8 = undefined;
        var last_cache_api_key_len: usize = 0;

        fn reset() void {
            post_cache_calls = 0;
            delete_calls = 0;
            chat_calls = 0;
            fail_next_cached_chat = false;
            fail_first_too_small = false;
            last_chat_len = 0;
            last_delete_len = 0;
            last_cache_api_key_len = 0;
        }

        fn call(_: *anyopaque, alloc: std.mem.Allocator, req: Request) anyerror!Response {
            if (req.method == .DELETE) {
                delete_calls += 1;
                last_delete_len = @min(req.url.len, last_delete_url.len);
                @memcpy(last_delete_url[0..last_delete_len], req.url[0..last_delete_len]);
                return .{ .status = 200, .body = "{}" };
            }
            if (std.mem.endsWith(u8, req.url, "/cachedContents") and req.method == .POST) {
                for (req.headers) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "x-goog-api-key")) {
                        last_cache_api_key_len = @min(h.value.len, last_cache_api_key.len);
                        @memcpy(last_cache_api_key[0..last_cache_api_key_len], h.value[0..last_cache_api_key_len]);
                    }
                }
                if (fail_first_too_small) {
                    fail_first_too_small = false;
                    return .{ .status = 400, .body = "{\"error\":{\"message\":\"CachedContent is too small. min_total_token_count=4096\"}}" };
                }
                post_cache_calls += 1;
                const body = try std.fmt.allocPrint(alloc, "{{\"name\":\"cachedContents/cc-{d}\"}}", .{post_cache_calls});
                return .{ .status = 200, .body = body };
            }
            chat_calls += 1;
            last_chat_len = @min(req.body.len, last_chat_body.len);
            @memcpy(last_chat_body[0..last_chat_len], req.body[0..last_chat_len]);
            if (fail_next_cached_chat and std.mem.indexOf(u8, req.body, "\"cached_content\"") != null) {
                fail_next_cached_chat = false;
                return .{ .status = 404, .body = "{\"error\":{\"message\":\"CachedContent not found\"}}" };
            }
            return .{ .status = 200, .body =
            \\{"choices":[{"index":0,"finish_reason":"tool_calls","message":{"role":"assistant","content":null,
            \\ "tool_calls":[{"id":"c1","type":"function","extra_content":{"google":{"thought_signature":"sig"}},
            \\   "function":{"name":"bash","arguments":"{\"command\":\"true\"}"}}]}}],
            \\ "usage":{"prompt_tokens":5000,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":4800}}}
            };
        }
    };
    Mock.reset();

    var ctx: u8 = 0;
    const runtime: Runtime = .{ .transport = .{ .ctx = &ctx, .call = Mock.call } };
    var env = EnvMap.init(a);
    try env.put("GEMINI_API_KEY", "gem-secret");
    try env.put("THRIFTY_GEMINI_CACHE_MIN_TOKENS", "1024");
    try env.put("THRIFTY_GEMINI_CACHE_STEP_TOKENS", "1024");

    const big = try a.alloc(u8, 5_000);
    @memset(big, 'a');

    var msgs: std.ArrayList(Value) = .empty;
    try msgs.append(a, try std.json.parseFromSliceLeaky(Value, a, "{\"role\":\"system\",\"content\":\"SYS\"}", .{}));
    try msgs.append(a, Value{ .object = blk: {
        var o: std.json.ObjectMap = .empty;
        try o.put(a, "role", .{ .string = "user" });
        try o.put(a, "content", .{ .string = big });
        break :blk o;
    } });
    try msgs.append(a, try std.json.parseFromSliceLeaky(Value, a, "{\"role\":\"assistant\",\"content\":\"respuesta 1\"}", .{}));
    try msgs.append(a, try std.json.parseFromSliceLeaky(Value, a, "{\"role\":\"user\",\"content\":\"turno 2\"}", .{}));

    const kw_high = try std.json.parseFromSliceLeaky(Value, a, "{\"reasoning_effort\":\"high\"}", .{});
    const m = try LitellmModel.init(a, .{
        .model_name = "gemini/gemini-3-flash",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
        .prompt_cache_key = "thrifty-s1",
        .model_kwargs = kw_high,
    }, &env, runtime);
    var ib = exceptions.InterruptBuffer{};

    // 1) Un 400 temporal ("too small") cae al request normal sin desactivar el modelo.
    Mock.fail_first_too_small = true;
    _ = try m.query(a, msgs.items, &ib);
    try std.testing.expectEqual(@as(usize, 0), Mock.post_cache_calls);
    try std.testing.expect(std.mem.indexOf(u8, Mock.last_chat_body[0..Mock.last_chat_len], "\"tools\"") != null);

    // 2) Siguiente llamada: crea `cachedContents/cc-1` con `x-goog-api-key` y manda sólo el sufijo `turno 2`.
    _ = try m.query(a, msgs.items, &ib);
    try std.testing.expectEqual(@as(usize, 1), Mock.post_cache_calls);
    try std.testing.expectEqualStrings("gem-secret", Mock.last_cache_api_key[0..Mock.last_cache_api_key_len]);
    const cached_chat = Mock.last_chat_body[0..Mock.last_chat_len];
    try std.testing.expect(std.mem.indexOf(u8, cached_chat, "\"cached_content\": \"cachedContents/cc-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cached_chat, "\"tools\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, cached_chat, "SYS") == null);
    try std.testing.expect(std.mem.indexOf(u8, cached_chat, "turno 2") != null);

    // 3) Cambiar el effort (`high` → `low`) reconstruyendo el modelo reusa el MISMO `CachedContent` sin recrearlo.
    const kw_low = try std.json.parseFromSliceLeaky(Value, a, "{\"reasoning_effort\":\"low\"}", .{});
    const m_low = try LitellmModel.init(a, .{
        .model_name = "gemini/gemini-3-flash",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
        .prompt_cache_key = "thrifty-s1",
        .model_kwargs = kw_low,
    }, &env, runtime);
    _ = try m_low.query(a, msgs.items, &ib);
    try std.testing.expectEqual(@as(usize, 1), Mock.post_cache_calls);
    try std.testing.expectEqual(@as(usize, 0), Mock.delete_calls);
    try std.testing.expect(std.mem.indexOf(u8, Mock.last_chat_body[0..Mock.last_chat_len], "\"cached_content\": \"cachedContents/cc-1\"") != null);

    // 4) Crecer un escalón entero (≥ 1024 tokens) crea `cc-2` y hace DELETE inmediato de `cc-1`.
    try msgs.append(a, Value{ .object = blk: {
        var o: std.json.ObjectMap = .empty;
        try o.put(a, "role", .{ .string = "assistant" });
        try o.put(a, "content", .{ .string = big });
        break :blk o;
    } });
    try msgs.append(a, try std.json.parseFromSliceLeaky(Value, a, "{\"role\":\"user\",\"content\":\"turno 3\"}", .{}));
    _ = try m_low.query(a, msgs.items, &ib);
    try std.testing.expectEqual(@as(usize, 2), Mock.post_cache_calls);
    try std.testing.expectEqual(@as(usize, 1), Mock.delete_calls);
    try std.testing.expect(std.mem.endsWith(u8, Mock.last_delete_url[0..Mock.last_delete_len], "/cachedContents/cc-1"));
    try std.testing.expect(std.mem.indexOf(u8, Mock.last_chat_body[0..Mock.last_chat_len], "\"cached_content\": \"cachedContents/cc-2\"") != null);

    // 5) Si `/chat/completions` devuelve 404 por expiración anticipada, invalida `cc-2` y reintenta con el prefijo completo.
    Mock.fail_next_cached_chat = true;
    const chat_before = Mock.chat_calls;
    _ = try m_low.query(a, msgs.items, &ib);
    try std.testing.expectEqual(chat_before + 2, Mock.chat_calls);
    try std.testing.expectEqual(@as(usize, 2), Mock.delete_calls);
    try std.testing.expect(std.mem.indexOf(u8, Mock.last_chat_body[0..Mock.last_chat_len], "\"tools\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, Mock.last_chat_body[0..Mock.last_chat_len], "\"cached_content\"") == null);
}

test "cliproxy: Session-Id viaja en cabecera HTTP junto con prompt_cache_key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Cap = struct {
        var session_hdr: [64]u8 = undefined;
        var session_hdr_len: usize = 0;
        fn call(_: *anyopaque, _: std.mem.Allocator, req: Request) anyerror!Response {
            session_hdr_len = 0;
            for (req.headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "session-id")) {
                    session_hdr_len = @min(h.value.len, session_hdr.len);
                    @memcpy(session_hdr[0..session_hdr_len], h.value[0..session_hdr_len]);
                }
            }
            return .{ .status = 200, .body =
            \\{"choices":[{"index":0,"finish_reason":"tool_calls","message":{"role":"assistant","content":null,
            \\ "tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{\"command\":\"true\"}"}}]}}],
            \\ "usage":{"prompt_tokens":10,"completion_tokens":2}}
            };
        }
    };
    var ctx: u8 = 0;
    var env = EnvMap.init(a);
    const m = try LitellmModel.init(a, .{
        .model_name = "gemini-4-hydrogen",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
        .prompt_cache_key = "thrifty-abc123",
    }, &env, .{ .transport = .{ .ctx = &ctx, .call = Cap.call } });
    var ib = exceptions.InterruptBuffer{};
    _ = try m.query(a, &.{}, &ib);
    try std.testing.expectEqualStrings("thrifty-abc123", Cap.session_hdr[0..Cap.session_hdr_len]);
}
