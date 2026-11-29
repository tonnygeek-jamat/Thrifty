//! Clon de minisweagent/exceptions.py: taxonomía de control de flujo del agente.
//! En Python son excepciones; aquí, errores Zig + InterruptBuffer con los
//! mensajes exit que acompañan al interrupt (equivalente de e.messages).
const std = @import("std");
const Value = std.json.Value;
const procrun = @import("procrun.zig");

/// exit_status de Python (atributo de clase de cada excepción).
pub const ExitStatus = enum {
    submitted,
    limits_exceeded,
    time_exceeded,
    repeated_format_error,
    user_interruption,
    user_new_task,
    user_rejection,
    format_error,
};

pub fn statusName(s: ExitStatus) []const u8 {
    return switch (s) {
        .submitted => "Submitted",
        .limits_exceeded => "LimitsExceeded",
        .time_exceeded => "TimeExceeded",
        .repeated_format_error => "RepeatedFormatError",
        .user_interruption => "UserInterruption",
        .user_new_task => "UserNewTask",
        .user_rejection => "UserRejection",
        .format_error => "FormatError",
    };
}

/// Mapea un error Zig de control de flujo a su exit_status (null si no lo es).
pub fn errorToStatus(err: anyerror) ?ExitStatus {
    return switch (err) {
        error.Submitted => .submitted,
        error.LimitsExceeded => .limits_exceeded,
        error.TimeExceeded => .time_exceeded,
        error.RepeatedFormatError => .repeated_format_error,
        error.UserInterruption => .user_interruption,
        error.UserNewTask => .user_new_task,
        error.UserRejection => .user_rejection,
        error.FormatError => .format_error,
        else => null,
    };
}

pub fn isInterruptAgentFlowError(err: anyerror) bool {
    return errorToStatus(err) != null;
}

/// LimitsExceeded y su subclase TimeExceeded.
pub fn isLimitsExceededError(err: anyerror) bool {
    return err == error.LimitsExceeded or err == error.TimeExceeded;
}

fn strVal(alloc: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error!Value {
    return .{ .string = try alloc.dupe(u8, s) };
}

/// Mensaje exit genérico: {"role":"exit","content":...,"extra":{exit_status,submission}}.
pub fn exitMessage(
    alloc: std.mem.Allocator,
    exit_status: []const u8,
    content: []const u8,
    submission: []const u8,
) std.mem.Allocator.Error!Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "exit_status", try strVal(alloc, exit_status));
    try extra.put(alloc, "submission", try strVal(alloc, submission));
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "exit" });
    try m.put(alloc, "content", try strVal(alloc, content));
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

/// Submitted: content y submission llevan la entrega.
pub fn submittedMessage(alloc: std.mem.Allocator, submission: []const u8) std.mem.Allocator.Error!Value {
    return exitMessage(alloc, "Submitted", submission, submission);
}

pub fn limitsExceededMessage(alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
    return exitMessage(alloc, "LimitsExceeded", "LimitsExceeded", "");
}

pub fn timeExceededMessage(alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
    return exitMessage(alloc, "TimeExceeded", "TimeExceeded", "");
}

pub fn repeatedFormatErrorMessage(alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
    return exitMessage(alloc, "RepeatedFormatError", "RepeatedFormatError", "");
}

/// handle_uncaught_exception: exit por excepción no capturada.
pub fn uncaughtExitMessage(
    alloc: std.mem.Allocator,
    type_name: []const u8,
    exception_str: []const u8,
    traceback: []const u8,
) std.mem.Allocator.Error!Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "exit_status", try strVal(alloc, type_name));
    try extra.put(alloc, "submission", try strVal(alloc, ""));
    try extra.put(alloc, "exception_str", try strVal(alloc, exception_str));
    try extra.put(alloc, "traceback", try strVal(alloc, traceback));
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "exit" });
    try m.put(alloc, "content", try strVal(alloc, exception_str));
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

/// Equivalente de e.messages del interrupt de Python.
pub const Interrupt = struct {
    err: anyerror,
    messages: []const Value,
};

/// Por qué se está reintentando (etiqueta del footer).
pub const RetryReason = enum(u8) {
    none = 0,
    http = 1,
    connection = 2,
    timeout = 3,
};

/// Estado del reintento en vuelo, publicado por el bucle del transporte y
/// leído por el hilo de render (la TUI pinta «⚠ reintentando n/max…» en vez
/// de un «Thinking» mudo). Atómico de punta a punta: el query escribe y la
/// UI lee sin lock.
pub const RetryStatus = struct {
    attempt: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    max: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Instante (ms del reloj real) en que termina la espera; 0 = sin espera
    /// en curso.
    wait_until_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    status: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    reason: std.atomic.Value(RetryReason) = std.atomic.Value(RetryReason).init(.none),

    pub fn publish(self: *RetryStatus, attempt: u32, max_attempts: u32, wait_until_ms: i64, status: u16, reason: RetryReason) void {
        self.attempt.store(attempt, .release);
        self.max.store(max_attempts, .release);
        self.wait_until_ms.store(wait_until_ms, .release);
        self.status.store(status, .release);
        self.reason.store(reason, .release);
    }

    pub fn clear(self: *RetryStatus) void {
        self.publish(0, 0, 0, 0, .none);
    }
};

/// Razonamiento en vivo del request en streaming (vista previa del
/// «Thinking»): el transporte publica los deltas de reasoning y el hilo de
/// render lee la cola. Solo se guarda la cola: la vista previa muestra las
/// últimas líneas. Lock de giro: las secciones críticas copian ≤ 4 KiB.
pub const ReasoningTap = struct {
    pub const capacity: usize = 4096;

    pub const Snapshot = struct {
        text: []const u8,
        /// Se descartó texto del inicio para conservar la cola.
        truncated: bool,
    };

    /// La UI lo enciende (vista previa activa): sin nadie mirando, el
    /// request no pide streaming y queda como siempre.
    listening: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    has_bytes: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    buf: [capacity]u8 = undefined,
    len: usize = 0,
    dropped: bool = false,

    pub fn setListening(self: *ReasoningTap, on: bool) void {
        self.listening.store(on, .release);
    }

    pub fn isListening(self: *const ReasoningTap) bool {
        return self.listening.load(.acquire);
    }

    pub fn hasData(self: *const ReasoningTap) bool {
        return self.has_bytes.load(.acquire);
    }

    fn lock(self: *ReasoningTap) void {
        while (self.busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn unlock(self: *ReasoningTap) void {
        self.busy.store(false, .release);
    }

    pub fn reset(self: *ReasoningTap) void {
        self.lock();
        defer self.unlock();
        self.len = 0;
        self.dropped = false;
        self.has_bytes.store(false, .release);
    }

    pub fn append(self: *ReasoningTap, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.lock();
        defer self.unlock();
        self.has_bytes.store(true, .release);
        if (bytes.len >= capacity) {
            @memcpy(self.buf[0..capacity], bytes[bytes.len - capacity ..]);
            self.len = capacity;
            self.dropped = true;
            return;
        }
        const overflow = (self.len + bytes.len) -| capacity;
        if (overflow > 0) {
            std.mem.copyForwards(u8, self.buf[0 .. self.len - overflow], self.buf[overflow..self.len]);
            self.len -= overflow;
            self.dropped = true;
        }
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    /// Copia la cola a `out`. Si se recortó, el texto arranca en el primer
    /// carácter completo (nunca a mitad de una secuencia UTF-8).
    pub fn snapshot(self: *ReasoningTap, out: *[capacity]u8) Snapshot {
        self.lock();
        const n = self.len;
        const truncated = self.dropped;
        @memcpy(out[0..n], self.buf[0..n]);
        self.unlock();
        var start: usize = 0;
        if (truncated) {
            while (start < n and (out[start] & 0xC0) == 0x80) start += 1;
        }
        return .{ .text = out[start..n], .truncated = truncated };
    }
};

pub const InterruptBuffer = struct {
    inner: ?Interrupt = null,
    /// Abort del usuario (Esc) en vuelo: la TUI la levanta desde su hilo y
    /// la leen el transporte HTTP y el ejecutor de comandos para cortar YA.
    abort: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Reintento en vuelo (politica-reintentos): lo publica el transporte,
    /// lo lee el footer.
    retry: RetryStatus = .{},
    /// Razonamiento en vivo (vista previa del «Thinking»): lo publica el
    /// transporte en streaming, lo lee la TUI.
    reasoning: ReasoningTap = .{},
    /// Texto de respuesta en vivo (`delta.content`): permite mostrar los
    /// tokens de la respuesta conforme llegan por SSE antes del cierre HTTP.
    content: ReasoningTap = .{},
    /// Progreso vivo del comando en curso (opcional): lo actualiza `procrun`
    /// mientras el proceso corre y lo lee la TUI para mostrar actividad real.
    command_progress: ?*procrun.LiveProgress = null,

    pub fn aborted(self: *const InterruptBuffer) bool {
        return self.abort.load(.acquire);
    }

    pub fn set(self: *const InterruptBuffer, i: Interrupt) void {
        // *const: los contratos pasan temporales '&InterruptBuffer{}' cuando
        // no esperan interrupt; el materializado vive en stack (escribible).
        @constCast(self).inner = i;
    }

    pub fn peek(self: *const InterruptBuffer) ?Interrupt {
        return self.inner;
    }

    pub fn take(self: *const InterruptBuffer) ?Interrupt {
        const i = self.inner;
        @constCast(self).inner = null;
        return i;
    }
};
