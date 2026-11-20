//! Capacidades por modelo (esfuerzo, imágenes, contexto).
//! VERBATIM de fx/src/core/config/model_capabilities.zig (archivo fx completo, tests in-file incluidos).
//! PLAN_CARCASA C3 (menús del cascarón).
//! Sin ediciones de código: los imports resuelven en el layout espejo.
const std = @import("std");
const types = @import("../shared/types.zig");
const model_provider = @import("model_provider.zig");

pub const ResolvedProviderOptions = struct {
    reasoning: ?types.ReasoningEffort = null,
    fast: bool = false,
    ultrafast: bool = false,
    parallel_tool_calls: ?bool = null,
    prompt_caching: bool = false,
    /// Borrowed gateway provider slugs in preference order. Empty leaves
    /// provider selection to the gateway. The backing memory must outlive
    /// request-body serialization.
    provider_order: []const []const u8 = &.{},
    /// Sends `provider_order` as the gateway's hard `only` restriction
    /// instead of its `order` preference.
    provider_strict: bool = false,
};

pub const ReasoningEffortOptions = struct {
    values: [types.ReasoningEffort.max_options]types.ReasoningEffort = undefined,
    len: usize = 0,

    pub fn fromSlice(source: []const types.ReasoningEffort) ReasoningEffortOptions {
        var result: ReasoningEffortOptions = .{};
        result.len = @min(source.len, result.values.len);
        for (source[0..result.len], 0..) |value, index| result.values[index] = value;
        return result;
    }

    pub fn slice(self: *const ReasoningEffortOptions) []const types.ReasoningEffort {
        return self.values[0..self.len];
    }
};

pub const ImageInputSupport = enum {
    unknown,
    non_native,
    native,
};

pub const GatewayMetadata = struct {
    supports_reasoning: bool = false,
    reasoning_efforts: ReasoningEffortOptions = .{},
    supports_fast_mode: bool = false,
    supports_ultrafast_mode: bool = false,
    supports_tool_use: bool = false,
    supports_vision: bool = false,
    supports_file_input: bool = false,
    supports_web_search: bool = false,
    supports_explicit_caching: bool = false,
    supports_implicit_caching: bool = false,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

pub const Capabilities = struct {
    supports_reasoning: bool = false,
    reasoning_efforts: ReasoningEffortOptions = .{},
    supports_fast_mode: bool = false,
    supports_ultrafast_mode: bool = false,
    intrinsic_fast: bool = false,
    supports_tool_use: bool = false,
    supports_vision: bool = false,
    supports_file_input: bool = false,
    image_input_support: ImageInputSupport = .unknown,
    supports_web_search: bool = false,
    supports_explicit_caching: bool = false,
    supports_implicit_caching: bool = false,
    parallel_tool_calls: ?bool = null,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

pub const ResolveError = error{Cancelled};

pub const Resolver = struct {
    ctx: *anyopaque,
    resolve_fn: *const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        model: []const u8,
    ) ResolveError!Capabilities,

    pub fn resolve(self: Resolver, arena: std.mem.Allocator, model: []const u8) ResolveError!Capabilities {
        return self.resolve_fn(self.ctx, arena, model);
    }
};

pub fn mergeCapabilities(capabilities_value: Capabilities, gateway_metadata: ?GatewayMetadata) Capabilities {
    var capabilities = capabilities_value;
    if (gateway_metadata) |metadata| {
        capabilities.supports_reasoning = metadata.supports_reasoning or metadata.reasoning_efforts.len > 0;
        capabilities.reasoning_efforts = metadata.reasoning_efforts;
        capabilities.supports_fast_mode = metadata.supports_fast_mode;
        capabilities.supports_ultrafast_mode = metadata.supports_ultrafast_mode;
        capabilities.supports_tool_use = metadata.supports_tool_use;
        capabilities.supports_vision = metadata.supports_vision;
        capabilities.supports_file_input = metadata.supports_file_input;
        capabilities.image_input_support = if (metadata.supports_vision and metadata.supports_file_input)
            .native
        else
            .non_native;
        capabilities.supports_web_search = metadata.supports_web_search;
        capabilities.supports_explicit_caching = metadata.supports_explicit_caching;
        capabilities.supports_implicit_caching = metadata.supports_implicit_caching;
        if (metadata.context_window) |window| capabilities.context_window = window;
        if (metadata.max_output_tokens) |tokens| capabilities.max_output_tokens = tokens;
    }
    return capabilities;
}

pub fn resolveCapabilities(model: []const u8, gateway_metadata: ?GatewayMetadata) Capabilities {
    return mergeCapabilities(capabilitiesForModel(model), gateway_metadata);
}

/// The models Maka's catalog lists with explicit reasoning levels. Matching is
/// by exact id or by trailing `/id`, so a provider prefix such as
/// `xai/grok-4.7` resolves to the same entry.
const known_models = [_]struct {
    id: []const u8,
    context_window: u32,
    efforts: []const []const u8,
}{
    .{ .id = "grok-4.3", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "grok-4.5", .context_window = 500_000, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "grok-4.6", .context_window = 500_000, .efforts = &.{ "low", "medium", "high", "xhigh" } },
    .{ .id = "grok-4.7", .context_window = 500_000, .efforts = &.{ "low", "medium", "high", "xhigh" } },
    .{ .id = "deepseek-flash", .context_window = 1_048_576, .efforts = &.{ "off", "low", "high", "max" } },
    .{ .id = "deepseek-v4-flash", .context_window = 1_048_576, .efforts = &.{ "off", "low", "high", "max" } },
    .{ .id = "deepseek-v4.1-flash", .context_window = 1_048_576, .efforts = &.{ "off", "low", "high", "max" } },
    .{ .id = "deepseek-v4.1-flash-1017", .context_window = 1_048_576, .efforts = &.{ "off", "low", "high", "max" } },
    .{ .id = "deepseek-v4-pro", .context_window = 1_048_576, .efforts = &.{ "off", "low", "high", "max" } },
    // Canonical ids served by the local cliproxy gateway. Personal aliases are
    // deliberately absent; only what the upstream catalog names.
    .{ .id = "claude-fable-5", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "claude-fable-5-1", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "claude-fable-5.1", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "claude-fable-5-2", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "claude-fable-5.2", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "claude-opus-5", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "claude-opus-5-5", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "claude-opus-5.5", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "claude-sonnet-5-5", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "claude-sonnet-5.5", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "claude-opus-4-6-thinking", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "max" } },
    .{ .id = "claude-opus-4.6-thinking", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "high", "max" } },
    .{ .id = "gpt-5.6-luna", .context_window = 1_050_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "gpt-5.6-terra", .context_window = 1_050_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "gpt-6-astra", .context_window = 1_050_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "gpt-6-luna", .context_window = 1_050_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "gpt-6-sol", .context_window = 1_050_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "gpt-6-terra", .context_window = 1_050_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "gpt-6.1-sol", .context_window = 1_050_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "gpt-6.1-terra", .context_window = 1_050_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "gpt-6.2-astra", .context_window = 1_050_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "gpt-6.2-sol", .context_window = 1_050_000, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "gemini-3.8-flash", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-3.8-flash-low", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-3.8-flash-medium", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-3.8-flash-high", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-3.8-flash-tiered", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-argon", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-argon-low", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-argon-medium", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-argon-high", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-hydrogen", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high", "extra" } },
    .{ .id = "gemini-4-hydrogen-low", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-hydrogen-medium", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-hydrogen-high", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-hydrogen-xhigh", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high", "extra" } },
    .{ .id = "gemini-4-hydrogen-tiered-high", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-hydrogen-tiered-xhigh", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high", "extra" } },
    .{ .id = "gemini-4-hydrogen-sonar", .context_window = 1_048_576, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "qwen3.8-max", .context_window = 1_000_000, .efforts = &.{ "low", "medium", "xhigh" } },
    .{ .id = "muse-spark-1.3", .context_window = 1_048_576, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh" } },
    .{ .id = "muse-wonder-1.0", .context_window = 1_048_576, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "muse-wonder-full-1.0", .context_window = 1_048_576, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "muse-wonder", .context_window = 1_048_576, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "muse-wonder-full", .context_window = 1_048_576, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
    .{ .id = "k3.1-pro", .context_window = 262_144, .efforts = &.{ "low", "high", "max" } },
    .{ .id = "k3.1-pro-highspeed", .context_window = 1_048_576, .efforts = &.{ "low", "high", "max" } },
};

fn isThinkingPresetOrDigits(tag: []const u8) bool {
    if (tag.len == 0) return false;
    const presets = [_][]const u8{ "minimal", "low", "medium", "high", "xhigh", "extra", "max", "none", "auto", "off" };
    for (presets) |p| {
        if (std.ascii.eqlIgnoreCase(tag, p)) return true;
    }
    for (tag) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn stripThinkingSuffix(model: []const u8) []const u8 {
    if (model.len < 3 or model[model.len - 1] != ')') return model;
    const open = std.mem.lastIndexOfScalar(u8, model, '(') orelse return model;
    const tag = model[open + 1 .. model.len - 1];
    if (!isThinkingPresetOrDigits(tag)) return model;
    return model[0..open];
}

fn indexOfIgnoreCaseAscii(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn isGeminiName(model: []const u8) bool {
    var bare = stripThinkingSuffix(model);
    if (std.mem.lastIndexOfScalar(u8, bare, '/')) |slash| bare = bare[slash + 1 ..];
    return indexOfIgnoreCaseAscii(bare, "gemini-") != null;
}

fn supportsGeminiWebSearch(model: []const u8) bool {
    var bare = stripThinkingSuffix(model);
    if (std.mem.lastIndexOfScalar(u8, bare, '/')) |slash| bare = bare[slash + 1 ..];
    const at = indexOfIgnoreCaseAscii(bare, "gemini-") orelse return false;
    const after = bare[at + "gemini-".len ..];
    var major: u32 = 0;
    var i: usize = 0;
    while (i < after.len and std.ascii.isDigit(after[i])) : (i += 1) {
        major = major *| 10 +| @as(u32, after[i] - '0');
    }
    if (i == 0) return false;
    return major >= 3;
}

fn knownModel(model: []const u8) ?@TypeOf(known_models[0]) {
    const bare = stripThinkingSuffix(model);
    for (known_models) |entry| {
        if (std.mem.eql(u8, bare, entry.id)) return entry;
        if (bare.len > entry.id.len and
            bare[bare.len - entry.id.len - 1] == '/' and
            std.mem.eql(u8, bare[bare.len - entry.id.len ..], entry.id))
        {
            return entry;
        }
    }
    return null;
}

fn startsWithIgnoreCaseAscii(haystack: []const u8, needle: []const u8) bool {
    return haystack.len >= needle.len and std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

/// True for real OpenAI / Codex models (implicit prefix KV caching), excluding
/// synthetic test doubles (`openai/fake*`) and open-weight `gpt-oss-*` models.
pub fn isOpenAIName(model: []const u8) bool {
    var bare = stripThinkingSuffix(model);
    if (std.mem.lastIndexOfScalar(u8, bare, '/')) |slash| bare = bare[slash + 1 ..];
    bare = std.mem.trim(u8, bare, " \t");
    if (bare.len == 0) return false;
    if (startsWithIgnoreCaseAscii(bare, "gpt-oss")) return false;
    if (startsWithIgnoreCaseAscii(bare, "gpt-") or startsWithIgnoreCaseAscii(bare, "codex-")) return true;
    for ([_][]const u8{ "o1", "o3", "o4" }) |tag| {
        if (std.ascii.eqlIgnoreCase(bare, tag)) return true;
        if (bare.len > tag.len and startsWithIgnoreCaseAscii(bare, tag) and bare[tag.len] == '-') return true;
    }
    return false;
}

pub fn isDeepSeekName(model: []const u8) bool {
    const trimmed = std.mem.trim(u8, stripThinkingSuffix(model), " \t");
    if (trimmed.len == 0) return false;
    if (std.mem.indexOfScalar(u8, trimmed, '/')) |slash| {
        return std.ascii.eqlIgnoreCase(trimmed[0..slash], "deepseek");
    }
    return startsWithIgnoreCaseAscii(trimmed, "deepseek-") or std.ascii.eqlIgnoreCase(trimmed, "deepseek");
}

pub fn capabilitiesForModel(model: []const u8) Capabilities {
    const bare = stripThinkingSuffix(model);
    var capabilities = Capabilities{
        .intrinsic_fast = std.mem.endsWith(u8, bare, "-fast"),
        .supports_implicit_caching = isGeminiName(bare) or isOpenAIName(bare) or isDeepSeekName(bare),
        .supports_web_search = supportsGeminiWebSearch(bare),
    };
    if (knownModel(bare)) |entry| {
        capabilities.context_window = entry.context_window;
        capabilities.supports_tool_use = true;
        var options: ReasoningEffortOptions = .{};
        for (entry.efforts) |name| {
            const effort = types.ReasoningEffort.parseDisplayLabel(name) orelse continue;
            if (options.len >= options.values.len) break;
            options.values[options.len] = effort;
            options.len += 1;
        }
        capabilities.reasoning_efforts = options;
        capabilities.supports_reasoning = options.len > 0;
    }
    return capabilities;
}

test "known models carry Maka's context windows and reasoning levels" {
    const grok = capabilitiesForModel("grok-4.7");
    try std.testing.expectEqual(@as(?u32, 500_000), grok.context_window);
    try std.testing.expectEqual(@as(usize, 4), grok.reasoning_efforts.len);
    try std.testing.expectEqualStrings("xhigh", grok.reasoning_efforts.values[3].displayLabel());

    const prefixed = capabilitiesForModel("xai/grok-4.6");
    try std.testing.expectEqual(@as(usize, 4), prefixed.reasoning_efforts.len);

    const deepseek = capabilitiesForModel("deepseek-v4-pro");
    try std.testing.expectEqual(@as(?u32, 1_048_576), deepseek.context_window);
    try std.testing.expectEqualStrings("off", deepseek.reasoning_efforts.values[0].displayLabel());
    try std.testing.expectEqualStrings("max", deepseek.reasoning_efforts.values[3].displayLabel());
    try std.testing.expect(deepseek.supports_implicit_caching);

    const kimi = capabilitiesForModel("k3.1-pro");
    try std.testing.expectEqual(@as(?u32, 262_144), kimi.context_window);
    try std.testing.expectEqual(@as(usize, 3), kimi.reasoning_efforts.len);
    try std.testing.expectEqualStrings("max", kimi.reasoning_efforts.values[2].displayLabel());

    const kimi_highspeed = capabilitiesForModel("k3.1-pro-highspeed");
    try std.testing.expectEqual(@as(?u32, 1_048_576), kimi_highspeed.context_window);
    try std.testing.expectEqual(@as(usize, 3), kimi_highspeed.reasoning_efforts.len);

    const hydrogen = capabilitiesForModel("gemini-4-hydrogen");
    try std.testing.expectEqual(@as(?u32, 1_048_576), hydrogen.context_window);
    try std.testing.expectEqual(@as(usize, 4), hydrogen.reasoning_efforts.len);
    try std.testing.expectEqualStrings("low", hydrogen.reasoning_efforts.values[0].displayLabel());
    try std.testing.expectEqualStrings("medium", hydrogen.reasoning_efforts.values[1].displayLabel());
    try std.testing.expectEqualStrings("high", hydrogen.reasoning_efforts.values[2].displayLabel());
    try std.testing.expectEqualStrings("extra", hydrogen.reasoning_efforts.values[3].displayLabel());
}

pub fn resolveForApp(comptime App: type, app: *App, model: []const u8) Capabilities {
    const generic = capabilitiesForModel(model);
    var capabilities = if (comptime @hasDecl(App, "resolvedModelCapabilities"))
        app.resolvedModelCapabilities(model)
    else
        generic;
    capabilities.intrinsic_fast = capabilities.intrinsic_fast or generic.intrinsic_fast;
    return capabilities;
}

// A catalog output limit that fills the whole context window cannot bound a real request, and
// omitting the limit lets some providers stop replies at a few thousand tokens.
const full_window_output_tokens: u32 = 32_768;
const full_window_output_divisor: u32 = 8;

/// Output tokens to request and reserve for one model call, or null to leave the limit unset.
pub fn requestOutputTokens(capabilities: Capabilities) ?u32 {
    const advertised = capabilities.max_output_tokens orelse return null;
    const window = capabilities.context_window orelse return advertised;
    if (advertised < window) return advertised;
    return @min(full_window_output_tokens, window / full_window_output_divisor);
}

test "request output limit bounds full-window catalog limits" {
    const cases = [_]struct {
        capabilities: Capabilities,
        expected: ?u32,
    }{
        .{ .capabilities = .{}, .expected = null },
        .{ .capabilities = .{ .max_output_tokens = 32_000 }, .expected = 32_000 },
        .{ .capabilities = .{ .context_window = 256_000 }, .expected = null },
        .{ .capabilities = .{ .context_window = 256_000, .max_output_tokens = 32_000 }, .expected = 32_000 },
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 1_000_000 }, .expected = 32_768 },
        .{ .capabilities = .{ .context_window = 131_072, .max_output_tokens = 131_072 }, .expected = 16_384 },
        .{ .capabilities = .{ .context_window = 128_000, .max_output_tokens = 256_000 }, .expected = 16_000 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, requestOutputTokens(case.capabilities));
    }
}

pub fn reasoningEffortSupported(capabilities: Capabilities, effort: types.ReasoningEffort) bool {
    if (effort.isDefault()) return true;
    for (capabilities.reasoning_efforts.slice()) |option| {
        if (option.eql(effort)) return true;
    }
    return false;
}

pub fn reasoningEffortIndex(capabilities: Capabilities, effort: types.ReasoningEffort) usize {
    if (effort.isDefault()) return 0;
    for (capabilities.reasoning_efforts.slice(), 0..) |option, i| {
        if (option.eql(effort)) return i + 1;
    }
    return 0;
}

pub fn reasoningEffortAtIndex(capabilities: Capabilities, index: usize) types.ReasoningEffort {
    if (index == 0 or capabilities.reasoning_efforts.len == 0) return .auto;
    return capabilities.reasoning_efforts.values[(index - 1) % capabilities.reasoning_efforts.len];
}

pub fn reasoningEffortLabelAtIndex(capabilities: *const Capabilities, index: usize) []const u8 {
    if (index == 0 or capabilities.reasoning_efforts.len == 0) return "default";
    return capabilities.reasoning_efforts.values[(index - 1) % capabilities.reasoning_efforts.len].displayLabel();
}

pub fn reasoningEffortOptionCount(capabilities: Capabilities) usize {
    return if (capabilities.reasoning_efforts.len == 0) 0 else capabilities.reasoning_efforts.len + 1;
}

pub fn resolveProviderOptionsForCapabilities(
    capabilities: Capabilities,
    effort: types.ReasoningEffort,
    fast_mode: bool,
) ResolvedProviderOptions {
    var resolved: ResolvedProviderOptions = .{
        .parallel_tool_calls = capabilities.parallel_tool_calls,
    };
    if (!effort.isDefault() and reasoningEffortSupported(capabilities, effort)) {
        resolved.reasoning = effort;
    }
    resolved.fast = fast_mode and capabilities.supports_fast_mode;
    return resolved;
}

/// Ultrafast is an explicit, catalog-verified OpenAI Gateway opt-in. Unlike Fast,
/// unsupported or unknown capabilities must not silently downgrade before sending.
pub fn resolveUltrafastProviderOptions(
    capabilities: Capabilities,
    provider: model_provider.ProviderId,
    model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool,
) error{UltrafastUnavailable}!ResolvedProviderOptions {
    var options = resolveProviderOptionsForCapabilities(capabilities, effort, fast_mode);
    if (!ultrafast_mode) return options;
    if (provider != .gateway or !std.mem.startsWith(u8, model, "openai/") or !capabilities.supports_ultrafast_mode) {
        return error.UltrafastUnavailable;
    }
    options.fast = false;
    options.ultrafast = true;
    return options;
}

test "Ultrafast requires explicit opt-in and verified OpenAI Gateway capability" {
    const caps = Capabilities{ .supports_fast_mode = true, .supports_ultrafast_mode = true };
    const normal = try resolveUltrafastProviderOptions(caps, .gateway, "openai/gpt-6-astra", .auto, true, false);
    try std.testing.expect(normal.fast and !normal.ultrafast);
    const ultra = try resolveUltrafastProviderOptions(caps, .gateway, "openai/gpt-6-astra", .auto, true, true);
    try std.testing.expect(ultra.ultrafast and !ultra.fast);
    try std.testing.expectError(error.UltrafastUnavailable, resolveUltrafastProviderOptions(.{}, .gateway, "openai/gpt-6-astra", .auto, false, true));
    try std.testing.expectError(error.UltrafastUnavailable, resolveUltrafastProviderOptions(caps, .codex, "openai/gpt-6-astra", .auto, false, true));
    try std.testing.expectError(error.UltrafastUnavailable, resolveUltrafastProviderOptions(caps, .gateway, "anthropic/model", .auto, false, true));
}

test "capabilities infer intrinsic fast identity but not controls from model IDs" {
    const models = [_]struct { id: []const u8, intrinsic_fast: bool }{
        .{ .id = "openai/gpt-5.6-sol", .intrinsic_fast = false },
        .{ .id = "anthropic/claude-opus-4.8", .intrinsic_fast = false },
        .{ .id = "zai/glm-5.2", .intrinsic_fast = false },
        .{ .id = "zai/glm-5.2-fast", .intrinsic_fast = true },
        .{ .id = "provider/breakfast", .intrinsic_fast = false },
    };
    for (models) |model| {
        const capabilities = capabilitiesForModel(model.id);
        try std.testing.expectEqual(@as(usize, 0), capabilities.reasoning_efforts.len);
        try std.testing.expect(!capabilities.supports_fast_mode);
        try std.testing.expectEqual(model.intrinsic_fast, capabilities.intrinsic_fast);
    }
}

test "resolveForApp adds intrinsic fast identity to provider capabilities" {
    const App = struct {
        pub fn resolvedModelCapabilities(_: *@This(), _: []const u8) Capabilities {
            return .{};
        }
    };
    var app = App{};

    try std.testing.expect(resolveForApp(App, &app, "provider/model-fast").intrinsic_fast);
    try std.testing.expect(!resolveForApp(App, &app, "provider/model-default").intrinsic_fast);
}

test "mergeCapabilities preserves provider controls and supplied fallback policy" {
    const efforts = [_]types.ReasoningEffort{
        types.ReasoningEffort.literal("future-tier"),
        types.ReasoningEffort.literal("high"),
    };
    const capabilities = mergeCapabilities(.{ .intrinsic_fast = true }, .{
        .reasoning_efforts = .fromSlice(&efforts),
        .supports_fast_mode = true,
        .supports_tool_use = true,
        .supports_vision = true,
        .supports_file_input = true,
        .supports_web_search = true,
        .supports_explicit_caching = true,
        .supports_implicit_caching = true,
        .context_window = 300_000,
        .max_output_tokens = 32_000,
    });

    try std.testing.expect(capabilities.supports_reasoning);
    try std.testing.expect(capabilities.intrinsic_fast);
    try std.testing.expectEqual(@as(usize, 2), capabilities.reasoning_efforts.len);
    try std.testing.expectEqualStrings("future-tier", capabilities.reasoning_efforts.values[0].label());
    try std.testing.expect(capabilities.supports_fast_mode);
    try std.testing.expect(capabilities.supports_tool_use);
    try std.testing.expect(capabilities.supports_vision);
    try std.testing.expect(capabilities.supports_file_input);
    try std.testing.expect(capabilities.supports_web_search);
    try std.testing.expect(capabilities.supports_explicit_caching);
    try std.testing.expect(capabilities.supports_implicit_caching);
    try std.testing.expectEqual(@as(?u32, 300_000), capabilities.context_window);
    try std.testing.expectEqual(@as(?u32, 32_000), capabilities.max_output_tokens);
}

test "image input support distinguishes unknown native and non native capability" {
    try std.testing.expectEqual(
        ImageInputSupport.unknown,
        capabilitiesForModel("provider/unknown").image_input_support,
    );

    const native = mergeCapabilities(.{}, .{
        .supports_vision = true,
        .supports_file_input = true,
    });
    try std.testing.expectEqual(ImageInputSupport.native, native.image_input_support);

    const non_native = mergeCapabilities(.{}, .{
        .supports_vision = true,
        .supports_file_input = false,
    });
    try std.testing.expectEqual(ImageInputSupport.non_native, non_native.image_input_support);
}

test "reasoning effort picker helpers prepend default and preserve Gateway order" {
    const efforts = [_]types.ReasoningEffort{
        types.ReasoningEffort.literal("future-tier"),
        types.ReasoningEffort.literal("high"),
    };
    const capabilities = Capabilities{ .reasoning_efforts = .fromSlice(&efforts) };

    try std.testing.expectEqual(@as(usize, 3), reasoningEffortOptionCount(capabilities));
    try std.testing.expect(reasoningEffortAtIndex(capabilities, 0).isDefault());
    try std.testing.expectEqualStrings("future-tier", reasoningEffortLabelAtIndex(&capabilities, 1));
    try std.testing.expectEqualStrings("high", reasoningEffortLabelAtIndex(&capabilities, 2));
    try std.testing.expectEqual(@as(usize, 1), reasoningEffortIndex(capabilities, types.ReasoningEffort.literal("future-tier")));
    try std.testing.expectEqual(@as(usize, 0), reasoningEffortIndex(capabilities, types.ReasoningEffort.literal("stale")));
}

test "request controls form a total fail-closed state machine" {
    const declared_efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("future-tier")};
    const selected = types.ReasoningEffort.literal("future-tier");
    const stale = types.ReasoningEffort.literal("stale");
    const cases = [_]struct {
        capabilities: Capabilities,
        effort: types.ReasoningEffort,
        fast_mode: bool,
        expected_effort: ?[]const u8,
        expected_fast: bool,
    }{
        .{ .capabilities = .{}, .effort = .auto, .fast_mode = false, .expected_effort = null, .expected_fast = false },
        .{ .capabilities = .{}, .effort = selected, .fast_mode = true, .expected_effort = null, .expected_fast = false },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts) }, .effort = .auto, .fast_mode = false, .expected_effort = null, .expected_fast = false },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts) }, .effort = selected, .fast_mode = false, .expected_effort = "future-tier", .expected_fast = false },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts) }, .effort = stale, .fast_mode = false, .expected_effort = null, .expected_fast = false },
        .{ .capabilities = .{ .supports_fast_mode = true }, .effort = .auto, .fast_mode = true, .expected_effort = null, .expected_fast = true },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts), .supports_fast_mode = true }, .effort = selected, .fast_mode = true, .expected_effort = "future-tier", .expected_fast = true },
    };

    for (cases) |case| {
        const resolved = resolveProviderOptionsForCapabilities(case.capabilities, case.effort, case.fast_mode);
        try std.testing.expectEqual(case.expected_fast, resolved.fast);
        if (case.expected_effort) |expected| {
            try std.testing.expectEqualStrings(expected, resolved.reasoning.?.label());
        } else {
            try std.testing.expect(resolved.reasoning == null);
        }
    }
}

test "request controls remain safe across repeated state transitions" {
    const declared_efforts = [_]types.ReasoningEffort{
        types.ReasoningEffort.literal("future-tier"),
        types.ReasoningEffort.literal("high"),
    };
    const states = [_]struct {
        capabilities: Capabilities,
        effort: types.ReasoningEffort,
        fast_mode: bool,
    }{
        .{ .capabilities = .{}, .effort = .auto, .fast_mode = false },
        .{ .capabilities = .{}, .effort = types.ReasoningEffort.literal("future-tier"), .fast_mode = true },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts) }, .effort = types.ReasoningEffort.literal("future-tier"), .fast_mode = true },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts), .supports_fast_mode = true }, .effort = types.ReasoningEffort.literal("high"), .fast_mode = true },
        .{ .capabilities = .{ .supports_fast_mode = true }, .effort = types.ReasoningEffort.literal("stale"), .fast_mode = false },
    };

    var transition: usize = 0;
    while (transition < 1_000) : (transition += 1) {
        const state = states[transition % states.len];
        const resolved = resolveProviderOptionsForCapabilities(state.capabilities, state.effort, state.fast_mode);
        if (resolved.reasoning) |effort| {
            try std.testing.expect(reasoningEffortSupported(state.capabilities, effort));
            try std.testing.expect(effort.eql(state.effort));
        }
        try std.testing.expect(!resolved.fast or (state.fast_mode and state.capabilities.supports_fast_mode));
    }
}

test "generic fallback capabilities contain no vendor policy" {
    const fallback = capabilitiesForModel("anthropic/claude-any");
    try std.testing.expect(fallback.context_window == null);
}

test "capabilitiesForModel strips cliproxy thinking suffix and sets Gemini cache/web flags" {
    const h = capabilitiesForModel("gemini-4-hydrogen(xhigh)");
    try std.testing.expectEqual(@as(?u32, 1_048_576), h.context_window);
    try std.testing.expect(h.supports_implicit_caching);
    try std.testing.expect(h.supports_web_search);
    try std.testing.expect(h.supports_reasoning);

    const g25 = capabilitiesForModel("gemini-2.5-flash");
    try std.testing.expect(g25.supports_implicit_caching);
    try std.testing.expect(!g25.supports_web_search);
}

test "capabilitiesForModel sets OpenAI/Codex implicit caching and efforts while excluding stubs" {
    const sol61 = capabilitiesForModel("gpt-6.1-sol(xhigh)");
    try std.testing.expectEqual(@as(?u32, 1_050_000), sol61.context_window);
    try std.testing.expect(sol61.supports_implicit_caching);
    try std.testing.expect(!sol61.supports_web_search);
    try std.testing.expect(sol61.supports_reasoning);
    try std.testing.expectEqual(@as(usize, 5), sol61.reasoning_efforts.len);
    try std.testing.expectEqualStrings("low", sol61.reasoning_efforts.values[0].label());
    try std.testing.expectEqualStrings("max", sol61.reasoning_efforts.values[4].label());

    const sol62 = capabilitiesForModel("gpt-6.2-sol(max)");
    try std.testing.expectEqual(@as(?u32, 1_050_000), sol62.context_window);
    try std.testing.expect(sol62.supports_implicit_caching);
    try std.testing.expectEqual(@as(usize, 5), sol62.reasoning_efforts.len);

    const astra62 = capabilitiesForModel("openai/gpt-6.2-astra(xhigh)");
    try std.testing.expectEqual(@as(?u32, 1_050_000), astra62.context_window);
    try std.testing.expect(astra62.supports_implicit_caching);
    try std.testing.expectEqual(@as(usize, 5), astra62.reasoning_efforts.len);

    const sol56 = capabilitiesForModel("gpt-5.6-sol");
    try std.testing.expect(sol56.supports_implicit_caching);
    try std.testing.expect(!sol56.supports_web_search);

    try std.testing.expect(!capabilitiesForModel("openai/fake").supports_implicit_caching);
    try std.testing.expect(!capabilitiesForModel("gpt-oss-120b-medium").supports_implicit_caching);
}
