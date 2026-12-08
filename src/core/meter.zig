const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");
const errors = @import("errors.zig");

pub const LONG_CONTEXT_ABOVE: u64 = 272_000;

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

const PricingEntry = struct {
    model: []const u8,
    pricing: ModelPricing,
};

/// Exact built-in pricing table matching FreeHand's `agent.py` `PRICING`.
pub const BUILTIN_PRICING = [_]PricingEntry{
    .{ .model = "gpt-6.2-astra", .pricing = tiered(8, 0.40, 10, 40, 16, 0.80, 20, 60, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6.2-sol", .pricing = tiered(2, 0.10, 2.50, 10, 4, 0.20, 5, 15, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6.1-sol", .pricing = tiered(2, 0.10, 2.50, 10, 4, 0.20, 5, 15, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6.1-terra", .pricing = tiered(1, 0.05, 1.25, 5, 2, 0.10, 2.50, 7.50, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6-astra", .pricing = tiered(10, 1, 12.50, 50, 20, 2, 25, 75, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6-sol", .pricing = tiered(2, 0.20, 2.50, 10, 4, 0.40, 5, 15, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-6-luna", .pricing = tiered(0.10, 0.01, 0.125, 0.50, 0.20, 0.02, 0.25, 0.75, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-5.6-sol", .pricing = tiered(4, 0.40, 5, 20, 8, 0.80, 10, 30, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-5.6-terra", .pricing = tiered(2, 0.20, 2.50, 12, 4, 0.40, 5, 18, LONG_CONTEXT_ABOVE) },
    .{ .model = "gpt-5.6-luna", .pricing = tiered(0.20, 0.02, 0.25, 1.20, 0.40, 0.04, 0.50, 1.80, LONG_CONTEXT_ABOVE) },
    .{ .model = "claude-fable-5-2", .pricing = flat(8, 0.20, 10, 40) },
    .{ .model = "claude-fable-5-1", .pricing = flat(10, 0.25, 12.50, 50) },
    .{ .model = "claude-fable-5", .pricing = flat(10, 1, 12.50, 50) },
    .{ .model = "claude-opus-5-5", .pricing = flat(4, 0.20, 5, 20) },
    .{ .model = "claude-opus-5", .pricing = flat(5, 0.50, 6.25, 25) },
    .{ .model = "claude-opus-4-8", .pricing = flat(5, 0.50, 6.25, 25) },
    .{ .model = "claude-opus-4-7", .pricing = flat(5, 0.50, 6.25, 25) },
    .{ .model = "claude-opus-4-6", .pricing = flat(5, 0.50, 6.25, 25) },
    .{ .model = "claude-sonnet-4-6", .pricing = flat(3, 0.30, 3.75, 15) },
    .{ .model = "claude-sonnet-5-5", .pricing = flat(2, 0.20, 2.50, 10) },
    .{ .model = "claude-sonnet-5", .pricing = flat(2, 0.20, 2.50, 10) },
    .{ .model = "claude-haiku-5-5", .pricing = tiered(0.10, 0.01, 0.125, 0.50, 0.50, 0.05, 0.625, 2.50, 100_000) },
    .{ .model = "claude-haiku-4-5", .pricing = flat(1, 0.10, 1.25, 5) },
    .{ .model = "claude-sonnet-4-5", .pricing = flat(3, 0.30, 3.75, 15) },
    .{ .model = "claude-opus-4-5", .pricing = flat(5, 0.50, 6.25, 25) },
    .{ .model = "gemini-4-neon", .pricing = flat(3.00, 0.15, 3.00, 15.00) },
    .{ .model = "gemini-4-hydrogen", .pricing = flat(1.50, 0.075, 1.50, 7.50) },
    .{ .model = "gemini-4-carbon", .pricing = flat(2.00, 0.10, 2.00, 10.00) },
    .{ .model = "gemini-4-argon", .pricing = flat(2.00, 0.10, 2.00, 10.00) },
    .{ .model = "gemini-2.5-pro", .pricing = tiered(1.25, 0.125, 1.25, 10, 2.50, 0.25, 2.50, 15, 200_000) },
    .{ .model = "gemini-2.5-flash", .pricing = flat(0.30, 0.03, 0.30, 2.50) },
    .{ .model = "gemini-2.5-flash-lite", .pricing = flat(0.10, 0.01, 0.10, 0.40) },
    .{ .model = "deepseek-v4-pro", .pricing = flat(0.66, 0.022, 0.66, 1.98) },
    .{ .model = "deepseek-v4.1-flash", .pricing = flat(0.15, 0.003, 0.15, 0.60) },
    .{ .model = "deepseek-v4-flash", .pricing = flat(0.15, 0.003, 0.15, 0.60) },
    .{ .model = "deepseek-chat", .pricing = flat(0.28, 0.028, 0.28, 0.42) },
    .{ .model = "deepseek-reasoner", .pricing = flat(0.28, 0.028, 0.28, 0.42) },
    .{ .model = "kimi-k3.1-pro", .pricing = flat(2.00, 0.20, 2.00, 10.00) },
    .{ .model = "kimi-k3", .pricing = flat(2.00, 0.20, 3.00, 10.00) },
    .{ .model = "kimi-k2.7-code", .pricing = flat(0.60, 0.10, 0.60, 3.50) },
    .{ .model = "kimi-k2.6", .pricing = flat(0.60, 0.10, 0.60, 3.00) },
    .{ .model = "qwen3.8-max", .pricing = flat(2.00, 0.25, 2.50, 6.00) },
    .{ .model = "qwen3.8-flash", .pricing = flat(0.15, 0.016, 0.20, 0.47) },
    .{ .model = "qwen-3.8-27b", .pricing = flat(0.99, 0.99, 0.99, 1.49) },
    .{ .model = "glm-5.3", .pricing = flat(1.40, 0.26, 1.40, 4.40) },
    .{ .model = "glm-5", .pricing = flat(1.00, 0.20, 1.00, 3.20) },
    .{ .model = "glm-4.7", .pricing = flat(0.60, 0.11, 0.60, 2.20) },
    .{ .model = "minimax-m3", .pricing = tiered(0.30, 0.06, 0.30, 1.20, 0.60, 0.12, 0.60, 2.40, 512_000) },
    .{ .model = "minimax-m3.1-flash", .pricing = flat(0.15, 0.015, 0.15, 0.60) },
    .{ .model = "mistral-large-4", .pricing = flat(0.70, 0.07, 0.70, 2.10) },
    .{ .model = "gpt-oss-120b", .pricing = flat(0.15, 0.075, 0.15, 0.60) },
    .{ .model = "grok-4.7", .pricing = tiered(2.00, 0.50, 2.00, 6.00, 4.00, 1.00, 4.00, 12.00, 200_000) },
    .{ .model = "grok-4", .pricing = flat(3.00, 0.75, 3.00, 15.00) },
};

const WindowEntry = struct {
    model: []const u8,
    tokens: u64,
};

pub const BUILTIN_CONTEXT_WINDOWS = [_]WindowEntry{
    .{ .model = "gpt-6.2-astra", .tokens = 1_050_000 },
    .{ .model = "gpt-6.2-sol", .tokens = 1_050_000 },
    .{ .model = "gpt-6.1-terra", .tokens = 1_050_000 },
    .{ .model = "gpt-6.1-sol", .tokens = 500_000 },
    .{ .model = "gpt-6-astra", .tokens = 272_000 },
    .{ .model = "gpt-6-sol", .tokens = 272_000 },
    .{ .model = "gpt-6-luna", .tokens = 272_000 },
    .{ .model = "gpt-5.6-sol", .tokens = 272_000 },
    .{ .model = "gpt-5.6-terra", .tokens = 272_000 },
    .{ .model = "gpt-5.6-luna", .tokens = 272_000 },
    .{ .model = "claude-fable-5-2", .tokens = 1_000_000 },
    .{ .model = "claude-fable-5-1", .tokens = 1_000_000 },
    .{ .model = "claude-fable-5", .tokens = 1_000_000 },
    .{ .model = "claude-opus-5-5", .tokens = 1_000_000 },
    .{ .model = "claude-opus-5", .tokens = 1_000_000 },
    .{ .model = "claude-opus-4-8", .tokens = 1_000_000 },
    .{ .model = "claude-opus-4-7", .tokens = 1_000_000 },
    .{ .model = "claude-opus-4-6", .tokens = 1_000_000 },
    .{ .model = "claude-sonnet-4-6", .tokens = 1_000_000 },
    .{ .model = "claude-sonnet-5-5", .tokens = 1_000_000 },
    .{ .model = "claude-sonnet-5", .tokens = 1_000_000 },
    .{ .model = "claude-haiku-5-5", .tokens = 1_000_000 },
    .{ .model = "claude-haiku-4-5", .tokens = 200_000 },
    .{ .model = "claude-sonnet-4-5", .tokens = 200_000 },
    .{ .model = "claude-opus-4-5", .tokens = 200_000 },
    .{ .model = "gemini-4-neon", .tokens = 1_048_576 },
    .{ .model = "gemini-4-hydrogen", .tokens = 1_048_576 },
    .{ .model = "gemini-4-carbon", .tokens = 1_048_576 },
    .{ .model = "gemini-4-argon", .tokens = 1_048_576 },
    .{ .model = "gemini-3.8-flash", .tokens = 1_048_576 },
    .{ .model = "gemini-3.1-pro-preview", .tokens = 1_048_576 },
    .{ .model = "gemini-2.5-pro", .tokens = 1_048_576 },
    .{ .model = "gemini-2.5-flash", .tokens = 1_048_576 },
    .{ .model = "deepseek-v4-pro", .tokens = 1_048_576 },
    .{ .model = "deepseek-v4.1-flash", .tokens = 1_048_576 },
    .{ .model = "deepseek-v4-flash", .tokens = 1_048_576 },
    .{ .model = "deepseek-chat", .tokens = 128_000 },
    .{ .model = "deepseek-reasoner", .tokens = 128_000 },
    .{ .model = "kimi-k3.1-pro", .tokens = 1_048_576 },
    .{ .model = "kimi-k3", .tokens = 1_048_576 },
    .{ .model = "kimi-k2.7-code", .tokens = 262_144 },
    .{ .model = "kimi-k2.6", .tokens = 262_144 },
    .{ .model = "qwen4-max", .tokens = 1_000_000 },
    .{ .model = "qwen3.8-max", .tokens = 1_000_000 },
    .{ .model = "qwen3.8-flash", .tokens = 1_000_000 },
    .{ .model = "qwen-3.8-27b", .tokens = 131_072 },
    .{ .model = "glm-5.3", .tokens = 1_048_576 },
    .{ .model = "glm-5.3-flash", .tokens = 1_048_576 },
    .{ .model = "glm-5", .tokens = 200_000 },
    .{ .model = "glm-4.7", .tokens = 200_000 },
    .{ .model = "minimax-m3", .tokens = 1_000_000 },
    .{ .model = "minimax-m3.1-flash", .tokens = 1_048_576 },
    .{ .model = "mistral-large-4", .tokens = 1_048_576 },
    .{ .model = "mistral-large-4-0", .tokens = 1_048_576 },
    .{ .model = "devstral-2512", .tokens = 262_144 },
    .{ .model = "gpt-oss-120b", .tokens = 131_072 },
    .{ .model = "grok-4.7", .tokens = 500_000 },
    .{ .model = "grok-4.6", .tokens = 500_000 },
    .{ .model = "grok-4.5", .tokens = 500_000 },
    .{ .model = "grok-4", .tokens = 256_000 },
};

/// Strips `@account`, `provider/`, `:tag`, and gateway prefixes (`gw-gpt-6-astra` -> `gpt-6-astra`).
pub fn baseModel(model: []const u8) []const u8 {
    const no_at = if (std.mem.indexOfScalar(u8, model, '@')) |i| model[0..i] else model;
    const after_slash = if (std.mem.lastIndexOfScalar(u8, no_at, '/')) |i| no_at[i + 1 ..] else no_at;
    const slug = if (std.mem.indexOfScalar(u8, after_slash, ':')) |i| after_slash[0..i] else after_slash;

    if (lookupPricingExact(slug) != null) return slug;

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
        if (indexOfIgnoreCase(slug, fam)) |idx| {
            return slug[idx..];
        }
    }

    var best: ?[]const u8 = null;
    for (BUILTIN_PRICING) |entry| {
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

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn lookupPricingExact(name: []const u8) ?ModelPricing {
    for (BUILTIN_PRICING) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.model, name)) return entry.pricing;
    }
    return null;
}

const HostPricingEntry = struct {
    host_suffix: []const u8,
    model: []const u8,
    pricing: ModelPricing,
};

/// Host-specific pricing overrides for open-weight models served on heterogeneous silicon/stacks
/// where the same model slug carries different rates or cache-billing rules per host.
pub const HOST_PRICING = [_]HostPricingEntry{
    .{ .host_suffix = "cerebras.ai", .model = "gpt-oss-120b", .pricing = flat(0.35, 0.35, 0.35, 0.75) },
    .{ .host_suffix = "cerebras.ai", .model = "qwen-3.8-27b", .pricing = flat(0.99, 0.99, 0.99, 1.49) },
};

const HostWindowEntry = struct {
    host_suffix: []const u8,
    model: []const u8,
    tokens: u64,
};

pub const HOST_CONTEXT_WINDOWS = [_]HostWindowEntry{
    .{ .host_suffix = "cerebras.ai", .model = "qwen-3.8-27b", .tokens = 131_072 },
    .{ .host_suffix = "cerebras.ai", .model = "gpt-oss-120b", .tokens = 131_072 },
};

fn hostMatchesSuffix(host: []const u8, suffix: []const u8) bool {
    if (host.len < suffix.len or suffix.len == 0) return false;
    if (!std.ascii.eqlIgnoreCase(host[host.len - suffix.len ..], suffix)) return false;
    return host.len == suffix.len or host[host.len - suffix.len - 1] == '.';
}

pub fn lookupPricing(model: []const u8) ?ModelPricing {
    return lookupPricingExact(baseModel(model));
}

pub fn lookupPricingForHost(api_base: []const u8, model: []const u8) ?ModelPricing {
    if (api_base.len > 0) {
        const host = errors.urlHost(api_base);
        if (host.len > 0) {
            const bm = baseModel(model);
            for (HOST_PRICING) |entry| {
                if (hostMatchesSuffix(host, entry.host_suffix) and
                    (std.ascii.eqlIgnoreCase(entry.model, model) or std.ascii.eqlIgnoreCase(entry.model, bm)))
                {
                    return entry.pricing;
                }
            }
        }
    }
    return lookupPricing(model);
}

pub fn lookupContextWindow(model: []const u8) ?u64 {
    for (BUILTIN_CONTEXT_WINDOWS) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.model, model)) return entry.tokens;
    }
    const bm = baseModel(model);
    for (BUILTIN_CONTEXT_WINDOWS) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.model, bm)) return entry.tokens;
    }
    return null;
}

pub fn lookupContextWindowForHost(api_base: []const u8, model: []const u8) ?u64 {
    if (api_base.len > 0) {
        const host = errors.urlHost(api_base);
        if (host.len > 0) {
            const bm = baseModel(model);
            for (HOST_CONTEXT_WINDOWS) |entry| {
                if (hostMatchesSuffix(host, entry.host_suffix) and
                    (std.ascii.eqlIgnoreCase(entry.model, model) or std.ascii.eqlIgnoreCase(entry.model, bm)))
                {
                    return entry.tokens;
                }
            }
        }
    }
    return lookupContextWindow(model);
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
    cached_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    output_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
    reported_cost_usd: ?f64 = null,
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
    /// 3. `(host, model)` override table (`HOST_PRICING`), falling back to slug `BUILTIN_PRICING`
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
            cost = computeTieredCost(usage, p);
            has_cost = true;
        } else if (usage.reported_cost_usd) |rc| {
            cost = rc;
            has_cost = true;
        } else if (lookupPricingForHost(api_base, model)) |p| {
            cost = computeTieredCost(usage, p);
            has_cost = true;
        } else {
            self.cost_known = false;
        }

        self.model_calls += 1;
        self.input_tokens += usage.input_tokens;
        self.cached_tokens += usage.cached_tokens;
        self.cache_write_tokens += usage.cache_write_tokens;
        self.output_tokens += usage.output_tokens;
        self.reasoning_tokens += usage.reasoning_tokens;
        self.cost_usd = round6(self.cost_usd + cost);
        self.last_context_tokens = usage.input_tokens;
        self.model_latency_s = round1(self.model_latency_s + latency_s);
        return if (has_cost) round6(cost) else null;
    }

    fn computeTieredCost(usage: Usage, p: ModelPricing) f64 {
        const tier = if (p.long != null and usage.input_tokens > p.long_above) p.long.? else p.standard;
        const non_plain = usage.cached_tokens + usage.cache_write_tokens;
        const plain: u64 = if (usage.input_tokens > non_plain) usage.input_tokens - non_plain else 0;
        return @as(f64, @floatFromInt(plain)) * tier.input +
            @as(f64, @floatFromInt(usage.cached_tokens)) * tier.cached_input +
            @as(f64, @floatFromInt(usage.cache_write_tokens)) * tier.cache_write +
            @as(f64, @floatFromInt(usage.output_tokens)) * tier.output;
    }

    pub fn formatStatusLine(self: Meta, allocator: Allocator, context_window: ?u64, now_ms: i64) ![]u8 {
        var ctx_buf: [32]u8 = undefined;
        var win_buf: [40]u8 = undefined;
        var in_buf: [32]u8 = undefined;
        var cached_buf: [32]u8 = undefined;
        var out_buf: [32]u8 = undefined;
        var cost_val_buf: [32]u8 = undefined;
        var cost_buf: [40]u8 = undefined;
        var elapsed_buf: [32]u8 = undefined;

        const ctx_s = formatCommas(&ctx_buf, self.last_context_tokens);
        const win_s = if (context_window) |w| blk: {
            var tmp: [32]u8 = undefined;
            const w_fmt = formatCommas(&tmp, w);
            break :blk std.fmt.bufPrint(&win_buf, " / {s}", .{w_fmt}) catch "";
        } else "";
        const in_s = formatCommas(&in_buf, self.input_tokens);
        const cached_s = formatCommas(&cached_buf, self.cached_tokens);
        const out_s = formatCommas(&out_buf, self.output_tokens);
        const cost_s = if (self.cost_known)
            std.fmt.bufPrint(&cost_buf, " | ${s}", .{json_util.formatFixed(&cost_val_buf, self.cost_usd, 2)}) catch ""
        else
            "";
        const elapsed_ms: f64 = @floatFromInt(@max(@as(i64, 0), now_ms - self.t0_ms));
        const elapsed_min = elapsed_ms / 60000.0;
        const elapsed_s = json_util.formatFixed(&elapsed_buf, elapsed_min, 1);

        return std.fmt.allocPrint(
            allocator,
            "[harness] turn {d} | context {s}{s} tokens | total in {s} (cached {s}) out {s}{s} | {s} min elapsed",
            .{ self.turn, ctx_s, win_s, in_s, cached_s, out_s, cost_s, elapsed_s },
        );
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

test "meter pricing, baseModel, deployment, and status line parity" {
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

    const line = try m.formatStatusLine(gpa, 1_000_000, 90_000);
    defer gpa.free(line);
    try std.testing.expectEqualStrings(
        "[harness] turn 1 | context 1,000 / 1,000,000 tokens | total in 1,000 (cached 850) out 40 | $0.00 | 1.5 min elapsed",
        line,
    );

    // Unknown model marks cost_known = false and omits cost
    var unk = Meta{ .turn = 2, .t0_ms = 0 };
    try std.testing.expect(unk.account(.{ .input_tokens = 500, .output_tokens = 10 }, "local-qwen4-35b-a3b", null, 0.1) == null);
    try std.testing.expect(!unk.cost_known);
    const unk_line = try unk.formatStatusLine(gpa, null, 0);
    defer gpa.free(unk_line);
    try std.testing.expect(std.mem.indexOfScalar(u8, unk_line, '$') == null);

    // Exact cost & elapsed fixed-point parity (rounding, large costs, negative clock skew)
    var rich = Meta{
        .turn = 14,
        .t0_ms = 10_000,
        .last_context_tokens = 123_456,
        .input_tokens = 2_500_000,
        .cached_tokens = 1_900_000,
        .output_tokens = 45_000,
        .cost_usd = 12.345,
        .cost_known = true,
    };
    const rich_line = try rich.formatStatusLine(gpa, 272_000, 10_000 + 738_000);
    defer gpa.free(rich_line);
    try std.testing.expectEqualStrings(
        "[harness] turn 14 | context 123,456 / 272,000 tokens | total in 2,500,000 (cached 1,900,000) out 45,000 | $12.35 | 12.3 min elapsed",
        rich_line,
    );

    const skew_line = try rich.formatStatusLine(gpa, null, 5_000);
    defer gpa.free(skew_line);
    try std.testing.expect(std.mem.endsWith(u8, skew_line, "| $12.35 | 0.0 min elapsed"));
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

    // Server-reported cost (e.g. OpenRouter) wins over BUILTIN_PRICING, while explicit pricing_override wins over both
    var or_meta = Meta{ .turn = 1, .t0_ms = 0 };
    var reported = sample;
    reported.reported_cost_usd = 0.42;
    const or_cost = or_meta.accountForHost(reported, "https://openrouter.ai/api/v1", "gpt-oss-120b", null, 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.42), or_cost, 1e-6);

    var ov_meta = Meta{ .turn = 1, .t0_ms = 0 };
    const ov_cost = ov_meta.accountForHost(reported, "https://openrouter.ai/api/v1", "gpt-oss-120b", flat(1.0, 1.0, 1.0, 2.0), 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), ov_cost, 1e-6);
}
