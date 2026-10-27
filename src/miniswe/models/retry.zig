//! Clon de minisweagent/models/utils/retry.py (tenacity).
const std = @import("std");
const EnvMap = std.process.Environ.Map;

pub const Policy = struct {
    stop_after_attempt: u32 = 10,
};

pub fn policyFromEnv(env: ?*EnvMap) Policy {
    if (env) |e| {
        if (e.get("MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT")) |v| {
            if (std.fmt.parseInt(u32, v, 10)) |n| {
                return .{ .stop_after_attempt = n };
            } else |_| {}
        }
    }
    return .{};
}

/// wait_exponential(multiplier=1, min=4, max=60): clamp(2^(n-1), 4, 60).
pub fn waitSeconds(_: Policy, attempt_number: u64) f64 {
    if (attempt_number == 0) return 4;
    const exp = std.math.pow(f64, 2, @as(f64, @floatFromInt(attempt_number)) - 1);
    return @min(60, @max(4, exp));
}

pub const Decision = union(enum) {
    abort: anyerror,
    retry_wait_s: f64,
    give_up: anyerror,
};

pub const RetryState = struct {
    policy: Policy,
    attempt: u64 = 0,

    pub fn recordError(self: *RetryState, err: anyerror, is_abort: *const fn (anyerror) bool) Decision {
        self.attempt += 1;
        if (is_abort(err)) return .{ .abort = err };
        if (self.attempt >= self.policy.stop_after_attempt) {
            return .{ .give_up = err };
        }
        return .{ .retry_wait_s = waitSeconds(self.policy, self.attempt) };
    }
};
