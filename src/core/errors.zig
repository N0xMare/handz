const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");
const output = @import("output.zig");

pub const USAGE_LIMIT_CODE = "subscription_sharing_usage_limit_exceeded";
pub const USAGE_URL = "https://chatgpt.com/settings/usage";
pub const MAX_ERROR_DETAIL_DEPTH: u8 = 4;

pub const NON_RETRYABLE_CODES = [_][]const u8{
    "subscription_sharing_usage_limit_exceeded",
    "subscription_sharing_user_not_eligible",
    "subscription_sharing_unsupported_capability",
    "subscription_sharing_route_not_supported",
    "subscription_sharing_invalid_user",
    "chatpass_v2_scope_not_authorized",
    "chatpass_v2_invalid_authorization_context",
    "insufficient_quota",
    "quota_exceeded",
    "usage_limit_reached",
    "billing_hard_limit_reached",
    "invalid_api_key",
    "authentication_error",
    "permission_error",
    "invalid_request_error",
    "context_length_exceeded",
    "model_not_found",
    "content_policy_violation",
    "content_filter",
    "policy_violation",
    "safety_filter",
};

pub const POLICY_REJECTION_CODES = [_][]const u8{
    "content_policy_violation",
    "content_filter",
    "policy_violation",
    "safety_filter",
};

pub const POLICY_REJECTION_PATTERNS = [_][]const u8{
    "cybersecurity risk",
    "content_policy_violation",
    "content_filter",
    "policy_violation",
    "flagged for possible",
    "safety_filter",
};

comptime {
    std.debug.assert(MAX_ERROR_DETAIL_DEPTH >= 2 and MAX_ERROR_DETAIL_DEPTH <= 16);
    std.debug.assert(NON_RETRYABLE_CODES.len > 0);
    var has_usage_limit = false;
    for (NON_RETRYABLE_CODES, 0..) |code, i| {
        std.debug.assert(code.len > 0);
        if (std.mem.eql(u8, code, USAGE_LIMIT_CODE)) has_usage_limit = true;
        for (NON_RETRYABLE_CODES[i + 1 ..]) |other| {
            std.debug.assert(!std.mem.eql(u8, code, other));
        }
    }
    std.debug.assert(has_usage_limit);
}

pub fn isNonRetryableCode(code: ?[]const u8) bool {
    const c = code orelse return false;
    for (NON_RETRYABLE_CODES) |item| {
        if (std.mem.eql(u8, c, item)) return true;
    }
    return false;
}

/// Returns true for deterministic provider policy / content-safety rejections that will not
/// succeed on retry or transport fallback.
pub fn isPolicyRejection(code: ?[]const u8, body: []const u8) bool {
    if (code) |c| {
        for (POLICY_REJECTION_CODES) |item| {
            if (std.ascii.eqlIgnoreCase(c, item)) return true;
        }
    }
    for (POLICY_REJECTION_PATTERNS) |pat| {
        if (containsIgnoreCase(body, pat)) return true;
    }
    return false;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return json_util.indexOfIgnoreCase(haystack, needle) != null;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub fn containsWordIgnoreCase(haystack: []const u8, word: []const u8) bool {
    if (word.len == 0 or word.len > haystack.len) return false;
    var i: usize = 0;
    while (i + word.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + word.len], word)) {
            const left_ok = (i == 0) or !isWordChar(haystack[i - 1]);
            const right_ok = (i + word.len == haystack.len) or !isWordChar(haystack[i + word.len]);
            if (left_ok and right_ok) return true;
        }
    }
    return false;
}

fn containsOrderIgnoreCase(haystack: []const u8, a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0 or a.len + b.len > haystack.len) return false;
    const first_a = json_util.indexOfIgnoreCase(haystack, a) orelse return false;
    return containsIgnoreCase(haystack[first_a + a.len ..], b);
}

/// HTTP 400 effort validation error: cannot be repaired by rewriting conversation or stripping thinking.
pub fn isEffortError(status: u16, body: []const u8) bool {
    if (status != 400) return false;
    return containsWordIgnoreCase(body, "effort") or containsWordIgnoreCase(body, "reasoning_effort");
}

/// Returns true for context-window overflow errors and false for rate limits or throttling.
pub fn isOverflowError(status: u16, code: ?[]const u8, body: []const u8) bool {
    if (containsIgnoreCase(body, "rate limit") or
        containsIgnoreCase(body, "too many requests") or
        containsIgnoreCase(body, "throttl"))
    {
        return false;
    }
    if (status == 413) return true;
    if (code) |c| {
        if (std.mem.eql(u8, c, "context_length_exceeded")) return true;
    }
    return (containsOrderIgnoreCase(body, "context_length", "exceed") or
        containsOrderIgnoreCase(body, "context_length", "limit") or
        containsOrderIgnoreCase(body, "context length", "exceed") or
        containsOrderIgnoreCase(body, "context length", "limit") or
        containsOrderIgnoreCase(body, "context_window", "exceed") or
        containsOrderIgnoreCase(body, "context_window", "limit") or
        containsOrderIgnoreCase(body, "context window", "exceed") or
        containsOrderIgnoreCase(body, "context window", "limit") or
        containsOrderIgnoreCase(body, "exceeds", "context window") or
        containsOrderIgnoreCase(body, "exceeds", "context length") or
        containsIgnoreCase(body, "maximum context") or
        containsIgnoreCase(body, "prompt is too long") or
        containsIgnoreCase(body, "prompt too long") or
        containsOrderIgnoreCase(body, "input token count", "exceeds") or
        containsIgnoreCase(body, "maximum prompt length") or
        containsIgnoreCase(body, "exceeded model token limit") or
        containsIgnoreCase(body, "context window exceeds") or
        containsIgnoreCase(body, "reduce the length of the messages") or
        containsIgnoreCase(body, "exceeds the available context size"));
}

pub fn isContextFullError(code: ?[]const u8, body: []const u8) bool {
    if (code) |c| {
        if (std.mem.eql(u8, c, "context_length_exceeded")) return true;
    }
    return containsIgnoreCase(body, "context length") or
        containsIgnoreCase(body, "context window") or
        containsIgnoreCase(body, "maximum context") or
        containsIgnoreCase(body, "prompt is too long") or
        containsOrderIgnoreCase(body, "input token count", "exceeds");
}

pub fn isUnpairedToolError(body: []const u8) bool {
    return containsIgnoreCase(body, "`tool_use` ids were found without `tool_result` blocks") or
        containsIgnoreCase(body, "No tool output found for function call") or
        containsIgnoreCase(body, "must be followed by tool messages responding to each") or
        containsIgnoreCase(body, "number of function response parts") or
        containsIgnoreCase(body, "not the same number of function calls and responses");
}

pub fn isImageInputError(body: []const u8) bool {
    if (containsIgnoreCase(body, "input_image image_url normalization error")) return true;
    if (containsWordIgnoreCase(body, "invalid image")) return true;
    // \binvalid_image(?:_[a-z]+)?\b
    var i: usize = 0;
    const prefix = "invalid_image";
    while (i + prefix.len <= body.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(body[i .. i + prefix.len], prefix)) {
            const left_ok = (i == 0) or !isWordChar(body[i - 1]);
            if (!left_ok) continue;
            var end = i + prefix.len;
            if (end < body.len and body[end] == '_') {
                end += 1;
                const alpha_start = end;
                while (end < body.len and std.ascii.isAlphabetic(body[end])) : (end += 1) {}
                if (end == alpha_start) continue;
            }
            const right_ok = (end == body.len) or !isWordChar(body[end]);
            if (right_ok) return true;
        }
    }
    // \bimage data\b.*\b(?:invalid|valid image|decode)\b
    var pos: usize = 0;
    const idata = "image data";
    while (pos + idata.len <= body.len) : (pos += 1) {
        if (std.ascii.eqlIgnoreCase(body[pos .. pos + idata.len], idata)) {
            const left_ok = (pos == 0) or !isWordChar(body[pos - 1]);
            const right_ok = (pos + idata.len == body.len) or !isWordChar(body[pos + idata.len]);
            if (left_ok and right_ok) {
                const tail = body[pos + idata.len ..];
                if (containsWordIgnoreCase(tail, "invalid") or
                    containsWordIgnoreCase(tail, "valid image") or
                    containsWordIgnoreCase(tail, "decode"))
                {
                    return true;
                }
            }
        }
    }
    return false;
}

pub fn isImageRejection(status: u16, body: []const u8) bool {
    if ((status == 400 or status == 422) and
        (containsIgnoreCase(body, "image") or
            containsIgnoreCase(body, "vision") or
            containsIgnoreCase(body, "multimodal")))
    {
        return true;
    }
    return status == 200 and isImageInputError(body);
}

pub fn isReasoningRejection(status: u16, body: []const u8) bool {
    if (status != 400) return false;
    return containsIgnoreCase(body, "reasoning") or
        containsIgnoreCase(body, "encrypted") or
        containsIgnoreCase(body, "thinking") or
        containsIgnoreCase(body, "signature") or
        containsIgnoreCase(body, "thought");
}

/// Checks `\b(?:messages|input)(?:\[\d+\]|\.\d+)\.content\b`.
fn hasIndexedContentPath(text: []const u8) bool {
    const roots = [_][]const u8{ "messages", "input" };
    for (roots) |root| {
        var i: usize = 0;
        while (i + root.len < text.len) : (i += 1) {
            if (!std.ascii.eqlIgnoreCase(text[i .. i + root.len], root)) continue;
            if (i > 0 and isWordChar(text[i - 1])) continue;
            var p = i + root.len;
            if (p >= text.len) continue;
            if (text[p] == '[') {
                p += 1;
                const d0 = p;
                while (p < text.len and std.ascii.isDigit(text[p])) : (p += 1) {}
                if (p == d0 or p >= text.len or text[p] != ']') continue;
                p += 1;
            } else if (text[p] == '.') {
                p += 1;
                const d0 = p;
                while (p < text.len and std.ascii.isDigit(text[p])) : (p += 1) {}
                if (p == d0) continue;
            } else continue;
            const suffix = ".content";
            if (p + suffix.len <= text.len and std.ascii.eqlIgnoreCase(text[p .. p + suffix.len], suffix)) {
                const after = p + suffix.len;
                if (after == text.len or !isWordChar(text[after])) return true;
            }
        }
    }
    return false;
}

/// Returns true when a provider error indicates a recently edited transcript was rejected and should be reverted.
pub fn rejectsTranscriptEdit(allocator: Allocator, status: u16, code: ?[]const u8, body: []const u8) bool {
    if (status == 400) return true;
    const msg = errorDetail(allocator, body) catch body;
    defer if (msg.ptr != body.ptr) allocator.free(msg);

    if (status == 422) {
        if (!hasIndexedContentPath(msg)) return false;
        return containsWordIgnoreCase(msg, "missing field") or
            containsWordIgnoreCase(msg, "invalid type") or
            containsWordIgnoreCase(msg, "unknown variant") or
            containsWordIgnoreCase(msg, "unknown field");
    }
    if (status != 200) return false;
    const c = code orelse return false;
    if (!std.mem.eql(u8, c, "validation_error") and !std.mem.eql(u8, c, "invalid_request_error")) {
        return false;
    }
    return containsIgnoreCase(msg, "no tool call found for function call output") or isUnpairedToolError(msg);
}

pub fn extractErrorCode(allocator: Allocator, body: []const u8) !?[]u8 {
    var parsed = json_util.parse(allocator, body) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    if (parsed.value.object.get("error")) |err_val| {
        switch (err_val) {
            .object => |eo| {
                if (eo.get("code")) |c| if (c == .string and c.string.len > 0) return try allocator.dupe(u8, c.string);
                if (eo.get("type")) |t| if (t == .string and t.string.len > 0) return try allocator.dupe(u8, t.string);
            },
            .string => |s| if (s.len > 0) return try allocator.dupe(u8, s),
            else => {},
        }
    }
    if (parsed.value.object.get("code")) |c| {
        if (c == .string and c.string.len > 0) return try allocator.dupe(u8, c.string);
    }
    return null;
}

pub fn errorDetail(allocator: Allocator, body: []const u8) ![]u8 {
    return errorDetailDepth(allocator, body, 0);
}

fn errorDetailDepth(allocator: Allocator, body: []const u8, depth: u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len == 0) return allocator.dupe(u8, "no details");

    if (depth < MAX_ERROR_DETAIL_DEPTH) {
        if (json_util.parse(allocator, trimmed)) |parsed_val| {
            var parsed = parsed_val;
            defer parsed.deinit();
            var root = parsed.value;
            if (root == .array and root.array.items.len > 0) {
                root = root.array.items[0];
            }
            if (root == .object) {
                const inner = root.object.get("error") orelse root;
                if (inner == .string) {
                    return innermost(allocator, inner.string, depth + 1);
                }
                if (inner == .object) {
                    const keys = [_][]const u8{ "message", "detail", "error_description" };
                    for (keys) |k| {
                        if (inner.object.get(k)) |v| {
                            if (v == .string and std.mem.trim(u8, v.string, " \t\r\n").len > 0) {
                                return innermost(allocator, v.string, depth + 1);
                            }
                        }
                    }
                }
                if (root.object.get("detail")) |d| {
                    if (d == .string) return innermost(allocator, d.string, depth + 1);
                }
            }
        } else |_| {}
    }

    if (extractHtmlTitle(trimmed)) |title| {
        const clean = std.mem.trim(u8, title, " \t\r\n");
        return allocator.dupe(u8, clean[0..output.utf8FloorBoundary(clean, @min(clean.len, 200))]);
    }

    return stripHtmlAndCollapse(allocator, trimmed, 400);
}

fn innermost(allocator: Allocator, message: []const u8, depth: u8) Allocator.Error![]u8 {
    if (depth < MAX_ERROR_DETAIL_DEPTH) {
        if (std.mem.indexOfScalar(u8, message, '{')) |start| {
            if (findBalancedJson(message[start..])) |slice| {
                const deeper = try errorDetailDepth(allocator, slice, depth + 1);
                if (!std.mem.eql(u8, deeper, "no details") and (deeper.len == 0 or deeper[0] != '{')) {
                    return deeper;
                }
                allocator.free(deeper);
            }
        }
    }
    return collapseWhitespace(allocator, message, 400);
}

fn findBalancedJson(s: []const u8) ?[]const u8 {
    if (s.len == 0 or s[0] != '{') return null;
    var depth: usize = 0;
    var in_str = false;
    var escape = false;
    for (s, 0..) |c, i| {
        if (in_str) {
            if (escape) {
                escape = false;
            } else if (c == '\\') {
                escape = true;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_str = true,
            '{' => depth += 1,
            '}' => {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0) return s[0 .. i + 1];
            },
            else => {},
        }
    }
    return null;
}

fn extractHtmlTitle(s: []const u8) ?[]const u8 {
    const open = "<title>";
    const close = "</title>";
    var i: usize = 0;
    while (i + open.len <= s.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(s[i .. i + open.len], open)) {
            const start = i + open.len;
            var j = start;
            while (j + close.len <= s.len) : (j += 1) {
                if (std.ascii.eqlIgnoreCase(s[j .. j + close.len], close)) {
                    return s[start..j];
                }
            }
            return null;
        }
    }
    return null;
}

fn stripHtmlAndCollapse(allocator: Allocator, s: []const u8, max_len: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var in_tag = false;
    var prev_space = true;
    for (s) |c| {
        if (c == '<') {
            in_tag = true;
            if (!prev_space and out.items.len < max_len) {
                try out.append(allocator, ' ');
                prev_space = true;
            }
            continue;
        }
        if (in_tag) {
            if (c == '>') in_tag = false;
            continue;
        }
        if (std.ascii.isWhitespace(c)) {
            if (!prev_space and out.items.len < max_len) {
                try out.append(allocator, ' ');
                prev_space = true;
            }
        } else {
            if (out.items.len > max_len) break;
            try out.append(allocator, c);
            prev_space = false;
        }
    }
    const bounded = if (out.items.len > max_len)
        out.items[0..output.utf8FloorBoundary(out.items, max_len)]
    else
        out.items;
    const trimmed = std.mem.trim(u8, bounded, " ");
    if (trimmed.len == 0) {
        out.deinit(allocator);
        return allocator.dupe(u8, "no details");
    }
    const res = try allocator.dupe(u8, trimmed);
    out.deinit(allocator);
    return res;
}

fn collapseWhitespace(allocator: Allocator, s: []const u8, max_len: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var prev_space = true;
    for (s) |c| {
        if (std.ascii.isWhitespace(c)) {
            if (!prev_space and out.items.len < max_len) {
                try out.append(allocator, ' ');
                prev_space = true;
            }
        } else {
            if (out.items.len > max_len) break;
            try out.append(allocator, c);
            prev_space = false;
        }
    }
    const bounded = if (out.items.len > max_len)
        out.items[0..output.utf8FloorBoundary(out.items, max_len)]
    else
        out.items;
    const trimmed = std.mem.trim(u8, bounded, " ");
    const res = try allocator.dupe(u8, trimmed);
    out.deinit(allocator);
    return res;
}

/// Parses `Retry-After` header value: either numeric seconds or IMF-fixdate HTTP date
/// (e.g. `Sun, 06 Nov 1994 08:49:37 GMT`). Rejects NaN/Inf, clamps negative to 0.0.
pub fn parseRetryAfter(raw: []const u8, now_epoch_s: f64) ?f64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;

    if (std.fmt.parseFloat(f64, trimmed)) |secs| {
        if (!std.math.isFinite(secs)) return null;
        return @max(0.0, secs);
    } else |_| {}

    if (parseHttpDateEpoch(trimmed)) |target_epoch| {
        const diff = @as(f64, @floatFromInt(target_epoch)) - now_epoch_s;
        if (!std.math.isFinite(diff)) return null;
        return @max(0.0, diff);
    }
    return null;
}

fn parseHttpDateEpoch(s: []const u8) ?i64 {
    const comma = std.mem.indexOfScalar(u8, s, ',') orelse return null;
    const rest = std.mem.trim(u8, s[comma + 1 ..], " ");
    var it = std.mem.tokenizeScalar(u8, rest, ' ');
    const day_s = it.next() orelse return null;
    const mon_s = it.next() orelse return null;
    const year_s = it.next() orelse return null;
    const time_s = it.next() orelse return null;

    const day = std.fmt.parseInt(u32, day_s, 10) catch return null;
    const year = std.fmt.parseInt(i64, year_s, 10) catch return null;
    const month: u32 = parseMonth(mon_s) orelse return null;
    if (day < 1 or day > 31 or year < 1970 or year > 9999) return null;

    var tit = std.mem.splitScalar(u8, time_s, ':');
    const hh = std.fmt.parseInt(u32, tit.next() orelse return null, 10) catch return null;
    const mm = std.fmt.parseInt(u32, tit.next() orelse return null, 10) catch return null;
    const ss = std.fmt.parseInt(u32, tit.next() orelse return null, 10) catch return null;
    if (hh > 23 or mm > 59 or ss > 60) return null;

    const days = civilToDays(year, month, day);
    return days * 86400 + @as(i64, hh) * 3600 + @as(i64, mm) * 60 + @as(i64, ss);
}

fn parseMonth(m: []const u8) ?u32 {
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    for (months, 1..) |name, idx| {
        if (std.ascii.eqlIgnoreCase(m, name)) return @intCast(idx);
    }
    return null;
}

/// Howard Hinnant's civil-from-days inverse: days since 1970-01-01.
fn civilToDays(y_in: i64, m: u32, d: u32) i64 {
    const y = y_in - @as(i64, if (m <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe: i64 = y - era * 400;
    const mp: i64 = @as(i64, m) + (if (m > 2) @as(i64, -3) else @as(i64, 9));
    const doy: i64 = @divTrunc(153 * mp + 2, 5) + @as(i64, d) - 1;
    const doe: i64 = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub fn urlHost(url: []const u8) []const u8 {
    if (std.mem.startsWith(u8, url, "unix://") or std.mem.startsWith(u8, url, "http+unix://")) {
        return "localhost";
    }
    const after_scheme = if (std.mem.indexOf(u8, url, "://")) |idx| url[idx + 3 ..] else url;
    const authority_end = std.mem.indexOfAny(u8, after_scheme, "/?#") orelse after_scheme.len;
    var authority = after_scheme[0..authority_end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        authority = authority[at + 1 ..];
    }
    if (authority.len > 0 and authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return authority;
        return authority[1..close];
    }
    if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
        return authority[0..colon];
    }
    return authority;
}

pub fn strictHttpsHost(api_base: []const u8, buf: []u8) ?[]const u8 {
    const uri = std.Uri.parse(api_base) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or (uri.port orelse 443) != 443 or
        uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return null;
    const host = uri.host orelse return null;
    return std.fmt.bufPrint(buf, "{f}", .{std.fmt.alt(host, .formatRaw)}) catch null;
}

pub fn isLoopbackHost(host: []const u8) bool {
    const h = if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    if (std.ascii.eqlIgnoreCase(h, "localhost") or std.ascii.eqlIgnoreCase(h, "localhost.") or
        std.mem.eql(u8, h, "::1") or std.mem.eql(u8, h, "0:0:0:0:0:0:0:1")) return true;
    if (!std.mem.startsWith(u8, h, "127.")) return false;
    var it = std.mem.splitScalar(u8, h[4..], '.');
    for (0..3) |_| {
        const octet = it.next() orelse return false;
        if (octet.len == 0 or octet.len > 3) return false;
        for (octet) |c| if (!std.ascii.isDigit(c)) return false;
        _ = std.fmt.parseUnsigned(u8, octet, 10) catch return false;
    }
    return it.next() == null;
}

pub fn isLocalHost(host: []const u8) bool {
    if (isLoopbackHost(host)) return true;
    const h = if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    return std.mem.eql(u8, h, "0.0.0.0") or std.mem.eql(u8, h, "::") or std.mem.eql(u8, h, "0:0:0:0:0:0:0:0");
}

pub fn isLocalApiBase(api_base: []const u8) bool {
    const base = std.mem.trim(u8, api_base, " \t\r\n");
    if (std.mem.indexOf(u8, base, "://") == null) return isLocalHost(base) or isLocalHost(urlHost(base));
    if (json_util.startsWithIgnoreCase(base, "unix://") or json_util.startsWithIgnoreCase(base, "http+unix://")) return true;
    const uri = std.Uri.parse(base) catch return false;
    var buf: [256]u8 = undefined;
    return isLocalHost((uri.host orelse return false).toRaw(&buf) catch return false);
}

pub const FailureContext = struct {
    api_base: []const u8,
    model: []const u8,
    auth_kind: []const u8,
    api_key_env: []const u8,
    status: u16,
    code: ?[]const u8,
    body: []const u8,
    retried_s: f64,
};

pub fn formatFailureText(allocator: Allocator, ctx: FailureContext) ![]u8 {
    const raw_host = urlHost(ctx.api_base);
    const host = if (raw_host.len > 0) raw_host else "the service";

    const raw_detail = if (ctx.status != 0) try errorDetail(allocator, ctx.body) else try allocator.dupe(u8, ctx.body);
    defer allocator.free(raw_detail);

    const ends_punct = raw_detail.len > 0 and (raw_detail[raw_detail.len - 1] == '.' or
        raw_detail[raw_detail.len - 1] == '!' or
        raw_detail[raw_detail.len - 1] == '?');
    const ends_url = endsWithUrl(raw_detail);
    const dot = if (ends_punct or ends_url) "" else ".";

    var secs_buf: [32]u8 = undefined;
    var retried_buf: [64]u8 = undefined;
    const retried = if (ctx.retried_s > 0.0)
        std.fmt.bufPrint(&retried_buf, ", still after retrying for {s}s", .{json_util.formatFixed(&secs_buf, ctx.retried_s, 0)}) catch ""
    else
        "";

    const chatgpt = std.mem.eql(u8, ctx.auth_kind, "chatgpt");
    const grok = std.mem.eql(u8, ctx.auth_kind, "grok");
    const codex = std.mem.eql(u8, ctx.auth_kind, "codex");
    const claude = std.mem.eql(u8, ctx.auth_kind, "claude");
    if (ctx.status == 0) {
        return std.fmt.allocPrint(allocator, "No answer from {s}{s}: {s}{s}", .{ host, retried, raw_detail, dot });
    }
    if (ctx.status == 401) {
        if (chatgpt or grok or codex or claude) {
            const who = if (grok) "Grok sign-in" else if (codex) "Codex sign-in" else if (claude) "Claude sign-in" else "ChatGPT sign-in";
            const login_cmd = if (grok) "hz login grok" else if (codex) "hz login codex" else if (claude) "hz login claude" else "hz login chatgpt";
            return std.fmt.allocPrint(
                allocator,
                "{s} did not accept the {s} (HTTP 401): {s}{s} Run `{s}` to sign in again.",
                .{ host, who, raw_detail, dot, login_cmd },
            );
        }
        return std.fmt.allocPrint(
            allocator,
            "{s} did not accept the API key (HTTP 401): {s}{s} Check the key in ${s}, or save a new one with `hz login <service>`.",
            .{ host, raw_detail, dot, ctx.api_key_env },
        );
    }
    if (ctx.status == 402 or (ctx.code != null and std.mem.eql(u8, ctx.code.?, "insufficient_quota"))) {
        return std.fmt.allocPrint(
            allocator,
            "{s} says the account has no credit or quota left (HTTP {d}): {s}{s}",
            .{ host, ctx.status, raw_detail, dot },
        );
    }
    if (ctx.status == 403) {
        return std.fmt.allocPrint(allocator, "{s} refused the request (HTTP 403): {s}{s}", .{ host, raw_detail, dot });
    }
    if (ctx.status == 404) {
        return std.fmt.allocPrint(
            allocator,
            "{s} does not know the model {s} or the address (HTTP 404): {s}{s} Pick another model or check api_base.",
            .{ host, ctx.model, raw_detail, dot },
        );
    }
    if (ctx.status == 413) {
        return std.fmt.allocPrint(allocator, "The request is too large for {s} (HTTP 413): {s}{s}", .{ host, raw_detail, dot });
    }
    if (ctx.status == 429) {
        return std.fmt.allocPrint(allocator, "{s} is limiting requests from this account (HTTP 429){s}: {s}{s}", .{ host, retried, raw_detail, dot });
    }
    if (ctx.status >= 500) {
        return std.fmt.allocPrint(allocator, "{s} is failing (HTTP {d}){s}: {s}{s}", .{ host, ctx.status, retried, raw_detail, dot });
    }
    if (ctx.status == 200) {
        return std.fmt.allocPrint(allocator, "{s} sent a reply that could not be read{s}: {s}{s}", .{ host, retried, raw_detail, dot });
    }
    return std.fmt.allocPrint(allocator, "{s} answered HTTP {d}: {s}{s}", .{ host, ctx.status, raw_detail, dot });
}

fn endsWithUrl(s: []const u8) bool {
    const last_space = std.mem.lastIndexOfAny(u8, s, " \t\r\n");
    const token = if (last_space) |idx| s[idx + 1 ..] else s;
    return std.mem.startsWith(u8, token, "http://") or std.mem.startsWith(u8, token, "https://");
}

test "errors scanners classify provider failures" {
    const gpa = std.testing.allocator;

    try std.testing.expect(isNonRetryableCode("insufficient_quota"));
    try std.testing.expect(isNonRetryableCode("content_filter"));
    try std.testing.expect(isNonRetryableCode("policy_violation"));
    try std.testing.expect(isNonRetryableCode("safety_filter"));
    try std.testing.expect(!isNonRetryableCode("server_error"));

    try std.testing.expect(isPolicyRejection("content_policy_violation", ""));
    try std.testing.expect(isPolicyRejection("CONTENT_FILTER", ""));
    try std.testing.expect(isPolicyRejection("policy_violation", ""));
    try std.testing.expect(isPolicyRejection("safety_filter", ""));
    try std.testing.expect(isPolicyRejection("server_error", "Request blocked due to Cybersecurity Risk detected"));
    try std.testing.expect(isPolicyRejection(null, "{\"error\":{\"message\":\"Prompt was flagged for possible policy misuse\"}}"));
    try std.testing.expect(isPolicyRejection(null, "blocked by content_policy_violation"));
    try std.testing.expect(isPolicyRejection(null, "blocked by content_filter"));
    try std.testing.expect(isPolicyRejection(null, "blocked by policy_violation"));
    try std.testing.expect(isPolicyRejection(null, "triggered safety_filter"));
    try std.testing.expect(!isPolicyRejection("server_error", "internal server error"));
    try std.testing.expect(!isPolicyRejection("rate_limit_exceeded", "too many requests"));

    try std.testing.expect(isEffortError(400, "output_config.effort: unsupported value xhigh"));
    try std.testing.expect(!isEffortError(500, "reasoning_effort"));

    try std.testing.expect(isOverflowError(413, null, "payload too large"));
    try std.testing.expect(isOverflowError(400, "context_length_exceeded", "too big"));
    try std.testing.expect(isOverflowError(400, null, "Your prompt is too long for this model"));
    try std.testing.expect(!isOverflowError(429, null, "rate limit exceeded context window"));

    try std.testing.expect(isUnpairedToolError("No tool output found for function call call_1"));
    try std.testing.expect(isImageInputError("invalid_image_format detected"));
    try std.testing.expect(isReasoningRejection(400, "Invalid signature in thinking block"));

    try std.testing.expect(rejectsTranscriptEdit(gpa, 400, null, "bad"));
    try std.testing.expect(rejectsTranscriptEdit(gpa, 422, null, "{\"error\":{\"message\":\"messages[1].content: missing field `type`\"}}"));
    try std.testing.expect(!rejectsTranscriptEdit(gpa, 422, null, "{\"error\":{\"message\":\"tools[0].name: missing field\"}}"));
    try std.testing.expect(rejectsTranscriptEdit(gpa, 200, "validation_error", "{\"error\":{\"message\":\"No tool call found for function call output\"}}"));

    const litellm = "{\"error\":{\"message\":\"litellm.APIError: {\\\"error\\\": {\\\"message\\\": \\\"Monthly quota exceeded\\\"}} failed\"}}";
    const detail = try errorDetail(gpa, litellm);
    defer gpa.free(detail);
    try std.testing.expectEqualStrings("Monthly quota exceeded", detail);

    const html_detail = try errorDetail(gpa, "<html><head><title>502 Bad Gateway</title></head><body>oops</body></html>");
    defer gpa.free(html_detail);
    try std.testing.expectEqualStrings("502 Bad Gateway", html_detail);

    try std.testing.expectEqual(@as(?f64, 3.5), parseRetryAfter("3.5", 1000.0));
    try std.testing.expectEqual(@as(?f64, null), parseRetryAfter("nan", 1000.0));
    try std.testing.expectEqual(@as(?f64, 10.0), parseRetryAfter("Thu, 01 Jan 1970 00:00:20 GMT", 10.0));
    try std.testing.expect(isLocalApiBase("http://127.0.0.1:8080/v1"));
    try std.testing.expect(isLocalApiBase("unix:///tmp/qwengine.sock"));
    try std.testing.expect(!isLocalApiBase("https://api.openai.com/v1"));

    const retried_txt = try formatFailureText(gpa, .{
        .api_base = "https://api.openai.com/v1",
        .model = "gpt-6-astra",
        .auth_kind = "api_key",
        .api_key_env = "OPENAI_API_KEY",
        .status = 429,
        .code = "rate_limit_exceeded",
        .body = "{\"error\":{\"message\":\"Slow down\"}}",
        .retried_s = 12.6,
    });
    defer gpa.free(retried_txt);
    try std.testing.expectEqualStrings(
        "api.openai.com is limiting requests from this account (HTTP 429), still after retrying for 13s: Slow down.",
        retried_txt,
    );

    const grok_401 = try formatFailureText(gpa, .{
        .api_base = "https://cli-chat-proxy.grok.com/v1",
        .model = "grok-4.7-build-fast",
        .auth_kind = "grok",
        .api_key_env = "XAI_API_KEY",
        .status = 401,
        .code = null,
        .body = "{\"error\":{\"message\":\"Token expired\"}}",
        .retried_s = 0.0,
    });
    defer gpa.free(grok_401);
    try std.testing.expectEqualStrings(
        "cli-chat-proxy.grok.com did not accept the Grok sign-in (HTTP 401): Token expired. Run `hz login grok` to sign in again.",
        grok_401,
    );

    const chatgpt_401 = try formatFailureText(gpa, .{
        .api_base = "https://api.openai.com/v1",
        .model = "gpt-6.2-sol",
        .auth_kind = "chatgpt",
        .api_key_env = "OPENAI_API_KEY",
        .status = 401,
        .code = null,
        .body = "{\"error\":{\"message\":\"Token expired\"}}",
        .retried_s = 0.0,
    });
    defer gpa.free(chatgpt_401);
    try std.testing.expectEqualStrings(
        "api.openai.com did not accept the ChatGPT sign-in (HTTP 401): Token expired. Run `hz login chatgpt` to sign in again.",
        chatgpt_401,
    );

    try std.testing.expectEqual(@as(?f64, null), parseRetryAfter("Sun, 06 Nov 999999999999999999 08:49:37 GMT", 1000.0));
    try std.testing.expectEqual(@as(?f64, null), parseRetryAfter("Sun, 06 Nov 10000 08:49:37 GMT", 1000.0));
    try std.testing.expect(parseRetryAfter("Sun, 06 Nov 9999 08:49:37 GMT", 1000.0) != null);

    var emojis: std.ArrayList(u8) = .empty;
    defer emojis.deinit(gpa);
    try emojis.append(gpa, 'x');
    for (0..120) |_| try emojis.appendSlice(gpa, "\xF0\x9F\x98\x80");

    const html_title = try std.fmt.allocPrint(gpa, "<html><title>{s}</title></html>", .{emojis.items});
    defer gpa.free(html_title);
    const d_title = try errorDetail(gpa, html_title);
    defer gpa.free(d_title);
    try std.testing.expect(std.unicode.utf8ValidateSlice(d_title));
    try std.testing.expect(d_title.len <= 200);

    const html_body = try std.fmt.allocPrint(gpa, "<div>{s}</div>", .{emojis.items});
    defer gpa.free(html_body);
    const d_html = try errorDetail(gpa, html_body);
    defer gpa.free(d_html);
    try std.testing.expect(std.unicode.utf8ValidateSlice(d_html));
    try std.testing.expect(d_html.len <= 400);

    const json_body = try std.fmt.allocPrint(gpa, "{{\"error\":{{\"message\":\"{s}\"}}}}", .{emojis.items});
    defer gpa.free(json_body);
    const d_json = try errorDetail(gpa, json_body);
    defer gpa.free(d_json);
    try std.testing.expect(std.unicode.utf8ValidateSlice(d_json));
    try std.testing.expect(d_json.len <= 400);
}

test "strictHttpsHost decodes into caller storage and rejects non-default origins" {
    var buf: [64]u8 = undefined;
    const host = strictHttpsHost("https://api%2Eopenai.com:443/v1", &buf).?;
    try std.testing.expectEqualStrings("api.openai.com", host);
    try std.testing.expect(&host[0] == &buf[0]);
    try std.testing.expect(strictHttpsHost("https://api.openai.com", buf[0..3]) == null);
    for ([_][]const u8{ "http://a", "https://user@a", "https://a:443/?", "https://a/#", "https://a:444" }) |base| {
        try std.testing.expect(strictHttpsHost(base, &buf) == null);
    }
}

test "formatFailureText reports Claude sign-in guidance on HTTP 401" {
    const gpa = std.testing.allocator;
    const claude_401 = try formatFailureText(gpa, .{
        .api_base = "https://api.anthropic.com",
        .model = "claude-opus-5-6",
        .auth_kind = "claude",
        .api_key_env = "ANTHROPIC_API_KEY",
        .status = 401,
        .code = "authentication_error",
        .body = "{\"error\":{\"message\":\"Token expired\"}}",
        .retried_s = 0.0,
    });
    defer gpa.free(claude_401);
    try std.testing.expectEqualStrings(
        "api.anthropic.com did not accept the Claude sign-in (HTTP 401): Token expired. Run `hz login claude` to sign in again.",
        claude_401,
    );
    try std.testing.expect(std.mem.indexOf(u8, claude_401, "Claude sign-in") != null);
    try std.testing.expect(std.mem.indexOf(u8, claude_401, "hz login claude") != null);
    try std.testing.expect(std.mem.indexOf(u8, claude_401, "$ANTHROPIC_API_KEY") == null);
}
