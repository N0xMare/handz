const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");
const errors = @import("errors.zig");

pub const LONG_CONTEXT_ABOVE: u64 = 272_000;
pub const DEFAULT_SOFT_CAP_TOKENS: u64 = 256_000;
pub const MEGA_CONTEXT_SOFT_CAP_TOKENS: u64 = 400_000;

pub const RateTier = struct {
    input: f64,
    cached_input: f64,
    cache_write: f64,
    output: f64,
};

pub const ModelPricing = struct {
    standard: RateTier,
    long: ?RateTier = null,
    long_above: u64 = LONG_CONTEXT_ABOVE,
};

pub const ModelSpec = struct {
    model: []const u8,
    context_window: ?u64 = null,
    pricing: ?ModelPricing = null,
};

pub const HostModelSpec = struct {
    host_suffix: []const u8,
    model: []const u8,
    context_window: ?u64 = null,
    pricing: ?ModelPricing = null,
};

fn perMillion(inp: f64, cached: f64, write: f64, out: f64) RateTier {
    return .{
        .input = inp / 1e6,
        .cached_input = cached / 1e6,
        .cache_write = write / 1e6,
        .output = out / 1e6,
    };
}

fn flat(inp: f64, cached: f64, write: f64, out: f64) ModelPricing {
    return .{ .standard = perMillion(inp, cached, write, out) };
}

fn tiered(
    inp: f64,
    cached: f64,
    write: f64,
    out: f64,
    l_inp: f64,
    l_cached: f64,
    l_write: f64,
    l_out: f64,
    above: u64,
) ModelPricing {
    return .{
        .standard = perMillion(inp, cached, write, out),
        .long = perMillion(l_inp, l_cached, l_write, l_out),
        .long_above = above,
    };
}

/// Unified built-in model metadata table (context windows + tiered/flat pricing).
pub const BUILTIN_MODELS = [_]ModelSpec{
    .{ .model = "gpt-6.2-astra", .context_window = 1_050_000, .pricing = tiered(8, 0.40, 10, 40, 16, 0.80, 20, 60, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6.2-sol", .context_window = 1_050_000, .pricing = tiered(2, 0.10, 2.50, 10, 4, 0.20, 5, 15, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6.1-sol", .context_window = 500_000, .pricing = tiered(2, 0.10, 2.50, 10, 4, 0.20, 5, 15, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6.1-terra", .context_window = 1_050_000, .pricing = tiered(1, 0.05, 1.25, 5, 2, 0.10, 2.50, 7.50, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6-astra", .context_window = 272_000, .pricing = tiered(10, 1, 12.50, 50, 20, 2, 25, 75, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6-sol", .context_window = 272_000, .pricing = tiered(2, 0.20, 2.50, 10, 4, 0.40, 5, 15, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6-luna", .context_window = 272_000, .pricing = tiered(0.10, 0.01, 0.125, 0.50, 0.20, 0.02, 0.25, 0.75, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-5.6-sol", .context_window = 272_000, .pricing = tiered(4, 0.40, 5, 20, 8, 0.80, 10, 30, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-5.6-terra", .context_window = 272_000, .pricing = tiered(2, 0.20, 2.50, 12, 4, 0.40, 5, 18, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-5.6-luna", .context_window = 272_000, .pricing = tiered(0.20, 0.02, 0.25, 1.20, 0.40, 0.04, 0.50, 1.80, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-5.4", .context_window = 1_050_000, .pricing = tiered(2.50, 0.25, 2.50, 15.00, 5.00, 0.50, 5.00, 22.50, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-5.2", .context_window = 400_000, .pricing = flat(1.75, 0.175, 1.75, 14.00) },
    .{ .model = "gpt-5", .context_window = 400_000, .pricing = flat(1.25, 0.125, 1.25, 10.00) },
    .{ .model = "gpt-5-mini", .context_window = 400_000, .pricing = flat(0.25, 0.025, 0.25, 2.00) },
    .{ .model = "gpt-4.1", .context_window = 1_047_576, .pricing = flat(2.00, 0.50, 2.00, 8.00) },
    .{ .model = "o3", .context_window = 200_000, .pricing = flat(2.00, 0.50, 2.00, 8.00) },
    .{ .model = "o4-mini", .context_window = 200_000, .pricing = flat(1.10, 0.275, 1.10, 4.40) },
    .{ .model = "claude-fable-5-2", .context_window = 1_000_000, .pricing = flat(8, 0.20, 10, 40) },
    .{ .model = "claude-fable-5-1", .context_window = 1_000_000, .pricing = flat(10, 0.25, 12.50, 50) },
    .{ .model = "claude-fable-5", .context_window = 1_000_000, .pricing = flat(10, 1, 12.50, 50) },
    .{ .model = "claude-opus-5-5", .context_window = 1_000_000, .pricing = flat(4, 0.20, 5, 20) },
    .{ .model = "claude-opus-5", .context_window = 1_000_000, .pricing = flat(5, 0.50, 6.25, 25) },
    .{ .model = "claude-opus-4-8", .context_window = 1_000_000, .pricing = flat(5, 0.50, 6.25, 25) },
    .{ .model = "claude-opus-4-7", .context_window = 1_000_000, .pricing = flat(5, 0.50, 6.25, 25) },
    .{ .model = "claude-opus-4-6", .context_window = 1_000_000, .pricing = flat(5, 0.50, 6.25, 25) },
    .{ .model = "claude-sonnet-4-6", .context_window = 1_000_000, .pricing = flat(3, 0.30, 3.75, 15) },
    .{ .model = "claude-sonnet-5-5", .context_window = 1_000_000, .pricing = flat(2, 0.20, 2.50, 10) },
    .{ .model = "claude-sonnet-5", .context_window = 1_000_000, .pricing = flat(2, 0.20, 2.50, 10) },
    .{ .model = "claude-haiku-5-5", .context_window = 1_000_000, .pricing = tiered(0.10, 0.01, 0.125, 0.50, 0.50, 0.05, 0.625, 2.50, 100_000) },
    .{ .model = "claude-haiku-4-5", .context_window = 200_000, .pricing = flat(1, 0.10, 1.25, 5) },
    .{ .model = "claude-sonnet-4-5", .context_window = 200_000, .pricing = flat(3, 0.30, 3.75, 15) },
    .{ .model = "claude-opus-4-5", .context_window = 200_000, .pricing = flat(5, 0.50, 6.25, 25) },
    .{ .model = "gemini-4-neon", .context_window = 1_048_576, .pricing = flat(3.00, 0.15, 3.00, 15.00) },
    .{ .model = "gemini-4-hydrogen", .context_window = 1_048_576, .pricing = flat(1.50, 0.075, 1.50, 7.50) },
    .{ .model = "gemini-4-carbon", .context_window = 1_048_576, .pricing = flat(2.00, 0.10, 2.00, 10.00) },
    .{ .model = "gemini-4-argon", .context_window = 1_048_576, .pricing = flat(2.00, 0.10, 2.00, 10.00) },
    .{ .model = "gemini-3.8-flash", .context_window = 1_048_576 },
    .{ .model = "gemini-3.1-pro-preview", .context_window = 1_048_576 },
    .{ .model = "gemini-2.5-pro", .context_window = 1_048_576, .pricing = tiered(1.25, 0.125, 1.25, 10, 2.50, 0.25, 2.50, 15, 200_000) },
    .{ .model = "gemini-2.5-flash", .context_window = 1_048_576, .pricing = flat(0.30, 0.03, 0.30, 2.50) },
    .{ .model = "gemini-2.5-flash-lite", .pricing = flat(0.10, 0.01, 0.10, 0.40) },
    .{ .model = "deepseek-v4-pro", .context_window = 1_048_576, .pricing = flat(0.66, 0.022, 0.66, 1.98) },
    .{ .model = "deepseek-v4.1-flash", .context_window = 1_048_576, .pricing = flat(0.15, 0.003, 0.15, 0.60) },
    .{ .model = "deepseek-v4-flash", .context_window = 1_048_576, .pricing = flat(0.15, 0.003, 0.15, 0.60) },
    .{ .model = "deepseek-chat", .context_window = 128_000, .pricing = flat(0.28, 0.028, 0.28, 0.42) },
    .{ .model = "deepseek-reasoner", .context_window = 128_000, .pricing = flat(0.28, 0.028, 0.28, 0.42) },
    .{ .model = "kimi-k3.1-pro", .context_window = 1_048_576, .pricing = flat(2.00, 0.20, 2.00, 10.00) },
    .{ .model = "kimi-k3", .context_window = 1_048_576, .pricing = flat(2.00, 0.20, 3.00, 10.00) },
    .{ .model = "kimi-k2.7-code", .context_window = 262_144, .pricing = flat(0.60, 0.10, 0.60, 3.50) },
    .{ .model = "kimi-k2.6", .context_window = 262_144, .pricing = flat(0.60, 0.10, 0.60, 3.00) },
    .{ .model = "qwen4-max", .context_window = 1_000_000 },
    .{ .model = "qwen4-35b-a3b", .context_window = 262_144 },
    .{ .model = "qwen3.8-max", .context_window = 1_000_000, .pricing = flat(2.00, 0.25, 2.50, 6.00) },
    .{ .model = "qwen3.8-flash", .context_window = 1_000_000, .pricing = flat(0.15, 0.016, 0.20, 0.47) },
    .{ .model = "qwen-3.8-27b", .context_window = 262_144 },
    .{ .model = "glm-5.3", .context_window = 1_048_576, .pricing = flat(1.40, 0.26, 1.40, 4.40) },
    .{ .model = "glm-5.3-flash", .context_window = 1_048_576 },
    .{ .model = "glm-5", .context_window = 200_000, .pricing = flat(1.00, 0.20, 1.00, 3.20) },
    .{ .model = "glm-4.7", .context_window = 200_000, .pricing = flat(0.60, 0.11, 0.60, 2.20) },
    .{ .model = "minimax-m3", .context_window = 1_000_000, .pricing = tiered(0.30, 0.06, 0.30, 1.20, 0.60, 0.12, 0.60, 2.40, 512_000) },
    .{ .model = "minimax-m3.1-flash", .context_window = 1_048_576, .pricing = flat(0.15, 0.015, 0.15, 0.60) },
    .{ .model = "mistral-large-4", .context_window = 1_048_576, .pricing = flat(0.70, 0.07, 0.70, 2.10) },
    .{ .model = "mistral-large-4-0", .context_window = 1_048_576 },
    .{ .model = "devstral-2512", .context_window = 262_144 },
    .{ .model = "gpt-oss-120b", .context_window = 131_072, .pricing = flat(0.15, 0.075, 0.15, 0.60) },
    .{ .model = "grok-4.7", .context_window = 500_000, .pricing = tiered(2.00, 0.50, 2.00, 6.00, 4.00, 1.00, 4.00, 12.00, 200_000) },
    .{ .model = "grok-4.6", .context_window = 500_000 },
    .{ .model = "grok-4.5", .context_window = 500_000 },
    .{ .model = "grok-4", .context_window = 256_000, .pricing = flat(3.00, 0.75, 3.00, 15.00) },
};

/// Host-specific context window and pricing overrides for open-weight models served on
/// heterogeneous silicon/stacks where the same model slug carries different limits or billing rules.
pub const HOST_MODELS = [_]HostModelSpec{
    .{
        .host_suffix = "cerebras.ai",
        .model = "gpt-oss-120b",
        .context_window = 131_072,
        .pricing = flat(0.35, 0.35, 0.35, 0.75),
    },
    .{
        .host_suffix = "cerebras.ai",
        .model = "qwen-3.8-27b",
        .context_window = 131_072,
        .pricing = flat(0.99, 0.99, 0.99, 1.49),
    },
};

/// Strips `@account`, `provider/`, `:tag`, and gateway prefixes (`gw-gpt-6-astra` -> `gpt-6-astra`).
pub fn baseModel(model: []const u8) []const u8 {
    const no_at = if (std.mem.indexOfScalar(u8, model, '@')) |i| model[0..i] else model;
    const after_slash = if (std.mem.lastIndexOfScalar(u8, no_at, '/')) |i| no_at[i + 1 ..] else no_at;
    const slug = if (std.mem.indexOfScalar(u8, after_slash, ':')) |i| after_slash[0..i] else after_slash;

    if (lookupModelExact(slug) != null) return slug;

    const families = [_][]const u8{
        "claude-",
        "gemini-",
        "deepseek-",
        "kimi-",
        "qwen",
        "glm-",
        "minimax-",
        "grok-",
    };
    for (families) |fam| {
        if (json_util.indexOfIgnoreCase(slug, fam)) |idx| {
            return slug[idx..];
        }
    }

    var best: ?[]const u8 = null;
    for (BUILTIN_MODELS) |entry| {
        if (slug.len > entry.model.len + 1 and
            slug[slug.len - entry.model.len - 1] == '-' and
            std.ascii.eqlIgnoreCase(slug[slug.len - entry.model.len ..], entry.model))
        {
            if (best == null or entry.model.len > best.?.len) {
                best = entry.model;
            }
        }
    }
    return best orelse slug;
}

fn lookupModelExact(name: []const u8) ?ModelSpec {
    for (BUILTIN_MODELS) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.model, name)) return entry;
    }
    if (json_util.startsWithIgnoreCase(name, "claude-") and
        name.len <= 128 and
        std.mem.indexOfScalar(u8, name, '.') != null)
    {
        var buf: [128]u8 = undefined;
        for (name, 0..) |ch, i| {
            buf[i] = if (ch == '.') '-' else ch;
        }
        const normalized = buf[0..name.len];
        for (BUILTIN_MODELS) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.model, normalized)) return entry;
        }
    }
    return null;
}

fn hostMatchesSuffix(host: []const u8, suffix: []const u8) bool {
    if (host.len < suffix.len or suffix.len == 0) return false;
    if (!std.ascii.eqlIgnoreCase(host[host.len - suffix.len ..], suffix)) return false;
    return host.len == suffix.len or host[host.len - suffix.len - 1] == '.';
}

/// Resolves unified model metadata (`context_window` and `pricing`) combining `BUILTIN_MODELS`
/// with any `(host, model)` override from `HOST_MODELS`.
pub fn lookupModelForHost(api_base: []const u8, model: []const u8) ModelSpec {
    const bm = baseModel(model);
    var spec: ModelSpec = lookupModelExact(model) orelse
        lookupModelExact(bm) orelse
        .{ .model = bm };

    if (api_base.len > 0) {
        const host = errors.urlHost(api_base);
        if (host.len > 0) {
            for (HOST_MODELS) |entry| {
                if (hostMatchesSuffix(host, entry.host_suffix) and
                    (std.ascii.eqlIgnoreCase(entry.model, model) or std.ascii.eqlIgnoreCase(entry.model, bm)))
                {
                    if (entry.context_window) |cw| spec.context_window = cw;
                    if (entry.pricing) |p| spec.pricing = p;
                    break;
                }
            }
        }
    }
    return spec;
}

pub fn lookupPricing(model: []const u8) ?ModelPricing {
    return lookupModelForHost("", model).pricing;
}

pub fn lookupPricingForHost(api_base: []const u8, model: []const u8) ?ModelPricing {
    return lookupModelForHost(api_base, model).pricing;
}

pub fn lookupContextWindow(model: []const u8) ?u64 {
    return lookupModelForHost("", model).context_window;
}

pub fn lookupContextWindowForHost(api_base: []const u8, model: []const u8) ?u64 {
    return lookupModelForHost(api_base, model).context_window;
}

/// Unified 3-rule compaction trigger derivation:
/// 0. Explicit `explicit_threshold` overrides everything (clamped >= 1).
/// 1. Pricing cliff: if tiered pricing has `long != null` and `long_above > 0`, cap ceiling at `long_above`.
/// 2. Flat-priced mega-context soft cap: cap ceiling at 400k for Claude/Gemini-4, 256k otherwise.
/// 3. Headroom: subtract `max(min(reserve_tokens, ceiling / 4), ceiling / 10)` from ceiling (clamped >= 1).
pub fn effectiveCompactionThreshold(
    api_base: []const u8,
    model: []const u8,
    explicit_window: ?u64,
    explicit_threshold: ?u64,
    reserve_tokens: u64,
) u64 {
    return effectiveCompactionThresholdWithPricing(
        api_base,
        model,
        explicit_window,
        explicit_threshold,
        reserve_tokens,
        null,
    );
}

/// Unified 3-rule compaction trigger derivation taking an optional configured `pricing_override`.
pub fn effectiveCompactionThresholdWithPricing(
    api_base: []const u8,
    model: []const u8,
    explicit_window: ?u64,
    explicit_threshold: ?u64,
    reserve_tokens: u64,
    pricing_override: ?ModelPricing,
) u64 {
    if (explicit_threshold) |et| {
        return @max(@as(u64, 1), et);
    }

    const window = explicit_window orelse lookupContextWindowForHost(api_base, model);
    const pricing = pricing_override orelse lookupPricingForHost(api_base, model);

    var ceiling: u64 = window orelse DEFAULT_SOFT_CAP_TOKENS;

    // Rule 1: Pricing cliff
    if (pricing) |p| {
        if (p.long != null and p.long_above > 0) {
            ceiling = @min(ceiling, p.long_above);
        }
    }

    // Rule 2: Mega-context soft cap when flat-priced
    if (pricing == null or pricing.?.long == null) {
        const bm = baseModel(model);
        if (json_util.startsWithIgnoreCase(bm, "claude-") or json_util.startsWithIgnoreCase(bm, "gemini-4")) {
            ceiling = @min(ceiling, MEGA_CONTEXT_SOFT_CAP_TOKENS);
        } else {
            ceiling = @min(ceiling, DEFAULT_SOFT_CAP_TOKENS);
        }
    }

    // Rule 3: Headroom
    const headroom = @max(@min(reserve_tokens, ceiling / 4), ceiling / 10);
    return @max(@as(u64, 1), ceiling -| headroom);
}

/// Bounds retained recent-context token budget to at most one-third of the compaction trigger.
pub fn effectiveKeepRecent(keep_recent_tokens: u64, trigger: u64) u64 {
    return @min(keep_recent_tokens, trigger / 3);
}

pub const AccountMapping = struct {
    prefix: []const u8,
    account: []const u8,
};

/// Maps `gw-gpt-6-astra` -> `gw/gpt-6-astra@team-a` when `accounts` has `{"gw-": "team-a"}`.
pub fn deployment(allocator: Allocator, model: []const u8, accounts: []const AccountMapping) ![]u8 {
    for (accounts) |acc| {
        if (acc.prefix.len > 0 and acc.account.len > 0 and
            std.mem.startsWith(u8, model, acc.prefix) and
            model.len > acc.prefix.len)
        {
            const trimmed_prefix = std.mem.trimEnd(u8, acc.prefix, "-");
            return std.fmt.allocPrint(allocator, "{s}/{s}@{s}", .{
                trimmed_prefix,
                model[acc.prefix.len..],
                acc.account,
            });
        }
    }
    return allocator.dupe(u8, model);
}

pub const Usage = struct {
    input_tokens: u64 = 0,
    cached_tokens: ?u64 = null,
    cache_write_tokens: u64 = 0,
    output_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
    reported_cost_usd: ?f64 = null,

    pub fn cachedTokensOrZero(self: Usage) u64 {
        return self.cached_tokens orelse 0;
    }
};

pub const StatusLineOpts = struct {
    context_window: ?u64 = null,
    start_turn: u64 = 0,
    max_turns: ?u64 = null,
    max_turns_explicit: bool = false,
    max_cost_usd: ?f64 = null,
};

pub const Meta = struct {
    turn: u64 = 0,
    t0_ms: i64 = 0,
    model_calls: u64 = 0,
    input_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    output_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
    cost_usd: f64 = 0.0,
    cost_known: bool = true,
    last_context_tokens: u64 = 0,
    last_cached_tokens: ?u64 = null,
    model_latency_s: f64 = 0.0,
    throttle_waits: u64 = 0,
    throttle_wait_s: f64 = 0.0,
    tool_calls: u64 = 0,
    bash_calls: u64 = 0,
    transcript_edits: u64 = 0,

    pub fn account(
        self: *Meta,
        usage: Usage,
        model: []const u8,
        pricing_override: ?ModelPricing,
        latency_s: f64,
    ) ?f64 {
        return self.accountForHost(usage, "", model, pricing_override, latency_s);
    }

    /// Cost accounting precedence:
    /// 1. Explicit `pricing_override` (from `config.json`)
    /// 2. Server-reported `usage.reported_cost_usd` (e.g. OpenRouter exact billed cost)
    /// 3. `(host, model)` override table (`HOST_MODELS`), falling back to slug `BUILTIN_MODELS`
    fn isValidRates(r: RateTier) bool {
        return std.math.isFinite(r.input) and r.input >= 0.0 and
            std.math.isFinite(r.cached_input) and r.cached_input >= 0.0 and
            std.math.isFinite(r.cache_write) and r.cache_write >= 0.0 and
            std.math.isFinite(r.output) and r.output >= 0.0;
    }

    fn isValidPricing(p: ModelPricing) bool {
        if (!isValidRates(p.standard)) return false;
        if (p.long) |l| if (!isValidRates(l)) return false;
        return true;
    }

    pub fn accountForHost(
        self: *Meta,
        usage: Usage,
        api_base: []const u8,
        model: []const u8,
        pricing_override: ?ModelPricing,
        latency_s: f64,
    ) ?f64 {
        var cost: f64 = 0.0;
        var has_cost = false;
        if (pricing_override) |p| {
            if (isValidPricing(p)) {
                const c = computeTieredCost(usage, p);
                if (std.math.isFinite(c) and c >= 0.0) {
                    cost = c;
                    has_cost = true;
                } else {
                    self.cost_known = false;
                }
            } else {
                self.cost_known = false;
            }
        } else if (usage.reported_cost_usd) |rc| {
            if (std.math.isFinite(rc) and rc >= 0.0) {
                cost = rc;
                has_cost = true;
            } else if (lookupPricingForHost(api_base, model)) |p| {
                const c = computeTieredCost(usage, p);
                if (std.math.isFinite(c) and c >= 0.0) {
                    cost = c;
                    has_cost = true;
                } else {
                    self.cost_known = false;
                }
            } else {
                self.cost_known = false;
            }
        } else if (lookupPricingForHost(api_base, model)) |p| {
            const c = computeTieredCost(usage, p);
            if (std.math.isFinite(c) and c >= 0.0) {
                cost = c;
                has_cost = true;
            } else {
                self.cost_known = false;
            }
        } else {
            self.cost_known = false;
        }

        self.model_calls +|= 1;
        self.input_tokens +|= usage.input_tokens;
        self.cached_tokens +|= usage.cachedTokensOrZero();
        self.cache_write_tokens +|= usage.cache_write_tokens;
        self.output_tokens +|= usage.output_tokens;
        self.reasoning_tokens +|= usage.reasoning_tokens;
        if (has_cost) {
            const next_cost = round6(self.cost_usd + cost);
            if (std.math.isFinite(next_cost) and next_cost >= self.cost_usd) {
                self.cost_usd = next_cost;
            }
        }
        self.last_context_tokens = usage.input_tokens;
        self.last_cached_tokens = usage.cached_tokens;
        if (std.math.isFinite(latency_s) and latency_s >= 0.0) {
            const next_lat = round1(self.model_latency_s + latency_s);
            if (std.math.isFinite(next_lat)) self.model_latency_s = next_lat;
        }
        return if (has_cost) round6(cost) else null;
    }

    fn computeTieredCost(usage: Usage, p: ModelPricing) f64 {
        const tier = if (p.long != null and usage.input_tokens > p.long_above) p.long.? else p.standard;
        const cached = usage.cachedTokensOrZero();
        const non_plain = cached +| usage.cache_write_tokens;
        const plain: u64 = if (usage.input_tokens > non_plain) usage.input_tokens - non_plain else 0;
        return @as(f64, @floatFromInt(plain)) * tier.input +
            @as(f64, @floatFromInt(cached)) * tier.cached_input +
            @as(f64, @floatFromInt(usage.cache_write_tokens)) * tier.cache_write +
            @as(f64, @floatFromInt(usage.output_tokens)) * tier.output;
    }

    pub fn formatStatusLine(self: Meta, allocator: Allocator, context_window: ?u64, now_ms: i64) ![]u8 {
        return self.formatStatusLineWithOpts(allocator, .{ .context_window = context_window }, now_ms);
    }

    pub fn formatStatusLineWithOpts(
        self: Meta,
        allocator: Allocator,
        opts: StatusLineOpts,
        now_ms: i64,
    ) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        // Turn section
        const show_cap = if (opts.max_turns) |mt| (opts.max_turns_explicit or mt < 1000) else false;
        if (show_cap) {
            const mt = opts.max_turns.?;
            if (opts.start_turn == 0) {
                try out.print(allocator, "[harness] turn {d}/{d}", .{ self.turn, mt });
            } else {
                try out.print(allocator, "[harness] turn {d} ({d}/{d} this run)", .{
                    self.turn,
                    self.turn -| opts.start_turn,
                    mt,
                });
            }
        } else {
            try out.print(allocator, "[harness] turn {d}", .{self.turn});
        }

        // Context section
        var ctx_buf: [32]u8 = undefined;
        const ctx_s = formatCommas(&ctx_buf, self.last_context_tokens);
        try out.print(allocator, " | context {s}", .{ctx_s});
        if (opts.context_window) |w| {
            var win_buf: [32]u8 = undefined;
            const win_s = formatCommas(&win_buf, w);
            try out.print(allocator, " / {s}", .{win_s});
        }
        if (self.last_cached_tokens) |c| {
            if (self.last_context_tokens > 0) {
                const pct = @min(@as(u64, 100), (c *| 100) / self.last_context_tokens);
                try out.print(allocator, " ({d}% cached)", .{pct});
            }
        }

        // Totals section
        var in_buf: [32]u8 = undefined;
        var out_buf: [32]u8 = undefined;
        const in_s = formatCommas(&in_buf, self.input_tokens);
        const out_s = formatCommas(&out_buf, self.output_tokens);
        try out.print(allocator, " | total in {s} out {s}", .{ in_s, out_s });

        // Cost section
        if (self.cost_known) {
            var cost_val_buf: [32]u8 = undefined;
            const cost_s = json_util.formatFixed(&cost_val_buf, self.cost_usd, 2);
            try out.print(allocator, " | ${s}", .{cost_s});
            if (opts.max_cost_usd) |mc| {
                if (std.math.isFinite(mc) and mc > 0.0) {
                    var max_cost_buf: [32]u8 = undefined;
                    const max_cost_s = json_util.formatFixed(&max_cost_buf, mc, 2);
                    try out.print(allocator, "/${s}", .{max_cost_s});
                }
            }
        }

        // Elapsed section
        var elapsed_buf: [32]u8 = undefined;
        const elapsed_ms: f64 = @floatFromInt(@max(@as(i64, 0), now_ms - self.t0_ms));
        const elapsed_min = elapsed_ms / 60000.0;
        const elapsed_s = json_util.formatFixed(&elapsed_buf, elapsed_min, 1);
        try out.print(allocator, " | {s} min", .{elapsed_s});

        return out.toOwnedSlice(allocator);
    }
};

pub fn round6(v: f64) f64 {
    return @round(v * 1e6) / 1e6;
}

pub fn round1(v: f64) f64 {
    return @round(v * 10.0) / 10.0;
}

pub fn formatCommas(buf: []u8, value: u64) []const u8 {
    var raw: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&raw, "{d}", .{value}) catch return "0";
    var pos: usize = 0;
    for (digits, 0..) |ch, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) {
            if (pos < buf.len) {
                buf[pos] = ',';
                pos += 1;
            }
        }
        if (pos < buf.len) {
            buf[pos] = ch;
            pos += 1;
        }
    }
    return buf[0..pos];
}

test "meter pricing, baseModel, deployment, and budget-aware status lines" {
    const gpa = std.testing.allocator;

    try std.testing.expectEqualStrings("gpt-6-astra", baseModel("gw-gpt-6-astra"));
    try std.testing.expectEqualStrings("claude-opus-5-5", baseModel("my-gateway-claude-opus-5-5"));
    try std.testing.expectEqualStrings("deepseek-reasoner", baseModel("deepseek/deepseek-reasoner:free"));

    const dep = try deployment(gpa, "gw-gpt-6-astra", &.{.{ .prefix = "gw-", .account = "team-a" }});
    defer gpa.free(dep);
    try std.testing.expectEqualStrings("gw/gpt-6-astra@team-a", dep);

    var m = Meta{ .turn = 1, .t0_ms = 0 };
    const c = m.account(.{
        .input_tokens = 1000,
        .cached_tokens = 850,
        .cache_write_tokens = 50,
        .output_tokens = 40,
    }, "claude-opus-5-5", null, 1.2);
    try std.testing.expect(c != null);
    // (100*4 + 850*0.20 + 50*5 + 40*20) / 1e6 = 0.00162
    try std.testing.expectApproxEqAbs(@as(f64, 0.00162), c.?, 1e-9);
    try std.testing.expectEqual(@as(?u64, 850), m.last_cached_tokens);

    const line = try m.formatStatusLine(gpa, 1_000_000, 90_000);
    defer gpa.free(line);
    try std.testing.expectEqualStrings(
        "[harness] turn 1 | context 1,000 / 1,000,000 (85% cached) | total in 1,000 out 40 | $0.00 | 1.5 min",
        line,
    );

    // Unknown model marks cost_known = false, omits cost, and omits % cached when null
    var unk = Meta{ .turn = 2, .t0_ms = 0 };
    try std.testing.expect(unk.account(.{ .input_tokens = 500, .output_tokens = 10 }, "local-qwen4-35b-a3b", null, 0.1) == null);
    try std.testing.expect(!unk.cost_known);
    try std.testing.expectEqual(@as(?u64, null), unk.last_cached_tokens);
    const unk_line = try unk.formatStatusLineWithOpts(gpa, .{ .max_cost_usd = 5.0 }, 0);
    defer gpa.free(unk_line);
    try std.testing.expect(std.mem.indexOfScalar(u8, unk_line, '$') == null);
    try std.testing.expect(std.mem.indexOf(u8, unk_line, "cached") == null);

    // Explicit 0 cached_tokens displays (0% cached) to expose real cache busts
    var bust = Meta{ .turn = 3, .t0_ms = 0 };
    _ = bust.account(.{ .input_tokens = 4000, .cached_tokens = 0, .output_tokens = 20 }, "claude-opus-5-5", null, 0.5);
    const bust_line = try bust.formatStatusLine(gpa, 200_000, 60_000);
    defer gpa.free(bust_line);
    try std.testing.expect(std.mem.indexOf(u8, bust_line, "(0% cached)") != null);

    // Full budget-aware status line with turn cap + cost cap + per-turn cached %
    var budget = Meta{
        .turn = 18,
        .t0_ms = 0,
        .last_context_tokens = 18_240,
        .last_cached_tokens = 17_146,
        .input_tokens = 52_100,
        .output_tokens = 2_140,
        .cost_usd = 0.06,
        .cost_known = true,
    };
    const budget_line = try budget.formatStatusLineWithOpts(gpa, .{
        .context_window = 131_072,
        .max_turns = 20,
        .max_cost_usd = 1.0,
    }, 24_000);
    defer gpa.free(budget_line);
    try std.testing.expectEqualStrings(
        "[harness] turn 18/20 | context 18,240 / 131,072 (94% cached) | total in 52,100 out 2,140 | $0.06/$1.00 | 0.4 min",
        budget_line,
    );

    // Resumed session (`start_turn > 0`) shows per-run progress; default max_turns=1000 hidden unless explicit
    const resumed_line = try budget.formatStatusLineWithOpts(gpa, .{
        .start_turn = 10,
        .max_turns = 20,
    }, 24_000);
    defer gpa.free(resumed_line);
    try std.testing.expect(std.mem.startsWith(u8, resumed_line, "[harness] turn 18 (8/20 this run) | "));

    const hidden_cap = try budget.formatStatusLineWithOpts(gpa, .{
        .max_turns = 1000,
        .max_turns_explicit = false,
    }, 24_000);
    defer gpa.free(hidden_cap);
    try std.testing.expect(std.mem.startsWith(u8, hidden_cap, "[harness] turn 18 | "));

    const explicit_cap = try budget.formatStatusLineWithOpts(gpa, .{
        .max_turns = 1000,
        .max_turns_explicit = true,
    }, 24_000);
    defer gpa.free(explicit_cap);
    try std.testing.expect(std.mem.startsWith(u8, explicit_cap, "[harness] turn 18/1000 | "));

    // Non-positive or non-finite max_cost_usd is ignored in status line formatting
    for ([_]f64{ 0.0, -1.0, std.math.nan(f64), std.math.inf(f64) }) |bad_mc| {
        const bad_line = try budget.formatStatusLineWithOpts(gpa, .{
            .max_cost_usd = bad_mc,
        }, 24_000);
        defer gpa.free(bad_line);
        try std.testing.expect(std.mem.indexOf(u8, bad_line, "| $0.06 | ") != null);
        try std.testing.expect(std.mem.indexOf(u8, bad_line, "/$") == null);
    }

    // Negative clock skew clamps elapsed to 0.0 min
    var rich = Meta{
        .turn = 14,
        .t0_ms = 10_000,
        .last_context_tokens = 123_456,
        .input_tokens = 2_500_000,
        .output_tokens = 45_000,
        .cost_usd = 12.345,
        .cost_known = true,
    };
    const skew_line = try rich.formatStatusLine(gpa, null, 5_000);
    defer gpa.free(skew_line);
    try std.testing.expect(std.mem.endsWith(u8, skew_line, "| $12.35 | 0.0 min"));
}

test "host+model pricing disambiguates open-weight hosts and respects reported_cost_usd" {
    const sample = Usage{
        .input_tokens = 1_000_000,
        .cached_tokens = 500_000,
        .output_tokens = 1_000_000,
    };

    // Same model slug `gpt-oss-120b` bills differently on Cerebras vs Groq/default
    var cb = Meta{ .turn = 1, .t0_ms = 0 };
    const cb_cost = cb.accountForHost(sample, "https://api.cerebras.ai/v1", "gpt-oss-120b", null, 0.5).?;
    // Cerebras: 500k*0.35 + 500k*0.35 + 1M*0.75 = 1.10
    try std.testing.expectApproxEqAbs(@as(f64, 1.10), cb_cost, 1e-6);

    var groq = Meta{ .turn = 1, .t0_ms = 0 };
    const groq_cost = groq.accountForHost(sample, "https://api.groq.com/openai/v1", "gpt-oss-120b", null, 0.5).?;
    // Default/Groq: 500k*0.15 + 500k*0.075 + 1M*0.60 = 0.7125
    try std.testing.expectApproxEqAbs(@as(f64, 0.7125), groq_cost, 1e-6);

    // Server-reported cost (e.g. OpenRouter) wins over BUILTIN_MODELS, while explicit pricing_override wins over both
    var or_meta = Meta{ .turn = 1, .t0_ms = 0 };
    var reported = sample;
    reported.reported_cost_usd = 0.42;
    const or_cost = or_meta.accountForHost(reported, "https://openrouter.ai/api/v1", "gpt-oss-120b", null, 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.42), or_cost, 1e-6);

    var ov_meta = Meta{ .turn = 1, .t0_ms = 0 };
    const ov_cost = ov_meta.accountForHost(reported, "https://openrouter.ai/api/v1", "gpt-oss-120b", flat(1.0, 1.0, 1.0, 2.0), 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), ov_cost, 1e-6);

    // Unified lookupModelForHost returns both pricing and window
    const spec = lookupModelForHost("https://api.cerebras.ai/v1", "qwen-3.8-27b");
    try std.testing.expectEqual(@as(?u64, 131_072), spec.context_window);
    try std.testing.expect(spec.pricing != null);
    try std.testing.expectEqual(@as(?u64, 262_144), lookupContextWindow("devstral-2512"));
    try std.testing.expectEqual(@as(?u64, null), lookupContextWindow("gemini-2.5-flash-lite"));
    try std.testing.expect(lookupPricing("gemini-2.5-flash-lite") != null);
}

test "effectiveCompactionThreshold 3-rule derivation across all model families and overrides" {
    const reserve: u64 = 16_384;

    // Rule 1: Pricing cliffs
    try std.testing.expectEqual(@as(u64, 244_800), effectiveCompactionThreshold("", "gpt-6.2-sol", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 83_616), effectiveCompactionThreshold("", "claude-haiku-5-5", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 180_000), effectiveCompactionThreshold("", "gemini-2.5-pro", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 180_000), effectiveCompactionThreshold("", "grok-4.7", null, null, reserve));

    // Rule 2: Flat-priced mega-context soft caps (400k Claude/Gemini-4, 256k others)
    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "claude-opus-5-5", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "gemini-4-neon", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 230_400), effectiveCompactionThreshold("", "deepseek-v4-pro", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 114_688), effectiveCompactionThreshold("https://api.cerebras.ai/v1", "qwen-3.8-27b", null, null, reserve));

    // Rule 3: Small explicit context windows (32k, 16k)
    try std.testing.expectEqual(@as(u64, 24_576), effectiveCompactionThreshold("", "local-model", 32_768, null, reserve));
    try std.testing.expectEqual(@as(u64, 12_288), effectiveCompactionThreshold("", "local-model", 16_384, null, reserve));

    // Explicit threshold override wins verbatim (clamped >= 1)
    try std.testing.expectEqual(@as(u64, 50_000), effectiveCompactionThreshold("", "gpt-6.2-sol", null, 50_000, reserve));
    try std.testing.expectEqual(@as(u64, 1), effectiveCompactionThreshold("", "gpt-6.2-sol", null, 0, reserve));

    // Dotted Claude slugs (e.g. OpenRouter `anthropic/claude-*-4.6` / `5.5`) normalize `.` -> `-`
    try std.testing.expectEqual(@as(?u64, 1_000_000), lookupContextWindow("anthropic/claude-sonnet-4.6"));
    try std.testing.expect(lookupPricing("anthropic/claude-sonnet-4.6") != null);
    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "anthropic/claude-sonnet-4.6", null, null, reserve));

    try std.testing.expectEqual(@as(?u64, 1_000_000), lookupContextWindow("anthropic/claude-opus-5.5"));
    try std.testing.expect(lookupPricing("anthropic/claude-opus-5.5") != null);
    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "anthropic/claude-opus-5.5", null, null, reserve));

    try std.testing.expectEqual(@as(?u64, 1_000_000), lookupContextWindow("anthropic/claude-haiku-5.5"));
    try std.testing.expect(lookupPricing("anthropic/claude-haiku-5.5") != null);
    try std.testing.expectEqual(@as(u64, 83_616), effectiveCompactionThreshold("", "anthropic/claude-haiku-5.5", null, null, reserve));

    // effectiveKeepRecent caps at trigger / 3
    try std.testing.expectEqual(@as(u64, 20_000), effectiveKeepRecent(20_000, 114_688));
    try std.testing.expectEqual(@as(u64, 4_096), effectiveKeepRecent(20_000, 12_288));
}

test "model registry: OpenAI GPT-5/4.1/o-series, qwen4-35b-a3b, and host-scoped qwen-3.8-27b" {
    const reserve: u64 = 16_384;

    // qwen-3.8-27b: Cerebras host override vs self-hosted/local default
    const cb_qwen = lookupModelForHost("https://api.cerebras.ai/v1", "qwen-3.8-27b");
    try std.testing.expectEqual(@as(?u64, 131_072), cb_qwen.context_window);
    try std.testing.expect(cb_qwen.pricing != null);
    try std.testing.expectApproxEqAbs(@as(f64, 0.99 / 1e6), cb_qwen.pricing.?.standard.input, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 1.49 / 1e6), cb_qwen.pricing.?.standard.output, 1e-12);

    const local_qwen = lookupModelForHost("http://127.0.0.1:8080/v1", "qwen-3.8-27b");
    try std.testing.expectEqual(@as(?u64, 262_144), local_qwen.context_window);
    try std.testing.expect(local_qwen.pricing == null);

    var local_meta = Meta{ .turn = 1, .t0_ms = 0 };
    try std.testing.expect(local_meta.accountForHost(
        .{ .input_tokens = 1000, .output_tokens = 200 },
        "http://127.0.0.1:8080/v1",
        "qwen-3.8-27b",
        null,
        0.2,
    ) == null);
    try std.testing.expect(!local_meta.cost_known);

    // qwen4-35b-a3b: 262k window, no global pricing
    const q4 = lookupModelForHost("", "qwen4-35b-a3b");
    try std.testing.expectEqual(@as(?u64, 262_144), q4.context_window);
    try std.testing.expect(q4.pricing == null);
    try std.testing.expectEqual(@as(?u64, 262_144), lookupContextWindow("local-qwen4-35b-a3b"));

    // gpt-5, gpt-5.2, gpt-5-mini, gpt-4.1, o3, o4-mini
    try std.testing.expectEqual(@as(?u64, 400_000), lookupContextWindow("gpt-5"));
    try std.testing.expectEqual(@as(?u64, 400_000), lookupContextWindow("gpt-5.2"));
    try std.testing.expectEqual(@as(?u64, 400_000), lookupContextWindow("gpt-5-mini"));
    try std.testing.expectEqual(@as(?u64, 1_047_576), lookupContextWindow("gpt-4.1"));
    try std.testing.expectEqual(@as(?u64, 200_000), lookupContextWindow("o3"));
    try std.testing.expectEqual(@as(?u64, 200_000), lookupContextWindow("o4-mini"));

    var m_gpt5 = Meta{ .turn = 1, .t0_ms = 0 };
    const c_gpt5 = m_gpt5.account(.{
        .input_tokens = 1_000_000,
        .cached_tokens = 400_000,
        .output_tokens = 100_000,
    }, "gpt-5", null, 0.5).?;
    // (600k * 1.25 + 400k * 0.125 + 100k * 10.00) / 1e6 = 0.75 + 0.05 + 1.00 = 1.80
    try std.testing.expectApproxEqAbs(@as(f64, 1.80), c_gpt5, 1e-6);

    var m_o3 = Meta{ .turn = 1, .t0_ms = 0 };
    const c_o3 = m_o3.account(.{
        .input_tokens = 1_000_000,
        .cached_tokens = 500_000,
        .output_tokens = 250_000,
    }, "o3", null, 0.5).?;
    // (500k * 2.00 + 500k * 0.50 + 250k * 8.00) / 1e6 = 1.00 + 0.25 + 2.00 = 3.25
    try std.testing.expectApproxEqAbs(@as(f64, 3.25), c_o3, 1e-6);
    try std.testing.expectEqual(@as(u64, 180_000), effectiveCompactionThreshold("", "o3", null, null, reserve));

    // gpt-5.4: 1.05M window + tiered pricing at LONG_CONTEXT_ABOVE (272k)
    try std.testing.expectEqual(@as(?u64, 1_050_000), lookupContextWindow("gpt-5.4"));
    try std.testing.expectEqual(@as(u64, 244_800), effectiveCompactionThreshold("", "gpt-5.4", null, null, reserve));

    var m54_std = Meta{ .turn = 1, .t0_ms = 0 };
    const c54_std = m54_std.account(.{
        .input_tokens = 100_000,
        .cached_tokens = 50_000,
        .output_tokens = 10_000,
    }, "gpt-5.4", null, 0.5).?;
    // Standard tier: (50k * 2.50 + 50k * 0.25 + 10k * 15.00) / 1e6 = 0.2875
    try std.testing.expectApproxEqAbs(@as(f64, 0.2875), c54_std, 1e-6);

    var m54_long = Meta{ .turn = 1, .t0_ms = 0 };
    const c54_long = m54_long.account(.{
        .input_tokens = 300_000,
        .cached_tokens = 100_000,
        .output_tokens = 10_000,
    }, "gpt-5.4", null, 0.5).?;
    // Long tier (>272k): (200k * 5.00 + 100k * 0.50 + 10k * 22.50) / 1e6 = 1.275
    try std.testing.expectApproxEqAbs(@as(f64, 1.275), c54_long, 1e-6);
}

test "meter rejects negative/NaN/Inf costs & pricing, saturates u64 tokens, and honors pricing_override cliff" {
    // 1. Negative / NaN / Inf reported_cost_usd cannot lower cost_usd or turn it NaN
    var m = Meta{ .turn = 1, .t0_ms = 0 };
    _ = m.accountForHost(.{ .input_tokens = 1000, .output_tokens = 100, .reported_cost_usd = 0.50 }, "", "unknown-model", null, 0.2);
    try std.testing.expectApproxEqAbs(@as(f64, 0.50), m.cost_usd, 1e-9);

    try std.testing.expect(m.accountForHost(.{ .input_tokens = 1000, .output_tokens = 100, .reported_cost_usd = -10.0 }, "", "unknown-model", null, -1.0) == null);
    try std.testing.expectApproxEqAbs(@as(f64, 0.50), m.cost_usd, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), m.model_latency_s, 1e-9);

    try std.testing.expect(m.accountForHost(.{ .input_tokens = 1000, .output_tokens = 100, .reported_cost_usd = std.math.nan(f64) }, "", "unknown-model", null, std.math.nan(f64)) == null);
    try std.testing.expect(std.math.isFinite(m.cost_usd));
    try std.testing.expectApproxEqAbs(@as(f64, 0.50), m.cost_usd, 1e-9);

    // Invalid negative/NaN pricing_override is rejected cleanly
    const bad_pricing = ModelPricing{
        .standard = .{ .input = -1.0, .cached_input = 0.0, .cache_write = 0.0, .output = std.math.inf(f64) },
    };
    try std.testing.expect(m.accountForHost(.{ .input_tokens = 1000, .output_tokens = 100 }, "", "gpt-5", bad_pricing, 0.1) == null);
    try std.testing.expectApproxEqAbs(@as(f64, 0.50), m.cost_usd, 1e-9);

    // 2. Saturating u64 token addition never panics on maxInt(u64)
    var sat = Meta{ .input_tokens = std.math.maxInt(u64) - 5, .cached_tokens = std.math.maxInt(u64) - 2 };
    _ = sat.accountForHost(.{
        .input_tokens = 100,
        .cached_tokens = 50,
        .cache_write_tokens = std.math.maxInt(u64),
        .output_tokens = 10,
    }, "", "gpt-5", null, 0.1);
    try std.testing.expectEqual(std.math.maxInt(u64), sat.input_tokens);
    try std.testing.expectEqual(std.math.maxInt(u64), sat.cached_tokens);

    // 3. effectiveCompactionThresholdWithPricing honors custom tiered pricing_override.long_above
    const custom_tiered = ModelPricing{
        .standard = .{ .input = 1.0e-6, .cached_input = 0.1e-6, .cache_write = 1.0e-6, .output = 2.0e-6 },
        .long = .{ .input = 2.0e-6, .cached_input = 0.2e-6, .cache_write = 2.0e-6, .output = 4.0e-6 },
        .long_above = 100_000,
    };
    const thr = effectiveCompactionThresholdWithPricing("", "custom-1m-model", 1_000_000, null, 16_384, custom_tiered);
    // ceiling = min(1_000_000, 100_000) = 100_000; headroom = max(min(16_384, 25_000), 10_000) = 16_384 -> 83_616
    try std.testing.expectEqual(@as(u64, 83_616), thr);
}
