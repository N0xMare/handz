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

const NONE_IDX: u8 = 0xFF;

const PackedRateTier = struct {
    /// Lossless rate in microdollars per 1M tokens (`1 USD/1M = 1_000_000`; `0.003` -> `3_000`, `75.0` -> `75_000_000`).
    input_u: u32,
    cached_input_u: u32,
    cache_write_u: u32,
    output_u: u32,

    fn eql(a: PackedRateTier, b: PackedRateTier) bool {
        return a.input_u == b.input_u and
            a.cached_input_u == b.cached_input_u and
            a.cache_write_u == b.cache_write_u and
            a.output_u == b.output_u;
    }

    fn toRateTier(self: PackedRateTier) RateTier {
        return .{
            .input = @as(f64, @floatFromInt(self.input_u)) / 1e12,
            .cached_input = @as(f64, @floatFromInt(self.cached_input_u)) / 1e12,
            .cache_write = @as(f64, @floatFromInt(self.cache_write_u)) / 1e12,
            .output = @as(f64, @floatFromInt(self.output_u)) / 1e12,
        };
    }
};

const PackedLongTier = struct {
    tier: PackedRateTier,
    long_above: u32,

    fn eql(a: PackedLongTier, b: PackedLongTier) bool {
        return a.long_above == b.long_above and a.tier.eql(b.tier);
    }
};

/// Compact 12-byte packed built-in model row with zero pointers/relocations.
pub const PackedModelSpec = struct {
    context_window: u32 = 0,
    name_off: u16,
    name_len: u8,
    std_idx: u8 = NONE_IDX,
    long_idx: u8 = NONE_IDX,

    pub fn name(self: PackedModelSpec) []const u8 {
        return BUILTIN_MODEL_NAMES[self.name_off .. self.name_off + self.name_len];
    }

    pub fn expand(self: PackedModelSpec) ModelSpec {
        return .{
            .model = self.name(),
            .context_window = if (self.context_window > 0) self.context_window else null,
            .pricing = if (self.std_idx == NONE_IDX)
                null
            else if (self.long_idx == NONE_IDX)
                .{ .standard = BUILTIN_STD_TIERS[self.std_idx].toRateTier() }
            else blk: {
                const lt = BUILTIN_LONG_TIERS[self.long_idx];
                break :blk .{
                    .standard = BUILTIN_STD_TIERS[self.std_idx].toRateTier(),
                    .long = lt.tier.toRateTier(),
                    .long_above = lt.long_above,
                };
            },
        };
    }
};

const RawModelDef = struct {
    model: []const u8,
    context_window: u32 = 0,
    std_tier: ?PackedRateTier = null,
    long_tier: ?PackedLongTier = null,
};

fn usdToMicro(comptime usd_per_m: comptime_float) u32 {
    const exact: f64 = @as(f64, usd_per_m) * 1_000_000.0;
    const rounded: f64 = @round(exact);
    std.debug.assert(rounded >= 0.0 and rounded <= @as(f64, @floatFromInt(std.math.maxInt(u32))));
    std.debug.assert(@abs(rounded - exact) < 1e-6);
    return @intFromFloat(rounded);
}

fn packedTier(
    comptime inp: comptime_float,
    comptime cached: comptime_float,
    comptime write: comptime_float,
    comptime out: comptime_float,
) PackedRateTier {
    return .{
        .input_u = usdToMicro(inp),
        .cached_input_u = usdToMicro(cached),
        .cache_write_u = usdToMicro(write),
        .output_u = usdToMicro(out),
    };
}

fn rawModel(comptime model: []const u8, comptime cw: u32) RawModelDef {
    return .{ .model = model, .context_window = cw };
}

fn rawFlat(
    comptime model: []const u8,
    comptime cw: u32,
    comptime inp: comptime_float,
    comptime cached: comptime_float,
    comptime write: comptime_float,
    comptime out: comptime_float,
) RawModelDef {
    return .{
        .model = model,
        .context_window = cw,
        .std_tier = packedTier(inp, cached, write, out),
    };
}

fn rawTiered(
    comptime model: []const u8,
    comptime cw: u32,
    comptime inp: comptime_float,
    comptime cached: comptime_float,
    comptime write: comptime_float,
    comptime out: comptime_float,
    comptime l_inp: comptime_float,
    comptime l_cached: comptime_float,
    comptime l_write: comptime_float,
    comptime l_out: comptime_float,
    comptime above: u64,
) RawModelDef {
    return .{
        .model = model,
        .context_window = cw,
        .std_tier = packedTier(inp, cached, write, out),
        .long_tier = .{
            .tier = packedTier(l_inp, l_cached, l_write, l_out),
            .long_above = @intCast(above),
        },
    };
}

const RAW_BUILTIN_MODELS = blk: {
    @setEvalBranchQuota(50_000);
    break :blk [_]RawModelDef{
        rawTiered("gpt-6.3-astra", 1_050_000, 8, 0.40, 10, 40, 16, 0.80, 20, 60, LONG_CONTEXT_ABOVE),
        rawTiered("gpt-6.2-astra", 1_050_000, 8, 0.40, 10, 40, 16, 0.80, 20, 60, LONG_CONTEXT_ABOVE),
        rawTiered("gpt-6.2-sol", 1_050_000, 2, 0.10, 2.50, 10, 4, 0.20, 5, 15, LONG_CONTEXT_ABOVE),
        rawTiered("gpt-6.1-sol", 500_000, 2, 0.10, 2.50, 10, 4, 0.20, 5, 15, LONG_CONTEXT_ABOVE),
        rawTiered("gpt-6.1-terra", 1_050_000, 1, 0.05, 1.25, 5, 2, 0.10, 2.50, 7.50, LONG_CONTEXT_ABOVE),
        rawTiered("gpt-6-astra", 272_000, 10, 1, 12.50, 50, 20, 2, 25, 75, LONG_CONTEXT_ABOVE),
        rawTiered("gpt-6-sol", 272_000, 2, 0.20, 2.50, 10, 4, 0.40, 5, 15, LONG_CONTEXT_ABOVE),
        rawTiered("gpt-6-luna", 272_000, 0.10, 0.01, 0.125, 0.50, 0.20, 0.02, 0.25, 0.75, LONG_CONTEXT_ABOVE),
        rawTiered("gpt-5.6-sol", 272_000, 4, 0.40, 5, 20, 8, 0.80, 10, 30, LONG_CONTEXT_ABOVE),
        rawTiered("gpt-5.6-terra", 272_000, 2, 0.20, 2.50, 12, 4, 0.40, 5, 18, LONG_CONTEXT_ABOVE),
        rawTiered("gpt-5.6-luna", 272_000, 0.20, 0.02, 0.25, 1.20, 0.40, 0.04, 0.50, 1.80, LONG_CONTEXT_ABOVE),
        rawTiered("gpt-5.4", 1_050_000, 2.50, 0.25, 2.50, 15.00, 5.00, 0.50, 5.00, 22.50, LONG_CONTEXT_ABOVE),
        rawFlat("gpt-5.2", 400_000, 1.75, 0.175, 1.75, 14.00),
        rawFlat("gpt-5", 400_000, 1.25, 0.125, 1.25, 10.00),
        rawFlat("gpt-5-mini", 400_000, 0.25, 0.025, 0.25, 2.00),
        rawFlat("gpt-4.1", 1_047_576, 2.00, 0.50, 2.00, 8.00),
        rawFlat("o3", 200_000, 2.00, 0.50, 2.00, 8.00),
        rawFlat("o4-mini", 200_000, 1.10, 0.275, 1.10, 4.40),
        rawFlat("claude-fable-5-2", 1_000_000, 8, 0.20, 10, 40),
        rawFlat("claude-fable-5-1", 1_000_000, 10, 0.25, 12.50, 50),
        rawFlat("claude-fable-5", 1_000_000, 10, 1, 12.50, 50),
        rawFlat("claude-opus-5-6", 1_000_000, 4, 0.20, 5, 20),
        rawFlat("claude-opus-5-5", 1_000_000, 4, 0.20, 5, 20),
        rawFlat("claude-opus-5", 1_000_000, 5, 0.50, 6.25, 25),
        rawFlat("claude-opus-4-8", 1_000_000, 5, 0.50, 6.25, 25),
        rawFlat("claude-opus-4-7", 1_000_000, 5, 0.50, 6.25, 25),
        rawFlat("claude-opus-4-6", 1_000_000, 5, 0.50, 6.25, 25),
        rawFlat("claude-sonnet-4-6", 1_000_000, 3, 0.30, 3.75, 15),
        rawFlat("claude-sonnet-5-6", 1_000_000, 2, 0.10, 2.50, 10),
        rawFlat("claude-sonnet-5-5", 1_000_000, 2, 0.20, 2.50, 10),
        rawFlat("claude-sonnet-5", 1_000_000, 2, 0.20, 2.50, 10),
        rawTiered("claude-haiku-5-5", 1_000_000, 0.10, 0.01, 0.125, 0.50, 0.50, 0.05, 0.625, 2.50, 100_000),
        rawFlat("claude-haiku-4-5", 200_000, 1, 0.10, 1.25, 5),
        rawFlat("claude-sonnet-4-5", 200_000, 3, 0.30, 3.75, 15),
        rawFlat("claude-opus-4-5", 200_000, 5, 0.50, 6.25, 25),
        rawFlat("gemini-4-neon", 1_048_576, 3.00, 0.15, 3.00, 15.00),
        rawFlat("gemini-4-hydrogen", 1_048_576, 1.50, 0.075, 1.50, 7.50),
        rawFlat("gemini-4-carbon", 1_048_576, 2.00, 0.10, 2.00, 10.00),
        rawFlat("gemini-4-argon", 1_048_576, 2.00, 0.10, 2.00, 10.00),
        rawModel("gemini-3.8-flash", 1_048_576),
        rawModel("gemini-3.1-pro-preview", 1_048_576),
        rawTiered("gemini-2.5-pro", 1_048_576, 1.25, 0.125, 1.25, 10, 2.50, 0.25, 2.50, 15, 200_000),
        rawFlat("gemini-2.5-flash", 1_048_576, 0.30, 0.03, 0.30, 2.50),
        rawFlat("gemini-2.5-flash-lite", 0, 0.10, 0.01, 0.10, 0.40),
        rawFlat("deepseek-v4-pro", 1_048_576, 0.66, 0.022, 0.66, 1.98),
        rawFlat("deepseek-v4.1-flash", 1_048_576, 0.15, 0.003, 0.15, 0.60),
        rawFlat("deepseek-v4-flash", 1_048_576, 0.15, 0.003, 0.15, 0.60),
        rawFlat("deepseek-chat", 128_000, 0.28, 0.028, 0.28, 0.42),
        rawFlat("deepseek-reasoner", 128_000, 0.28, 0.028, 0.28, 0.42),
        rawFlat("kimi-k3.1-pro", 1_048_576, 2.00, 0.20, 2.00, 10.00),
        rawFlat("kimi-k3", 1_048_576, 2.00, 0.20, 3.00, 10.00),
        rawFlat("kimi-k2.7-code", 262_144, 0.60, 0.10, 0.60, 3.50),
        rawFlat("kimi-k2.6", 262_144, 0.60, 0.10, 0.60, 3.00),
        rawModel("qwen4-max", 1_000_000),
        rawModel("qwen4-35b-a3b", 262_144),
        rawFlat("qwen3.8-max", 1_000_000, 2.00, 0.25, 2.50, 6.00),
        rawFlat("qwen3.8-flash", 1_000_000, 0.15, 0.016, 0.20, 0.47),
        rawModel("qwen-3.8-27b", 262_144),
        rawFlat("glm-5.3", 1_048_576, 1.40, 0.26, 1.40, 4.40),
        rawModel("glm-5.3-flash", 1_048_576),
        rawFlat("glm-5", 200_000, 1.00, 0.20, 1.00, 3.20),
        rawFlat("glm-4.7", 200_000, 0.60, 0.11, 0.60, 2.20),
        rawTiered("minimax-m3", 1_000_000, 0.30, 0.06, 0.30, 1.20, 0.60, 0.12, 0.60, 2.40, 512_000),
        rawFlat("minimax-m3.1-flash", 1_048_576, 0.15, 0.015, 0.15, 0.60),
        rawFlat("mistral-large-4", 1_048_576, 0.70, 0.07, 0.70, 2.10),
        rawModel("mistral-large-4-0", 1_048_576),
        rawModel("devstral-2512", 262_144),
        rawFlat("gpt-oss-120b", 131_072, 0.15, 0.075, 0.15, 0.60),
        rawTiered("grok-4.7-build-fast", 256_000, 4.00, 1.00, 4.00, 12.00, 8.00, 2.00, 8.00, 24.00, 200_000),
        rawTiered("grok-4.7", 256_000, 2.00, 0.50, 2.00, 6.00, 4.00, 1.00, 4.00, 12.00, 200_000),
        rawModel("grok-4.6", 256_000),
        rawModel("grok-4.5", 256_000),
        rawFlat("grok-4", 256_000, 3.00, 0.75, 3.00, 15.00),
    };
};

const PackedRegistry = blk: {
    @setEvalBranchQuota(50_000);
    var names_len: usize = 0;
    for (RAW_BUILTIN_MODELS) |m| names_len += m.model.len;

    var names_buf: [names_len]u8 = undefined;
    var std_tmp: [RAW_BUILTIN_MODELS.len]PackedRateTier = undefined;
    var std_len: usize = 0;
    var long_tmp: [RAW_BUILTIN_MODELS.len]PackedLongTier = undefined;
    var long_len: usize = 0;
    var rows: [RAW_BUILTIN_MODELS.len]PackedModelSpec = undefined;

    var off: usize = 0;
    for (RAW_BUILTIN_MODELS, 0..) |m, idx| {
        @memcpy(names_buf[off .. off + m.model.len], m.model);
        var std_idx: u8 = NONE_IDX;
        if (m.std_tier) |st| {
            var found: ?u8 = null;
            for (std_tmp[0..std_len], 0..) |existing, j| {
                if (existing.eql(st)) {
                    found = @intCast(j);
                    break;
                }
            }
            if (found) |f| {
                std_idx = f;
            } else {
                std.debug.assert(std_len < NONE_IDX);
                std_idx = @intCast(std_len);
                std_tmp[std_len] = st;
                std_len += 1;
            }
        }
        var long_idx: u8 = NONE_IDX;
        if (m.long_tier) |lt| {
            var found: ?u8 = null;
            for (long_tmp[0..long_len], 0..) |existing, j| {
                if (existing.eql(lt)) {
                    found = @intCast(j);
                    break;
                }
            }
            if (found) |f| {
                long_idx = f;
            } else {
                std.debug.assert(long_len < NONE_IDX);
                long_idx = @intCast(long_len);
                long_tmp[long_len] = lt;
                long_len += 1;
            }
        }
        rows[idx] = .{
            .context_window = m.context_window,
            .name_off = @intCast(off),
            .name_len = @intCast(m.model.len),
            .std_idx = std_idx,
            .long_idx = long_idx,
        };
        off += m.model.len;
    }

    var final_std: [std_len]PackedRateTier = undefined;
    for (0..std_len) |i| final_std[i] = std_tmp[i];
    var final_long: [long_len]PackedLongTier = undefined;
    for (0..long_len) |i| final_long[i] = long_tmp[i];

    break :blk .{
        .names = names_buf,
        .rows = rows,
        .std_tiers = final_std,
        .long_tiers = final_long,
    };
};

const BUILTIN_MODEL_NAMES = PackedRegistry.names;
const BUILTIN_STD_TIERS = PackedRegistry.std_tiers;
const BUILTIN_LONG_TIERS = PackedRegistry.long_tiers;

/// Compact packed built-in model metadata table (context windows + deduplicated lossless microdollar tiers).
pub const BUILTIN_MODELS = PackedRegistry.rows;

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
        const ename = entry.name();
        if (slug.len > ename.len + 1 and
            slug[slug.len - ename.len - 1] == '-' and
            std.ascii.eqlIgnoreCase(slug[slug.len - ename.len ..], ename))
        {
            if (best == null or ename.len > best.?.len) {
                best = ename;
            }
        }
    }
    return best orelse slug;
}

fn lookupModelExact(name: []const u8) ?ModelSpec {
    for (BUILTIN_MODELS) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name(), name)) return entry.expand();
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
            if (std.ascii.eqlIgnoreCase(entry.name(), normalized)) return entry.expand();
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
    var spec: ModelSpec = if (lookupModelExact(model)) |exact| exact else blk: {
        const bm = baseModel(model);
        if (!std.mem.eql(u8, bm, model)) {
            if (lookupModelExact(bm)) |exact_bm| break :blk exact_bm;
        }
        break :blk .{ .model = bm };
    };

    if (api_base.len > 0) {
        const host = errors.urlHost(api_base);
        if (host.len > 0) {
            for (HOST_MODELS) |entry| {
                if (hostMatchesSuffix(host, entry.host_suffix) and
                    (std.ascii.eqlIgnoreCase(entry.model, model) or std.ascii.eqlIgnoreCase(entry.model, spec.model)))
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

pub fn effectiveCompactionThresholdForSpec(
    spec: ModelSpec,
    explicit_window: ?u64,
    explicit_threshold: ?u64,
    reserve_tokens: u64,
    pricing_override: ?ModelPricing,
) u64 {
    if (explicit_threshold) |et| {
        return @max(@as(u64, 1), et);
    }

    const window = explicit_window orelse spec.context_window;
    const pricing = pricing_override orelse spec.pricing;

    var ceiling: u64 = window orelse DEFAULT_SOFT_CAP_TOKENS;

    if (pricing) |p| {
        if (p.long != null and p.long_above > 0) {
            ceiling = @min(ceiling, p.long_above);
        }
    }

    if (pricing == null or pricing.?.long == null) {
        if (json_util.startsWithIgnoreCase(spec.model, "claude-") or json_util.startsWithIgnoreCase(spec.model, "gemini-4")) {
            ceiling = @min(ceiling, MEGA_CONTEXT_SOFT_CAP_TOKENS);
        } else {
            ceiling = @min(ceiling, DEFAULT_SOFT_CAP_TOKENS);
        }
    }

    const headroom = @max(@min(reserve_tokens, ceiling / 4), ceiling / 10);
    return @max(@as(u64, 1), ceiling -| headroom);
}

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
    const spec = lookupModelForHost(api_base, model);
    return effectiveCompactionThresholdForSpec(
        spec,
        explicit_window,
        explicit_threshold,
        reserve_tokens,
        pricing_override,
    );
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

pub const BillingTier = enum {
    standard,
    fast_2x,
    flex_half,
    unmetered,
};

pub fn tierMultiplier(tier: BillingTier) ?f64 {
    return switch (tier) {
        .standard => 1.0,
        .fast_2x => 2.0,
        .flex_half => 0.5,
        .unmetered => null,
    };
}

pub fn classifyOpenAiTier(raw: ?[]const u8) ?BillingTier {
    const s = std.mem.trim(u8, raw orelse return null, " \t\r\n");
    if (s.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(s, "default") or
        std.ascii.eqlIgnoreCase(s, "auto") or
        std.ascii.eqlIgnoreCase(s, "standard"))
    {
        return .standard;
    }
    if (std.ascii.eqlIgnoreCase(s, "priority") or std.ascii.eqlIgnoreCase(s, "fast")) {
        return .fast_2x;
    }
    if (std.ascii.eqlIgnoreCase(s, "flex")) {
        return .flex_half;
    }
    return .unmetered;
}

pub fn classifyAnthropicSpeed(raw: ?[]const u8) ?BillingTier {
    const s = std.mem.trim(u8, raw orelse return null, " \t\r\n");
    if (s.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(s, "standard") or
        std.ascii.eqlIgnoreCase(s, "default"))
    {
        return .standard;
    }
    if (std.ascii.eqlIgnoreCase(s, "fast")) {
        return .fast_2x;
    }
    return .unmetered;
}

const OFFICIAL_CLOUD_API_HOSTS = [_][]const u8{
    "api.openai.com",
    "api.anthropic.com",
    "api.x.ai",
    "api.cerebras.ai",
    "generativelanguage.googleapis.com",
};

pub fn isOfficialCloudApiHost(api_base: []const u8) bool {
    var buf: [256]u8 = undefined;
    const host = errors.strictHttpsHost(api_base, &buf) orelse return false;
    for (OFFICIAL_CLOUD_API_HOSTS) |official| {
        if (std.ascii.eqlIgnoreCase(host, official)) return true;
    }
    return false;
}

pub const isLocalApiBase = errors.isLocalApiBase;

pub const Usage = struct {
    has_usage: bool = false,
    input_tokens: u64 = 0,
    cached_tokens: ?u64 = null,
    cache_write_tokens: u64 = 0,
    output_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
    reported_cost_usd: ?f64 = null,
    billing_tier: ?BillingTier = null,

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

pub const CostState = union(enum) {
    uninitialized,
    known: f64,
    unknown,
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
    cost: CostState = .uninitialized,
    last_context_tokens: u64 = 0,
    last_cached_tokens: ?u64 = null,
    model_latency_s: f64 = 0.0,
    throttle_waits: u64 = 0,
    throttle_wait_s: f64 = 0.0,
    tool_calls: u64 = 0,
    bash_calls: u64 = 0,
    transcript_edits: u64 = 0,

    pub fn knownCost(self: Meta) ?f64 {
        return switch (self.cost) {
            .known => |v| v,
            else => null,
        };
    }

    pub fn costKnown(self: Meta) bool {
        return self.cost == .known;
    }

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

    pub fn accountWithDefaultPricing(
        self: *Meta,
        usage: Usage,
        default_pricing: ?ModelPricing,
        pricing_override: ?ModelPricing,
        allow_reported_cost: bool,
        effective_tier: BillingTier,
        latency_s: f64,
    ) ?f64 {
        const cost: ?f64 = blk: {
            if (pricing_override) |p| {
                if (usage.has_usage and isValidPricing(p)) break :blk validCost(computeTieredCost(usage, p));
            }
            if (usage.reported_cost_usd) |rc| {
                if (allow_reported_cost and validCost(rc) != null) break :blk rc;
            }
            const p = default_pricing orelse break :blk null;
            if (!usage.has_usage or !isValidPricing(p)) break :blk null;
            const mult = tierMultiplier(effective_tier) orelse break :blk null;
            break :blk validCost(computeTieredCost(usage, p) * mult);
        };
        self.cost = if (cost) |c| switch (self.cost) {
            .uninitialized => .{ .known = c },
            .known => |prev| if (validCost(prev + c)) |sum| .{ .known = sum } else .unknown,
            .unknown => .unknown,
        } else .unknown;

        self.model_calls +|= 1;
        self.input_tokens +|= usage.input_tokens;
        self.cached_tokens +|= usage.cachedTokensOrZero();
        self.cache_write_tokens +|= usage.cache_write_tokens;
        self.output_tokens +|= usage.output_tokens;
        self.reasoning_tokens +|= usage.reasoning_tokens;
        self.last_context_tokens = usage.input_tokens;
        self.last_cached_tokens = usage.cached_tokens;
        if (std.math.isFinite(latency_s) and latency_s >= 0.0) {
            const next_lat = round1(self.model_latency_s + latency_s);
            if (std.math.isFinite(next_lat)) self.model_latency_s = next_lat;
        }
        return cost;
    }

    fn validCost(c: f64) ?f64 {
        return if (std.math.isFinite(c) and c >= 0) c else null;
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

        var in_buf: [32]u8 = undefined;
        var out_buf: [32]u8 = undefined;
        const in_s = formatCommas(&in_buf, self.input_tokens);
        const out_s = formatCommas(&out_buf, self.output_tokens);
        try out.print(allocator, " | total in {s} out {s}", .{ in_s, out_s });

        if (self.knownCost()) |v| {
            var cost_val_buf: [32]u8 = undefined;
            const cost_s = json_util.formatFixed(&cost_val_buf, v, 2);
            try out.print(allocator, " | ${s}", .{cost_s});
            if (opts.max_cost_usd) |mc| {
                if (std.math.isFinite(mc) and mc > 0.0) {
                    var max_cost_buf: [32]u8 = undefined;
                    const max_cost_s = json_util.formatFixed(&max_cost_buf, mc, 2);
                    try out.print(allocator, "/${s}", .{max_cost_s});
                }
            }
        }

        var elapsed_buf: [32]u8 = undefined;
        const elapsed_ms: f64 = @floatFromInt(@max(@as(i64, 0), now_ms - self.t0_ms));
        const elapsed_min = elapsed_ms / 60000.0;
        const elapsed_s = json_util.formatFixed(&elapsed_buf, elapsed_min, 1);
        try out.print(allocator, " | {s} min", .{elapsed_s});

        return out.toOwnedSlice(allocator);
    }

    pub fn putUsageFields(self: *const Meta, allocator: Allocator, out: *json_util.ObjectMap) !void {
        try json_util.putInt(allocator, out, "model_calls", clampI64(self.model_calls));
        try json_util.putInt(allocator, out, "tool_calls", clampI64(self.tool_calls));
        try json_util.putInt(allocator, out, "input_tokens", clampI64(self.input_tokens));
        try json_util.putInt(allocator, out, "cached_tokens", clampI64(self.cached_tokens));
        try json_util.putInt(allocator, out, "cache_write_tokens", clampI64(self.cache_write_tokens));
        try json_util.putInt(allocator, out, "output_tokens", clampI64(self.output_tokens));
        try json_util.putInt(allocator, out, "reasoning_tokens", clampI64(self.reasoning_tokens));
        if (self.knownCost()) |v| {
            try json_util.putFloat(allocator, out, "cost_usd", round6(v));
        } else {
            try json_util.putValue(allocator, out, "cost_usd", .null);
        }
    }

    pub fn toUsageObject(self: *const Meta, allocator: Allocator) !json_util.ObjectMap {
        var out: json_util.ObjectMap = .empty;
        errdefer {
            for (out.keys()) |k| allocator.free(k);
            out.deinit(allocator);
        }
        try out.ensureTotalCapacity(allocator, 9);
        try json_util.putInt(allocator, &out, "turns", clampI64(self.turn));
        try self.putUsageFields(allocator, &out);
        return out;
    }
};

fn clampI64(v: u64) i64 {
    return @intCast(@min(v, @as(u64, std.math.maxInt(i64))));
}

pub fn round6(v: f64) f64 {
    const scaled = v * 1e6;
    return if (std.math.isFinite(scaled)) @round(scaled) / 1e6 else v;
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
    const c = m.accountWithDefaultPricing(.{
        .has_usage = true,
        .input_tokens = 1000,
        .cached_tokens = 850,
        .cache_write_tokens = 50,
        .output_tokens = 40,
    }, lookupPricing("claude-opus-5-5"), null, true, .standard, 1.2);
    try std.testing.expect(c != null);
    try std.testing.expectApproxEqAbs(@as(f64, 0.00162), c.?, 1e-9);
    try std.testing.expectEqual(@as(?u64, 850), m.last_cached_tokens);

    const line = try m.formatStatusLine(gpa, 1_000_000, 90_000);
    defer gpa.free(line);
    try std.testing.expectEqualStrings(
        "[harness] turn 1 | context 1,000 / 1,000,000 (85% cached) | total in 1,000 out 40 | $0.00 | 1.5 min",
        line,
    );

    var unk = Meta{ .turn = 2, .t0_ms = 0 };
    try std.testing.expect(unk.accountWithDefaultPricing(.{ .has_usage = true, .input_tokens = 500, .output_tokens = 10 }, lookupPricing("local-qwen4-35b-a3b"), null, true, .standard, 0.1) == null);
    try std.testing.expect(!unk.costKnown());
    try std.testing.expectEqual(@as(?u64, null), unk.last_cached_tokens);
    const unk_line = try unk.formatStatusLineWithOpts(gpa, .{ .max_cost_usd = 5.0 }, 0);
    defer gpa.free(unk_line);
    try std.testing.expect(std.mem.indexOfScalar(u8, unk_line, '$') == null);
    try std.testing.expect(std.mem.indexOf(u8, unk_line, "cached") == null);

    var bust = Meta{ .turn = 3, .t0_ms = 0 };
    _ = bust.accountWithDefaultPricing(.{ .has_usage = true, .input_tokens = 4000, .cached_tokens = 0, .output_tokens = 20 }, lookupPricing("claude-opus-5-5"), null, true, .standard, 0.5);
    const bust_line = try bust.formatStatusLine(gpa, 200_000, 60_000);
    defer gpa.free(bust_line);
    try std.testing.expect(std.mem.indexOf(u8, bust_line, "(0% cached)") != null);

    var budget = Meta{
        .turn = 18,
        .t0_ms = 0,
        .last_context_tokens = 18_240,
        .last_cached_tokens = 17_146,
        .input_tokens = 52_100,
        .output_tokens = 2_140,
        .cost = .{ .known = 0.06 },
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

    for ([_]f64{ 0.0, -1.0, std.math.nan(f64), std.math.inf(f64) }) |bad_mc| {
        const bad_line = try budget.formatStatusLineWithOpts(gpa, .{
            .max_cost_usd = bad_mc,
        }, 24_000);
        defer gpa.free(bad_line);
        try std.testing.expect(std.mem.indexOf(u8, bad_line, "| $0.06 | ") != null);
        try std.testing.expect(std.mem.indexOf(u8, bad_line, "/$") == null);
    }

    var rich = Meta{
        .turn = 14,
        .t0_ms = 10_000,
        .last_context_tokens = 123_456,
        .input_tokens = 2_500_000,
        .output_tokens = 45_000,
        .cost = .{ .known = 12.345 },
    };
    const skew_line = try rich.formatStatusLine(gpa, null, 5_000);
    defer gpa.free(skew_line);
    try std.testing.expect(std.mem.endsWith(u8, skew_line, "| $12.35 | 0.0 min"));
}

test "host+model pricing disambiguates open-weight hosts and respects reported_cost_usd" {
    const sample = Usage{
        .has_usage = true,
        .input_tokens = 1_000_000,
        .cached_tokens = 500_000,
        .output_tokens = 1_000_000,
    };

    var cb = Meta{ .turn = 1, .t0_ms = 0 };
    const cb_cost = cb.accountWithDefaultPricing(sample, lookupPricingForHost("https://api.cerebras.ai/v1", "gpt-oss-120b"), null, true, .standard, 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 1.10), cb_cost, 1e-6);

    var groq = Meta{ .turn = 1, .t0_ms = 0 };
    const groq_cost = groq.accountWithDefaultPricing(sample, lookupPricingForHost("https://api.groq.com/openai/v1", "gpt-oss-120b"), null, true, .standard, 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.7125), groq_cost, 1e-6);

    var or_meta = Meta{ .turn = 1, .t0_ms = 0 };
    var reported = sample;
    reported.reported_cost_usd = 0.42;
    const or_cost = or_meta.accountWithDefaultPricing(reported, lookupPricingForHost("https://openrouter.ai/api/v1", "gpt-oss-120b"), null, true, .standard, 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.42), or_cost, 1e-6);

    var ov_meta = Meta{ .turn = 1, .t0_ms = 0 };
    const ov_cost = ov_meta.accountWithDefaultPricing(reported, lookupPricingForHost("https://openrouter.ai/api/v1", "gpt-oss-120b"), flat(1.0, 1.0, 1.0, 2.0), true, .standard, 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), ov_cost, 1e-6);

    const spec = lookupModelForHost("https://api.cerebras.ai/v1", "qwen-3.8-27b");
    try std.testing.expectEqual(@as(?u64, 131_072), spec.context_window);
    try std.testing.expect(spec.pricing != null);
    try std.testing.expectEqual(@as(?u64, 262_144), lookupContextWindow("devstral-2512"));
    try std.testing.expectEqual(@as(?u64, null), lookupContextWindow("gemini-2.5-flash-lite"));
    try std.testing.expect(lookupPricing("gemini-2.5-flash-lite") != null);
}

test "effectiveCompactionThreshold 3-rule derivation across all model families and overrides" {
    const reserve: u64 = 16_384;

    try std.testing.expectEqual(@as(?u64, 1_050_000), lookupContextWindow("gpt-6.3-astra"));
    try std.testing.expectEqual(@as(u64, 244_800), effectiveCompactionThreshold("", "gpt-6.3-astra", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 244_800), effectiveCompactionThreshold("", "gpt-6.2-sol", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 83_616), effectiveCompactionThreshold("", "claude-haiku-5-5", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 180_000), effectiveCompactionThreshold("", "gemini-2.5-pro", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 180_000), effectiveCompactionThreshold("", "grok-4.7", null, null, reserve));

    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "claude-opus-5-6", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "claude-opus-5-5", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "claude-sonnet-5-6", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "gemini-4-neon", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 230_400), effectiveCompactionThreshold("", "deepseek-v4-pro", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 114_688), effectiveCompactionThreshold("https://api.cerebras.ai/v1", "qwen-3.8-27b", null, null, reserve));

    try std.testing.expectEqual(@as(u64, 24_576), effectiveCompactionThreshold("", "local-model", 32_768, null, reserve));
    try std.testing.expectEqual(@as(u64, 12_288), effectiveCompactionThreshold("", "local-model", 16_384, null, reserve));

    try std.testing.expectEqual(@as(u64, 50_000), effectiveCompactionThreshold("", "gpt-6.2-sol", null, 50_000, reserve));
    try std.testing.expectEqual(@as(u64, 1), effectiveCompactionThreshold("", "gpt-6.2-sol", null, 0, reserve));

    try std.testing.expectEqual(@as(?u64, 1_000_000), lookupContextWindow("anthropic/claude-sonnet-4.6"));
    try std.testing.expect(lookupPricing("anthropic/claude-sonnet-4.6") != null);
    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "anthropic/claude-sonnet-4.6", null, null, reserve));

    try std.testing.expectEqual(@as(?u64, 1_000_000), lookupContextWindow("anthropic/claude-opus-5.6"));
    try std.testing.expect(lookupPricing("anthropic/claude-opus-5.6") != null);
    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "anthropic/claude-opus-5.6", null, null, reserve));

    try std.testing.expectEqual(@as(?u64, 1_000_000), lookupContextWindow("anthropic/claude-sonnet-5.6"));
    try std.testing.expect(lookupPricing("anthropic/claude-sonnet-5.6") != null);
    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "anthropic/claude-sonnet-5.6", null, null, reserve));

    try std.testing.expectEqual(@as(?u64, 1_000_000), lookupContextWindow("anthropic/claude-opus-5.5"));
    try std.testing.expect(lookupPricing("anthropic/claude-opus-5.5") != null);
    try std.testing.expectEqual(@as(u64, 360_000), effectiveCompactionThreshold("", "anthropic/claude-opus-5.5", null, null, reserve));

    try std.testing.expectEqual(@as(?u64, 1_000_000), lookupContextWindow("anthropic/claude-haiku-5.5"));
    try std.testing.expect(lookupPricing("anthropic/claude-haiku-5.5") != null);
    try std.testing.expectEqual(@as(u64, 83_616), effectiveCompactionThreshold("", "anthropic/claude-haiku-5.5", null, null, reserve));

    try std.testing.expectEqual(@as(u64, 20_000), effectiveKeepRecent(20_000, 114_688));
    try std.testing.expectEqual(@as(u64, 4_096), effectiveKeepRecent(20_000, 12_288));
}

test "model registry: OpenAI GPT-5/4.1/o-series, qwen4-35b-a3b, and host-scoped qwen-3.8-27b" {
    const reserve: u64 = 16_384;

    const cb_qwen = lookupModelForHost("https://api.cerebras.ai/v1", "qwen-3.8-27b");
    try std.testing.expectEqual(@as(?u64, 131_072), cb_qwen.context_window);
    try std.testing.expect(cb_qwen.pricing != null);
    try std.testing.expectApproxEqAbs(@as(f64, 0.99 / 1e6), cb_qwen.pricing.?.standard.input, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 1.49 / 1e6), cb_qwen.pricing.?.standard.output, 1e-12);

    const local_qwen = lookupModelForHost("http://127.0.0.1:8080/v1", "qwen-3.8-27b");
    try std.testing.expectEqual(@as(?u64, 262_144), local_qwen.context_window);
    try std.testing.expect(local_qwen.pricing == null);

    var local_meta = Meta{ .turn = 1, .t0_ms = 0 };
    try std.testing.expect(local_meta.accountWithDefaultPricing(
        .{ .has_usage = true, .input_tokens = 1000, .output_tokens = 200 },
        local_qwen.pricing,
        null,
        true,
        .standard,
        0.2,
    ) == null);
    try std.testing.expect(!local_meta.costKnown());

    const q4 = lookupModelForHost("", "qwen4-35b-a3b");
    try std.testing.expectEqual(@as(?u64, 262_144), q4.context_window);
    try std.testing.expect(q4.pricing == null);
    try std.testing.expectEqual(@as(?u64, 262_144), lookupContextWindow("local-qwen4-35b-a3b"));

    try std.testing.expectEqual(@as(?u64, 400_000), lookupContextWindow("gpt-5"));
    try std.testing.expectEqual(@as(?u64, 400_000), lookupContextWindow("gpt-5.2"));
    try std.testing.expectEqual(@as(?u64, 400_000), lookupContextWindow("gpt-5-mini"));
    try std.testing.expectEqual(@as(?u64, 1_047_576), lookupContextWindow("gpt-4.1"));
    try std.testing.expectEqual(@as(?u64, 200_000), lookupContextWindow("o3"));
    try std.testing.expectEqual(@as(?u64, 200_000), lookupContextWindow("o4-mini"));

    var m_gpt5 = Meta{ .turn = 1, .t0_ms = 0 };
    const c_gpt5 = m_gpt5.accountWithDefaultPricing(.{
        .has_usage = true,
        .input_tokens = 1_000_000,
        .cached_tokens = 400_000,
        .output_tokens = 100_000,
    }, lookupPricing("gpt-5"), null, true, .standard, 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 1.80), c_gpt5, 1e-6);

    var m_o3 = Meta{ .turn = 1, .t0_ms = 0 };
    const c_o3 = m_o3.accountWithDefaultPricing(.{
        .has_usage = true,
        .input_tokens = 1_000_000,
        .cached_tokens = 500_000,
        .output_tokens = 250_000,
    }, lookupPricing("o3"), null, true, .standard, 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 3.25), c_o3, 1e-6);
    try std.testing.expectEqual(@as(u64, 180_000), effectiveCompactionThreshold("", "o3", null, null, reserve));

    try std.testing.expectEqual(@as(?u64, 1_050_000), lookupContextWindow("gpt-5.4"));
    try std.testing.expectEqual(@as(u64, 244_800), effectiveCompactionThreshold("", "gpt-5.4", null, null, reserve));

    var m54_std = Meta{ .turn = 1, .t0_ms = 0 };
    const c54_std = m54_std.accountWithDefaultPricing(.{
        .has_usage = true,
        .input_tokens = 100_000,
        .cached_tokens = 50_000,
        .output_tokens = 10_000,
    }, lookupPricing("gpt-5.4"), null, true, .standard, 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.2875), c54_std, 1e-6);

    var m54_long = Meta{ .turn = 1, .t0_ms = 0 };
    const c54_long = m54_long.accountWithDefaultPricing(.{
        .has_usage = true,
        .input_tokens = 300_000,
        .cached_tokens = 100_000,
        .output_tokens = 10_000,
    }, lookupPricing("gpt-5.4"), null, true, .standard, 0.5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 1.275), c54_long, 1e-6);
}

test "meter rejects negative/NaN/Inf costs & pricing, saturates u64 tokens, and honors pricing_override cliff" {
    var m = Meta{ .turn = 1, .t0_ms = 0 };
    _ = m.accountWithDefaultPricing(.{ .reported_cost_usd = 0.50 }, null, null, true, .standard, 0.2);
    try std.testing.expectEqual(@as(f64, 0.50), m.knownCost().?);
    for ([_]f64{ -10.0, std.math.nan(f64), std.math.inf(f64) }) |bad| {
        try std.testing.expect(m.accountWithDefaultPricing(.{ .reported_cost_usd = bad }, null, null, true, .standard, bad) == null);
        try std.testing.expect(m.cost == .unknown);
    }
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), m.model_latency_s, 1e-9);
    const bad_pricing = ModelPricing{
        .standard = .{ .input = -1.0, .cached_input = 0.0, .cache_write = 0.0, .output = std.math.inf(f64) },
    };
    try std.testing.expect(m.accountWithDefaultPricing(.{ .has_usage = true }, null, bad_pricing, true, .standard, 0.1) == null);

    var sat = Meta{ .input_tokens = std.math.maxInt(u64) - 5, .cached_tokens = std.math.maxInt(u64) - 2 };
    _ = sat.accountWithDefaultPricing(.{
        .has_usage = true,
        .input_tokens = 100,
        .cached_tokens = 50,
        .cache_write_tokens = std.math.maxInt(u64),
        .output_tokens = 10,
    }, lookupPricing("gpt-5"), null, true, .standard, 0.1);
    try std.testing.expectEqual(std.math.maxInt(u64), sat.input_tokens);
    try std.testing.expectEqual(std.math.maxInt(u64), sat.cached_tokens);

    const custom_tiered = ModelPricing{
        .standard = .{ .input = 1.0e-6, .cached_input = 0.1e-6, .cache_write = 1.0e-6, .output = 2.0e-6 },
        .long = .{ .input = 2.0e-6, .cached_input = 0.2e-6, .cache_write = 2.0e-6, .output = 4.0e-6 },
        .long_above = 100_000,
    };
    const thr = effectiveCompactionThresholdWithPricing("", "custom-1m-model", 1_000_000, null, 16_384, custom_tiered);
    try std.testing.expectEqual(@as(u64, 83_616), thr);
}

test "packed BUILTIN_MODELS stays compact and lossless across all 73 models and 17 tiered specs" {
    try std.testing.expectEqual(@as(usize, 73), BUILTIN_MODELS.len);
    try std.testing.expect(@sizeOf(PackedModelSpec) <= 12);

    var tiered_count: usize = 0;
    for (BUILTIN_MODELS) |row| {
        if (row.long_idx != NONE_IDX) tiered_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 17), tiered_count);

    const astra63 = lookupPricing("gpt-6.3-astra").?;
    try std.testing.expectApproxEqAbs(@as(f64, 8.0 / 1e6), astra63.standard.input, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 40.0 / 1e6), astra63.standard.output, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 16.0 / 1e6), astra63.long.?.input, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 60.0 / 1e6), astra63.long.?.output, 1e-18);
    try std.testing.expectEqual(@as(u64, LONG_CONTEXT_ABOVE), astra63.long_above);

    const ds_flash = lookupPricing("deepseek-v4-flash").?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.15 / 1e6), ds_flash.standard.input, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 0.003 / 1e6), ds_flash.standard.cached_input, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 0.60 / 1e6), ds_flash.standard.output, 1e-18);

    const astra = lookupPricing("gpt-6-astra").?;
    try std.testing.expectApproxEqAbs(@as(f64, 12.50 / 1e6), astra.standard.cache_write, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 75.0 / 1e6), astra.long.?.output, 1e-18);
    try std.testing.expectEqual(@as(u64, LONG_CONTEXT_ABOVE), astra.long_above);

    const qwen_flash = lookupPricing("qwen3.8-flash").?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.016 / 1e6), qwen_flash.standard.cached_input, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 0.47 / 1e6), qwen_flash.standard.output, 1e-18);

    const haiku = lookupPricing("claude-haiku-5-5").?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.125 / 1e6), haiku.standard.cache_write, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 0.625 / 1e6), haiku.long.?.cache_write, 1e-18);
    try std.testing.expectEqual(@as(u64, 100_000), haiku.long_above);

    const opus56 = lookupPricing("claude-opus-5-6").?;
    try std.testing.expectApproxEqAbs(@as(f64, 4.0 / 1e6), opus56.standard.input, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 0.20 / 1e6), opus56.standard.cached_input, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 5.0 / 1e6), opus56.standard.cache_write, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 20.0 / 1e6), opus56.standard.output, 1e-18);

    const sonnet56 = lookupPricing("claude-sonnet-5-6").?;
    try std.testing.expectApproxEqAbs(@as(f64, 2.0 / 1e6), sonnet56.standard.input, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 0.10 / 1e6), sonnet56.standard.cached_input, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 2.50 / 1e6), sonnet56.standard.cache_write, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 10.0 / 1e6), sonnet56.standard.output, 1e-18);
}

test "Meta.toUsageObject emits all usage keys and clamps u64 values to i64" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const m = Meta{
        .turn = 4,
        .model_calls = 6,
        .tool_calls = 3,
        .input_tokens = std.math.maxInt(u64),
        .cached_tokens = 1200,
        .cache_write_tokens = 50,
        .output_tokens = 300,
        .reasoning_tokens = 75,
        .cost = .{ .known = 0.125 },
    };
    const obj = try m.toUsageObject(arena.allocator());
    const v = json_util.Value{ .object = obj };
    try std.testing.expectEqual(@as(?i64, 4), json_util.getInt(v, "turns"));
    try std.testing.expectEqual(@as(?i64, 6), json_util.getInt(v, "model_calls"));
    try std.testing.expectEqual(@as(?i64, 3), json_util.getInt(v, "tool_calls"));
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), json_util.getInt(v, "input_tokens"));
    try std.testing.expectEqual(@as(?i64, 1200), json_util.getInt(v, "cached_tokens"));
    try std.testing.expectEqual(@as(?i64, 50), json_util.getInt(v, "cache_write_tokens"));
    try std.testing.expectEqual(@as(?i64, 300), json_util.getInt(v, "output_tokens"));
    try std.testing.expectEqual(@as(?i64, 75), json_util.getInt(v, "reasoning_tokens"));
    try std.testing.expectApproxEqAbs(@as(f64, 0.125), json_util.getFloat(v, "cost_usd").?, 1e-9);
}

test "grok-4.7-build-fast pricing (2x grok-4.7), 256k context window, and 180k compaction threshold" {
    const reserve: u64 = 16_384;

    try std.testing.expectEqual(@as(?u64, 256_000), lookupContextWindow("grok-4.7-build-fast"));
    try std.testing.expectEqual(@as(?u64, 256_000), lookupContextWindow("grok-4.7"));
    try std.testing.expectEqual(@as(?u64, 256_000), lookupContextWindow("grok-4.6"));
    try std.testing.expectEqual(@as(?u64, 256_000), lookupContextWindow("grok-4.5"));

    try std.testing.expectEqual(@as(u64, 180_000), effectiveCompactionThreshold("", "grok-4.7-build-fast", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 180_000), effectiveCompactionThreshold("", "grok-4.7", null, null, reserve));
    try std.testing.expectEqual(@as(u64, 180_000), effectiveCompactionThreshold("", "grok-4.7", 500_000, null, reserve));

    const p_base = lookupPricing("grok-4.7").?;
    const p_fast = lookupPricing("grok-4.7-build-fast").?;
    try std.testing.expectEqual(@as(u64, 200_000), p_fast.long_above);
    try std.testing.expectApproxEqAbs(p_base.standard.input * 2.0, p_fast.standard.input, 1e-18);
    try std.testing.expectApproxEqAbs(p_base.standard.cached_input * 2.0, p_fast.standard.cached_input, 1e-18);
    try std.testing.expectApproxEqAbs(p_base.standard.cache_write * 2.0, p_fast.standard.cache_write, 1e-18);
    try std.testing.expectApproxEqAbs(p_base.standard.output * 2.0, p_fast.standard.output, 1e-18);
    try std.testing.expectApproxEqAbs(p_base.long.?.input * 2.0, p_fast.long.?.input, 1e-18);
    try std.testing.expectApproxEqAbs(p_base.long.?.cached_input * 2.0, p_fast.long.?.cached_input, 1e-18);
    try std.testing.expectApproxEqAbs(p_base.long.?.cache_write * 2.0, p_fast.long.?.cache_write, 1e-18);
    try std.testing.expectApproxEqAbs(p_base.long.?.output * 2.0, p_fast.long.?.output, 1e-18);

    const std_usage = Usage{ .has_usage = true, .input_tokens = 100_000, .cached_tokens = 40_000, .output_tokens = 10_000 };
    var m_base = Meta{ .turn = 1, .t0_ms = 0 };
    var m_fast = Meta{ .turn = 1, .t0_ms = 0 };
    const c_base = m_base.accountWithDefaultPricing(std_usage, lookupPricing("grok-4.7"), null, true, .standard, 0.5).?;
    const c_fast = m_fast.accountWithDefaultPricing(std_usage, lookupPricing("grok-4.7-build-fast"), null, true, .standard, 0.5).?;
    try std.testing.expectApproxEqAbs(c_base * 2.0, c_fast, 1e-9);

    const long_usage = Usage{ .has_usage = true, .input_tokens = 250_000, .cached_tokens = 100_000, .output_tokens = 20_000 };
    var ml_base = Meta{ .turn = 1, .t0_ms = 0 };
    var ml_fast = Meta{ .turn = 1, .t0_ms = 0 };
    const cl_base = ml_base.accountWithDefaultPricing(long_usage, lookupPricing("grok-4.7"), null, true, .standard, 0.5).?;
    const cl_fast = ml_fast.accountWithDefaultPricing(long_usage, lookupPricing("grok-4.7-build-fast"), null, true, .standard, 0.5).?;
    try std.testing.expectApproxEqAbs(cl_base * 2.0, cl_fast, 1e-9);
}

test "billing tiers, host classifiers, honest cost accounting, and null cost_usd on unmetered Meta" {
    // tierMultiplier
    try std.testing.expectEqual(@as(?f64, 1.0), tierMultiplier(.standard));
    try std.testing.expectEqual(@as(?f64, 2.0), tierMultiplier(.fast_2x));
    try std.testing.expectEqual(@as(?f64, 0.5), tierMultiplier(.flex_half));
    try std.testing.expectEqual(@as(?f64, null), tierMultiplier(.unmetered));

    // classifyOpenAiTier
    try std.testing.expectEqual(@as(?BillingTier, null), classifyOpenAiTier(null));
    try std.testing.expectEqual(@as(?BillingTier, null), classifyOpenAiTier(""));
    try std.testing.expectEqual(@as(?BillingTier, null), classifyOpenAiTier("   "));
    try std.testing.expectEqual(@as(?BillingTier, .standard), classifyOpenAiTier("default"));
    try std.testing.expectEqual(@as(?BillingTier, .standard), classifyOpenAiTier("AUTO"));
    try std.testing.expectEqual(@as(?BillingTier, .standard), classifyOpenAiTier("Standard"));
    try std.testing.expectEqual(@as(?BillingTier, .fast_2x), classifyOpenAiTier("priority"));
    try std.testing.expectEqual(@as(?BillingTier, .fast_2x), classifyOpenAiTier("FAST"));
    try std.testing.expectEqual(@as(?BillingTier, .flex_half), classifyOpenAiTier("flex"));
    try std.testing.expectEqual(@as(?BillingTier, .unmetered), classifyOpenAiTier("ultrafast"));
    try std.testing.expectEqual(@as(?BillingTier, .unmetered), classifyOpenAiTier("scale"));
    try std.testing.expectEqual(@as(?BillingTier, .unmetered), classifyOpenAiTier("custom_tier"));

    // classifyAnthropicSpeed
    try std.testing.expectEqual(@as(?BillingTier, null), classifyAnthropicSpeed(null));
    try std.testing.expectEqual(@as(?BillingTier, null), classifyAnthropicSpeed(""));
    try std.testing.expectEqual(@as(?BillingTier, null), classifyAnthropicSpeed(" \t\r\n"));
    try std.testing.expectEqual(@as(?BillingTier, .standard), classifyAnthropicSpeed("standard"));
    try std.testing.expectEqual(@as(?BillingTier, .standard), classifyAnthropicSpeed("DEFAULT"));
    try std.testing.expectEqual(@as(?BillingTier, .fast_2x), classifyAnthropicSpeed("fast"));
    try std.testing.expectEqual(@as(?BillingTier, .fast_2x), classifyAnthropicSpeed("FAST"));
    try std.testing.expectEqual(@as(?BillingTier, .unmetered), classifyAnthropicSpeed("priority"));
    try std.testing.expectEqual(@as(?BillingTier, .unmetered), classifyAnthropicSpeed("ultrafast"));
    try std.testing.expectEqual(@as(?BillingTier, .unmetered), classifyAnthropicSpeed("batch"));

    // isOfficialCloudApiHost
    try std.testing.expect(isOfficialCloudApiHost("https://api.openai.com/v1"));
    try std.testing.expect(isOfficialCloudApiHost("https://API.OPENAI.COM:443/v1"));
    try std.testing.expect(isOfficialCloudApiHost("https://api.anthropic.com"));
    try std.testing.expect(isOfficialCloudApiHost("https://api.x.ai/v1"));
    try std.testing.expect(isOfficialCloudApiHost("https://api.cerebras.ai/v1"));
    try std.testing.expect(isOfficialCloudApiHost("https://generativelanguage.googleapis.com/v1beta/openai"));
    try std.testing.expect(!isOfficialCloudApiHost("http://api.openai.com/v1"));
    try std.testing.expect(!isOfficialCloudApiHost("https://api.openai.com:8443/v1"));
    try std.testing.expect(!isOfficialCloudApiHost("https://user@api.openai.com/v1"));
    try std.testing.expect(!isOfficialCloudApiHost("https://user:pass@api.openai.com/v1"));
    try std.testing.expect(!isOfficialCloudApiHost("https://api.openai.com/v1?x=1"));
    try std.testing.expect(!isOfficialCloudApiHost("https://api.openai.com/v1#frag"));
    try std.testing.expect(!isOfficialCloudApiHost("https://api.openai.com.evil.com/v1"));
    try std.testing.expect(!isOfficialCloudApiHost("https://openrouter.ai/api/v1"));
    try std.testing.expect(!isOfficialCloudApiHost("https://cli-chat-proxy.grok.com/v1"));
    try std.testing.expect(!isOfficialCloudApiHost("http://127.0.0.1:8080/v1"));
    try std.testing.expect(!isOfficialCloudApiHost("unix:///tmp/llm.sock"));
    try std.testing.expect(!isOfficialCloudApiHost(""));

    try std.testing.expect(isLocalApiBase("http://localhost.:8080/v1"));
    try std.testing.expect(isLocalApiBase("http://[0:0:0:0:0:0:0:1]:8181"));
    try std.testing.expect(isLocalApiBase("0:0:0:0:0:0:0:1"));
    try std.testing.expect(isLocalApiBase("http://[::]:8000"));
    try std.testing.expect(isLocalApiBase("http://127.255.0.3"));
    try std.testing.expect(!isLocalApiBase("http://127.256.0.3"));
    try std.testing.expect(isLocalApiBase("unix:///tmp/qwengine.sock"));
    try std.testing.expect(isLocalApiBase("UNIX:///tmp/qwengine.sock"));
    try std.testing.expect(isLocalApiBase("http+unix:///tmp/qwengine.sock"));
    try std.testing.expect(isLocalApiBase("http://127.0.0.1:8080/v1"));
    try std.testing.expect(isLocalApiBase("https://127.0.0.1/v1"));
    try std.testing.expect(isLocalApiBase("http://127.0.1.1:8000/v1"));
    try std.testing.expect(isLocalApiBase("http://localhost:11434/v1"));
    try std.testing.expect(isLocalApiBase("http://LOCALHOST/v1"));
    try std.testing.expect(isLocalApiBase("http://[::1]:8080/v1"));
    try std.testing.expect(isLocalApiBase("localhost:8080"));
    try std.testing.expect(isLocalApiBase("127.0.0.1:8080"));
    try std.testing.expect(isLocalApiBase("::1"));
    try std.testing.expect(isLocalApiBase("[::1]"));
    try std.testing.expect(!isLocalApiBase("http://127.0.0.1.evil.com/v1"));
    try std.testing.expect(!isLocalApiBase("https://localhost.evil.com/v1"));
    try std.testing.expect(!isLocalApiBase("https://127.0.0.1@api.openai.com/v1"));
    try std.testing.expect(!isLocalApiBase("https://api.openai.com/v1"));
    try std.testing.expect(!isLocalApiBase("https://openrouter.ai/api/v1"));
    try std.testing.expect(!isLocalApiBase(""));

    // accountWithDefaultPricing precedence & multipliers
    const sample = Usage{ .has_usage = true, .input_tokens = 1_000_000, .output_tokens = 100_000 };
    const p = lookupPricing("gpt-5").?; // input 1.25/M, output 10/M => 1.25 + 1.00 = 2.25

    var m_std = Meta{};
    try std.testing.expectApproxEqAbs(@as(f64, 2.25), m_std.accountWithDefaultPricing(sample, p, null, true, .standard, 0.1).?, 1e-6);
    try std.testing.expect(m_std.costKnown());

    var m_fast = Meta{};
    try std.testing.expectApproxEqAbs(@as(f64, 4.50), m_fast.accountWithDefaultPricing(sample, p, null, true, .fast_2x, 0.1).?, 1e-6);
    try std.testing.expect(m_fast.costKnown());

    var m_flex = Meta{};
    try std.testing.expectApproxEqAbs(@as(f64, 1.125), m_flex.accountWithDefaultPricing(sample, p, null, true, .flex_half, 0.1).?, 1e-6);
    try std.testing.expect(m_flex.costKnown());

    var m_unm_tier = Meta{};
    try std.testing.expect(m_unm_tier.accountWithDefaultPricing(sample, p, null, true, .unmetered, 0.1) == null);
    try std.testing.expect(!m_unm_tier.costKnown());
    try std.testing.expect(m_unm_tier.cost == .unknown);

    var m_disallowed = Meta{};
    try std.testing.expect(m_disallowed.accountWithDefaultPricing(sample, null, null, true, .standard, 0.1) == null);
    try std.testing.expect(!m_disallowed.costKnown());

    // Explicit pricing_override applies at 1.0x even when no built-in pricing & tier=.unmetered.
    var m_ovr = Meta{};
    const ovr = flat(2.0, 0.5, 2.0, 10.0); // 2.0 + 1.0 = 3.0
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), m_ovr.accountWithDefaultPricing(sample, null, ovr, false, .unmetered, 0.1).?, 1e-6);
    try std.testing.expect(m_ovr.costKnown());

    // Server-reported cost applies even when no built-in pricing & tier=.unmetered.
    var rep = sample;
    rep.reported_cost_usd = 0.77;
    var m_rep = Meta{};
    try std.testing.expectApproxEqAbs(@as(f64, 0.77), m_rep.accountWithDefaultPricing(rep, null, null, true, .unmetered, 0.1).?, 1e-6);
    try std.testing.expect(m_rep.costKnown());

    // Once an earlier call is unmetered, the cumulative cost stays unknown.
    try std.testing.expect(m_disallowed.accountWithDefaultPricing(rep, p, null, false, .standard, 0.1) != null);
    try std.testing.expect(!m_disallowed.costKnown());

    // Meta.putUsageFields / toUsageObject emits JSON null for unknown cost.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const unk_obj = try m_unm_tier.toUsageObject(arena.allocator());
    const cost_val = unk_obj.get("cost_usd").?;
    try std.testing.expect(cost_val == .null);
}

test "meter distinguishes absent and zero usage, accumulates sub-micro costs and rounds only at output" {
    const p = flat(0.1, 0.1, 0.1, 0.1);
    var m = Meta{};
    try std.testing.expect(m.cost == .uninitialized);
    try std.testing.expect(m.knownCost() == null);
    try std.testing.expectEqual(@as(?f64, 0), m.accountWithDefaultPricing(.{ .has_usage = true }, p, null, true, .standard, 0));
    for (0..12) |_| {
        _ = m.accountWithDefaultPricing(.{ .has_usage = true, .input_tokens = 1 }, p, null, true, .standard, 0);
    }
    try std.testing.expectApproxEqAbs(@as(f64, 1.2e-6), m.knownCost().?, 1e-15);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const usage = try m.toUsageObject(arena.allocator());
    try std.testing.expectEqual(@as(f64, 1e-6), usage.get("cost_usd").?.float);
    try std.testing.expect(m.accountWithDefaultPricing(.{}, p, p, true, .standard, 0) == null);
    try std.testing.expect(m.cost == .unknown);
    _ = m.accountWithDefaultPricing(.{ .reported_cost_usd = 1 }, null, null, true, .standard, 0);
    try std.testing.expect(m.cost == .unknown);
    var recovered = Meta{ .cost = .unknown };
    _ = recovered.accountWithDefaultPricing(.{ .has_usage = true }, p, null, true, .standard, 0);
    try std.testing.expect(recovered.cost == .unknown);
}

test "meter toUsageObject releases keys on allocation failure" {
    const Check = struct {
        fn run(allocator: Allocator) !void {
            const meta = Meta{};
            var obj = try meta.toUsageObject(allocator);
            defer obj.deinit(allocator);
            for (obj.keys()) |key| allocator.free(key);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}
