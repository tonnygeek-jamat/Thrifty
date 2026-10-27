//! CONTRATO unit:retry — clon exacto de minisweagent/models/utils/retry.py
//! (tenacity: stop_after_attempt desde MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT default 10,
//! wait_exponential(multiplier=1, min=4, max=60), reraise, abort_exceptions).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const retry = miniswe.models.retry;

test "waitSeconds: secuencia exponencial clampeada [4,4,4,8,16,32,60,60,...]" {
    const p = retry.Policy{};
    // tenacity wait_exponential: multiplier * 2^(n-1), clampeado a [min=4, max=60]
    const expected = [_]f64{ 4, 4, 4, 8, 16, 32, 60, 60, 60, 60 };
    for (expected, 1..) |e, n| {
        try std.testing.expectApproxEqAbs(e, retry.waitSeconds(p, n), 1e-9);
    }
}

test "policyFromEnv: default 10 intentos; MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT override" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var empty = try helpers.makeEnv(a, &[_][2][]const u8{});
    try std.testing.expectEqual(@as(u32, 10), retry.policyFromEnv(&empty).stop_after_attempt);
    var custom = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT", "3" }});
    try std.testing.expectEqual(@as(u32, 3), retry.policyFromEnv(&custom).stop_after_attempt);
    try std.testing.expect(retry.policyFromEnv(null).stop_after_attempt == 10);
}

fn notAbort(err: anyerror) bool {
    _ = &err;
    return false;
}

fn abort500(err: anyerror) bool {
    return err == error.AuthenticationError or err == error.NotFoundError;
}

test "RetryState: error abortivo corta de inmediato" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = a;
    var state = retry.RetryState{ .policy = .{} };
    const d = state.recordError(error.AuthenticationError, abort500);
    try std.testing.expect(d == .abort);
    try std.testing.expect(d.abort == error.AuthenticationError);
    // un solo intento consumido
    try std.testing.expectEqual(@as(u64, 1), state.attempt);
}

test "RetryState: reintenta con la espera de tenacity y se rinde al llegar al tope" {
    var state = retry.RetryState{ .policy = .{ .stop_after_attempt = 3 } };
    const d1 = state.recordError(error.RateLimitError, abort500);
    try std.testing.expect(d1 == .retry_wait_s);
    try std.testing.expectApproxEqAbs(@as(f64, 4), d1.retry_wait_s, 1e-9);
    const d2 = state.recordError(error.ApiError, abort500);
    try std.testing.expect(d2 == .retry_wait_s);
    try std.testing.expectApproxEqAbs(@as(f64, 4), d2.retry_wait_s, 1e-9);
    const d3 = state.recordError(error.ApiError, abort500);
    try std.testing.expect(d3 == .give_up);
    try std.testing.expect(d3.give_up == error.ApiError);
    try std.testing.expectEqual(@as(u64, 3), state.attempt);
}

test "RetryState: espera crece según la secuencia exponencial" {
    var state = retry.RetryState{ .policy = .{} };
    const w1 = state.recordError(error.ApiError, notAbort).retry_wait_s;
    const w2 = state.recordError(error.ApiError, notAbort).retry_wait_s;
    const w3 = state.recordError(error.ApiError, notAbort).retry_wait_s;
    const w4 = state.recordError(error.ApiError, notAbort).retry_wait_s;
    const w5 = state.recordError(error.ApiError, notAbort).retry_wait_s;
    const w6 = state.recordError(error.ApiError, notAbort).retry_wait_s;
    const w7 = state.recordError(error.ApiError, notAbort).retry_wait_s;
    try std.testing.expectApproxEqAbs(@as(f64, 4), w1, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4), w2, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4), w3, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 8), w4, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 16), w5, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 32), w6, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 60), w7, 1e-9);
}
