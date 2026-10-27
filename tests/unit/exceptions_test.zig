//! CONTRATO unit:exceptions — taxonomía exacta de minisweagent/exceptions.py
//! (InterruptAgentFlow, Submitted, LimitsExceeded, TimeExceeded, UserInterruption,
//! FormatError) + constructores de mensajes de salida.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;

test "nombres de exit_status exactos" {
    try std.testing.expectEqualStrings("Submitted", exceptions.statusName(.submitted));
    try std.testing.expectEqualStrings("LimitsExceeded", exceptions.statusName(.limits_exceeded));
    try std.testing.expectEqualStrings("TimeExceeded", exceptions.statusName(.time_exceeded));
    try std.testing.expectEqualStrings("RepeatedFormatError", exceptions.statusName(.repeated_format_error));
    try std.testing.expectEqualStrings("UserInterruption", exceptions.statusName(.user_interruption));
    try std.testing.expectEqualStrings("UserNewTask", exceptions.statusName(.user_new_task));
    try std.testing.expectEqualStrings("UserRejection", exceptions.statusName(.user_rejection));
    try std.testing.expectEqualStrings("FormatError", exceptions.statusName(.format_error));
}

test "errorToStatus mapea solo los errores de control de flujo" {
    try std.testing.expectEqual(exceptions.ExitStatus.submitted, exceptions.errorToStatus(error.Submitted).?);
    try std.testing.expectEqual(exceptions.ExitStatus.limits_exceeded, exceptions.errorToStatus(error.LimitsExceeded).?);
    try std.testing.expectEqual(exceptions.ExitStatus.time_exceeded, exceptions.errorToStatus(error.TimeExceeded).?);
    try std.testing.expectEqual(exceptions.ExitStatus.user_interruption, exceptions.errorToStatus(error.UserInterruption).?);
    try std.testing.expectEqual(exceptions.ExitStatus.user_new_task, exceptions.errorToStatus(error.UserNewTask).?);
    try std.testing.expectEqual(exceptions.ExitStatus.user_rejection, exceptions.errorToStatus(error.UserRejection).?);
    try std.testing.expectEqual(exceptions.ExitStatus.format_error, exceptions.errorToStatus(error.FormatError).?);
    try std.testing.expect(exceptions.errorToStatus(error.OutOfMemory) == null);
    try std.testing.expect(exceptions.errorToStatus(error.RuntimeErrorBoom) == null);
}

test "isInterruptAgentFlowError" {
    try std.testing.expect(exceptions.isInterruptAgentFlowError(error.Submitted));
    try std.testing.expect(exceptions.isInterruptAgentFlowError(error.LimitsExceeded));
    try std.testing.expect(exceptions.isInterruptAgentFlowError(error.TimeExceeded));
    try std.testing.expect(exceptions.isInterruptAgentFlowError(error.UserInterruption));
    try std.testing.expect(exceptions.isInterruptAgentFlowError(error.UserNewTask));
    try std.testing.expect(exceptions.isInterruptAgentFlowError(error.UserRejection));
    try std.testing.expect(exceptions.isInterruptAgentFlowError(error.FormatError));
    try std.testing.expect(!exceptions.isInterruptAgentFlowError(error.OutOfMemory));
    try std.testing.expect(!exceptions.isInterruptAgentFlowError(error.BrokenPipe));
}

test "isLimitsExceededError: LimitsExceeded y TimeExceeded (subclase)" {
    try std.testing.expect(exceptions.isLimitsExceededError(error.LimitsExceeded));
    try std.testing.expect(exceptions.isLimitsExceededError(error.TimeExceeded));
    try std.testing.expect(!exceptions.isLimitsExceededError(error.Submitted));
    try std.testing.expect(!exceptions.isLimitsExceededError(error.UserInterruption));
}

test "mensaje exit de Submitted: content y submission con la entrega" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try exceptions.submittedMessage(a, "Task completed successfully\n");
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"role":"exit","content":"Task completed successfully\n",
        \\ "extra":{"exit_status":"Submitted","submission":"Task completed successfully\n"}}
    ), m);
}

test "mensajes exit de límites: content = nombre del estado, submission vacía" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"role":"exit","content":"LimitsExceeded","extra":{"exit_status":"LimitsExceeded","submission":""}}
    ), try exceptions.limitsExceededMessage(a));
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"role":"exit","content":"TimeExceeded","extra":{"exit_status":"TimeExceeded","submission":""}}
    ), try exceptions.timeExceededMessage(a));
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"role":"exit","content":"RepeatedFormatError","extra":{"exit_status":"RepeatedFormatError","submission":""}}
    ), try exceptions.repeatedFormatErrorMessage(a));
}

test "mensaje exit de excepción no capturada (handle_uncaught_exception)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try exceptions.uncaughtExitMessage(a, "RuntimeError", "boom happened", "Traceback: ...");
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"role":"exit","content":"boom happened",
        \\ "extra":{"exit_status":"RuntimeError","submission":"","exception_str":"boom happened","traceback":"Traceback: ..."}}
    ), m);
}

test "InterruptBuffer: set / peek / take" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ib = exceptions.InterruptBuffer{};
    try std.testing.expect(ib.peek() == null);
    const msg = try helpers.parseJson(a, "{\"role\":\"exit\",\"content\":\"Submitted\"}");
    ib.set(.{ .err = error.Submitted, .messages = &[_]std.json.Value{msg} });
    const p1 = ib.peek().?;
    try std.testing.expect(p1.err == error.Submitted);
    const taken = ib.take().?;
    try std.testing.expect(taken.err == error.Submitted);
    try std.testing.expectEqual(@as(usize, 1), taken.messages.len);
    try helpers.expectJsonEq(msg, taken.messages[0]);
    // take vacía el buffer
    try std.testing.expect(ib.take() == null);
    try std.testing.expect(ib.peek() == null);
}
